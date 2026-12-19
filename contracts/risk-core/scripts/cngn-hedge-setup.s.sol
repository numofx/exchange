// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import "forge-std/console2.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../src/SubAccounts.sol";
import {IAllowances} from "../src/interfaces/IAllowances.sol";
import {WrappedERC20Asset} from "../src/assets/WrappedERC20Asset.sol";
import {FutureAsset} from "../src/assets/FutureAsset.sol";
import {MarginEngine} from "../src/risk-managers/MarginEngine.sol";
import {IAsset} from "../src/interfaces/IAsset.sol";
import {IManager} from "../src/interfaces/IManager.sol";
import {OnchainBook} from "../src/periphery/OnchainBook.sol";

/**
 * Hedge cNGN on cNGN-31DEC26 with the cNGN itself as the only margin: a new account under MarginEngine v2 owned by the
 * sender, `HEDGE_LOTS` x 1,000 cNGN deposited, and the same amount of the future sold, so the size and the collateral
 * always match. No USDC is deposited: what the short owes is borrowed against the cNGN
 * (test/fork/CngnMarginedShortFork.t.sol).
 *
 *   HEDGE_MODE=rest (default): one PostOnly sell at `HEDGE_PRICE`, no fee, expiring in `HEDGE_TTL` seconds (1 day).
 *     It must undercut the book's best ask: at an equal price the maker's spline fills first. NOT HEDGED until it fills.
 *   HEDGE_MODE=take: one FillOrKill sell, at `HEDGE_PRICE` or better, paying the 15 bps fee. Hedged at once.
 *
 *   Rehearse (nothing sent; the cNGN is dealt inside the simulation, and a price is picked if none is given):
 *     REHEARSE=true HEDGE_MODE=rest forge script scripts/cngn-hedge-setup.s.sol --fork-url $BASE_RPC_URL \
 *       --sender <wallet, with a little ETH> --skip-simulation
 *   Send (the wallet's own key, holding the cNGN and a little ETH):
 *     HEDGE_MODE=rest HEDGE_PRICE=<18 dp> forge script scripts/cngn-hedge-setup.s.sol --rpc-url $BASE_RPC_URL \
 *       --account <name> --sender <wallet> --broadcast --slow --skip-simulation
 *   --skip-simulation: forge's replay runs its clock ahead of the forked state, so the maker's 60-second quote can
 *   expire in it and a good sale reverts OB_BelowMinFill before anything is sent (2026-12-19). The checks below still run.
 *   The book's bids are nearly all Numo's own maker (#60): until others buy, a sale to it moves the risk within Numo.
 */
