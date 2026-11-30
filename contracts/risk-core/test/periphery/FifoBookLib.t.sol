// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "forge-std/Test.sol";

import {FifoBookLib} from "../../src/periphery/FifoBookLib.sol";

/// @dev FifoBookLib in its own storage, with the structure's internals readable.
contract FifoHarness {
  using FifoBookLib for FifoBookLib.Book;

  FifoBookLib.Book internal b;

  function insert(uint acc, bool isBid, uint tick, uint lots, uint expiry, bool reduceOnly) external returns (uint32) {
    return b.insert(acc, isBid, tick, lots, expiry, reduceOnly);
  }

  function reduce(uint32 id, uint lots) external {
    b.reduce(id, lots);
  }

  function remove(uint32 id) external {
    b.remove(id);
  }

  function removeAll(uint acc) external returns (uint) {
    return b.removeAll(acc);
  }

  function next(bool isBid, uint from) external view returns (bool, uint) {
    return b.next(isBid, from);
  }

  function order(uint32 id) external view returns (FifoBookLib.Order memory) {
    return b.orders[id];
  }

  function level(bool isBid, uint tick) external view returns (FifoBookLib.Level memory) {
    return (isBid ? b.bids : b.asks).levels[tick];
  }

  function ids(uint acc, bool isBid) external view returns (uint32[] memory) {
    return isBid ? b.accounts[acc].bids : b.accounts[acc].asks;
  }

  function notional(uint acc) external view returns (uint n, uint r) {
    return (b.accounts[acc].notionalTicks, b.accounts[acc].reduceNotionalTicks);
  }

  function live() external view returns (uint) {
    return b.live;
  }
}

/**
 * FifoBookLib against a brute-force model: random inserts, partial fills and removals across ticks chosen to cross
 * every bitmap boundary (bit, word, and top word), then every level, list and account index checked.
 */
