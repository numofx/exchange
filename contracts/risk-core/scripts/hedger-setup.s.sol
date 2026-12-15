// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import "forge-std/console2.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../src/SubAccounts.sol";
import {IAllowances} from "../src/interfaces/IAllowances.sol";
import {CashAsset} from "../src/assets/CashAsset.sol";
import {IAsset} from "../src/interfaces/IAsset.sol";
import {IManager} from "../src/interfaces/IManager.sol";
import {OnchainBook} from "../src/periphery/OnchainBook.sol";
import {FifoBookLib} from "../src/periphery/FifoBookLib.sol";

/**
 * The hedge experiment's hedger, on cNGN-31DEC26 (OnchainBook v3, market 2): a new account under MarginEngine v2
 * owned by the sender, `HEDGER_USDC` deposited as cash, the book allowed to sell `HEDGER_LOTS` and to move cash for
 * variation margin (bounded, not 2^128), and one PostOnly sell of `HEDGER_LOTS` at `HEDGER_PRICE`, expiring in
 * `HEDGER_TTL` seconds. Rehearsed in test/fork/HedgerExperimentFork.t.sol.
 *
 * Refuses unless #60's spline is widened to `MIN_HALF_SPREAD` ticks and #60's best ask is at least `MIN_GAP_TICKS`
 * above the price: at an equal price the spline fills first (OnchainBookTaker.sol:558), so a tie hands the lock to #60.
 *
 *   Rehearse (nothing sent; #60 widened and USDC dealt inside the simulation):
 *     REHEARSE=true [HEDGER_PRICE=<18 dp>] forge script scripts/hedger-setup.s.sol --fork-url $BASE_RPC_URL \
 *       --sender <hedger address>
 *   Send (the hedger's own key, after #60's widening is deployed and read back):
 *     HEDGER_PRICE=<18 dp> forge script scripts/hedger-setup.s.sol --rpc-url $BASE_RPC_URL --account <hedger> --broadcast
 */
contract HedgerSetup is Script, StdCheats {
  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  CashAsset constant CASH = CashAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  IAsset constant FUTURE = IAsset(0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75);
  address constant ENGINE = 0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950;
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  uint constant MARKET = 2;
  uint constant MAKER = 60;
  uint constant TICK = 1e10;
  uint constant LOT = 1e15;
  uint32 constant MIN_HALF_SPREAD = 303;
  uint constant MIN_GAP_TICKS = 150;

  function run() external {
    bool rehearse = vm.envOr("REHEARSE", false);
    // a rehearsal without a price takes #60's best ask before the widening, as the plan's H
    uint price = vm.envOr("HEDGER_PRICE", uint(0));
    if (price == 0 && rehearse) price = _bestAsk();
    require(price > 0, "HEDGER_PRICE (18 dp) is required");
    uint lots = vm.envOr("HEDGER_LOTS", uint(1_000));
    uint usdc = vm.envOr("HEDGER_USDC", uint(400e6));
    uint ttl = vm.envOr("HEDGER_TTL", uint(2 hours));
    address hedger = msg.sender;

    require(price % TICK == 0, "price is off the tick");
    if (rehearse) _rehearsalWorld(hedger, usdc);

    // Before anything is sent
    require(BOOK.splines(MARKET, MAKER).halfSpreadTicks >= MIN_HALF_SPREAD, "#60 is not widened: deploy and read back first");
    require(BOOK.splines(MARKET, MAKER).active, "#60 is not quoting");
    uint makerAsk = _bestAsk();
    console2.log("#60 best ask", makerAsk);
    require(makerAsk >= price + MIN_GAP_TICKS * TICK, "#60's ask is within MIN_GAP_TICKS of the price");
    require(IERC20Metadata(USDC).balanceOf(hedger) >= usdc, "the hedger holds too little USDC");

    vm.startBroadcast();
    uint acc = SUBACCOUNTS.createAccount(hedger, IManager(ENGINE));
    IERC20Metadata(USDC).approve(address(CASH), usdc);
    CASH.deposit(acc, usdc);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(FUTURE, 0, lots * LOT);
    a[1] = IAllowances.AssetAllowance(IAsset(address(CASH)), usdc * 1e12, usdc * 1e12);
    SUBACCOUNTS.setAssetAllowances(acc, address(BOOK), a);
    (,, uint orderId) = BOOK.placeOrder(
      OnchainBook.PlaceOrder({
        marketId: MARKET,
        accountId: acc,
        isBuy: false,
        amount: lots * LOT,
        price: price,
        orderType: OnchainBook.OrderType.PostOnly,
        reduceOnly: false,
        expiry: uint64(block.timestamp + ttl),
        maxFee: 0,
        deadline: uint64(block.timestamp + 300),
        maxLevels: 1,
        selfTradeMode: OnchainBook.SelfTradeMode.Abort,
        managerData: ""
      }),
      ""
    );
    vm.stopBroadcast();

    // Read back what is on chain, not what was sent
    require(address(SUBACCOUNTS.manager(acc)) == ENGINE, "manager");
    require(SUBACCOUNTS.ownerOf(acc) == hedger, "owner");
    FifoBookLib.Order memory o = BOOK.order(MARKET, orderId);
    require(o.accountId == acc && o.lots == lots && o.expiry == block.timestamp + ttl, "the order as stored");
    require(_bestAsk() == price, "the hedger's ask is not the book's best");
    console2.log("hedger account", acc);
    console2.log("order id", orderId);
    console2.log("order lots", uint(o.lots));
    console2.log("order expiry", uint(o.expiry));
    console2.log("book best ask", price);
  }

  function _bestAsk() internal view returns (uint avg) {
    (, avg,,) = BOOK.quote(
      OnchainBook.TakeOrder({
        marketId: MARKET,
        takerAccountId: 0,
        isBuy: true,
        amount: LOT,
        limitPrice: type(uint).max / 2,
        minFill: 0,
        maxFee: type(uint).max,
        deadline: uint64(block.timestamp),
        maxLevels: 20,
        selfTradeMode: OnchainBook.SelfTradeMode.Abort,
        managerData: ""
      })
    );
  }

  /// Simulation only: #60 widened as its deploy would send it, and USDC for the hedger.
  function _rehearsalWorld(address hedger, uint usdc) internal {
    OnchainBook.SplineView memory sp = BOOK.splines(MARKET, MAKER);
    OnchainBook.SplineUpdate[] memory u = new OnchainBook.SplineUpdate[](1);
    u[0] = OnchainBook.SplineUpdate({
      marketId: MARKET,
      accountId: MAKER,
      offsetTicks: sp.offsetTicks,
      halfSpreadTicks: MIN_HALF_SPREAD,
      bidCurve: sp.bidCurve,
      askCurve: sp.askCurve,
      skewTicksPerLot: sp.skewTicksPerLot,
      maxSkewTicks: sp.maxSkewTicks,
      refillLotsPerSecond: sp.refillLotsPerSecond,
      ttl: 60,
      seq: sp.seq + 1,
      selfPriced: true
    });
    vm.prank(sp.owner);
    BOOK.updateSplines(u);
    deal(USDC, hedger, usdc);
    console2.log("REHEARSAL: #60 widened to", uint(MIN_HALF_SPREAD), "and USDC dealt; nothing is sent");
  }
}
