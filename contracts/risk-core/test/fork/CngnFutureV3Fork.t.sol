// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {IAllowances} from "../../src/interfaces/IAllowances.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {FutureAsset} from "../../src/assets/FutureAsset.sol";
import {IFutureAssetV3} from "../../src/interfaces/IFutureAssetV3.sol";
import {FutureAssetV2} from "../../src/legacy/v2/FutureAssetV2.sol";
import {WrappedERC20Asset} from "../../src/assets/WrappedERC20Asset.sol";
import {DutchAuction} from "../../src/liquidation/DutchAuction.sol";
import {MarginEngine} from "../../src/risk-managers/MarginEngine.sol";
import {IDutchAuction} from "../../src/interfaces/IDutchAuction.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {IMarginEngine} from "../../src/interfaces/IMarginEngine.sol";
import {ISpotFeed} from "../../src/interfaces/ISpotFeed.sol";
import {OnchainBook} from "../../src/periphery/OnchainBook.sol";
import {DeployCngnFutureV3} from "../../scripts/deploy-cngn-future-v3.s.sol";

/**
 * cNGN futures on the v3 asset in an engine market of their own, beside the live v2 one in market 1: deploy-cngn-future-
 * v3.s.sol's own deploy(), then its three vault batches sent from the impersonated vault as written, on Base at a pinned
 * block just after the live hedge (account 79, short one v2 cNGN-31DEC26 contract against 1,000,000 cNGN). Nothing sent.
 *
 * What it pins: the cNGN in market 1 margins a short in the new market; the live hedge moves to either v3 series in its
 * own account; v2's and v3's 31 December series close out independently; a broken fixing recovers with no owner.
 *
 * Not covered: a real maker on the new series (a test buyer bids here), Matching, the services, completing a
 * liquidation, a cNGN depeg.
 */
