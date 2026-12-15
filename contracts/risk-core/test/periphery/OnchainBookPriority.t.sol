// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "./OnchainBook.t.sol";

/**
 * Priority between one spline (alice's, as the book maker's on mainnet) and a resting order (dave's, as a hedger's),
 * on both sides: price first across both kinds; at an equal price the spline fills first (OnchainBookTaker._walkLevels);
 * past the resting level the same take goes on into the spline. Also: two splines at one price share it pro rata, two
 * resting orders at one price fill oldest first, and updateSplines refills the depth already taken.
 *
 * Each case also runs as an Earn lock does: a FillOrKill placeOrder (BookCustodian's act → onAct → placeOrderFor →
 * _placeOrder → _take), which walks the same levels as a plain take.
 */
contract OnchainBookPriorityTest is OnchainBookBase {
  address dave = address(0xda5e);
  address erin = address(0xe514);
  uint daveAcc;
  uint erinAcc;

  uint constant ASK = PRICE + HALF_SPREAD * TICK; // the spline's best ask, 1.1001
  uint constant BID = PRICE - HALF_SPREAD * TICK; // and best bid, 1.0999

  function setUp() public override {
    super.setUp();
    book.setOrderParams(mkt, 1, 1000);
    daveAcc = _account(dave, 10_000e18);
    erinAcc = _account(erin, 10_000e18);
    // one spline, as on mainnet's cNGN market (#60 alone); the two-spline case puts carol back
    book.removeMaker(mkt, carolAcc);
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

  function _rest(address who, uint acc, bool isBuy, uint lots, uint price) internal returns (uint id) {
    vm.prank(who);
    (,, id) = book.placeOrder(_po(acc, isBuy, lots, price, OnchainBook.OrderType.PostOnly), "");
  }

  /// A take as Earn sends it: FillOrKill through placeOrder, all or nothing up to `limit`.
  function _fok(bool isBuy, uint lots, uint limit) internal returns (uint filled, uint avg) {
    vm.prank(bob);
    (filled, avg,) = book.placeOrder(_po(bobAcc, isBuy, lots, limit, OnchainBook.OrderType.FillOrKill), "");
  }

  function _lots(uint id) internal view returns (uint) {
    return book.order(mkt, id).lots;
  }

  /////////
  // Ask //
  /////////

  /// Spline and resting ask both at 1.1001, a buy of 100 (under both): the spline takes all of it.
  function testAskEqualPriceSmallTakeFillsTheSpline() public {
    uint id = _rest(dave, daveAcc, false, 500, ASK);
    (uint filled, uint avg) = _fok(true, 100, ASK);
    assertEq(filled, 100 * LOT);
    assertEq(avg, ASK);
    assertEq(_pos(aliceAcc), -int(100 * LOT), "the spline fills first");
    assertEq(_pos(daveAcc), 0, "the resting ask waits");
    assertEq(_lots(id), 500);
  }

  /// The resting ask one tick under the spline: it fills first, at its own price.
  function testAskOneTickBetterFillsFirst() public {
    uint price = ASK - TICK;
    uint id = _rest(dave, daveAcc, false, 500, price);
    (uint filled, uint avg) = _fok(true, 100, ASK);
    assertEq(filled, 100 * LOT);
    assertEq(avg, price);
    assertEq(_pos(daveAcc), -int(100 * LOT), "the better price first");
    assertEq(_pos(aliceAcc), 0);
    assertEq(_lots(id), 400);
  }

  /// A buy bigger than the resting ask: the ask in full, then the spline, in the same transaction.
  function testAskTakeBiggerThanTheAskGoesOnIntoTheSpline() public {
    uint price = ASK - TICK;
    uint id = _rest(dave, daveAcc, false, 300, price);
    (uint filled, uint avg) = _fok(true, 800, ASK);
    assertEq(filled, 800 * LOT);
    assertEq(_pos(daveAcc), -int(300 * LOT), "the ask in full");
    assertEq(_pos(aliceAcc), -int(500 * LOT), "the rest from the spline");
    assertEq(avg, (300 * price + 500 * ASK) / 800);
    assertEq(_lots(id), 0);
  }

  /////////
  // Bid //
  /////////

  function testBidEqualPriceSmallTakeFillsTheSpline() public {
    uint id = _rest(dave, daveAcc, true, 500, BID);
    (uint filled, uint avg) = _fok(false, 100, BID);
    assertEq(filled, 100 * LOT);
    assertEq(avg, BID);
    assertEq(_pos(aliceAcc), int(100 * LOT), "the spline fills first");
    assertEq(_pos(daveAcc), 0, "the resting bid waits");
    assertEq(_lots(id), 500);
  }

  function testBidOneTickBetterFillsFirst() public {
    uint price = BID + TICK;
    uint id = _rest(dave, daveAcc, true, 500, price);
    (uint filled, uint avg) = _fok(false, 100, BID);
    assertEq(filled, 100 * LOT);
    assertEq(avg, price);
    assertEq(_pos(daveAcc), int(100 * LOT), "the better price first");
    assertEq(_pos(aliceAcc), 0);
    assertEq(_lots(id), 400);
  }

  function testBidTakeBiggerThanTheBidGoesOnIntoTheSpline() public {
    uint price = BID + TICK;
    uint id = _rest(dave, daveAcc, true, 300, price);
    (uint filled, uint avg) = _fok(false, 800, BID);
    assertEq(filled, 800 * LOT);
    assertEq(_pos(daveAcc), int(300 * LOT), "the bid in full");
    assertEq(_pos(aliceAcc), int(500 * LOT), "the rest from the spline");
    assertEq(avg, (300 * price + 500 * BID) / 800);
    assertEq(_lots(id), 0);
  }

  ///////////
  // Ties  //
  ///////////

  /// Two resting asks at one price: the older first (time priority within a level).
  function testTwoRestingAsksAtOnePriceFillOldestFirst() public {
    uint price = ASK - TICK;
    uint d = _rest(dave, daveAcc, false, 100, price);
    uint e = _rest(erin, erinAcc, false, 100, price);
    _fok(true, 150, ASK);
    assertEq(_lots(d), 0);
    assertEq(_lots(e), 50);
  }

  ////////////
  // Refill //
  ////////////

  /// updateSplines resets what was taken: depth already filled comes back at the top of the curve at once.
  function testUpdateSplinesRefillsTakenDepth() public {
    _fok(true, 1000, ASK); // alice's whole first region (1,000 lots at 1.1001)
    // without an update the next lot is her second region, 50 ticks out
    (, uint before) = _fok(true, 100, 2e18);
    assertEq(before, ASK + 50 * TICK, "the first region is used up");
    _update(alice, aliceAcc, 0, 2);
    (, uint afterUpdate) = _fok(true, 100, 2e18);
    assertEq(afterUpdate, ASK, "the update refilled it");
  }
}

/// Two splines at one price, as in OnchainBook.t.sol's setUp (alice registered before carol, the same curve).
contract OnchainBookTwoSplinesTest is OnchainBookBase {
  uint constant ASK = PRICE + HALF_SPREAD * TICK;

  /// Pro rata by their lots at the price: floor(1,000 x 101 / 2,000) = 50 each, the leftover lot to alice, the first
  /// registered.
  function testTwoSplinesAtOnePriceShareProRata() public {
    _take(_order(true, 101, ASK));
    assertEq(_pos(aliceAcc), -int(51 * LOT));
    assertEq(_pos(carolAcc), -int(50 * LOT));
  }
}
