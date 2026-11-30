// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "./OnchainBook.t.sol";

/**
 * v3's spline rules (docs/onchain-book-v3-spec.md): V3-4, makers at one price share a take pro-rata (Phoenix's split at
 * a spline price); V3-3, a maker's long and short limits (Phoenix's max_position_size). Each against `quote` too.
 */
contract OnchainBookSplineRulesTest is OnchainBookBase {
  address frank = address(0xf4a4c);
  uint frankAcc;

  /// One region of `lots` at the half spread, both sides, as curve `id`; seq bumps the spline.
  function _flat(address owner, uint acc, uint16 id, uint32 lots, uint64 seq) internal {
    OnchainBook.Region[] memory r = new OnchainBook.Region[](1);
    r[0] = OnchainBook.Region(lots, 0);
    vm.prank(owner);
    book.setCurve(id, r);
    OnchainBook.SplineUpdate[] memory u = new OnchainBook.SplineUpdate[](1);
    u[0] = OnchainBook.SplineUpdate(mkt, acc, 0, uint32(HALF_SPREAD), id, id, 0, 0, 0, 1 hours, seq, false);
    vm.prank(owner);
    book.updateSplines(u);
  }

  function _quoteMatches(OnchainBook.TakeOrder memory o) internal returns (uint filled) {
    (uint qFilled, uint qAvg, uint qFee,) = book.quote(o);
    int feeBefore = _cash(feeAcc);
    uint avg;
    (filled, avg) = _take(o);
    assertEq(qFilled, filled, "quote's fill is take's");
    assertEq(qAvg, avg, "quote's average is take's");
    assertEq(int(qFee), _cash(feeAcc) - feeBefore, "quote's fee is take's");
  }

  /////////////////////////
  // V3-4: pro-rata ties //
  /////////////////////////

  /// Two makers at one price with 100 and 300 lots; a take of 200 fills them 50 and 150.
  function testTwoMakersShareInProportion() public {
    _flat(alice, aliceAcc, 7, 100, 2);
    _flat(carol, carolAcc, 7, 300, 2);
    uint filled = _quoteMatches(_order(true, 200, 2e18));
    assertEq(filled, 200 * LOT);
    assertEq(_pos(aliceAcc), -int(50 * LOT));
    assertEq(_pos(carolAcc), -int(150 * LOT));
  }

  /// 3 lots against makers of 1, 1 and 2 lots: shares rounded down (0, 0, 1), the 2 left over one each in registration
  /// order (alice, carol): 1, 1, 1. The same in quote.
  function testTheRemainderGoesInRegistrationOrder() public {
    frankAcc = _account(frank, 10_000e18);
    book.setMakerAllowed(frank, true);
    vm.prank(frank);
    book.registerMaker(mkt, frankAcc);
    _flat(alice, aliceAcc, 7, 1, 2);
    _flat(carol, carolAcc, 7, 1, 2);
    _flat(frank, frankAcc, 7, 2, 1);
    uint filled = _quoteMatches(_order(true, 3, 2e18));
    assertEq(filled, 3 * LOT);
    assertEq(_pos(aliceAcc), -int(LOT));
    assertEq(_pos(carolAcc), -int(LOT));
    assertEq(_pos(frankAcc), -int(LOT));
  }

  /// A take larger than the level fills every maker's whole level, then goes on to the next price.
  function testALevelSmallerThanTheTakeFillsWhole() public {
    uint filled = _quoteMatches(_order(true, 2500, 2e18));
    assertEq(filled, 2500 * LOT);
    // both first regions (1,000 each), then 500 of the next level (2,000 each at +50 ticks) shared 250/250
    assertEq(_pos(aliceAcc), -int(1250 * LOT));
    assertEq(_pos(carolAcc), -int(1250 * LOT));
  }

  /// Self-trade at a shared level: Abort reverts; DecrementTake cancels the own maker's lots from the take, leaves it
  /// out, and the rest of the level goes to the others.
  function testSelfTradeAtASharedLevel() public {
    book.setMakerAllowed(bob, true);
    uint bobMaker = _account(bob, 10_000e18);
    vm.prank(bob);
    book.registerMaker(mkt, bobMaker);
    _flat(bob, bobMaker, 7, 300, 1);

    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_SelfTrade.selector);
    book.take(_order(true, 100, 2e18), "");

    OnchainBook.TakeOrder memory o = _order(true, 1000, 2e18);
    o.selfTradeMode = OnchainBook.SelfTradeMode.DecrementTake;
    uint filled = _quoteMatches(o);
    assertEq(filled, 700 * LOT, "bob's own 300 at the level cancelled from the take");
    assertEq(_pos(bobMaker), 0);
    assertEq(_pos(aliceAcc), -int(350 * LOT), "the other 700 shared by alice and carol");
    assertEq(_pos(carolAcc), -int(350 * LOT));
  }

  //////////////////////////////
  // V3-3: long, short limits //
  //////////////////////////////

  /// alice at +990 with a 1,000 long limit: a sell into her bid fills exactly 10, in the take and in quote.
  function testALongLimitCapsTheBid() public {
    _buildPosition(aliceAcc, alice, 990);
    vm.prank(alice);
    book.setLimits(mkt, aliceAcc, 1000, 5000, true);
    book.removeMaker(mkt, carolAcc);
    uint filled = _quoteMatches(_order(false, 500, 0));
    assertEq(filled, 10 * LOT);
    assertEq(_pos(aliceAcc), int(1000 * LOT));
    // the ask side is not touched by the long limit
    filled = _quoteMatches(_order(true, 500, 2e18));
    assertEq(filled, 500 * LOT);
  }

  /// 0/0 only ever reduces: long 100, alice can sell her 100 and buy nothing.
  function testZeroLimitsOnlyReduce() public {
    _buildPosition(aliceAcc, alice, 100);
    vm.prank(alice);
    book.setLimits(mkt, aliceAcc, 0, 0, true);
    book.removeMaker(mkt, carolAcc);
    assertEq(_quoteMatches(_order(false, 50, 0)), 0, "no bid: buying would add to the long");
    assertEq(_quoteMatches(_order(true, 500, 2e18)), 100 * LOT, "the ask sells the 100 and no further");
    assertEq(_pos(aliceAcc), 0);
  }

  /// A limit cuts a level the take would otherwise share: alice capped at 10 lots shares the bid with carol's 1,000.
  function testALimitedMakerSharesOnlyItsRoom() public {
    _buildPosition(aliceAcc, alice, 990);
    vm.prank(alice);
    book.setLimits(mkt, aliceAcc, 1000, 5000, true);
    uint filled = _quoteMatches(_order(false, 101, 0));
    assertEq(filled, 101 * LOT);
    // level lots 10 + 1,000: alice floor(10 x 101 / 1,010) = 1, carol 100
    assertEq(_pos(aliceAcc), int(991 * LOT));
  }

  /// A limit that falls inside a later region: alice's curve is 1,000 then 2,000; a 1,500 long limit stops her bid
  /// 500 into the second region.
  function testALimitInsideALaterRegion() public {
    vm.prank(alice);
    book.setLimits(mkt, aliceAcc, 1500, 0, true);
    book.removeMaker(mkt, carolAcc);
    assertEq(_quoteMatches(_order(false, 3000, 0)), 1500 * LOT);
    assertEq(_pos(aliceAcc), int(1500 * LOT));
  }

  /// Unset is no limit; setting is for the account's owner or operator only; `set` false removes them.
  function testLimitsAreTheMakersAndRemovable() public {
    vm.prank(bob);
    vm.expectRevert(OnchainBook.OB_NotAuthorized.selector);
    book.setLimits(mkt, aliceAcc, 0, 0, true);

    vm.prank(alice);
    book.setLimits(mkt, aliceAcc, 0, 0, true);
    OnchainBook.Limits memory l = book.limits(mkt, aliceAcc);
    assertTrue(l.set);
    book.removeMaker(mkt, carolAcc);
    assertEq(_quoteMatches(_order(true, 10, 2e18)), 0, "flat at 0/0: nothing");

    vm.prank(alice);
    book.setLimits(mkt, aliceAcc, 0, 0, false);
    assertEq(_quoteMatches(_order(true, 10, 2e18)), 10 * LOT, "removed: v2's behaviour");
  }

  /// `acc` goes long `lots` (negative: short) against carol, with its own spline down meanwhile, then back up.
  function _buildPosition(uint acc, address owner, uint lots) internal {
    vm.prank(owner);
    book.cancelSpline(mkt, acc);
    OnchainBook.TakeOrder memory o = _order(true, lots, 2e18);
    o.takerAccountId = acc;
    vm.prank(owner);
    (uint filled,) = book.take(o, "");
    assertEq(filled, lots * LOT);
    _update(owner, acc, 0, 9);
  }
}