contract CngnFutureV3Fork is Test {
  uint constant FORK_BLOCK = 72_664_400;

  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  CashAsset constant CASH = CashAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  FutureAssetV2 constant V2 = FutureAssetV2(0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75);
  WrappedERC20Asset constant BASE = WrappedERC20Asset(0x37c976bb5d4887a714ef19AF6B83e34fe2f37c98);
  MarginEngine constant ENGINE = MarginEngine(0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950);
  DutchAuction constant AUCTION = DutchAuction(0xd07176B006cE8246e930d37b8bc44B1154f8c4cE);
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  address constant CNGN = 0x46C85152bFe9f96829aA94755D9f915F9B10EF5F;

  uint constant V2_BOOK_MARKET = 2;
  uint96 constant V2_SUB_ID = 1798725600; // cNGN-31DEC26
  uint64 constant EXPIRY = 1806501600; // cNGN-31MAR27
  uint96 constant DEC = 1798736400; // the v3 cNGN-31DEC26, 17:00 UTC
  uint constant LIVE = 79;
  uint constant POSTED = 1_000_000; // whole cNGN: one contract's worth
  uint constant TICK = 1e10;

  address vault;
  address holder = makeAddr("cngn holder");
  address maker = makeAddr("maker");
  FutureAsset v3;
  DeployCngnFutureV3 script;
  uint bookMarket; // March's
  uint decBookMarket;
  uint96 constant subId = uint96(EXPIRY);
  uint index0;
  uint mark0; // March, on the tick
  uint decMark0;
  uint factor = 1e18;

  function setUp() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), FORK_BLOCK);
    vault = ENGINE.owner();
    (index0,) = V2.indexFeed().getSpot();

    script = new DeployCngnFutureV3();
    DeployCngnFutureV3.Params memory p = script.loadChainParams(0.1222e18, true);
    script.checkParams(p);
    v3 = script.deploy(p);
    vm.prank(address(script));
    script.assertDeployment(v3, p);
    mark0 = p.series[0].initialMark / TICK * TICK;
    decMark0 = p.series[1].initialMark / TICK * TICK;
    bookMarket = p.series[0].bookMarketId;
    decBookMarket = p.series[1].bookMarketId;

    _send(script.setupActions(v3, p));
    _send(script.enableActions(v3, p));
    _send(script.bookActions(v3, p));
    uint fee = script.BOOK_TAKER_FEE();
    vm.startPrank(vault);
    BOOK.setMarketParams(bookMarket, fee, 1, 3600, 10, true);
    BOOK.setMarketParams(decBookMarket, fee, 1, 3600, 10, true);
    vm.stopPrank();

    // a buyer with USDC rests a bid for two contracts of each series at its mark
    uint makerAcc = SUBACCOUNTS.createAccount(maker, IManager(address(ENGINE)));
    _depositUsdc(maker, makerAcc, 5_000e6);
    _allowBook(maker, makerAcc);
    vm.prank(maker);
    BOOK.placeOrder(_order(bookMarket, makerAcc, true, 2e18, mark0, OnchainBook.OrderType.PostOnly), "");
    vm.prank(maker);
    BOOK.placeOrder(_order(decBookMarket, makerAcc, true, 2e18, decMark0, OnchainBook.OrderType.PostOnly), "");
  }

  /////////////
  // Helpers //
  /////////////

  function _send(DeployCngnFutureV3.Action[] memory a) internal {
    for (uint i; i < a.length; ++i) {
      vm.prank(vault);
      (bool ok,) = a[i].to.call(a[i].data);
      assertTrue(ok, a[i].description);
    }
  }

  function _depositUsdc(address who, uint acc, uint amount) internal {
    deal(USDC, who, amount);
    vm.startPrank(who);
    IERC20Metadata(USDC).approve(address(CASH), amount);
    CASH.deposit(acc, amount);
    vm.stopPrank();
  }

  function _allowBook(address who, uint acc) internal {
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](3);
    a[0] = IAllowances.AssetAllowance(IAsset(address(v3)), type(uint).max, type(uint).max);
    a[1] = IAllowances.AssetAllowance(IAsset(address(V2)), type(uint).max, type(uint).max);
    a[2] = IAllowances.AssetAllowance(IAsset(address(CASH)), type(uint).max, type(uint).max);
    vm.prank(who);
    SUBACCOUNTS.setAssetAllowances(acc, address(BOOK), a);
  }

  function _order(uint market, uint acc, bool isBuy, uint amount, uint price, OnchainBook.OrderType t)
    internal
    view
    returns (OnchainBook.PlaceOrder memory)
  {
    return OnchainBook.PlaceOrder({
      marketId: market,
      accountId: acc,
      isBuy: isBuy,
      amount: amount,
      price: price,
      orderType: t,
      reduceOnly: false,
      expiry: 0,
      maxFee: 10e18,
      deadline: uint64(block.timestamp),
      maxLevels: 20,
      // account 79's owner has an older order resting on the v2 book, which Abort would refuse to cross
      selfTradeMode: OnchainBook.SelfTradeMode.CancelResting,
      managerData: ""
    });
  }

  function _sellV3(address who, uint acc, uint amount) internal {
    _sell(who, acc, bookMarket, mark0, amount);
  }

  function _sell(address who, uint acc, uint market, uint price, uint amount) internal {
    OnchainBook.PlaceOrder memory o = _order(market, acc, false, amount, price, OnchainBook.OrderType.FillOrKill);
    vm.prank(who);
    (uint filled,,) = BOOK.placeOrder(o, "");
    assertEq(filled, amount, "filled in full");
  }

  function _buyBackV2(address who) internal returns (uint avg) {
    OnchainBook.PlaceOrder memory o =
      _order(V2_BOOK_MARKET, LIVE, true, 1e18, index0 * 101 / 100 / TICK * TICK, OnchainBook.OrderType.FillOrKill);
    uint bought;
    vm.prank(who);
    (bought, avg,) = BOOK.placeOrder(o, "");
    assertEq(bought, 1e18);
    assertEq(_pos(LIVE, address(V2), V2_SUB_ID), 0, "out of v2");
  }

  /// A new account holding 1,000,000 cNGN and no USDC.
  function _cngnAccount() internal returns (uint acc) {
    acc = SUBACCOUNTS.createAccount(holder, IManager(address(ENGINE)));
    deal(CNGN, holder, POSTED * 1e6);
    vm.startPrank(holder);
    IERC20Metadata(CNGN).approve(address(BASE), POSTED * 1e6);
    BASE.deposit(acc, POSTED * 1e6);
    vm.stopPrank();
    _allowBook(holder, acc);
  }

  function _cash(uint acc) internal view returns (int) {
    return SUBACCOUNTS.getBalance(acc, CASH, 0);
  }

  function _pos(uint acc, address future, uint id) internal view returns (int) {
    return SUBACCOUNTS.getBalance(acc, IAsset(future), id);
  }

  function _mockFeeds() internal {
    vm.mockCall(
      address(V2.indexFeed()),
      abi.encodeWithSelector(ISpotFeed.getSpot.selector),
      abi.encode(index0 * factor / 1e18, 1e18)
    );
    vm.mockCall(
      address(ENGINE.stableFeed()), abi.encodeWithSelector(ISpotFeed.getSpot.selector), abi.encode(1e18, 1e18)
    );
  }

  /// Index and v3 mark moved together, in the steps and at the interval the asset allows.
  function _moveNairaTo(uint target, uint acc) internal {
    while (factor != target) {
      uint up = factor * 1.04e18 / 1e18;
      uint down = factor * 1e18 / 1.04e18;
      factor = target > up ? up : target < down ? down : target;
      vm.warp(block.timestamp + 1 hours);
      _mockFeeds();
      vm.prank(vault);
      v3.setMark(subId, uint64(block.timestamp), mark0 * factor / 1e18);
      ENGINE.settleAccount(acc);
    }
  }

  function _worth(uint acc) internal view returns (int) {
    return int(POSTED * index0 * factor / 1e18) + _cash(acc);
  }

  ///////////
  // Tests //
  ///////////

  /// The question itself: cNGN held in market 1 margins, and secures the loan for, a short in the new market.
  function testCngnInMarket1MarginsAV3ShortInItsOwnMarket() public {
    uint acc = _cngnAccount();
    int imBefore = ENGINE.getMargin(acc, true);
    int cashLive = _cash(LIVE);
    int imLive = ENGINE.getMargin(LIVE, true);
    _sellV3(holder, acc, 1e18);

    assertEq(_pos(acc, address(v3), subId), -1e18);
    assertEq(SUBACCOUNTS.getBalance(acc, BASE, 0), int(POSTED * 1e18), "no cNGN sold");
    assertLt(_cash(acc), 0, "the fee was borrowed");
    int im = ENGINE.getMargin(acc, true);
    assertGt(im, 0);
    // 25% of the notional (at the mark, not the tick it traded on) and the loan come off the cNGN's margin
    assertApproxEqAbs(im, imBefore - int(POSTED * mark0 / 4) + _cash(acc), 0.01e18);

    // market 1 and the live hedge are as they were
    assertEq(address(ENGINE.assetMap(1, IMarginEngine.AssetType.Future)), address(V2));
    assertEq(_cash(LIVE), cashLive);
    assertEq(ENGINE.getMargin(LIVE, true), imLive);
    console2.log("initial margin left (USDC 1e18):", im);
  }

  /// The control: with cNGN's factor in market 1 at zero the same sale cannot fill, so market 1's cNGN is what pays.
  function testWithoutCngnsMarginFactorTheSaleCannotFill() public {
    uint acc = _cngnAccount();
    vm.prank(vault);
    ENGINE.setBaseAssetMarginFactor(1, 0, 0);
    OnchainBook.PlaceOrder memory o = _order(bookMarket, acc, false, 1e18, mark0, OnchainBook.OrderType.FillOrKill);
    vm.prank(holder);
    vm.expectRevert();
    BOOK.placeOrder(o, "");
  }

  function testTheDollarValueHoldsBothWays() public {
    uint acc = _cngnAccount();
    _sellV3(holder, acc, 1e18);
    int worth = _worth(acc);
    _moveNairaTo(1.2e18, acc);
    assertLt(_cash(acc), -120e18, "the rise is a loan");
    assertApproxEqRel(_worth(acc), worth, 0.01e18, "naira up 20%");
    _moveNairaTo(0.8e18, acc);
    assertGt(_cash(acc), 120e18, "the fall is paid in USDC");
    assertApproxEqRel(_worth(acc), worth, 0.01e18, "naira down 20%");
    assertEq(SUBACCOUNTS.getBalance(acc, BASE, 0), int(POSTED * 1e18), "no cNGN sold");
  }

  /// Liquidation sees both markets: not before the naira is up 50%, and by 62%.
  function testLiquidationCountsBothMarkets() public {
    uint acc = _cngnAccount();
    _sellV3(holder, acc, 1e18);
    _moveNairaTo(1.5e18, acc);
    vm.expectRevert(IDutchAuction.DA_AccountIsAboveMaintenanceMargin.selector);
    AUCTION.startAuction(acc, 0);
    while (ENGINE.getMargin(acc, false) >= 0) {
      _moveNairaTo(factor + 0.005e18, acc);
      assertLt(factor, 1.62e18, "never became liquidatable");
    }
    AUCTION.startAuction(acc, 0);
    assertTrue(AUCTION.isAuctionLive(acc));
    console2.log("liquidatable at x1e18:", factor);
  }

  /// The live hedge rolled in its own account: March sold first, then December bought back, so it is never unhedged.
  /// Both shorts fit on the same cNGN, with about $2 of initial margin to spare: a slightly higher price would not fit,
  /// and the roll would go in two parts.
  function testTheLiveHedgeRollsToMarch() public {
    address owner = SUBACCOUNTS.ownerOf(LIVE);
    _allowBook(owner, LIVE);

    _sellV3(owner, LIVE, 1e18);
    int both = ENGINE.getMargin(LIVE, true);
    assertGt(both, 0);
    assertLt(both, 10e18, "barely fits");
    console2.log("initial margin with both open (USDC 1e18):", both);

    uint avg = _buyBackV2(owner);
    assertEq(_pos(LIVE, address(v3), subId), -1e18, "hedged to March");
    assertEq(SUBACCOUNTS.getBalance(LIVE, BASE, 0), int(POSTED * 1e18), "the same cNGN");
    assertGt(ENGINE.getMargin(LIVE, true), 100e18);
    console2.log("bought back at", avg);
    console2.log("loan after the roll (USDC 1e18):", _cash(LIVE));
  }

  /// December is dearer than March, so both December shorts do not fit at once: 90%, v2 closed, then the last 10%.
  function testTheLiveHedgeMovesToV3DecemberInTwoParts() public {
    address owner = SUBACCOUNTS.ownerOf(LIVE);
    _allowBook(owner, LIVE);
    OnchainBook.PlaceOrder memory o =
      _order(decBookMarket, LIVE, false, 1e18, decMark0, OnchainBook.OrderType.FillOrKill);
    vm.prank(owner);
    vm.expectRevert(OnchainBook.OB_BelowMinFill.selector);
    BOOK.placeOrder(o, "");

    _sell(owner, LIVE, decBookMarket, decMark0, 0.9e18);
    _buyBackV2(owner);
    _sell(owner, LIVE, decBookMarket, decMark0, 0.1e18);
    assertEq(_pos(LIVE, address(v3), DEC), -1e18, "hedged on v3 to 31 December");
    assertEq(SUBACCOUNTS.getBalance(LIVE, BASE, 0), int(POSTED * 1e18), "the same cNGN");
    console2.log("loan after the move (USDC 1e18):", _cash(LIVE));
  }

  /// 31 December with both open: v2 settles and closes out at 14:00 while v3 runs on, then v3 at 17:00.
  function testBothDecemberSeriesCloseOutOnTheirOwn() public {
    uint acc = _cngnAccount();
    _sell(holder, acc, decBookMarket, decMark0, 1e18);
    _mockFeeds();

    for (uint t = V2_SUB_ID - 1 hours; t <= V2_SUB_ID; t += 10 minutes) {
      vm.warp(t);
      V2.recordFixingSample(V2_SUB_ID);
    }
    V2.fixSettlementFromIndex(V2_SUB_ID);
    ENGINE.closeOutExpired(LIVE, V2_SUB_ID);
    assertEq(_pos(LIVE, address(V2), V2_SUB_ID), 0, "v2 closed out");
    vm.expectRevert(IMarginEngine.ME_NotSettled.selector);
    ENGINE.closeOutExpired(acc, DEC);
    assertEq(_pos(acc, address(v3), DEC), -1e18, "v3 still open");

    for (uint t = DEC - 30 minutes; t <= DEC; t += 2 minutes) {
      vm.warp(t);
      v3.recordFixingSample(DEC);
    }
    v3.fixSettlementFromIndex(DEC);
    ENGINE.closeOutExpired(acc, DEC);
    assertEq(_pos(acc, address(v3), DEC), 0, "v3 closed out");
    assertEq(SUBACCOUNTS.getBalance(acc, BASE, 0), int(POSTED * 1e18), "no cNGN sold");
  }

  /// The script refuses v2's expiry, and a December listed too late.
  function testTheScriptRefusesASharedOrLateExpiry() public {
    vm.rollFork(FORK_BLOCK);
    script = new DeployCngnFutureV3();
    DeployCngnFutureV3.Params memory p = script.loadChainParams(0.1222e18, true);
    p.series[1].expiry = uint64(V2_SUB_ID);
    vm.expectRevert("another market lists this expiry: closeOutExpired would couple them");
    script.checkParams(p);
    p.series[1].expiry = uint64(block.timestamp + 2 days);
    vm.expectRevert("a series expires within 3 days (INCLUDE_DEC=false?)");
    script.checkParams(p);
  }

  /// Expiry with a loan open and the sampling broken: no owner, a second window settles it, and the cNGN comes out.
  function testExpiryRecoversFromABrokenFixing() public {
    uint acc = _cngnAccount();
    _sellV3(holder, acc, 1e18);
    factor = 1.2e18;
    _mockFeeds();

    vm.warp(EXPIRY - 30 minutes);
    v3.recordFixingSample(subId); // then nothing
    vm.warp(EXPIRY + 1);
    vm.expectRevert(IFutureAssetV3.FA_FixingIncomplete.selector);
    v3.fixSettlementFromIndex(subId);
    v3.openRecoveryWindow(subId);
    IFutureAssetV3.Fixing memory f = v3.fixings(subId);
    for (uint t = f.windowStart; t <= f.windowEnd; t += 2 minutes) {
      vm.warp(t);
      v3.recordFixingSample(subId);
    }
    vm.warp(f.windowEnd + 1);
    v3.fixSettlementFromIndex(subId);
    ENGINE.closeOutExpired(acc, subId);
    assertEq(_pos(acc, address(v3), subId), 0, "closed out");

    int loan = _cash(acc);
    assertLt(loan, -120e18, "the rise is owed");
    _depositUsdc(holder, acc, uint(-loan) / 1e12 + 1);
    vm.prank(holder);
    BASE.withdraw(acc, POSTED * 1e6, holder);
    assertEq(IERC20Metadata(CNGN).balanceOf(holder), POSTED * 1e6, "all the cNGN is out");
  }
}
