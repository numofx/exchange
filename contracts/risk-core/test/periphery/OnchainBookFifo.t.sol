// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "./OnchainBook.t.sol";
import {FifoBookLib} from "../../src/periphery/FifoBookLib.sol";
import {OnchainBookTaker} from "../../src/periphery/OnchainBookTaker.sol";

/**
 * Resting limit orders on the OnchainBook (docs/onchain-fifo-book-scope.md), beside alice's and carol's splines, against
 * the real SubAccounts, MarginEngine and FutureAsset of OnchainBookBase.
 *
 * Splines: alice and carol each 1,000 lots at index ± 100 ticks, then 2,000 more 50 ticks further out. Index 1.10,
 * tick 0.000001, lot 1 EURC. dave and erin rest orders; bob takes.
 */
contract OnchainBookFifoTest is OnchainBookBase {
  address dave = address(0xda5e);
  address erin = address(0xe514);
  uint daveAcc;
  uint erinAcc;

  uint constant ASK = PRICE + HALF_SPREAD * TICK; // the splines' best ask, 1.1001
  uint constant BID = PRICE - HALF_SPREAD * TICK; // and best bid, 1.0999

  function setUp() public override {
    super.setUp();
    book.setOrderParams(mkt, 1, 1000);
    daveAcc = _account(dave, 10_000e18);
    erinAcc = _account(erin, 10_000e18);
  }

  /////////////
  // Helpers //
  /////////////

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

  function _place(address who, OnchainBook.PlaceOrder memory q) internal returns (uint filled, uint avg, uint id) {
    vm.prank(who);
    return book.placeOrder(q, "");
  }

  /// A PostOnly order: rests whole or reverts.
  function _rest(address who, uint acc, bool isBuy, uint lots, uint price) internal returns (uint id) {
    (,, id) = _place(who, _po(acc, isBuy, lots, price, OnchainBook.OrderType.PostOnly));
  }

  function _lots(uint id) internal view returns (uint) {
    return book.order(mkt, id).lots;
  }

  function _countLogs(bytes32 topic) internal returns (uint n) {
    Vm.Log[] memory logs = vm.getRecordedLogs();
    for (uint i; i < logs.length; ++i) {
      if (logs[i].emitter == address(book) && logs[i].topics[0] == topic) ++n;
    }
  }

  //////////////
  // Priority //
  //////////////

  /// A resting ask inside the splines' fills first, at its own price; the resting maker pays no fee.
  function testABetterRestingAskFillsFirstAtItsPrice() public {
    uint price = ASK - 50 * TICK;
    uint id = _rest(dave, daveAcc, false, 300, price);
    int daveCash = _cash(daveAcc);
    (uint filled, uint avg) = _take(_order(true, 300, 2e18));
    assertEq(filled, 300 * LOT);
    assertEq(avg, price);
    assertEq(_pos(daveAcc), -int(300 * LOT));
    assertEq(_pos(aliceAcc), 0, "the spline is worse: untouched");
    assertEq(_cash(feeAcc), int(_fee(300, price)), "the taker pays the fee");
    // dave's cash moves only by the variation margin of selling 50 ticks over the mark: no fee
    assertEq(_cash(daveAcc) - daveCash, int(300 * LOT * 1_000e18 / 1e18 * (price - PRICE) / 1e18), "no maker fee");
    assertEq(_lots(id), 0, "filled in full: removed");
    assertEq(book.liveOrders(mkt), 0);
  }

  /// Past the resting level the take goes on into the splines, in one take and one settlement batch.
  function testATakeCrossesRestingAndSplineLevelsInOneBatch() public {
    _rest(dave, daveAcc, false, 300, ASK - 50 * TICK);
    vm.recordLogs();
    (uint filled, uint avg) = _take(_order(true, 800, 2e18));
    assertEq(filled, 800 * LOT);
    assertEq(_pos(daveAcc), -int(300 * LOT));
    assertEq(_pos(aliceAcc), -int(250 * LOT), "the splines' level, shared pro-rata");
    assertEq(_pos(carolAcc), -int(250 * LOT));
    assertEq(avg, (300 * (ASK - 50 * TICK) + 500 * ASK) / 800);
    assertEq(_countLogs(OnchainBook.Fill.selector), 3, "one Fill per counterparty");
  }

  /// At an equal price the spline fills first (scope decision 3), then the resting order.
  function testAtAnEqualPriceTheSplineFillsFirst() public {
    book.removeMaker(mkt, carolAcc);
    uint id = _rest(dave, daveAcc, false, 500, ASK);
    _take(_order(true, 1200, ASK));
    assertEq(_pos(aliceAcc), -int(1000 * LOT), "alice's whole first region");
    assertEq(_pos(daveAcc), -int(200 * LOT), "then dave");
    assertEq(_lots(id), 300, "dave keeps the rest, in place");
  }

  /// Within a level, time: dave posted first, so he fills before erin.
  function testWithinALevelTheOlderOrderFillsFirst() public {
    uint price = ASK - 10 * TICK;
    uint d = _rest(dave, daveAcc, false, 100, price);
    uint e = _rest(erin, erinAcc, false, 100, price);
    _take(_order(true, 150, 2e18));
    assertEq(_lots(d), 0);
    assertEq(_lots(e), 50);
    assertEq(_pos(daveAcc), -int(100 * LOT));
    assertEq(_pos(erinAcc), -int(50 * LOT));
    assertEq(book.level(mkt, false, price / TICK).head, e, "erin is now first");
  }

  /// A partial fill keeps the order's place ahead of later ones.
  function testAPartialFillKeepsItsPlace() public {
    uint price = ASK - 10 * TICK;
    uint d = _rest(dave, daveAcc, false, 100, price);
    uint e = _rest(erin, erinAcc, false, 100, price);
    _take(_order(true, 40, 2e18));
    assertEq(book.level(mkt, false, price / TICK).head, d);
    _take(_order(true, 70, 2e18));
    assertEq(_lots(d), 0);
    assertEq(_lots(e), 90);
  }

  function testSellsWalkRestingBidsDownwards() public {
    uint hi = BID + 20 * TICK;
    uint lo = BID + 10 * TICK;
    _rest(erin, erinAcc, true, 100, lo);
    _rest(dave, daveAcc, true, 100, hi);
    (uint filled, uint avg) = _take(_order(false, 150, 0));
    assertEq(filled, 150 * LOT);
    assertEq(_pos(daveAcc), int(100 * LOT), "the higher bid first");
    assertEq(_pos(erinAcc), int(50 * LOT));
    assertEq(avg, (100 * hi + 50 * lo) / 150);
  }

  /// The index rises 4% after dave rests an ask: it is now under the 3% band, cannot fill, and does not block the
  /// side. The pegged splines moved with the index and fill.
  function testARestingAskLeftBelowTheBandIsSkipped() public {
    uint id = _rest(dave, daveAcc, false, 100, ASK - 10 * TICK);
    uint up = PRICE * 104 / 100;
    vm.warp(block.timestamp + 1); // a report must be newer than the stored one
    _postIndex(up);
    (uint filled, uint avg) = _take(_order(true, 100, 2e18));
    assertEq(filled, 100 * LOT);
    assertEq(avg, up + HALF_SPREAD * TICK, "the spline fills");
    assertEq(_lots(id), 100, "the order stays");
    assertEq(_pos(daveAcc), 0);
  }

  ////////////////
  // Order types //
  ////////////////

  /// A Limit order takes what crosses, then rests the rest at its limit.
  function testALimitOrderTakesThenRests() public {
    book.removeMaker(mkt, carolAcc);
    (uint filled, uint avg, uint id) = _place(bob, _po(bobAcc, true, 1500, ASK, OnchainBook.OrderType.Limit));
    assertEq(filled, 1000 * LOT, "alice's first region");
    assertEq(avg, ASK);
    assertEq(_lots(id), 500, "the rest rests");
    FifoBookLib.Order memory o = book.order(mkt, id);
    assertEq(o.tick, ASK / TICK);
    assertEq(o.accountId, bobAcc);
    assertTrue(o.flags & FifoBookLib.FLAG_BID != 0);
  }

  function testPostOnlyRefusesToTake() public {
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_WouldTake.selector);
    book.placeOrder(_po(daveAcc, true, 100, ASK, OnchainBook.OrderType.PostOnly), "");
    // one tick under the best ask rests
    uint id = _rest(dave, daveAcc, true, 100, ASK - TICK);
    assertEq(_lots(id), 100);
  }

  function testPostOnlyRefusesToCrossARestingOrder() public {
    _rest(erin, erinAcc, false, 100, ASK - 20 * TICK);
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_WouldTake.selector);
    book.placeOrder(_po(daveAcc, true, 100, ASK - 20 * TICK, OnchainBook.OrderType.PostOnly), "");
  }

  function testImmediateOrCancelRestsNothing() public {
    book.removeMaker(mkt, carolAcc);
    (uint filled,, uint id) = _place(bob, _po(bobAcc, true, 1500, ASK, OnchainBook.OrderType.ImmediateOrCancel));
    assertEq(filled, 1000 * LOT);
    assertEq(id, 0);
    assertEq(book.liveOrders(mkt), 0);
  }

  function testFillOrKillRevertsShort() public {
    book.removeMaker(mkt, carolAcc);
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_BelowMinFill.selector);
    book.placeOrder(_po(bobAcc, true, 1500, ASK, OnchainBook.OrderType.FillOrKill), "");
    (uint filled,,) = _place(bob, _po(bobAcc, true, 1000, ASK, OnchainBook.OrderType.FillOrKill));
    assertEq(filled, 1000 * LOT);
  }

  /// Short of its amount inside its limit, a fill-or-kill reverts and nothing moves: not the taker, the resting order
  /// it would have filled, nor the spline. The same amount less 100 lots fills in full in one take.
  function testFillOrKillShortLeavesEverythingAsItWas() public {
    book.removeMaker(mkt, carolAcc);
    uint id = _rest(dave, daveAcc, false, 300, ASK - 50 * TICK);
    // inside ASK: dave's 300, then alice's 1,000; alice's next 2,000 sit 50 ticks out, past the limit
    int bobPos = _pos(bobAcc);
    int bobCash = _cash(bobAcc);
    int daveCash = _cash(daveAcc);
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_BelowMinFill.selector);
    book.placeOrder(_po(bobAcc, true, 1400, ASK, OnchainBook.OrderType.FillOrKill), "");
    assertEq(_pos(bobAcc), bobPos, "taker: no position");
    assertEq(_cash(bobAcc), bobCash, "taker: no fee, no cash");
    assertEq(_pos(daveAcc), 0, "resting maker: untouched");
    assertEq(_cash(daveAcc), daveCash);
    assertEq(_lots(id), 300, "the resting order keeps its lots");
    assertEq(_pos(aliceAcc), 0, "spline: untouched");

    (uint filled, uint avg,) = _place(bob, _po(bobAcc, true, 1300, ASK, OnchainBook.OrderType.FillOrKill));
    assertEq(filled, 1300 * LOT, "exactly the depth inside the limit");
    assertEq(_pos(bobAcc), bobPos + int(1300 * LOT));
    assertEq(avg, (300 * (ASK - 50 * TICK) + 1000 * ASK) / 1300);
    assertEq(_lots(id), 0);
  }

  /// A take cut short by maxLevels is short like any other: the fill-or-kill reverts rather than fill what it reached.
  function testFillOrKillCutShortByMaxLevelsReverts() public {
    book.removeMaker(mkt, carolAcc);
    _rest(dave, daveAcc, false, 300, ASK - 50 * TICK);
    OnchainBook.PlaceOrder memory q = _po(bobAcc, true, 500, 2e18, OnchainBook.OrderType.FillOrKill);
    q.maxLevels = 1; // dave's level only
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_BelowMinFill.selector);
    book.placeOrder(q, "");
    assertEq(_pos(bobAcc), 0);
    q.maxLevels = 2;
    (uint filled,,) = _place(bob, q);
    assertEq(filled, 500 * LOT);
  }

  /// The amount is whole lots: a fraction of a lot is dropped before the check, so it never makes a fill-or-kill
  /// revert, and is never filled.
  function testFillOrKillDropsAFractionOfALot() public {
    OnchainBook.PlaceOrder memory q = _po(bobAcc, true, 100, ASK, OnchainBook.OrderType.FillOrKill);
    q.amount += LOT / 2;
    (uint filled,,) = _place(bob, q);
    assertEq(filled, 100 * LOT);
    assertEq(_pos(bobAcc), int(100 * LOT));
  }

  /// Reduce-only clamps the amount to the position before the check: a reduce-only fill-or-kill for more than the
  /// position fills the position, and does not revert.
  function testReduceOnlyFillOrKillIsClampedToThePosition() public {
    _place(bob, _po(bobAcc, true, 100, ASK, OnchainBook.OrderType.FillOrKill));
    OnchainBook.PlaceOrder memory q = _po(bobAcc, false, 300, BID, OnchainBook.OrderType.FillOrKill);
    q.reduceOnly = true;
    (uint filled,,) = _place(bob, q);
    assertEq(filled, 100 * LOT, "the position, not the 300 asked");
    assertEq(_pos(bobAcc), 0);
  }

  /// Self-trade DecrementTake shrinks the take by the taker's own crossing order, which leaves the fill-or-kill short.
  function testFillOrKillDecrementedBySelfTradeReverts() public {
    book.removeMaker(mkt, carolAcc);
    _rest(bob, bobAcc, false, 200, ASK - 50 * TICK);
    OnchainBook.PlaceOrder memory q = _po(bobAcc, true, 300, ASK, OnchainBook.OrderType.FillOrKill);
    q.selfTradeMode = OnchainBook.SelfTradeMode.DecrementTake;
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_BelowMinFill.selector);
    book.placeOrder(q, "");
    assertEq(_pos(bobAcc), 0);
  }

  function testAPriceOffTheTickIsRefused() public {
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_InvalidOrder.selector);
    book.placeOrder(_po(daveAcc, true, 100, BID - 1, OnchainBook.OrderType.PostOnly), "");
  }

  ////////////////////////////
  // Cancel, change, expire //
  ////////////////////////////

  function testCancelOnlyByTheOwner() public {
    uint id = _rest(dave, daveAcc, true, 100, BID - TICK);
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    book.cancelOrder(mkt, id);
    vm.prank(dave);
    book.cancelOrder(mkt, id);
    assertEq(_lots(id), 0);
    (bool found,) = book.nextLevel(mkt, true, FifoBookLib.MAX_TICK);
    assertFalse(found);
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_InvalidOrder.selector);
    book.cancelOrder(mkt, id);
  }

  /// An id above uint32 is refused, never truncated onto another order.
  function testAnOversizedIdIsRefusedNotTruncated() public {
    uint id = _rest(dave, daveAcc, true, 100, BID - TICK);
    vm.prank(dave);
    vm.expectRevert();
    book.cancelOrder(mkt, id + (uint(1) << 32));
    assertEq(_lots(id), 100);
  }

  function testCancelAll() public {
    _rest(dave, daveAcc, true, 100, BID - TICK);
    _rest(dave, daveAcc, false, 100, ASK + TICK);
    vm.prank(dave);
    book.cancelAllOrders(mkt, daveAcc);
    assertEq(book.liveOrders(mkt), 0);
  }

  /// A smaller size keeps the order's place; a larger one moves it to the back.
  function testChangeOrderPriority() public {
    uint price = ASK - 10 * TICK;
    uint d = _rest(dave, daveAcc, false, 100, price);
    uint e = _rest(erin, erinAcc, false, 100, price);
    vm.prank(dave);
    assertEq(book.changeOrder(mkt, d, 60 * LOT, 0), d, "cut in place");
    assertEq(_lots(d), 60);
    assertEq(book.level(mkt, false, price / TICK).head, d);

    vm.prank(dave);
    uint d2 = book.changeOrder(mkt, d, 200 * LOT, 0);
    assertTrue(d2 != d);
    assertEq(_lots(d), 0);
    assertEq(_lots(d2), 200);
    assertEq(book.level(mkt, false, price / TICK).head, e, "erin is first now");
    assertEq(book.level(mkt, false, price / TICK).tail, d2);

    vm.prank(dave);
    assertEq(book.changeOrder(mkt, d2, 0, 0), 0, "0 cancels");
    assertEq(_lots(d2), 0);
  }

  /// A take walking into an expired order passes it and removes it.
  function testAnExpiredOrderIsSkippedAndRemoved() public {
    OnchainBook.PlaceOrder memory q = _po(daveAcc, false, 100, ASK - 10 * TICK, OnchainBook.OrderType.PostOnly);
    q.expiry = uint64(block.timestamp + 60);
    (,, uint id) = _place(dave, q);
    vm.warp(block.timestamp + 61);
    _postIndex(PRICE);
    (uint filled, uint avg) = _take(_order(true, 100, 2e18));
    assertEq(filled, 100 * LOT);
    assertEq(avg, ASK, "the spline, not the expired order");
    assertEq(_lots(id), 0, "removed by the take");
    assertEq(_pos(daveAcc), 0);
  }

  ////////////////
  // Self-trade //
  ////////////////

  /// Self-trade on a resting order is by account: bob's resting order on the account he takes with.
  function testSelfTradeModes() public {
    uint price = ASK - 10 * TICK;
    uint id = _rest(bob, bobAcc, false, 100, price);

    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_SelfTrade.selector);
    book.take(_order(true, 100, 2e18), "");

    // DecrementTake: the crossing size leaves the take, the order stays
    OnchainBook.TakeOrder memory o = _order(true, 150, 2e18);
    o.selfTradeMode = OnchainBook.SelfTradeMode.DecrementTake;
    (uint filled,) = _take(o);
    assertEq(filled, 50 * LOT, "150 less bob's own 100");
    assertEq(_lots(id), 100);

    // CancelResting: the order is cancelled and the take goes on through it
    o.selfTradeMode = OnchainBook.SelfTradeMode.CancelResting;
    (filled,) = _take(o);
    assertEq(filled, 150 * LOT);
    assertEq(_lots(id), 0);
    assertEq(_pos(bobAcc), int(200 * LOT), "50 earlier, then 150, all from the splines");
  }

  /// Another account of the same owner is not a self-trade: two app users' accounts share one owner, the custodian.
  function testAnotherAccountOfTheSameOwnerIsNotASelfTrade() public {
    uint bobRest = _account(bob, 10_000e18);
    _rest(bob, bobRest, false, 100, ASK - 10 * TICK);
    (uint filled, uint avg) = _take(_order(true, 100, 2e18));
    assertEq(filled, 100 * LOT);
    assertEq(avg, ASK - 10 * TICK);
    assertEq(_pos(bobRest), -int(100 * LOT));
  }

  /////////////////
  // Reduce-only //
  /////////////////

  function testReduceOnlyIsClampedAndDroppedWhenFlat() public {
    // dave buys 100 from the splines: long 100
    vm.prank(dave);
    book.take(
      OnchainBook.TakeOrder(
        mkt,
        daveAcc,
        true,
        100 * LOT,
        2e18,
        0,
        1_000e18,
        uint64(block.timestamp),
        20,
        OnchainBook.SelfTradeMode.Abort,
        ""
      ),
      ""
    );
    assertEq(_pos(daveAcc), int(100 * LOT));

    // a reduce-only ask for 300 rests as 100
    OnchainBook.PlaceOrder memory q = _po(daveAcc, false, 300, ASK - 10 * TICK, OnchainBook.OrderType.PostOnly);
    q.reduceOnly = true;
    (,, uint id) = _place(dave, q);
    assertEq(_lots(id), 100);

    // a reduce-only bid while long cannot rest
    q = _po(daveAcc, true, 50, BID - 10 * TICK, OnchainBook.OrderType.PostOnly);
    q.reduceOnly = true;
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_NotReducing.selector);
    book.placeOrder(q, "");

    // dave sells 100 elsewhere: flat, so the reduce-only ask is dropped when a take reaches it
    vm.prank(dave);
    book.take(
      OnchainBook.TakeOrder(
        mkt, daveAcc, false, 100 * LOT, 0, 0, 1_000e18, uint64(block.timestamp), 20, OnchainBook.SelfTradeMode.Abort, ""
      ),
      ""
    );
    assertEq(_pos(daveAcc), 0);
    (uint filled, uint avg) = _take(_order(true, 50, 2e18));
    assertEq(filled, 50 * LOT);
    assertEq(avg, ASK, "from the spline");
    assertEq(_lots(id), 0, "dropped");
    assertEq(_pos(daveAcc), 0);
  }

  ////////////
  // Margin //
  ////////////

  function testAPostMustLeaveMarginForTheOrders() public {
    uint poor = _account(dave, 100e18);
    // 1,000 lots at ~1.1: notional 1,100, at 15% IM + 2 x 3% band = 231 > 100
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_InsufficientMargin.selector);
    book.placeOrder(_po(poor, true, 1000, BID - 10 * TICK, OnchainBook.OrderType.PostOnly), "");
    // 400 lots need ~92
    uint id = _rest(dave, poor, true, 400, BID - 10 * TICK);
    assertEq(_lots(id), 400);
    // the next 400 would need ~185 in all
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_InsufficientMargin.selector);
    book.placeOrder(_po(poor, true, 400, BID - 20 * TICK, OnchainBook.OrderType.PostOnly), "");
  }

  /// Margin moved out after posting: anyone may purge the orders, and until then a take that reaches them fills the
  /// others (the failed batch falls back to one per counterparty).
  function testUncoveredOrdersArePurgedAndDoNotBlockTakes() public {
    uint id = _rest(dave, daveAcc, false, 1000, ASK - 10 * TICK);
    // dave moves his cash out
    vm.prank(dave);
    subAccounts.submitTransfer(
      ISubAccounts.AssetTransfer(daveAcc, erinAcc, IAsset(address(cash)), 0, int(10_000e18), bytes32(0)), ""
    );
    assertFalse(book.pokeOrders(mkt, aliceAcc), "alice has no orders: nothing to purge");

    vm.recordLogs();
    (uint filled, uint avg) = _take(_order(true, 1500, 2e18));
    assertEq(filled, 1500 * LOT, "the splines fill it all");
    assertEq(avg, ASK);
    assertEq(_pos(daveAcc), 0, "dave's fill reverted on margin: skipped");
    assertEq(_lots(id), 1000, "a margin revert is not attributable: the order stays");
    assertEq(_countLogs(OnchainBook.MakerSkipped.selector), 1);

    assertTrue(book.pokeOrders(mkt, daveAcc));
    assertEq(_lots(id), 0, "purged");
  }

  /// The owner moved the account: its orders cannot fill and the take purges them.
  function testATransferredAccountsOrdersArePurgedByATake() public {
    uint id = _rest(dave, daveAcc, false, 100, ASK - 10 * TICK);
    vm.prank(dave);
    subAccounts.transferFrom(dave, erin, daveAcc);
    (uint filled, uint avg) = _take(_order(true, 100, 2e18));
    assertEq(filled, 100 * LOT);
    assertEq(avg, ASK);
    assertEq(_lots(id), 0);
    assertEq(_pos(daveAcc), 0);
  }

  /// The account changes hands and its new owner grants the book its allowance: the old owner's orders still never fill
  /// (they were posted under someone else), and the take purges them.
  function testAnOrderNeverFillsForANewOwner() public {
    uint id = _rest(dave, daveAcc, false, 100, ASK - 10 * TICK);
    vm.prank(dave);
    subAccounts.transferFrom(dave, erin, daveAcc);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(future, type(uint).max, type(uint).max);
    a[1] = IAllowances.AssetAllowance(IAsset(address(cash)), type(uint).max, type(uint).max);
    vm.prank(erin);
    subAccounts.setAssetAllowances(daveAcc, address(book), a);
    (uint filled, uint avg) = _take(_order(true, 100, 2e18));
    assertEq(filled, 100 * LOT);
    assertEq(avg, ASK, "the spline, not the old owner's order");
    assertEq(_pos(daveAcc), 0);
    assertEq(_lots(id), 0, "purged");
  }

  /// DecrementTake cancels a crossing own order's size once, even when the take re-plans after a failed settlement:
  /// erin's uncovered order fails, the take re-plans, and bob's own order is not counted against him a second time.
  function testDecrementTakeCountsOnceAcrossRounds() public {
    _rest(bob, bobAcc, false, 100, ASK - 30 * TICK);
    _rest(erin, erinAcc, false, 1000, ASK - 20 * TICK);
    vm.prank(erin);
    subAccounts.submitTransfer(
      ISubAccounts.AssetTransfer(erinAcc, daveAcc, IAsset(address(cash)), 0, int(10_000e18), bytes32(0)), ""
    );
    OnchainBook.TakeOrder memory o = _order(true, 1300, 2e18);
    o.selfTradeMode = OnchainBook.SelfTradeMode.DecrementTake;
    (uint filled,) = _take(o);
    assertEq(_pos(erinAcc), 0, "erin's fill failed");
    assertEq(filled, 1200 * LOT, "1,300 less bob's own 100, once");
  }

  /// A level crowded with orders that cannot fill costs a bounded read: past MAX_ORDERS_VISITED the round stops.
  /// Five of dave's accounts rest 64 one-lot asks each at the best level, then change hands: every order is passed
  /// over. Past 256 reads the round stops before the splines and the take fills nothing; without the cap it would read
  /// all 320 and fill from alice.
  function testOrdersVisitedAreCapped() public {
    book.setOrderParams(mkt, 1, 2000);
    uint price = ASK - 10 * TICK;
    for (uint i; i < 5; ++i) {
      uint acc = _account(dave, 10_000e18);
      for (uint j; j < 64; ++j) {
        _rest(dave, acc, false, 1, price);
      }
      vm.prank(dave);
      subAccounts.transferFrom(dave, erin, acc);
    }
    (uint filled,) = _take(_order(true, 10, 2e18));
    assertEq(filled, 0, "stopped at the read cap");
  }

  /// The book's allowance withdrawn: attributable, so the take purges the orders.
  function testWithdrawnAllowancePurgesTheOrders() public {
    uint id = _rest(dave, daveAcc, false, 100, ASK - 10 * TICK);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](1);
    a[0] = IAllowances.AssetAllowance(future, 0, 0);
    vm.prank(dave);
    subAccounts.setAssetAllowances(daveAcc, address(book), a);
    (uint filled,) = _take(_order(true, 100, 2e18));
    assertEq(filled, 100 * LOT);
    assertEq(_lots(id), 0);
  }

  ///////////////////////
  // Who may rest, how //
  ///////////////////////

  function testASplineMakerAccountCannotRestNorAnAccountWithOrdersRegister() public {
    vm.prank(alice);
    vm.expectRevert(OnchainBook.OB_MakerAccount.selector);
    book.placeOrder(_po(aliceAcc, true, 100, BID - 10 * TICK, OnchainBook.OrderType.PostOnly), "");

    _rest(dave, daveAcc, true, 100, BID - 10 * TICK);
    book.setMakerAllowed(dave, true);
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_MakerAccount.selector);
    book.registerMaker(mkt, daveAcc);
  }

  function testOrdersOffByDefaultAndCapped() public {
    book.setOrderParams(mkt, 50, 2);
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_InvalidOrder.selector);
    book.placeOrder(_po(daveAcc, true, 49, BID - 10 * TICK, OnchainBook.OrderType.PostOnly), "");
    _rest(dave, daveAcc, true, 50, BID - 10 * TICK);
    _rest(erin, erinAcc, true, 50, BID - 10 * TICK);
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_TooManyOrders.selector);
    book.placeOrder(_po(daveAcc, true, 50, BID - 10 * TICK, OnchainBook.OrderType.PostOnly), "");

    book.setOrderParams(mkt, 1, 0);
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_OrdersDisabled.selector);
    book.placeOrder(_po(daveAcc, true, 50, BID - 20 * TICK, OnchainBook.OrderType.PostOnly), "");
  }

  function testAnAccountUnderAnotherManagerCannotRest() public {
    MarginEngine other =
      new MarginEngine(subAccounts, ICashAsset(address(cash)), IDutchAuction(address(auction)), viewer);
    uint acc = subAccounts.createAccount(dave, other);
    vm.prank(dave);
    vm.expectRevert(OnchainBook.OB_WrongManager.selector);
    book.placeOrder(_po(acc, true, 50, BID - 10 * TICK, OnchainBook.OrderType.PostOnly), "");
  }

  ///////////
  // Quote //
  ///////////

  /// quote equals take across resting orders and splines.
  function testQuoteEqualsTakeWithRestingOrders() public {
    _rest(dave, daveAcc, false, 300, ASK - 50 * TICK);
    _rest(erin, erinAcc, false, 200, ASK - 20 * TICK);
    OnchainBook.TakeOrder memory o = _order(true, 1200, 2e18);
    (uint qFilled, uint qAvg, uint qFee, uint makerCount) = book.quote(o);
    (uint filled, uint avg) = _take(o);
    assertEq(qFilled, filled);
    assertEq(qAvg, avg);
    assertEq(int(qFee), _cash(feeAcc));
    assertEq(makerCount, 4, "dave, erin, and alice and carol sharing the splines' level");
  }

  //////////////
  // Plumbing //
  //////////////

  /// The taker engine runs only in the book's frame.
  function testTheTakerEngineRefusesADirectCall() public {
    OnchainBookTaker t = OnchainBookTaker(book.taker());
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    t.take(_order(true, 100, 2e18), "");
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    t.quote(_order(true, 100, 2e18));
  }

  function testRelayQuoteIsTheBooksOwn() public {
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    book.relayQuote(_order(true, 100, 2e18));
  }

  /// Reentry from the index adapter into the order functions is refused, as into the maker ones.
  function testReentryIntoOrdersIsRefused() public {
    (ReentrantAdapter evil, uint m2) = _evilMarket();
    OnchainBook.TakeOrder memory o = _order(true, 500, 2e18);
    o.marketId = m2;
    bytes[4] memory calls = [
      abi.encodeCall(OnchainBook.placeOrder, (_po(bobAcc, true, 1, BID, OnchainBook.OrderType.PostOnly), bytes(""))),
      abi.encodeCall(OnchainBook.cancelOrder, (mkt, 1)),
      abi.encodeCall(OnchainBook.changeOrder, (mkt, 1, 1, 0)),
      abi.encodeCall(OnchainBook.pokeOrders, (mkt, daveAcc))
    ];
    for (uint i; i < calls.length; ++i) {
      evil.setReentry(calls[i]);
      vm.prank(bob);
      vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
      book.take(o, hex"01");
    }
  }

  /// Gas: a take across 8 resting accounts and both splines settles in one batch.
  function testGasTenCounterpartiesOneBatch() public {
    for (uint i; i < 8; ++i) {
      address who = address(uint160(0xf000 + i));
      uint acc = _account(who, 1_000e18);
      _rest(who, acc, false, 10, ASK - (10 + i) * TICK);
    }
    uint g = gasleft();
    (uint filled,) = _take(_order(true, 2080, 2e18));
    g -= gasleft();
    assertEq(filled, 2080 * LOT);
    emit log_named_uint("gas, 8 resting + 2 splines", g);
  }
}
