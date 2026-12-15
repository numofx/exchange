// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {IAllowances} from "../../src/interfaces/IAllowances.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {IMarginEngine} from "../../src/interfaces/IMarginEngine.sol";
import {IFutureAsset} from "../../src/interfaces/IFutureAsset.sol";
import {ISpotFeed} from "../../src/interfaces/ISpotFeed.sol";
import {MarginEngine} from "../../src/risk-managers/MarginEngine.sol";
import {OnchainBook} from "../../src/periphery/OnchainBook.sol";

import {DeployMxnbFuture} from "../../scripts/deploy-mxnb-future.s.sol";

/**
 * MXNB-31DEC26 on Base at a pinned block (2026-12-15), nothing sent: the deploy script's own deploy(), then its three
 * vault batches sent from the impersonated vault exactly as written (to, data), then the book market enabled and one
 * fill between two fresh accounts. The world before the vault acts is pinned; nothing here reads head.
 *
 * Verified by breaking it: testWithoutMarket3sSpotFeedNothingFills drops the setOraclesForMarket action and the same
 * fill reverts, which is why it sits in SETUP, before the future is on the market.
 */
contract MxnbFutureFork is Test {
  uint constant FORK_BLOCK = 70_922_000;

  address constant VAULT = 0x1dcA42ab54Bd3862853A821F84B29BF65245F435;
  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  CashAsset constant CASH = CashAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  address constant ENGINE = 0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950;
  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  uint constant LOT = 0.1e18; // 100 MXNB
  uint constant TICK = 1e12;

  DeployMxnbFuture script;
  DeployMxnbFuture.Params params;
  DeployMxnbFuture.Deployment d;
  address maker = makeAddr("maker");
  address taker = makeAddr("taker");
  uint makerAcc;
  uint takerAcc;

  function setUp() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), FORK_BLOCK);
    script = new DeployMxnbFuture();
    params = script.loadChainParams();
    params.forwardSigner = makeAddr("forwardSigner");
    params.futureOICap = script.UNCAPPED();
    params.initialMark = script.fairForward(params);
    script.checkParams(params);
    d = script.deploy(params);
    vm.prank(address(script));
    script.assertDeployment(d, params);
  }

  /////////////
  // Helpers //
  /////////////

  function _send(DeployMxnbFuture.Action[] memory a, uint skip) internal {
    for (uint i = 0; i < a.length; i++) {
      if (i == skip) continue;
      vm.prank(VAULT);
      (bool ok, bytes memory ret) = a[i].to.call(a[i].data);
      if (!ok) {
        assembly {
          revert(add(ret, 32), mload(ret))
        }
      }
    }
  }

  function _all(uint skipSetup) internal {
    _send(script.vaultActions(d, params), skipSetup);
    _send(script.enableActions(d, params), type(uint).max);
    _send(script.bookActions(d, params), type(uint).max);
    vm.prank(VAULT);
    BOOK.setMarketParams(params.bookMarketId, 0.0005e18, 1, 3600, 10, true);
  }

  function _account(address owner, uint usdc) internal returns (uint acc) {
    acc = SUBACCOUNTS.createAccount(owner, IManager(ENGINE));
    deal(USDC, owner, usdc);
    vm.startPrank(owner);
    IERC20Metadata(USDC).approve(address(CASH), usdc);
    CASH.deposit(acc, usdc);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(IAsset(address(d.future)), type(uint).max, type(uint).max);
    a[1] = IAllowances.AssetAllowance(IAsset(address(CASH)), type(uint).max, type(uint).max);
    SUBACCOUNTS.setAssetAllowances(acc, address(BOOK), a);
    vm.stopPrank();
  }

  function _po(uint acc, bool isBuy, uint lots, uint price, OnchainBook.OrderType t)
    internal
    view
    returns (OnchainBook.PlaceOrder memory)
  {
    return OnchainBook.PlaceOrder({
      marketId: params.bookMarketId,
      accountId: acc,
      isBuy: isBuy,
      amount: lots * LOT,
      price: price,
      orderType: t,
      reduceOnly: false,
      expiry: 0,
      maxFee: 1_000e18,
      deadline: uint64(block.timestamp),
      maxLevels: 20,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
  }

  /// A maker rests 50 lots (5,000 MXNB) at the initial mark; the taker buys 20 lots (2,000 MXNB, ~$100) fill-or-kill.
  function _trade() internal returns (uint filled) {
    makerAcc = _account(maker, 1_000e6);
    takerAcc = _account(taker, 1_000e6);
    uint price = params.initialMark / TICK * TICK;
    vm.prank(maker);
    BOOK.placeOrder(_po(makerAcc, false, 50, price, OnchainBook.OrderType.PostOnly), "");
    vm.prank(taker);
    (filled,,) = BOOK.placeOrder(_po(takerAcc, true, 20, price, OnchainBook.OrderType.FillOrKill), "");
  }

  ///////////
  // Tests //
  ///////////

  function testDeploysClosedAndNominatedToTheVault() public view {
    MarginEngine engine = MarginEngine(ENGINE);
    assertEq(engine.lastMarketId(), 2, "no market 3 until the vault");
    IFutureAsset.FutureContract memory c = d.future.futureContracts(d.subId);
    assertTrue(c.listed);
    assertEq(c.expiry, 1798732800, "Thu 2026-12-31 16:00 UTC");
    assertEq(c.lastTradeTime, 1798731000, "15:30");
    assertEq(d.future.contractSize(), 1_000e18);
    (uint spot,) = d.indexFeed.getSpot();
    assertGt(spot, 0.045e18, "MXN / USD, USD per MXN");
    assertLt(spot, 0.055e18);
    // the initial mark is the carry forward: a little under the index for a positive MXN carry
    assertLt(c.markPrice, spot);
    assertGt(c.markPrice, spot * 997 / 1000);
  }

  function testTheThreeBatchesOpenMarket3AndTheBookMarket() public {
    MarginEngine engine = MarginEngine(ENGINE);
    address ngnFuture = address(engine.assetMap(1, IMarginEngine.AssetType.Future));
    address eurFuture = address(engine.assetMap(2, IMarginEngine.AssetType.Future));
    _all(type(uint).max);
    assertEq(engine.lastMarketId(), 3);
    assertEq(address(engine.assetMap(3, IMarginEngine.AssetType.Future)), address(d.future));
    (ISpotFeed spotFeed,,) = engine.getMarketFeeds(3);
    assertEq(address(spotFeed), address(d.indexFeed));
    (uint mm, uint im) = engine.futureMarginRequirements(3);
    assertEq(mm, 0.1e18);
    assertEq(im, 0.15e18);
    assertEq(d.future.totalPositionCap(IManager(ENGINE)), type(uint).max, "uncapped");
    assertEq(d.future.owner(), VAULT);
    assertEq(d.forwardFeed.owner(), VAULT);
    assertEq(d.indexFeed.owner(), VAULT);
    // markets 1 and 2 as they were
    assertEq(address(engine.assetMap(1, IMarginEngine.AssetType.Future)), ngnFuture);
    assertEq(address(engine.assetMap(2, IMarginEngine.AssetType.Future)), eurFuture);
    OnchainBook.Market memory m = BOOK.markets(params.bookMarketId);
    assertEq(address(m.future), address(d.future));
    assertEq(m.subId, d.subId);
    assertEq(m.lotSize, 0.1e18);
    assertTrue(m.enabled);
  }

  function testAFillOpensBothSidesWithMarginOnMarket3() public {
    _all(type(uint).max);
    uint filled = _trade();
    assertEq(filled, 20 * LOT, "2,000 MXNB");
    assertEq(SUBACCOUNTS.getBalance(takerAcc, IAsset(address(d.future)), d.subId), int(20 * LOT));
    assertEq(SUBACCOUNTS.getBalance(makerAcc, IAsset(address(d.future)), d.subId), -int(20 * LOT));
    // both accounts compute margin through market 3, and hold plenty: ~$100 notional at 15% against $1,000
    (int takerIm,) = MarginEngine(ENGINE).getMarginAndMarkToMarket(takerAcc, true, 0);
    (int makerIm,) = MarginEngine(ENGINE).getMarginAndMarkToMarket(makerAcc, true, 0);
    assertGt(takerIm, 900e18);
    assertGt(makerIm, 900e18);
  }

  /// The break: SETUP without setOraclesForMarket (action 4). The future lists on market 3 but the market has no spot
  /// feed, and the engine reads it for any account holding market 3: the fill cannot pass its margin check.
  function testWithoutMarket3sSpotFeedNothingFills() public {
    _all(4);
    makerAcc = _account(maker, 1_000e6);
    takerAcc = _account(taker, 1_000e6);
    uint price = params.initialMark / TICK * TICK;
    vm.prank(maker);
    BOOK.placeOrder(_po(makerAcc, false, 50, price, OnchainBook.OrderType.PostOnly), "");
    vm.prank(taker);
    vm.expectRevert();
    BOOK.placeOrder(_po(takerAcc, true, 20, price, OnchainBook.OrderType.FillOrKill), "");
  }
}