contract FifoBookLibTest is Test {
  FifoHarness h;

  // the model
  uint32[] liveIds;
  mapping(uint32 => bool) isLive;

  uint[] TICKS;

  function setUp() public {
    h = new FifoHarness();
    // the edges of a bit word (256), a level-1 word (65,536), the top, and neighbours
    uint[14] memory t =
      [uint(1), 2, 255, 256, 257, 65_535, 65_536, 65_537, 1_100_000, 1_100_001, 8_388_608, 16_777_214, 16_777_215, 300];
    for (uint i; i < t.length; ++i) {
      TICKS.push(t[i]);
    }
  }

  function testInsertAndTimePriority() public {
    uint32 a = h.insert(1, false, 500, 10, 0, false);
    uint32 b = h.insert(2, false, 500, 20, 0, false);
    FifoBookLib.Level memory l = h.level(false, 500);
    assertEq(l.head, a);
    assertEq(l.tail, b);
    assertEq(l.lots, 30);
    assertEq(h.order(a).next, b);
    assertEq(h.order(b).prev, a);
    // a partial fill keeps the order first
    h.reduce(a, 4);
    assertEq(h.level(false, 500).head, a);
    assertEq(h.order(a).lots, 6);
    assertEq(h.level(false, 500).lots, 26);
    // a full fill removes it; the next is head
    h.reduce(a, 6);
    assertEq(h.level(false, 500).head, b);
    assertEq(h.order(a).lots, 0);
    h.remove(b);
    (bool found,) = h.next(false, 0);
    assertFalse(found, "an emptied level leaves the bitmap");
  }

  function testRefusesBadInput() public {
    vm.expectRevert(FifoBookLib.FB_InvalidOrder.selector);
    h.insert(1, true, 0, 1, 0, false);
    vm.expectRevert(FifoBookLib.FB_InvalidOrder.selector);
    h.insert(1, true, 1 << 24, 1, 0, false);
    vm.expectRevert(FifoBookLib.FB_InvalidOrder.selector);
    h.insert(1, true, 5, 0, 0, false);
    vm.expectRevert(FifoBookLib.FB_InvalidOrder.selector);
    h.insert(uint(type(uint48).max) + 1, true, 5, 1, 0, false);
    vm.expectRevert(FifoBookLib.FB_NoSuchOrder.selector);
    h.remove(7);
  }

  function testPerSideCap() public {
    for (uint i; i < 64; ++i) {
      h.insert(9, true, 100 + i, 1, 0, false);
    }
    vm.expectRevert(FifoBookLib.FB_TooManyOrders.selector);
    h.insert(9, true, 50, 1, 0, false);
    // the other side has its own 64
    h.insert(9, false, 50, 1, 0, false);
    assertEq(h.removeAll(9), 65);
    assertEq(h.live(), 0);
  }

  function testNextFindsEveryBoundary() public {
    for (uint i; i < TICKS.length; ++i) {
      h.insert(1, true, TICKS[i], 1, 0, false);
      h.insert(2, false, TICKS[i], 1, 0, false);
    }
    _checkNext();
  }

  /// Random operations against the model; every structure checked after each.
  function testFuzzAgainstTheModel(uint seed) public {
    for (uint step; step < 60; ++step) {
      seed = uint(keccak256(abi.encode(seed, step)));
      uint op = seed % 4;
      if (op <= 1 || liveIds.length == 0) _opInsert(seed);
      else if (op == 2) _opReduce(seed);
      else _opRemove(seed);
      _checkAll();
    }
  }

  function _opInsert(uint seed) internal {
    uint acc = 1 + (seed >> 8) % 3;
    bool isBid = (seed >> 16) % 2 == 0;
    if (h.ids(acc, isBid).length == 64) return;
    uint32 id =
      h.insert(acc, isBid, TICKS[(seed >> 24) % TICKS.length], 1 + (seed >> 40) % 50, 0, (seed >> 60) % 3 == 0);
    liveIds.push(id);
    isLive[id] = true;
  }

  function _opReduce(uint seed) internal {
    uint32 id = liveIds[(seed >> 8) % liveIds.length];
    uint left = h.order(id).lots;
    uint cut = 1 + (seed >> 16) % left;
    h.reduce(id, cut);
    if (cut >= left) _forget(id);
  }

  function _opRemove(uint seed) internal {
    uint32 id = liveIds[(seed >> 8) % liveIds.length];
    h.remove(id);
    _forget(id);
  }

  function _forget(uint32 id) internal {
    isLive[id] = false;
    for (uint i; i < liveIds.length; ++i) {
      if (liveIds[i] == id) {
        liveIds[i] = liveIds[liveIds.length - 1];
        liveIds.pop();
        return;
      }
    }
  }

  function _checkAll() internal view {
    assertEq(h.live(), liveIds.length, "live count");
    _checkNext();
    for (uint t; t < TICKS.length; ++t) {
      _checkLevel(true, TICKS[t]);
      _checkLevel(false, TICKS[t]);
    }
    for (uint acc = 1; acc <= 3; ++acc) {
      _checkAccount(acc);
    }
  }

  /// A level's list, walked head to tail, is exactly the live orders at that tick on that side, with their lots
  /// summed; prev links mirror next links.
  function _checkLevel(bool isBid, uint tick) internal view {
    FifoBookLib.Level memory l = h.level(isBid, tick);
    uint sum;
    uint count;
    uint32 prev;
    for (uint32 id = l.head; id != 0; id = h.order(id).next) {
      FifoBookLib.Order memory o = h.order(id);
      assertTrue(isLive[id], "a dead order is linked");
      assertEq(o.tick, tick);
      assertEq(o.flags & FifoBookLib.FLAG_BID != 0, isBid);
      assertEq(o.prev, prev, "prev link");
      prev = id;
      sum += o.lots;
      ++count;
    }
    assertEq(l.tail, prev, "tail");
    assertEq(l.lots, sum, "level lots");
    uint expected;
    for (uint i; i < liveIds.length; ++i) {
      FifoBookLib.Order memory o = h.order(liveIds[i]);
      if (o.tick == tick && (o.flags & FifoBookLib.FLAG_BID != 0) == isBid) ++expected;
    }
    assertEq(count, expected, "every live order at the level is linked");
  }

  /// An account's id lists hold exactly its live orders, each at its own index; its notional sums match.
  function _checkAccount(uint acc) internal view {
    uint n;
    uint r;
    uint listed;
    for (uint side; side < 2; ++side) {
      uint32[] memory list = h.ids(acc, side == 0);
      listed += list.length;
      for (uint i; i < list.length; ++i) {
        FifoBookLib.Order memory o = h.order(list[i]);
        assertEq(o.accIdx, i, "account index");
        assertEq(o.accountId, acc);
        assertEq(o.flags & FifoBookLib.FLAG_BID != 0, side == 0);
        if (o.flags & FifoBookLib.FLAG_REDUCE_ONLY != 0) r += uint(o.lots) * o.tick;
        else n += uint(o.lots) * o.tick;
      }
    }
    uint owned;
    for (uint i; i < liveIds.length; ++i) {
      if (h.order(liveIds[i]).accountId == acc) ++owned;
    }
    assertEq(listed, owned, "account lists");
    (uint hn, uint hr) = h.notional(acc);
    assertEq(hn, n, "notional");
    assertEq(hr, r, "reduce-only notional");
  }

  /// `next` from every tick of interest and its neighbours equals a scan of the model.
  function _checkNext() internal view {
    for (uint side; side < 2; ++side) {
      bool isBid = side == 0;
      for (uint t; t < TICKS.length; ++t) {
        for (uint d; d < 3; ++d) {
          uint from = TICKS[t] + d;
          if (from >= 1) from -= 1;
          (bool found, uint tick) = h.next(isBid, from);
          (bool want, uint wantTick) = _scan(isBid, from > FifoBookLib.MAX_TICK ? FifoBookLib.MAX_TICK : from);
          assertEq(found, want, "found");
          if (want) assertEq(tick, wantTick, "tick");
        }
      }
      (bool f0,) = h.next(isBid, isBid ? FifoBookLib.MAX_TICK : 0);
      (bool w0,) = _scan(isBid, isBid ? FifoBookLib.MAX_TICK : 0);
      assertEq(f0, w0);
    }
  }

  function _scan(bool isBid, uint from) internal view returns (bool found, uint best) {
    for (uint t; t < TICKS.length; ++t) {
      uint tick = TICKS[t];
      if (h.level(isBid, tick).head == 0) continue;
      if (isBid ? tick > from : tick < from) continue;
      if (!found || (isBid ? tick > best : tick < best)) {
        found = true;
        best = tick;
      }
    }
  }
}
