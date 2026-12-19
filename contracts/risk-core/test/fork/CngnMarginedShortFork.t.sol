// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {IAllowances} from "../../src/interfaces/IAllowances.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {FutureAsset} from "../../src/assets/FutureAsset.sol";
import {WrappedERC20Asset} from "../../src/assets/WrappedERC20Asset.sol";
import {DutchAuction} from "../../src/liquidation/DutchAuction.sol";
import {MarginEngine} from "../../src/risk-managers/MarginEngine.sol";
import {IDutchAuction} from "../../src/interfaces/IDutchAuction.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {IMarginEngine} from "../../src/interfaces/IMarginEngine.sol";
import {ISpotFeed} from "../../src/interfaces/ISpotFeed.sol";
import {OnchainBook} from "../../src/periphery/OnchainBook.sol";

/**
 * A cNGN holder hedging on cNGN-31DEC26 with nothing but cNGN: 1,000,000 cNGN posted, one contract (1,000,000 cNGN)
 * sold into the live book, no USDC ever deposited. On Base at a pinned block (2026-12-19), nothing sent.
 *
 * What it pins: the account borrows the USDC it owes against its cNGN; the dollar value is locked whichever way the
 * naira goes; and it can be auctioned only after the naira rises about 54%, not before. With cNGN counted at 0.5 and a
 * 15% maintenance requirement, a naira up by x leaves 0.5(1 + x) - x - 0.15(1 + x), which is zero at x = 0.538.
 *
 * Modelled: the index and the mark move by the same factor, the mark by the owner's setMark in the steps the asset
 * allows (5%, an hour apart), so the basis is held. The stable feed is held at 1: a cNGN depeg is not covered here.
 */
