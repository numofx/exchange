// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "./OnchainBook.t.sol";
import {FifoBookLib} from "../../src/periphery/FifoBookLib.sol";
import {BookCustodian, ICustodianAsset} from "../../src/periphery/BookCustodian.sol";

/**
 * App users' resting orders through the deployed BookCustodian design: the book is allowed as a Book (for takes) and as
 * a Module (`act` -> `OnchainBook.onAct`), and a resting order fills later on the grant the wallet persisted to the
 * book. Two app users' accounts share one owner, the custodian.
 */
contract OnchainBookCustodianTest is OnchainBookBase {
  BookCustodian custodian;

  uint aPk = 0xA11;
  uint bPk = 0xB22;
  address walletA;
  address walletB;
  uint accA;
  uint accB;
  uint nonce;

  uint constant ASK = PRICE + HALF_SPREAD * TICK;

  function setUp() public override {
    super.setUp();
    book.setOrderParams(mkt, 1, 1000);
    walletA = vm.addr(aPk);
    walletB = vm.addr(bPk);

    BookCustodian.Kind[] memory kinds = new BookCustodian.Kind[](4);
    address[] memory targets = new address[](4);
    (kinds[0], targets[0]) = (BookCustodian.Kind.Manager, address(engine));
    (kinds[1], targets[1]) = (BookCustodian.Kind.Asset, address(cash));
    (kinds[2], targets[2]) = (BookCustodian.Kind.Book, address(book));
    (kinds[3], targets[3]) = (BookCustodian.Kind.Module, address(book));
    custodian = new BookCustodian(subAccounts, IAsset(address(cash)), address(this), kinds, targets);

    accA = _custodied(walletA);
    accB = _custodied(walletB);
  }

  function _custodied(address wallet) internal returns (uint acc) {
    acc = custodian.openAccount(wallet, IManager(address(engine)));
    usdc.mint(wallet, 10_000e18);
    vm.startPrank(wallet);
    usdc.approve(address(custodian), type(uint).max);
    custodian.deposit(acc, ICustodianAsset(address(cash)), 10_000e18);
    vm.stopPrank();
  }

  /// A signed `act` on the book. `positive`/`negative`: the grant on the series (persisted with `persist`); `fee`: cash.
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
    (BookCustodian.Action memory x, bytes memory sig) =
      _signed(pk, acc, action, args, _grants(positive, negative, fee), persist);
    custodian.act(x, sig);
  }

  /// No grant at all for an action that moves nothing: a call-only grant on a persisted key is refused.
  function _grants(uint positive, uint negative, uint fee) internal view returns (BookCustodian.Grant[] memory g) {
    uint n = (positive + negative > 0 ? 1 : 0) + (fee > 0 ? 1 : 0);
    g = new BookCustodian.Grant[](n);
    if (positive + negative > 0) g[0] = BookCustodian.Grant(address(future), subId, positive, negative);
    if (fee > 0) g[n - 1] = BookCustodian.Grant(address(cash), 0, 0, fee);
  }

  /// The signed action, not sent: build it before an expectRevert, which would otherwise catch `actDigest`.
  function _signed(
    uint pk,
    uint acc,
    OnchainBook.CustodianAction action,
    bytes memory args,
    BookCustodian.Grant[] memory g,
    bool persist
  ) internal returns (BookCustodian.Action memory x, bytes memory sig) {
    x = BookCustodian.Action({
      accountId: acc,
      module: address(book),
      data: abi.encode(action, args),
      grants: g,
      persist: persist,
      nonce: ++nonce,
      deadline: uint64(block.timestamp)
    });
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, custodian.actDigest(x));
    sig = abi.encodePacked(r, s, v);
  }

  function _po(uint acc, bool isBuy, uint lots, uint price, OnchainBook.OrderType t)
    internal
    view
    returns (OnchainBook.PlaceOrder memory)
  {
    return OnchainBook.PlaceOrder({
      marketId: mkt,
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

  /// A rests an ask through the custodian, B takes it through the custodian: one owner, two accounts, a trade.
  function testOneAppUserFillsAnothersRestingOrder() public {
    uint price = ASK - 10 * TICK;
    _act(
      aPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, false, 300, price, OnchainBook.OrderType.PostOnly)),
      0,
      300 * LOT,
      0,
      true
    );
    uint32[] memory asks;
    (, asks) = book.ordersOf(mkt, accA);
    assertEq(asks.length, 1);

    _act(
      bPk,
      accB,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accB, true, 300, 2e18, OnchainBook.OrderType.ImmediateOrCancel)),
      300 * LOT,
      0,
      1_000e18,
      false
    );
    assertEq(_pos(accB), int(300 * LOT));
    assertEq(_pos(accA), -int(300 * LOT), "A's resting order filled on its persisted grant");
    assertEq(book.order(mkt, asks[0]).lots, 0);
  }

  /// Every action is held to the signed account: A cannot cancel B's order, nor place for B, though the custodian
  /// owns both.
  function testAnActionIsHeldToTheSignedAccount() public {
    _act(
      bPk,
      accB,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accB, false, 100, ASK - 10 * TICK, OnchainBook.OrderType.PostOnly)),
      0,
      100 * LOT,
      0,
      true
    );
    (, uint32[] memory asks) = book.ordersOf(mkt, accB);

    (BookCustodian.Action memory x, bytes memory sig) =
      _signed(aPk, accA, OnchainBook.CustodianAction.Cancel, abi.encode(mkt, uint(asks[0])), _grants(0, 0, 0), false);
    vm.expectRevert(OnchainBook.OB_InvalidOrder.selector);
    custodian.act(x, sig);
    (x, sig) = _signed(
      aPk,
      accA,
      OnchainBook.CustodianAction.Change,
      abi.encode(mkt, uint(asks[0]), 1 * LOT, uint64(0)),
      _grants(0, 0, 0),
      false
    );
    vm.expectRevert(OnchainBook.OB_InvalidOrder.selector);
    custodian.act(x, sig);
    (x, sig) = _signed(
      aPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accB, true, 100, PRICE - 200 * TICK, OnchainBook.OrderType.PostOnly)),
      _grants(0, 0, 0),
      false
    );
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    custodian.act(x, sig);
    assertEq(book.order(mkt, asks[0]).lots, 100, "B's order untouched");

    // B may cancel its own
    _act(bPk, accB, OnchainBook.CustodianAction.Cancel, abi.encode(mkt, uint(asks[0])), 0, 0, 0, false);
    assertEq(book.order(mkt, asks[0]).lots, 0);
  }

  /// `BookCustodian.take` sets, then zeroes, the book's grant on the series: it wipes a resting order's persisted
  /// grant, and the next take that reaches the order purges it. A take through `onAct` (ImmediateOrCancel) does not.
  function testCustodianTakeWipesARestingGrantButAnActTakeDoesNot() public {
    // A's ask sits above the splines' first level (ASK) and below their second (ASK + 50 ticks), so A's own buys at
    // ASK come from the splines, and bob reaches A's order once those first 2,000 lots are gone
    uint price = ASK + 10 * TICK;
    // A rests 100, granting 100 to the book on the series' negative side
    _act(
      aPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, false, 100, price, OnchainBook.OrderType.PostOnly)),
      0,
      100 * LOT,
      0,
      true
    );
    (, uint32[] memory asks) = book.ordersOf(mkt, accA);

    // A buys 10 through onAct, persisting its full grant (resting 100 short + 10 long): the order survives
    _act(
      aPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, true, 10, ASK, OnchainBook.OrderType.ImmediateOrCancel)),
      10 * LOT,
      100 * LOT,
      1_000e18,
      true
    );
    vm.prank(bob);
    book.take(_order(true, 2040, 2e18), "");
    assertEq(_pos(accA), int(10 * LOT) - int(50 * LOT), "A's order filled 50 after A's own act take");

    // A sells 10 into the spline bids through BookCustodian.take: it sets, then zeroes, the book's grant on the
    // series' negative side, the very grant A's resting ask settles on
    BookCustodian.Take memory t = BookCustodian.Take({
      accountId: accA,
      book: address(book),
      marketId: mkt,
      isBuy: false,
      amount: 10 * LOT,
      limitPrice: 0,
      minFill: 0,
      maxFee: 1_000e18,
      deadline: uint64(block.timestamp),
      maxLevels: 20,
      reduceOnly: false,
      nonce: ++nonce
    });
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(aPk, custodian.takeDigest(t));
    custodian.take(t, abi.encodePacked(r, s, v), "");

    vm.prank(bob);
    (uint filled, uint avg) = book.take(_order(true, 50, 2e18), "");
    assertEq(filled, 50 * LOT);
    assertEq(avg, ASK + 50 * TICK, "from the splines' second level: A's order could not settle");
    assertEq(book.order(mkt, asks[0]).lots, 0, "and was purged");
  }

  /// `onAct` is for the account's owner (the custodian): anyone else, the wallet included, is refused. Without the check
  /// anyone could cancel every order of any account through CancelAll.
  function testOnActRefusesAnyoneButTheOwner() public {
    bytes memory data = abi.encode(
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, false, 100, ASK + 10 * TICK, OnchainBook.OrderType.PostOnly))
    );
    vm.prank(walletA);
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    book.onAct(accA, walletA, walletA, data);
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    book.onAct(accA, walletA, walletA, data);

    // CancelAll is where this check is the only one: the others authorize again further in
    _act(
      aPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, false, 100, ASK + 10 * TICK, OnchainBook.OrderType.PostOnly)),
      0,
      100 * LOT,
      0,
      true
    );
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    book.onAct(accA, walletA, walletA, abi.encode(OnchainBook.CustodianAction.CancelAll, abi.encode(mkt)));
    assertEq(book.liveOrders(mkt), 1, "A's order stays");
  }

  /// A wallet's `exit` hands the account back: its orders were posted under the custodian and never fill again.
  function testExitEndsTheOrders() public {
    _act(
      aPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, false, 100, ASK - 10 * TICK, OnchainBook.OrderType.PostOnly)),
      0,
      100 * LOT,
      0,
      true
    );
    vm.prank(walletA);
    custodian.exit(accA);
    vm.prank(bob);
    (, uint avg) = book.take(_order(true, 100, 2e18), "");
    assertEq(avg, ASK);
    assertEq(_pos(accA), 0);
    assertEq(book.liveOrders(mkt), 0);
  }

  /// CancelAll through the custodian removes only the signed account's orders.
  function testCancelAllIsTheSignedAccountsOnly() public {
    OnchainBook.PlaceOrder memory qa = _po(accA, false, 100, ASK - 10 * TICK, OnchainBook.OrderType.PostOnly);
    OnchainBook.PlaceOrder memory qb = _po(accB, false, 100, ASK - 10 * TICK, OnchainBook.OrderType.PostOnly);
    _act(aPk, accA, OnchainBook.CustodianAction.Place, abi.encode(qa), 0, 100 * LOT, 0, true);
    _act(bPk, accB, OnchainBook.CustodianAction.Place, abi.encode(qb), 0, 100 * LOT, 0, true);
    _act(aPk, accA, OnchainBook.CustodianAction.CancelAll, abi.encode(mkt), 0, 0, 0, false);
    assertEq(book.liveOrders(mkt), 1);
    (, uint32[] memory asks) = book.ordersOf(mkt, accB);
    assertEq(asks.length, 1);
  }
}
