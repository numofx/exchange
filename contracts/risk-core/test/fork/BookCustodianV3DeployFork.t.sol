// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {IAllowances} from "../../src/interfaces/IAllowances.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {OnchainBook} from "../../src/periphery/OnchainBook.sol";
import {BookCustodian, ICustodianAsset} from "../../src/periphery/BookCustodian.sol";
import {DeployBookCustodianV3} from "../../scripts/deploy-book-custodian-v3.s.sol";

/**
 * deploy-book-custodian-v3.s.sol against Base after the v3 cutover (OnchainBook v3 live, both makers on it): the
 * script's exact deploy and postconditions, then the app's path on the live book: a wallet opens and funds an account;
 * its TRADING KEY places a resting cNGN ask through `act` (KeyModule); another user's wallet buys through `act` (IOC)
 * and fills it at its price; a `take` through the new custodian against a spline; the v2 books refused. The world
 * before the deploy: the block is pinned (CLAUDE.md). Requires BASE_RPC_URL.
 */
contract BookCustodianV3DeployFork is Test {
  /// @dev After the cutover (2026-12-01 14:52 UTC): v3 live, makers on it, custodian v3 not deployed
  uint constant FORK_BLOCK = 64_732_000;
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  address constant VAULT = 0x1dcA42ab54Bd3862853A821F84B29BF65245F435;
  address constant ENGINE = 0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950;
  address constant CASH = 0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272;
  address constant CNGN_FUTURE = 0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75;
  uint96 constant CNGN_SUB = 1798725600;
  uint constant TICK = 1e10;
  address constant V2_BOOK = 0x83C5741a24d57189379E1215F7A22d9f048E89d5;

  DeployBookCustodianV3 script;
  BookCustodian custodian;
  SubAccounts sa = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  uint nonce;

  function setUp() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), FORK_BLOCK);
    script = new DeployBookCustodianV3();
    script.loadAndCheck();
    custodian = script.deploy();
  }

  function testThePostconditionsHold() public view {
    script.assertDeployment(custodian);
    assertTrue(custodian.allowed(BookCustodian.Kind.KeyModule, address(BOOK)));
    assertFalse(custodian.allowed(BookCustodian.Kind.Book, V2_BOOK), "the v2 books are not on it");
    assertEq(custodian.owner(), VAULT);
  }

  /// The app's path on the live v3 book, at once: no queue.
  function testAppUsersTradeOnV3ThroughTheNewCustodianAtOnce() public {
    uint maker = _testMaker();
    (uint aPk, uint aKeyPk, uint bPk) = (0xA11CE5, 0xA11CE6, 0xB0B5);
    uint accA = _custodied(vm.addr(aPk));
    uint accB = _custodied(vm.addr(bPk));
    vm.prank(vm.addr(aPk));
    custodian.setTradingKey(vm.addr(aKeyPk), uint64(block.timestamp + 1 days));

    // just inside the live best ask (#60 prices off the forward, under the spot index by the carry), never crossing
    // the best bid: B's buy reaches A's order first
    uint price = (_best(true) / TICK - 2) * TICK;
    // A's trading key rests an ask (KeyModule), persisting the grant its later fill needs
    _act(
      aKeyPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, false, 30, price, OnchainBook.OrderType.PostOnly)),
      0,
      30e15,
      0,
      true
    );
    (, uint32[] memory asks) = BOOK.ordersOf(2, accA);
    assertEq(asks.length, 1, "A's ask rests, signed by its trading key");

    // B's wallet buys through act (IOC): A's resting ask fills first, at its price
    _act(
      bPk,
      accB,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accB, true, 30, price + 50 * TICK, OnchainBook.OrderType.ImmediateOrCancel)),
      30e15,
      0,
      1_000e18,
      false
    );
    assertEq(sa.getBalance(accB, IAsset(CNGN_FUTURE), CNGN_SUB), int(30e15));
    assertEq(sa.getBalance(accA, IAsset(CNGN_FUTURE), CNGN_SUB), -int(30e15), "filled on A's persisted grant");
    assertEq(sa.getBalance(maker, IAsset(CNGN_FUTURE), CNGN_SUB), 0, "before the spline");

    // a take through the new custodian: the spline
    BookCustodian.Take memory t = _take(accB, address(BOOK), 20e15);
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(bPk, custodian.takeDigest(t));
    (uint filled,) = custodian.take(t, abi.encodePacked(r, s, v), "");
    assertEq(filled, 20e15);

    // the v2 book is not allowed here
    t = _take(accB, V2_BOOK, 20e15);
    t.nonce = 78;
    (v, r, s) = vm.sign(bPk, custodian.takeDigest(t));
    vm.expectRevert(BookCustodian.BC_NotAllowed.selector);
    custodian.take(t, abi.encodePacked(r, s, v), "");
  }

  /// Anything after the constructor still waits the 48 h: the delay is not gone, only not needed for v3.
  function testALaterAdditionStillWaitsTheDelay() public {
    vm.startPrank(VAULT);
    custodian.queue(BookCustodian.Kind.Book, V2_BOOK);
    vm.expectRevert(BookCustodian.BC_TooEarly.selector);
    custodian.enable(BookCustodian.Kind.Book, V2_BOOK);
    vm.stopPrank();
  }

  ////////////
  // helpers //
  ////////////

  function _index() internal view returns (uint index) {
    (index,) = SpotLike(0xFaC420d160C7c219A72DC676971670980bAC20a5).getSpot();
  }

  /// A one-lot take's average with no account: the best ask (buy) or bid, splines and resting orders together.
  function _best(bool isBuy) internal returns (uint avg) {
    OnchainBook.TakeOrder memory o = OnchainBook.TakeOrder({
      marketId: 2,
      takerAccountId: 0,
      isBuy: isBuy,
      amount: 1e15,
      limitPrice: isBuy ? 1e18 : 0,
      minFill: 0,
      maxFee: type(uint).max,
      deadline: uint64(block.timestamp),
      maxLevels: 255,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
    (, avg,,) = BOOK.quote(o);
    assertGt(avg, 0, "a live cNGN quote at the block");
  }

  /// A maker of the test's own on cNGN (market 2), so the test does not depend on #60's spline being live at the block.
  function _testMaker() internal returns (uint acc) {
    // centred on the live book (#60 quotes the forward, ~1% under the spot index by the carry): a maker centred on the
    // index would bid above #60's ask, and every resting ask between them would cross
    uint mid = (_best(true) + _best(false)) / 2;
    address owner = address(0x4a4e);
    vm.prank(VAULT);
    BOOK.setMakerAllowed(owner, true);
    acc = sa.createAccount(owner, IManager(ENGINE));
    deal(USDC, owner, 5_000e6);
    vm.startPrank(owner);
    IERC20Metadata(USDC).approve(CASH, 5_000e6);
    CashAsset(CASH).deposit(acc, 5_000e6);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(IAsset(CNGN_FUTURE), type(uint).max, type(uint).max);
    a[1] = IAllowances.AssetAllowance(IAsset(CASH), type(uint).max, type(uint).max);
    sa.setAssetAllowances(acc, address(BOOK), a);
    OnchainBook.Region[] memory r = new OnchainBook.Region[](1);
    r[0] = OnchainBook.Region(1000, 0);
    BOOK.setCurve(9, r);
    BOOK.registerMaker(2, acc);
    OnchainBook.SplineUpdate[] memory u = new OnchainBook.SplineUpdate[](1);
    // wide (400 ticks a side, ~0.6%): liquidity for the take, never in the way of the resting order
    u[0] = OnchainBook.SplineUpdate(2, acc, int32(int(mid / TICK)), 400, 9, 9, 0, 0, 0, 60, 1, true);
    BOOK.updateSplines(u);
    vm.stopPrank();
  }

  function _custodied(address wallet) internal returns (uint acc) {
    acc = custodian.openAccount(wallet, IManager(ENGINE));
    deal(USDC, wallet, 1_000e6);
    vm.startPrank(wallet);
    IERC20Metadata(USDC).approve(address(custodian), type(uint).max);
    custodian.deposit(acc, ICustodianAsset(CASH), 1_000e6);
    vm.stopPrank();
  }

  function _act(
    uint pk,
    uint acc,
    OnchainBook.CustodianAction action,
    bytes memory args,
    uint positive,
    uint negative,
    uint fee,
    bool persist
  ) internal {
    uint n = (positive + negative > 0 ? 1 : 0) + (fee > 0 ? 1 : 0);
    BookCustodian.Grant[] memory g = new BookCustodian.Grant[](n);
    if (positive + negative > 0) g[0] = BookCustodian.Grant(CNGN_FUTURE, CNGN_SUB, positive, negative);
    if (fee > 0) g[n - 1] = BookCustodian.Grant(CASH, 0, 0, fee);
    BookCustodian.Action memory x = BookCustodian.Action({
      accountId: acc,
      module: address(BOOK),
      data: abi.encode(action, args),
      grants: g,
      persist: persist,
      nonce: ++nonce,
      deadline: uint64(block.timestamp)
    });
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, custodian.actDigest(x));
    custodian.act(x, abi.encodePacked(r, s, v));
  }

  function _po(uint acc, bool isBuy, uint lots, uint price, OnchainBook.OrderType t)
    internal
    view
    returns (OnchainBook.PlaceOrder memory)
  {
    return OnchainBook.PlaceOrder({
      marketId: 2,
      accountId: acc,
      isBuy: isBuy,
      amount: lots * 1e15,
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

  function _take(uint acc, address book, uint amount) internal view returns (BookCustodian.Take memory) {
    return BookCustodian.Take({
      accountId: acc,
      book: book,
      marketId: 2,
      isBuy: true,
      amount: amount,
      limitPrice: 1e18,
      minFill: 0,
      maxFee: 1_000e18,
      deadline: uint64(block.timestamp),
      maxLevels: 255,
      reduceOnly: false,
      nonce: 77
    });
  }
}

interface SpotLike {
  function getSpot() external view returns (uint, uint);
}