contract CngnMarginedShortFork is Test {
  uint constant FORK_BLOCK = 72_516_000;

  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  CashAsset constant CASH = CashAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  FutureAsset constant FUTURE = FutureAsset(0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75);
  WrappedERC20Asset constant BASE = WrappedERC20Asset(0x37c976bb5d4887a714ef19AF6B83e34fe2f37c98);
  MarginEngine constant ENGINE = MarginEngine(0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950);
  DutchAuction constant AUCTION = DutchAuction(0xd07176B006cE8246e930d37b8bc44B1154f8c4cE);
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  address constant CNGN = 0x46C85152bFe9f96829aA94755D9f915F9B10EF5F;

  uint constant MARKET = 2;
  uint96 constant SUB_ID = 1798725600; // cNGN-31DEC26
  uint constant LOT = 1e15;
  uint constant CNGN_POSTED = 1_000_000; // whole cNGN: one contract's worth
  uint constant MAX_STEP = 1.04e18; // inside the asset's 5% mark deviation

  address holder = makeAddr("cngn holder");
  uint acc;
  uint index0;
  uint mark0;
  uint factor = 1e18; // the naira's dollar price now, over its price at the fork

  function setUp() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), FORK_BLOCK);
    (index0,) = FUTURE.indexFeed().getSpot();
    mark0 = FUTURE.futureContracts(SUB_ID).markPrice;

    acc = SUBACCOUNTS.createAccount(holder, IManager(address(ENGINE)));
    deal(CNGN, holder, CNGN_POSTED * 1e6);
    vm.startPrank(holder);
    IERC20Metadata(CNGN).approve(address(BASE), type(uint).max);
    BASE.deposit(acc, CNGN_POSTED * 1e6);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(IAsset(address(FUTURE)), type(uint).max, type(uint).max);
    a[1] = IAllowances.AssetAllowance(IAsset(address(CASH)), type(uint).max, type(uint).max);
    SUBACCOUNTS.setAssetAllowances(acc, address(BOOK), a);
    vm.stopPrank();
  }

  /////////////
  // Helpers //
  /////////////

  function _sellOneContract() internal returns (uint avg, uint fee) {
    OnchainBook.PlaceOrder memory o = OnchainBook.PlaceOrder({
      marketId: MARKET,
      accountId: acc,
      isBuy: false,
      amount: 1000 * LOT,
      price: 0.00064e18,
      orderType: OnchainBook.OrderType.FillOrKill,
      reduceOnly: false,
      expiry: 0,
      maxFee: 10e18,
      deadline: uint64(block.timestamp),
      maxLevels: 20,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
    (,, uint quotedFee,) = BOOK.quote(
      OnchainBook.TakeOrder({
        marketId: MARKET,
        takerAccountId: acc,
        isBuy: false,
        amount: 1000 * LOT,
        limitPrice: 0.00064e18,
        minFill: 0,
        maxFee: 10e18,
        deadline: uint64(block.timestamp),
        maxLevels: 20,
        selfTradeMode: OnchainBook.SelfTradeMode.Abort,
        managerData: ""
      })
    );
    fee = quotedFee;
    uint filled;
    vm.prank(holder);
    (filled, avg,) = BOOK.placeOrder(o, "");
    assertEq(filled, 1000 * LOT, "filled in full");
  }

  function _mockFeeds() internal {
    vm.mockCall(
      address(FUTURE.indexFeed()), abi.encodeWithSelector(ISpotFeed.getSpot.selector), abi.encode(_at(index0), 1e18)
    );
    vm.mockCall(
      address(ENGINE.stableFeed()), abi.encodeWithSelector(ISpotFeed.getSpot.selector), abi.encode(1e18, 1e18)
    );
  }

  function _at(uint price) internal view returns (uint) {
    return price * factor / 1e18;
  }

  /// Walk the naira to `target` times its price at the fork, marking the series at every step as the chain would.
  function _moveNairaTo(uint target) internal {
    while (factor != target) {
      uint up = factor * MAX_STEP / 1e18;
      uint down = factor * 1e18 / MAX_STEP;
      factor = target > up ? up : target < down ? down : target;
      vm.warp(block.timestamp + FUTURE.minMarkInterval());
      _mockFeeds();
      address owner = FUTURE.owner();
      vm.prank(owner);
      FUTURE.setMark(SUB_ID, uint64(block.timestamp), _at(mark0));
      ENGINE.settleAccount(acc);
    }
  }

  function _cash() internal view returns (int) {
    return SUBACCOUNTS.getBalance(acc, CASH, 0);
  }

  /// What the account is worth in dollars: its cNGN at the index, plus its cash (a loan counts against it).
  function _worth() internal view returns (int) {
    return int(CNGN_POSTED * _at(index0)) + _cash();
  }

  function _assertNotLiquidatable() internal {
    assertGt(ENGINE.getMargin(acc, false), 0, "above maintenance");
    vm.expectRevert(IDutchAuction.DA_AccountIsAboveMaintenanceMargin.selector);
    AUCTION.startAuction(acc, 0);
  }

  ///////////
  // Tests //
  ///////////

  /// With no USDC in the account, the sale still fills: the fee is borrowed.
  function testAShortOpensWithOnlyCngn() public {
    assertEq(_cash(), 0);
    (, uint fee) = _sellOneContract();
    ENGINE.settleAccount(acc);
    assertEq(SUBACCOUNTS.getBalance(acc, FUTURE, SUB_ID), -1e18);
    assertEq(SUBACCOUNTS.getBalance(acc, BASE, 0), int(CNGN_POSTED * 1e18), "no cNGN sold");
    assertGt(fee, 0);
    assertLt(_cash(), 0, "a loan");
    assertGt(ENGINE.getMargin(acc, true), 0, "above initial margin");
    _assertNotLiquidatable();
    console2.log("cash after opening (USDC 1e18):", _cash());
  }

  /// The naira up 20%: the short's loss is borrowed, no cNGN is sold, and the dollar value has barely moved.
  function testANairaRiseIsBorrowedAndTheDollarValueHolds() public {
    _sellOneContract();
    ENGINE.settleAccount(acc);
    int worth = _worth();
    int cash = _cash();
    _moveNairaTo(1.2e18);

    int loss = int(CNGN_POSTED * (_at(mark0) - mark0));
    assertApproxEqAbs(cash - _cash(), loss, 0.05e18, "the loss, plus interest, is the loan");
    assertEq(SUBACCOUNTS.getBalance(acc, BASE, 0), int(CNGN_POSTED * 1e18), "no cNGN sold");
    assertApproxEqRel(_worth(), worth, 0.005e18, "dollar value held");
    _assertNotLiquidatable();
    console2.log("worth before (USDC 1e18):", worth);
    console2.log("worth after  (USDC 1e18):", _worth());

    // the cNGN secures the loan: it cannot all leave until the USDC is repaid
    vm.prank(holder);
    vm.expectRevert(IMarginEngine.SRM_PortfolioBelowMargin.selector);
    BASE.withdraw(acc, CNGN_POSTED * 1e6, holder);
  }

  /// The naira down 20%: the gain arrives as USDC, and the dollar value has barely moved.
  function testANairaFallPaysUsdcAndTheDollarValueHolds() public {
    _sellOneContract();
    ENGINE.settleAccount(acc);
    int worth = _worth();
    _moveNairaTo(0.8e18);
    assertGt(_cash(), 0, "paid in USDC");
    assertApproxEqRel(_worth(), worth, 0.005e18, "dollar value held");
    _assertNotLiquidatable();
    console2.log("worth before (USDC 1e18):", worth);
    console2.log("worth after  (USDC 1e18):", _worth());
  }

  /// Not auctionable at +50%; auctionable by +56%; the line is where the arithmetic above puts it.
  function testLiquidationStartsOnlyAfterAboutA54PercentRise() public {
    _sellOneContract();
    ENGINE.settleAccount(acc);
    bool initialBroken;
    while (ENGINE.getMargin(acc, false) >= 0) {
      if (factor <= 1.5e18) _assertNotLiquidatable();
      if (!initialBroken && ENGINE.getMargin(acc, true) < 0) {
        initialBroken = true;
        console2.log("initial margin broken at x1e18:", factor);
        assertApproxEqAbs(factor, 1.333e18, 0.02e18);
      }
      _moveNairaTo(factor + 0.005e18);
      assertLt(factor, 1.6e18, "never became liquidatable");
    }
    console2.log("maintenance margin broken at x1e18:", factor);
    console2.log("loan then (USDC 1e18):", _cash());
    assertApproxEqAbs(factor, 1.538e18, 0.02e18);
    AUCTION.startAuction(acc, 0);
    assertTrue(AUCTION.isAuctionLive(acc));
  }

  /// The control: the loan is what makes it work. With borrowing off the book cannot fill the same sale, and $5 of
  /// USDC in the account, enough for the fee, is all it takes to fill it.
  function testWithBorrowingOffTheSaleNeedsUsdc() public {
    address owner = ENGINE.owner();
    vm.prank(owner);
    ENGINE.setBorrowingEnabled(false);
    vm.expectRevert(OnchainBook.OB_BelowMinFill.selector);
    this.sellExternal();

    deal(USDC, holder, 5e6);
    vm.startPrank(holder);
    IERC20Metadata(USDC).approve(address(CASH), 5e6);
    CASH.deposit(acc, 5e6);
    vm.stopPrank();
    _sellOneContract();
    assertGt(_cash(), 0, "no loan");
  }

  function sellExternal() external {
    _sellOneContract();
  }
}
