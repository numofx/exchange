// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

/**
 * @title FifoBookLib
 * @notice Resting limit orders for one OnchainBook market (docs/onchain-fifo-book-scope.md): price-time priority, one
 *         storage slot per order. Linked (its external functions run by DELEGATECALL), so the state stays in the book
 *         and the book stays under EIP-170.
 *
 *         Per side, a three-level bitmap over price ticks (2^24 levels): the next non-empty level in either direction
 *         in at most three words. Per level, a doubly linked FIFO list of orders, head first. Per account, its order
 *         ids on each side (at most `MAX_ORDERS_PER_SIDE`), so cancelling all of an account's orders is bounded.
 *
 *         This library keeps the structure consistent and nothing else: who may post, cancel or fill, and what a fill
 *         settles, is the book's.
 */
library FifoBookLib {
  uint internal constant MAX_TICK = (1 << 24) - 1;
  uint internal constant MAX_ORDERS_PER_SIDE = 64;

  uint8 internal constant FLAG_BID = 1;
  uint8 internal constant FLAG_REDUCE_ONLY = 2;

  /// @dev One slot: 48 + 48 + 24 + 40 + 32 + 32 + 8 + 8 = 240 bits.
  struct Order {
    uint48 accountId;
    /// @dev lots left
    uint48 lots;
    uint24 tick;
    /// @dev 0: none of its own (every order dies at the series' last trade time)
    uint40 expiry;
    uint32 prev;
    uint32 next;
    /// @dev its index in the account's list for its side
    uint8 accIdx;
    uint8 flags;
  }

  struct Level {
    uint32 head;
    uint32 tail;
    uint64 lots;
  }

  struct Side {
    uint l2;
    mapping(uint => uint) l1;
    mapping(uint => uint) l0;
    mapping(uint => Level) levels;
  }

  struct Account {
    /// @dev the account's owner when it last posted: a transfer of the account leaves its orders unfillable, and the
    ///      book purges them
    address owner;
    uint32[] bids;
    uint32[] asks;
    /// @dev sum of lots x tick over its orders that are not reduce-only, and over those that are: the margin a post
    ///      must cover (OnchainBook._ordersCovered)
    uint notionalTicks;
    uint reduceNotionalTicks;
  }

  struct Book {
    uint32 lastId;
    uint32 live;
    Side bids;
    Side asks;
    mapping(uint32 id => Order) orders;
    mapping(uint accountId => Account) accounts;
  }

  error FB_InvalidOrder();
  error FB_TooManyOrders();
  error FB_NoSuchOrder();

  ///////////
  // Write //
  ///////////

  /// @notice Append an order at the back of its level. The book has checked everything else.
  function insert(Book storage b, uint accountId, bool isBid, uint tick, uint lots, uint expiry, bool reduceOnly)
    external
    returns (uint32 id)
  {
    if (
      tick == 0 || tick > MAX_TICK || lots == 0 || lots > type(uint48).max || accountId > type(uint48).max
        || expiry > type(uint40).max
    ) revert FB_InvalidOrder();
    Account storage a = b.accounts[accountId];
    uint32[] storage list = isBid ? a.bids : a.asks;
    if (list.length >= MAX_ORDERS_PER_SIDE) revert FB_TooManyOrders();

    id = ++b.lastId;
    Side storage s = isBid ? b.bids : b.asks;
    Level storage l = s.levels[tick];
    uint32 tail = l.tail;
    if (tail == 0) {
      l.head = id;
      _set(s, tick);
    } else {
      b.orders[tail].next = id;
    }
    l.tail = id;
    l.lots += uint64(lots);

    b.orders[id] = Order({
      accountId: uint48(accountId),
      lots: uint48(lots),
      tick: uint24(tick),
      expiry: uint40(expiry),
      prev: tail,
      next: 0,
      accIdx: uint8(list.length),
      flags: (isBid ? FLAG_BID : 0) | (reduceOnly ? FLAG_REDUCE_ONLY : 0)
    });
    list.push(id);
    _addNotional(a, reduceOnly, lots * tick, true);
    ++b.live;
  }

  /// @notice Take `lots` off an order, removing it when nothing is left. Keeps its place.
  function reduce(Book storage b, uint32 id, uint lots) public {
    Order storage o = b.orders[id];
    uint left = o.lots;
    if (left == 0) revert FB_NoSuchOrder();
    if (lots >= left) {
      remove(b, id);
      return;
    }
    o.lots = uint48(left - lots);
    bool isBid = o.flags & FLAG_BID != 0;
    (isBid ? b.bids : b.asks).levels[o.tick].lots -= uint64(lots);
    _addNotional(b.accounts[o.accountId], o.flags & FLAG_REDUCE_ONLY != 0, lots * o.tick, false);
  }

  /// @notice Unlink an order from its level and its account, and delete it.
  function remove(Book storage b, uint32 id) public {
    Order memory o = b.orders[id];
    if (o.lots == 0) revert FB_NoSuchOrder();
    bool isBid = o.flags & FLAG_BID != 0;
    Side storage s = isBid ? b.bids : b.asks;
    Level storage l = s.levels[o.tick];

    if (o.prev == 0) l.head = o.next;
    else b.orders[o.prev].next = o.next;
    if (o.next == 0) l.tail = o.prev;
    else b.orders[o.next].prev = o.prev;
    if (l.head == 0) {
      delete s.levels[o.tick];
      _clear(s, o.tick);
    } else {
      l.lots -= o.lots;
    }

    Account storage a = b.accounts[o.accountId];
    uint32[] storage list = isBid ? a.bids : a.asks;
    uint32 last = list[list.length - 1];
    if (last != id) {
      list[o.accIdx] = last;
      b.orders[last].accIdx = o.accIdx;
    }
    list.pop();
    _addNotional(a, o.flags & FLAG_REDUCE_ONLY != 0, uint(o.lots) * o.tick, false);

    delete b.orders[id];
    --b.live;
  }

  /// @notice Remove every order the account has; returns how many.
  function removeAll(Book storage b, uint accountId) external returns (uint n) {
    Account storage a = b.accounts[accountId];
    while (a.bids.length > 0) {
      remove(b, a.bids[a.bids.length - 1]);
      ++n;
    }
    while (a.asks.length > 0) {
      remove(b, a.asks[a.asks.length - 1]);
      ++n;
    }
  }

  //////////
  // Read //
  //////////

  /// @notice The first non-empty level from `from` inclusive, in the side's direction of worsening price: downwards for
  ///         bids, upwards for asks. `from` above MAX_TICK reads as MAX_TICK.
  function next(Book storage b, bool isBid, uint from) external view returns (bool found, uint tick) {
    if (from > MAX_TICK) from = MAX_TICK;
    return isBid ? _atOrBelow(b.bids, from) : _atOrAbove(b.asks, from);
  }

  /////////////
  // Bitmaps //
  /////////////

  function _set(Side storage s, uint t) private {
    uint w = t >> 8;
    uint word = s.l0[w];
    s.l0[w] = word | (1 << (t & 255));
    if (word != 0) return;
    uint h = w >> 8;
    uint w1 = s.l1[h];
    s.l1[h] = w1 | (1 << (w & 255));
    if (w1 != 0) return;
    s.l2 |= 1 << h;
  }

  function _clear(Side storage s, uint t) private {
    uint w = t >> 8;
    uint word = s.l0[w] & ~(1 << (t & 255));
    s.l0[w] = word;
    if (word != 0) return;
    uint h = w >> 8;
    uint w1 = s.l1[h] & ~(1 << (w & 255));
    s.l1[h] = w1;
    if (w1 != 0) return;
    s.l2 &= ~(1 << h);
  }

  /// @dev Shifts of 256 or more yield 0, so the masks need no edge cases.
  function _atOrAbove(Side storage s, uint t) private view returns (bool, uint) {
    uint w = t >> 8;
    uint word = s.l0[w] & (type(uint).max << (t & 255));
    if (word != 0) return (true, (w << 8) | _lsb(word));
    uint h = w >> 8;
    uint m = s.l1[h] & (type(uint).max << ((w & 255) + 1));
    if (m == 0) {
      m = s.l2 & (type(uint).max << (h + 1));
      if (m == 0) return (false, 0);
      h = _lsb(m);
      m = s.l1[h];
    }
    w = (h << 8) | _lsb(m);
    return (true, (w << 8) | _lsb(s.l0[w]));
  }

  function _atOrBelow(Side storage s, uint t) private view returns (bool, uint) {
    uint w = t >> 8;
    uint word = s.l0[w] & (type(uint).max >> (255 - (t & 255)));
    if (word != 0) return (true, (w << 8) | _msb(word));
    uint h = w >> 8;
    uint m = s.l1[h] & ((1 << (w & 255)) - 1);
    if (m == 0) {
      m = s.l2 & ((1 << h) - 1);
      if (m == 0) return (false, 0);
      h = _msb(m);
      m = s.l1[h];
    }
    w = (h << 8) | _msb(m);
    return (true, (w << 8) | _msb(s.l0[w]));
  }

  /// @dev Index of the highest set bit; x > 0.
  function _msb(uint x) private pure returns (uint r) {
    if (x >= 1 << 128) {
      x >>= 128;
      r += 128;
    }
    if (x >= 1 << 64) {
      x >>= 64;
      r += 64;
    }
    if (x >= 1 << 32) {
      x >>= 32;
      r += 32;
    }
    if (x >= 1 << 16) {
      x >>= 16;
      r += 16;
    }
    if (x >= 1 << 8) {
      x >>= 8;
      r += 8;
    }
    if (x >= 1 << 4) {
      x >>= 4;
      r += 4;
    }
    if (x >= 1 << 2) {
      x >>= 2;
      r += 2;
    }
    if (x >= 1 << 1) r += 1;
  }

  /// @dev Index of the lowest set bit; x > 0.
  function _lsb(uint x) private pure returns (uint) {
    unchecked {
      return _msb(x & (~x + 1));
    }
  }

  function _addNotional(Account storage a, bool reduceOnly, uint amount, bool add) private {
    if (reduceOnly) {
      a.reduceNotionalTicks = add ? a.reduceNotionalTicks + amount : a.reduceNotionalTicks - amount;
    } else {
      a.notionalTicks = add ? a.notionalTicks + amount : a.notionalTicks - amount;
    }
  }
}