contract CngnHedgeSetup is Script, StdCheats {
  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  IAsset constant CASH = IAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  FutureAsset constant FUTURE = FutureAsset(0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75);
  WrappedERC20Asset constant BASE = WrappedERC20Asset(0x37c976bb5d4887a714ef19AF6B83e34fe2f37c98);
  MarginEngine constant ENGINE = MarginEngine(0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950);
  address constant CNGN = 0x46C85152bFe9f96829aA94755D9f915F9B10EF5F;
  uint constant MARKET = 2;
  uint96 constant SUB_ID = 1798725600; // cNGN-31DEC26
  uint constant TICK = 1e10;
  uint constant LOT = 1e15; // 1,000 cNGN
  uint constant MAX_LOTS = 3000; // about all the book bids for

  struct Plan {
    bool take;
    uint lots;
    uint price;
    uint ttl;
    uint maxFee;
  }

  function run() external returns (uint acc, uint orderId) {
    Plan memory p = _plan();
    require(ENGINE.borrowingEnabled(), "borrowing is off: a cNGN-only short cannot pay what it owes");
    require(IERC20Metadata(CNGN).balanceOf(msg.sender) >= p.lots * 1000e6, "the wallet holds too little cNGN");

    vm.startBroadcast(msg.sender);
    acc = _openAndFund(p.lots);
    orderId = _place(acc, p);
    vm.stopBroadcast();

    _readBack(acc, orderId, p);
  }

  /// The order to send, checked against the book as it is now.
  function _plan() internal returns (Plan memory p) {
    bool rehearse = vm.envOr("REHEARSE", false);
    p.take = _isTake(vm.envOr("HEDGE_MODE", string("rest")));
    p.lots = vm.envOr("HEDGE_LOTS", uint(1000));
    p.ttl = vm.envOr("HEDGE_TTL", uint(1 days));
    p.price = vm.envOr("HEDGE_PRICE", uint(0));
    require(p.lots > 0 && p.lots <= MAX_LOTS, "HEDGE_LOTS: 1 to 3000 (1,000 cNGN each)");

    (, uint bestBid,) = _quoteSell(1);
    uint bestAsk = _bestAsk();
    (uint sellable, uint avgBid, uint fee) = _quoteSell(p.lots);
    console2.log("best bid, ask", bestBid, bestAsk);
    if (rehearse) {
      deal(CNGN, msg.sender, p.lots * 1000e6);
      if (p.price == 0) p.price = p.take ? avgBid * 995 / 1000 / TICK * TICK : bestAsk - TICK;
      console2.log("REHEARSAL: cNGN dealt; nothing is sent");
    }

    require(p.price > 0, "HEDGE_PRICE (18 dp) is required");
    require(p.price % TICK == 0, "price is off the tick");
    if (p.take) {
      require(sellable == p.lots * LOT, "the book does not bid for all of it");
      require(avgBid >= p.price, "the book pays less than HEDGE_PRICE");
      p.maxFee = fee * 11 / 10;
      console2.log("average price", avgBid);
      console2.log("fee (USDC 1e18)", fee);
    } else {
      require(p.price > bestBid, "a resting sell must be above the best bid");
      require(p.price < bestAsk, "a resting sell must be below the best ask, or it fills last");
    }
  }

  function _openAndFund(uint lots) internal returns (uint acc) {
    acc = SUBACCOUNTS.createAccount(msg.sender, IManager(address(ENGINE)));
    IERC20Metadata(CNGN).approve(address(BASE), lots * 1000e6);
    BASE.deposit(acc, lots * 1000e6);
    // The book may sell this much and no more, and move cash for the fee and the fill's variation margin
    uint cashBound = lots * 0.1e18; // $100 for 1,000 lots
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(IAsset(address(FUTURE)), 0, lots * LOT);
    a[1] = IAllowances.AssetAllowance(CASH, cashBound, cashBound);
    SUBACCOUNTS.setAssetAllowances(acc, address(BOOK), a);
  }

  function _place(uint acc, Plan memory p) internal returns (uint orderId) {
    OnchainBook.PlaceOrder memory o;
    o.marketId = MARKET;
    o.accountId = acc;
    o.amount = p.lots * LOT;
    o.price = p.price;
    o.orderType = p.take ? OnchainBook.OrderType.FillOrKill : OnchainBook.OrderType.PostOnly;
    o.expiry = p.take ? 0 : uint64(block.timestamp + p.ttl);
    o.maxFee = p.maxFee;
    o.deadline = uint64(block.timestamp + 300);
    o.maxLevels = p.take ? 20 : 1;
    o.selfTradeMode = OnchainBook.SelfTradeMode.Abort;
    (,, orderId) = BOOK.placeOrder(o, "");
  }

  /// What is on chain, not what was sent.
  function _readBack(uint acc, uint orderId, Plan memory p) internal view {
    require(SUBACCOUNTS.ownerOf(acc) == msg.sender, "owner");
    require(address(SUBACCOUNTS.manager(acc)) == address(ENGINE), "manager");
    require(SUBACCOUNTS.getBalance(acc, BASE, 0) == int(p.lots * 1000e18), "collateral");
    int position = SUBACCOUNTS.getBalance(acc, FUTURE, SUB_ID);
    console2.log("account", acc);
    console2.log("cNGN posted", p.lots * 1000);
    if (p.take) {
      require(position == -int(p.lots * LOT), "position");
      console2.log("HEDGED: position in lots", p.lots);
    } else {
      require(position == 0 && BOOK.order(MARKET, orderId).lots == p.lots, "the order as stored");
      console2.log("RESTING, NOT HEDGED until it fills: order", orderId);
      console2.log("price", p.price);
    }
    require(ENGINE.getMargin(acc, true) > 0, "initial margin");
  }

  function _isTake(string memory mode) internal pure returns (bool) {
    bytes32 m = keccak256(bytes(mode));
    if (m == keccak256("take")) return true;
    require(m == keccak256("rest"), "HEDGE_MODE: rest or take");
    return false;
  }

  function _quoteSell(uint lots) internal view returns (uint filled, uint avg, uint fee) {
    (filled, avg, fee,) = BOOK.quote(_takeOrder(false, lots));
  }

  function _bestAsk() internal view returns (uint avg) {
    (, avg,,) = BOOK.quote(_takeOrder(true, 1));
  }

  function _takeOrder(bool isBuy, uint lots) internal view returns (OnchainBook.TakeOrder memory) {
    return OnchainBook.TakeOrder({
      marketId: MARKET,
      takerAccountId: 0,
      isBuy: isBuy,
      amount: lots * LOT,
      limitPrice: isBuy ? type(uint).max / 2 : 1,
      minFill: 0,
      maxFee: type(uint).max,
      deadline: uint64(block.timestamp),
      maxLevels: 20,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
  }
}
