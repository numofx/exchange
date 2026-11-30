// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "openzeppelin/utils/math/SafeCast.sol";

import {FifoBookLib} from "./FifoBookLib.sol";
import {OnchainBook} from "./OnchainBook.sol";
import {OnchainBookLib} from "./OnchainBookLib.sol";
import {OnchainBookEngineLayout} from "./OnchainBookEngineLayout.sol";
import {ISubAccounts} from "../interfaces/ISubAccounts.sol";
import {IAsset} from "../interfaces/IAsset.sol";

/**
 * @title OnchainBookTaker
 * @notice The OnchainBook's take, quote and order-placing code. The book creates it in its constructor and runs it by
 *         DELEGATECALL, in the book's storage, under the book's reentrancy guard: the two together exceed EIP-170.
 *         Every external function here refuses a direct call. Docs are on the book's functions of the same name.
 *
 * @dev Storage: OnchainBookEngineLayout (the book's bases' three slots), then `OnchainBook.State`, and nothing else, so
 *      every slot is the book's (scripts/check-book-layout.sh). Never add a variable here.
 */
contract OnchainBookTaker is OnchainBookEngineLayout {
  using SafeCast for uint;
  using SafeCast for int;
  using FifoBookLib for FifoBookLib.Book;
  using OnchainBookLib for OnchainBook.State;

  /// @dev A take's running totals across rounds.
  struct Pass {
    uint remainingLots;
    uint levelsLeft;
    bool[] excluded;
    uint filledLots;
    uint notionalTicks;
    uint fee;
    /// @dev Per maker, lots settled earlier in this call that storage does not show: always 0 in `take` (its settlements
    ///      write the cursor and the position), the simulated settlements in `quote`. Read by `_loadMaker`.
    uint[] pendingLots;
    // Resting orders. `cps` and `touches` are this round's plan; the lists below last the whole take.
    Cp[] cps;
    uint cpN;
    Touch[] touches;
    uint touchN;
    /// @dev orders to remove (expired, CancelResting, nothing to reduce), with their reasons
    uint[] drops;
    uint8[] dropWhy;
    uint dropN;
    /// @dev accounts whose orders cannot fill for a reason on chain: purged by take, skipped by quote
    uint[] bad;
    uint badN;
    /// @dev how many of `bad` take has purged
    uint badDone;
    /// @dev accounts whose settlement reverted: left out for the rest of the take
    uint[] skipped;
    uint skipN;
    /// @dev quote only: lots its simulated settlements filled from each order in earlier rounds
    Touch[] used;
    uint usedN;
    /// @dev resting orders read this round
    uint visits;
    /// @dev a cap stopped the walk: no further round
    bool full;
  }

  /// @dev In-memory state of one maker during a take.
  struct MakerState {
    uint accountId;
    address owner;
    uint16 curveId;
    int midTicks;
    uint32 halfSpreadTicks;
    uint8 region;
    uint regionLotsLeft;
    uint curveLotsLeft;
    uint filledLots;
    uint notionalTicks;
    bool done;
    bool ok;
  }

  /// @dev A resting-order account's part of one round.
  struct Cp {
    uint accountId;
    uint lots;
    uint notionalTicks;
    bool ok;
  }

  /// @dev Lots planned from one resting order.
  struct Touch {
    uint32 id;
    uint lots;
    uint cp;
  }

  /// @dev The walk's index, band, and its place among the resting levels.
  struct Walk {
    uint index;
    uint band;
    bool rest;
    uint restTick;
  }

  ISubAccounts public immutable subAccounts;
  IAsset public immutable cash;
  address private immutable self;

  OnchainBook.State internal s;

  constructor(ISubAccounts subAccounts_, IAsset cash_) {
    subAccounts = subAccounts_;
    cash = cash_;
    self = address(this);
  }

  /// @dev Only in the book's frame: called directly, this contract's own storage is empty and its guard unheld.
  modifier delegated() {
    if (address(this) == self) revert OnchainBook.OB_NotAuthorized();
    _;
  }

  /// @notice OnchainBook.take, run in the book's storage.
  function take(OnchainBook.TakeOrder calldata o, bytes calldata optionalReport)
    external
    delegated
    returns (uint filled, uint avgPrice)
  {
    return _take(o, optionalReport);
  }

  /// @notice OnchainBook.quote, run in the book's storage.
  function quote(OnchainBook.TakeOrder calldata o)
    external
    view
    delegated
    returns (uint filled, uint avgPrice, uint fee, uint makerCount)
  {
    return _quote(o);
  }

  /**
   * @notice Place an order for `q.accountId`: take what crosses (unless PostOnly), then rest the rest (Limit, PostOnly)
   *         or drop it (ImmediateOrCancel, FillOrKill). A reduce-only order is first clamped to the position. The
   *         caller must own the account or be its owner's operator. A PostOnly order reads the stored index and posts
   *         no reports. Returns what filled and the resting order's id, 0 if nothing rests.
   */
  function placeOrder(OnchainBook.PlaceOrder calldata q, bytes calldata optionalReport)
    external
    delegated
    returns (uint, uint, OnchainBook.Rest memory)
  {
    return _placeOrder(q, optionalReport);
  }

  /// @notice OnchainBook.onAct's Place: `args` is abi.encode(PlaceOrder), which must be for `accountId`.
  function placeOrderFor(uint accountId, bytes calldata args)
    external
    delegated
    returns (uint, uint, OnchainBook.Rest memory)
  {
    OnchainBook.PlaceOrder memory q = abi.decode(args, (OnchainBook.PlaceOrder));
    if (q.accountId != accountId) revert OnchainBook.OB_NotAuthorized();
    return _placeOrder(q, "");
  }

  /// @dev The take part of an order, and what is left to rest, for the book to post (`r.lots` 0: nothing rests).
  function _placeOrder(OnchainBook.PlaceOrder memory q, bytes memory optionalReport)
    internal
    returns (uint filled, uint avgPrice, OnchainBook.Rest memory r)
  {
    OnchainBook.Market memory m = _open(q.marketId, q.deadline);
    address owner_ = _authorize(q.accountId);
    uint tick = q.price / m.tickSize;
    if (tick == 0 || tick > FifoBookLib.MAX_TICK || tick * m.tickSize != q.price) revert OnchainBook.OB_InvalidOrder();
    uint amount = q.amount;
    if (q.reduceOnly) {
      uint room = _reducible(m, q.accountId, q.isBuy) * m.lotSize;
      if (room == 0) revert OnchainBook.OB_NotReducing();
      if (amount > room) amount = room;
    }
    OnchainBook.TakeOrder memory t = OnchainBook.TakeOrder({
      marketId: q.marketId,
      takerAccountId: q.accountId,
      isBuy: q.isBuy,
      amount: amount,
      limitPrice: q.price,
      minFill: q.orderType == OnchainBook.OrderType.FillOrKill ? amount / m.lotSize * m.lotSize : 0,
      maxFee: q.maxFee,
      deadline: q.deadline,
      maxLevels: q.maxLevels,
      selfTradeMode: q.selfTradeMode,
      managerData: q.managerData
    });
    if (q.orderType == OnchainBook.OrderType.PostOnly) {
      if (_crosses(m, t, owner_)) revert OnchainBook.OB_WouldTake();
    } else {
      (filled, avgPrice) = _take(t, optionalReport);
    }
    r = OnchainBook.Rest(q.marketId, q.accountId, owner_, q.isBuy, tick, 0, q.expiry, q.reduceOnly);
    if (q.orderType == OnchainBook.OrderType.Limit || q.orderType == OnchainBook.OrderType.PostOnly) {
      r.lots = (amount - filled) / m.lotSize;
    }
  }

  function _take(OnchainBook.TakeOrder memory o, bytes memory optionalReport)
    internal
    returns (uint filled, uint avgPrice)
  {
    OnchainBook.Market memory m = _open(o.marketId, o.deadline);
    address takerOwner = _authorize(o.takerAccountId);

    // Post before transferring: the future checks each fill against the index in its asset hook (B6).
    if (optionalReport.length > 0) {
      if (address(m.adapter) == address(0)) revert OnchainBook.OB_NoAdapter();
      m.adapter.acceptData(optionalReport);
    }

    uint tax = _priorityTax();
    _checkTakerAllowance(o, m);

    // Plan, settle, and re-plan without any counterparty whose settlement failed, so one failing counterparty cannot
    // hold the take's size away from the others (B5a). Each further round follows a failure that left at least one
    // counterparty out, and resting-order failures are capped, so the rounds are bounded.
    Pass memory p = _pass(o, m);
    for (
      uint round;
      round <= p.excluded.length + 2 * OnchainBookLib.MAX_RESTING_FAILURES && p.remainingLots > 0 && p.levelsLeft > 0
        && !p.full;
      ++round
    ) {
      if (!_settleAll(o, m, _walk(m, o, takerOwner, p), p)) break;
    }

    // The tax prices priority in the block; a take that fills nothing pays none.
    if (tax > 0 && p.filledLots > 0) {
      _chargeCash(o.takerAccountId, tax, o.managerData);
      p.fee += tax;
    }
    if (p.fee > o.maxFee) revert OnchainBook.OB_FeeTooHigh();
    filled = p.filledLots * m.lotSize;
    if (filled < o.minFill) revert OnchainBook.OB_BelowMinFill();
    if (p.filledLots > 0) avgPrice = p.notionalTicks * m.tickSize / p.filledLots;
    emit OnchainBook.TakeExecuted(o.marketId, o.takerAccountId, o.isBuy, filled, avgPrice, p.fee);
  }

  function _quote(OnchainBook.TakeOrder memory o)
    internal
    view
    returns (uint filled, uint avgPrice, uint fee, uint makerCount)
  {
    OnchainBook.Market memory m = _open(o.marketId, o.deadline);
    address takerOwner;
    if (o.takerAccountId != 0) {
      takerOwner = subAccounts.ownerOf(o.takerAccountId);
      _checkTakerAllowance(o, m);
    }
    Pass memory p = _pass(o, m);
    p.used = new Touch[](4 * OnchainBookLib.MAX_ORDERS_TOUCHED);
    bool[] memory settled = new bool[](p.excluded.length);
    makerCount = _quoteRounds(o, m, takerOwner, p, settled);
    uint tax = _priorityTax();
    if (tax > 0 && p.filledLots > 0) p.fee += tax;
    if (p.fee > o.maxFee) revert OnchainBook.OB_FeeTooHigh();
    filled = p.filledLots * m.lotSize;
    if (filled < o.minFill) revert OnchainBook.OB_BelowMinFill();
    if (p.filledLots > 0) avgPrice = p.notionalTicks * m.tickSize / p.filledLots;
    fee = p.fee;
    for (uint i; i < settled.length; ++i) {
      if (settled[i]) ++makerCount;
    }
  }

  function _quoteRounds(
    OnchainBook.TakeOrder memory o,
    OnchainBook.Market memory m,
    address takerOwner,
    Pass memory p,
    bool[] memory settled
  ) internal view returns (uint resting) {
    for (
      uint round;
      round <= p.excluded.length + 2 * OnchainBookLib.MAX_RESTING_FAILURES && p.remainingLots > 0 && p.levelsLeft > 0
        && !p.full;
      ++round
    ) {
      (bool anyFailed, uint n) = _simulateSettleAll(o, m, _walk(m, o, takerOwner, p), p, settled);
      resting += n;
      if (!anyFailed) break;
    }
  }

  function _open(uint marketId, uint64 deadline) internal view returns (OnchainBook.Market memory m) {
    m = _market(marketId);
    if (!m.enabled) revert OnchainBook.OB_MarketDisabled();
    if (block.timestamp > deadline) revert OnchainBook.OB_Expired();
    if (block.timestamp >= m.lastTradeTime) revert OnchainBook.OB_TradingClosed();
  }

  function _checkTakerAllowance(OnchainBook.TakeOrder memory o, OnchainBook.Market memory m) internal view {
    if (!_allowanceCovers(o.takerAccountId, m.future, m.subId, o.isBuy, o.amount)) {
      revert OnchainBook.OB_TakerAllowanceTooLow();
    }
    if (o.maxFee > 0 && !_allowanceCovers(o.takerAccountId, cash, 0, false, o.maxFee)) {
      revert OnchainBook.OB_TakerAllowanceTooLow();
    }
  }

  function _pass(OnchainBook.TakeOrder memory o, OnchainBook.Market memory m) internal view returns (Pass memory p) {
    uint n = s._makers[o.marketId].length;
    p.remainingLots = o.amount / m.lotSize;
    p.levelsLeft = o.maxLevels;
    p.excluded = new bool[](n);
    p.pendingLots = new uint[](n);
    p.cps = new Cp[](OnchainBookLib.MAX_RESTING_COUNTERPARTIES);
    p.touches = new Touch[](OnchainBookLib.MAX_ORDERS_TOUCHED);
    p.drops = new uint[](OnchainBookLib.MAX_ORDERS_TOUCHED);
    p.dropWhy = new uint8[](OnchainBookLib.MAX_ORDERS_TOUCHED);
    p.bad = new uint[](OnchainBookLib.MAX_RESTING_FAILURES);
    p.skipped = new uint[](OnchainBookLib.MAX_RESTING_FAILURES);
  }

  /// @dev `_settleAll` without settling, for `quote`: the allowance check and its exclusion as there; every other
  ///      counterparty succeeds. Keep the two in step (test: quote equals take).
  function _simulateSettleAll(
    OnchainBook.TakeOrder memory o,
    OnchainBook.Market memory m,
    MakerState[] memory makers,
    Pass memory p,
    bool[] memory settled
  ) internal view returns (bool anyFailed, uint resting) {
    for (uint i; i < makers.length; ++i) {
      MakerState memory mk = makers[i];
      if (mk.filledLots == 0) continue;
      if (!_allowanceCovers(mk.accountId, m.future, m.subId, !o.isBuy, mk.filledLots * m.lotSize)) {
        p.remainingLots += mk.filledLots;
        p.excluded[i] = true;
        anyFailed = true;
        continue;
      }
      _addFilled(m, p, mk.filledLots, mk.notionalTicks);
      p.pendingLots[i] += mk.filledLots;
      settled[i] = true;
    }
    for (uint c; c < p.cpN; ++c) {
      Cp memory cp = p.cps[c];
      if (!_allowanceCovers(cp.accountId, m.future, m.subId, !o.isBuy, cp.lots * m.lotSize)) {
        p.remainingLots += cp.lots;
        _addBad(p, cp.accountId);
        anyFailed = true;
        continue;
      }
      _addFilled(m, p, cp.lots, cp.notionalTicks);
      ++resting;
      for (uint t; t < p.touchN; ++t) {
        if (p.touches[t].cp != c) continue;
        if (p.usedN == p.used.length) {
          p.full = true;
          break;
        }
        p.used[p.usedN++] = p.touches[t];
      }
    }
  }

  function _addFilled(OnchainBook.Market memory m, Pass memory p, uint lots, uint notionalTicks)
    internal
    view
    returns (uint fee)
  {
    fee = _cpFee(m, lots, notionalTicks);
    p.filledLots += lots;
    p.notionalTicks += notionalTicks;
    p.fee += fee;
  }

  /**
   * @dev Settle the round's counterparties. One whose allowance no longer covers its fill fails on chain, whoever
   *      takes: a spline is switched off, a resting account's orders are purged. The rest settle in one batch; if
   *      it reverts, one batch each, and a counterparty whose batch reverts is only left out of this take (a margin
   *      revert carries no account id, and the taker sits in every batch). Every failure's lots go back to the take.
   *      Returns whether any counterparty failed.
   */
  function _settleAll(
    OnchainBook.TakeOrder memory o,
    OnchainBook.Market memory m,
    MakerState[] memory makers,
    Pass memory p
  ) internal returns (bool anyFailed) {
    uint n;
    for (uint i; i < makers.length; ++i) {
      MakerState memory mk = makers[i];
      if (mk.filledLots == 0) continue;
      if (_allowanceCovers(mk.accountId, m.future, m.subId, !o.isBuy, mk.filledLots * m.lotSize)) {
        ++n;
        continue;
      }
      s.deactivate(o.marketId, mk.accountId, OnchainBook.DeactivationReason.AllowanceTooLow);
      p.remainingLots += mk.filledLots;
      mk.filledLots = 0;
      p.excluded[i] = true;
      anyFailed = true;
    }
    for (uint c; c < p.cpN; ++c) {
      Cp memory cp = p.cps[c];
      if (_allowanceCovers(cp.accountId, m.future, m.subId, !o.isBuy, cp.lots * m.lotSize)) {
        ++n;
        continue;
      }
      _addBad(p, cp.accountId);
      p.remainingLots += cp.lots;
      cp.lots = 0;
      anyFailed = true;
    }

    // One batch for the whole round saves the taker's margin check per further counterparty (~150k, scope "Gas").
    if (n > 1) {
      if (gasleft() < s.gasFloor) revert OnchainBook.OB_GasFloor();
      (bool ok,) = _submit(_batch(o, m, makers, p, n), o.managerData);
      if (ok) {
        for (uint i; i < makers.length; ++i) {
          if (makers[i].filledLots > 0) makers[i].ok = true;
        }
        for (uint c; c < p.cpN; ++c) {
          if (p.cps[c].lots > 0) p.cps[c].ok = true;
        }
        n = 0;
      }
    }
    if (n > 0) {
      for (uint i; i < makers.length; ++i) {
        MakerState memory mk = makers[i];
        if (mk.filledLots == 0) continue;
        mk.ok = _settleOne(o, m, mk.accountId, mk.filledLots, mk.notionalTicks);
        if (mk.ok) continue;
        p.remainingLots += mk.filledLots;
        p.excluded[i] = true;
        anyFailed = true;
      }
      for (uint c; c < p.cpN; ++c) {
        Cp memory cp = p.cps[c];
        if (cp.lots == 0) continue;
        cp.ok = _settleOne(o, m, cp.accountId, cp.lots, cp.notionalTicks);
        if (cp.ok) continue;
        p.remainingLots += cp.lots;
        _skip(p, cp.accountId);
        anyFailed = true;
      }
    }

    for (uint i; i < makers.length; ++i) {
      MakerState memory mk = makers[i];
      if (!mk.ok) continue;
      OnchainBook.Cursor storage cur = s.cursors[o.marketId][mk.accountId][!o.isBuy];
      uint consumed = OnchainBookLib.consumedNow(cur, s._splines[o.marketId][mk.accountId].refillLotsPerSecond);
      cur.consumedLots = (consumed + mk.filledLots).toUint64();
      cur.at = uint40(block.timestamp);
      _credit(o, m, p, mk.accountId, mk.filledLots, mk.notionalTicks);
    }
    FifoBookLib.Book storage b = s._fifo[o.marketId];
    for (uint c; c < p.cpN; ++c) {
      Cp memory cp = p.cps[c];
      if (!cp.ok) continue;
      for (uint t; t < p.touchN; ++t) {
        Touch memory tc = p.touches[t];
        if (tc.cp != c) continue;
        emit OnchainBook.OrderFilled(
          o.marketId, tc.id, cp.accountId, tc.lots * m.lotSize, uint(b.orders[tc.id].tick) * m.tickSize
        );
        b.reduce(tc.id, tc.lots);
      }
      _credit(o, m, p, cp.accountId, cp.lots, cp.notionalTicks);
    }

    // Removals the walk found: expired orders, CancelResting, reduce-only with nothing to reduce, and accounts whose
    // orders cannot fill.
    for (uint d; d < p.dropN; ++d) {
      uint32 id = uint32(p.drops[d]);
      FifoBookLib.Order storage r = b.orders[id];
      if (r.lots == 0) continue;
      emit OnchainBook.OrderRemoved(o.marketId, id, r.accountId, OnchainBook.OrderRemoval(p.dropWhy[d]));
      b.remove(id);
    }
    p.dropN = 0;
    for (; p.badDone < p.badN; ++p.badDone) {
      s.purge(o.marketId, p.bad[p.badDone], OnchainBook.OrderRemoval.Purged);
    }
  }

  function _credit(
    OnchainBook.TakeOrder memory o,
    OnchainBook.Market memory m,
    Pass memory p,
    uint accountId,
    uint lots,
    uint notionalTicks
  ) internal {
    uint fee = _addFilled(m, p, lots, notionalTicks);
    emit OnchainBook.Fill(
      o.marketId, o.takerAccountId, accountId, o.isBuy, lots * m.lotSize, notionalTicks * m.tickSize / lots, fee
    );
  }

  /// @dev Plans the take in memory: no state is written, so a counterparty skipped later changes nothing stored.
  function _walk(OnchainBook.Market memory m, OnchainBook.TakeOrder memory o, address takerOwner, Pass memory p)
    internal
    view
    returns (MakerState[] memory makers)
  {
    uint[] storage list = s._makers[o.marketId];
    makers = new MakerState[](list.length);
    p.cpN = 0;
    p.touchN = 0;
    p.visits = 0;

    // Pegged splines need fresh reports (takeMaxAge); self-priced ones do not, but every fill stays inside the index
    // band, so an index that cannot be read (its reports over its own max age) stops all quoting: fail closed (C3).
    (bool live, int indexTicks) = s.peg(m, o.marketId);
    if (!live) return makers;
    uint index;
    try m.future.indexFeed().getSpot() returns (uint spot, uint) {
      index = spot;
    } catch {
      return makers;
    }
    uint band = m.future.markIndexBand(m.expiry);

    for (uint i; i < list.length; ++i) {
      if (p.excluded[i]) {
        makers[i].done = true;
        continue;
      }
      makers[i] = _loadMaker(m, o.marketId, list[i], !o.isBuy, indexTicks, p.pendingLots[i]);
    }

    // A buy walks the resting asks up from the lowest, a sell the resting bids down from the highest.
    Walk memory w = Walk({index: index, band: band, rest: false, restTick: 0});
    if (s._fifo[o.marketId].live > 0) {
      (w.rest, w.restTick) = s._fifo[o.marketId].next(!o.isBuy, o.isBuy ? 0 : FifoBookLib.MAX_TICK);
    }
    _walkLevels(m, o, takerOwner, p, makers, w);
  }

  /// @dev The merged walk over the loaded splines and the resting levels.
  ///      A level counts against maxLevels when it fills or is cancelled by DecrementTake. A level dropped for being
  ///      short of the band's near edge does not: it costs the taker nothing, and counting it would let a maker's
  ///      unfillable levels use up a small maxLevels. Spline drops are bounded by MAX_REGIONS per maker, resting ones
  ///      by the orders a round may visit.
  function _walkLevels(
    OnchainBook.Market memory m,
    OnchainBook.TakeOrder memory o,
    address takerOwner,
    Pass memory p,
    MakerState[] memory makers,
    Walk memory w
  ) internal view {
    while (p.levelsLeft > 0 && p.remainingLots > 0 && !p.full) {
      (uint best, int priceTicks) = _best(makers, o.isBuy);
      // Price first; at an equal price the splines (scope decision 3, as Phoenix)
      bool resting =
        w.rest && (best == type(uint).max || (o.isBuy ? int(w.restTick) < priceTicks : int(w.restTick) > priceTicks));
      if (resting) priceTicks = int(w.restTick);
      else if (best == type(uint).max) break;
      uint price = uint(priceTicks) * m.tickSize;
      if (o.isBuy ? price > o.limitPrice : price < o.limitPrice) break;
      if (!OnchainBookLib.insideBand(price, w.index, w.band)) {
        // Past the far edge (an ask above the band, a bid below it) every later level is further out: stop. Short of
        // the near edge (an ask below the band, a bid above it) this level cannot fill, but a worse one may: drop it
        // for this take and go on, so one quote cannot close the side.
        if (o.isBuy ? price > w.index : price < w.index) break;
        if (resting) (w.rest, w.restTick) = _nextLevel(s._fifo[o.marketId], o.isBuy, w.restTick);
        else _advance(makers[best], makers[best].regionLotsLeft);
        continue;
      }

      if (resting) {
        if (_walkLevel(m, o, p, w.restTick)) --p.levelsLeft;
        (w.rest, w.restTick) = _nextLevel(s._fifo[o.marketId], o.isBuy, w.restTick);
        continue;
      }

      _fillSplineLevel(o, takerOwner, p, makers, priceTicks);
    }
  }

  /**
   * @dev One spline price level, shared pro-rata (V3-4, Phoenix's split at a spline price): every maker quoting the
   *      price gets floor(its lots x fill / the level's lots), and the lots left over go one each in registration
   *      order. The level counts once against maxLevels, however many makers share it.
   *
   *      A maker of the taker's owner at the price: Abort reverts; otherwise (DecrementTake, and CancelResting, which
   *      cancels only resting orders) its lots there are cancelled from the take, it is out for the whole take, the
   *      level counts, and the walk comes back to the price for the others.
   */
  function _fillSplineLevel(
    OnchainBook.TakeOrder memory o,
    address takerOwner,
    Pass memory p,
    MakerState[] memory makers,
    int priceTicks
  ) internal view {
    uint total;
    for (uint i; i < makers.length; ++i) {
      MakerState memory mk = makers[i];
      if (mk.done || _levelTicks(mk, o.isBuy) != priceTicks) continue;
      if (mk.owner == takerOwner) {
        if (o.selfTradeMode == OnchainBook.SelfTradeMode.Abort) revert OnchainBook.OB_SelfTrade();
        p.remainingLots -= mk.regionLotsLeft < p.remainingLots ? mk.regionLotsLeft : p.remainingLots;
        mk.done = true;
        p.excluded[i] = true;
        --p.levelsLeft;
        return;
      }
      total += mk.regionLotsLeft;
    }
    uint fill = total < p.remainingLots ? total : p.remainingLots;
    uint[] memory alloc = new uint[](makers.length);
    uint given;
    for (uint i; i < makers.length; ++i) {
      MakerState memory mk = makers[i];
      if (mk.done || _levelTicks(mk, o.isBuy) != priceTicks) continue;
      alloc[i] = mk.regionLotsLeft * fill / total;
      given += alloc[i];
    }
    // Each share was rounded down by less than a lot, so the leftover is under the makers' count: one pass gives it.
    // A share below a maker's lots (fill < total) can always take one more.
    for (uint i; i < makers.length && given < fill; ++i) {
      MakerState memory mk = makers[i];
      if (mk.done || _levelTicks(mk, o.isBuy) != priceTicks || alloc[i] == mk.regionLotsLeft) continue;
      ++alloc[i];
      ++given;
    }
    for (uint i; i < makers.length; ++i) {
      if (alloc[i] == 0) continue;
      MakerState memory mk = makers[i];
      mk.filledLots += alloc[i];
      mk.notionalTicks += alloc[i] * uint(priceTicks);
      _advance(mk, alloc[i]);
    }
    p.remainingLots -= fill;
    --p.levelsLeft;
  }

  /// @dev The next resting level after `tick`, worse for the taker.
  function _nextLevel(FifoBookLib.Book storage b, bool isBuy, uint tick) internal view returns (bool, uint) {
    if (isBuy) return tick >= FifoBookLib.MAX_TICK ? (false, 0) : b.next(false, tick + 1);
    return tick <= 1 ? (false, 0) : b.next(true, tick - 1);
  }

  /// @dev Plan one resting level, oldest order first. Returns whether it counts against maxLevels: something filled,
  ///      or DecrementTake cancelled size.
  function _walkLevel(OnchainBook.Market memory m, OnchainBook.TakeOrder memory o, Pass memory p, uint tick)
    internal
    view
    returns (bool counted)
  {
    FifoBookLib.Book storage b = s._fifo[o.marketId];
    uint32 id = (o.isBuy ? b.asks : b.bids).levels[tick].head;
    while (id != 0 && p.remainingLots > 0) {
      // Every order read counts, filled or passed over, so a level crowded with orders that cannot fill costs a bounded
      // amount: past the cap the round stops here.
      if (++p.visits > OnchainBookLib.MAX_ORDERS_VISITED) {
        p.full = true;
        return counted;
      }
      FifoBookLib.Order memory r = b.orders[id];
      uint32 here = id;
      id = r.next;
      uint acc = r.accountId;
      uint avail = r.lots - _used(p, here);
      if (avail == 0 || _has(p.drops, p.dropN, here) || _has(p.bad, p.badN, acc) || _has(p.skipped, p.skipN, acc)) {
        continue;
      }
      if (r.expiry != 0 && block.timestamp > r.expiry) {
        _drop(p, here, OnchainBook.OrderRemoval.Expired);
        continue;
      }

      uint c = _cpOf(p, acc);
      if (c == type(uint).max) {
        // Self-trade on a resting order is by account, not owner: the BookCustodian owns every app user's account,
        // so by owner every custodian take would cross every custodian order. (Splines keep v2's owner rule: a maker
        // account is never custodian-held.)
        if (acc == o.takerAccountId) {
          if (o.selfTradeMode == OnchainBook.SelfTradeMode.Abort) revert OnchainBook.OB_SelfTrade();
          if (o.selfTradeMode == OnchainBook.SelfTradeMode.CancelResting) {
            _drop(p, here, OnchainBook.OrderRemoval.SelfTrade);
          } else {
            // DecrementTake: the crossing size is cancelled from the take; the order stays, and its account is out
            // for the whole take, as a crossing spline's maker is, so a re-planned round cannot cancel it again
            p.remainingLots -= avail < p.remainingLots ? avail : p.remainingLots;
            counted = true;
            _skip(p, acc);
          }
          continue;
        }
        // Facts on chain, whoever takes: the account changed hands since it posted, or is in an auction
        if (subAccounts.ownerOf(acc) != b.accounts[acc].owner || m.engine.liquidation().isAuctionLive(acc)) {
          _addBad(p, acc);
          continue;
        }
      }

      uint lots = avail < p.remainingLots ? avail : p.remainingLots;
      if (r.flags & FifoBookLib.FLAG_REDUCE_ONLY != 0) {
        uint room = _reducible(m, acc, r.flags & FifoBookLib.FLAG_BID != 0);
        uint planned = c == type(uint).max ? 0 : p.cps[c].lots;
        room = room > planned ? room - planned : 0;
        if (room == 0) {
          _drop(p, here, OnchainBook.OrderRemoval.NothingToReduce);
          continue;
        }
        if (lots > room) lots = room;
      }
      if (c == type(uint).max) {
        // A new counterparty: past the cap, stop here rather than fill a later order before this one
        if (p.cpN == OnchainBookLib.MAX_RESTING_COUNTERPARTIES) {
          p.full = true;
          return counted;
        }
        c = p.cpN++;
        p.cps[c] = Cp(acc, 0, 0, false);
      }
      if (p.touchN == OnchainBookLib.MAX_ORDERS_TOUCHED) {
        p.full = true;
        return counted;
      }
      p.touches[p.touchN++] = Touch(here, lots, c);
      p.cps[c].lots += lots;
      p.cps[c].notionalTicks += lots * tick;
      p.remainingLots -= lots;
      counted = true;
    }
  }

  function _used(Pass memory p, uint32 id) internal pure returns (uint lots) {
    for (uint i; i < p.usedN; ++i) {
      if (p.used[i].id == id) lots += p.used[i].lots;
    }
  }

  function _has(uint[] memory list, uint n, uint x) internal pure returns (bool) {
    for (uint i; i < n; ++i) {
      if (list[i] == x) return true;
    }
    return false;
  }

  function _cpOf(Pass memory p, uint accountId) internal pure returns (uint) {
    for (uint c; c < p.cpN; ++c) {
      if (p.cps[c].accountId == accountId) return c;
    }
    return type(uint).max;
  }

  function _drop(Pass memory p, uint32 id, OnchainBook.OrderRemoval why) internal pure {
    if (p.dropN == OnchainBookLib.MAX_ORDERS_TOUCHED) {
      p.full = true;
      return;
    }
    p.drops[p.dropN] = id;
    p.dropWhy[p.dropN++] = uint8(why);
  }

  function _skip(Pass memory p, uint accountId) internal pure {
    if (p.skipN == OnchainBookLib.MAX_RESTING_FAILURES) p.full = true;
    else p.skipped[p.skipN++] = accountId;
  }

  function _addBad(Pass memory p, uint accountId) internal pure {
    if (p.badN == OnchainBookLib.MAX_RESTING_FAILURES) p.full = true;
    else p.bad[p.badN++] = accountId;
  }

  /// @dev Whether a spline quotes now: active, inside its ttl, and either self-priced (ttl capped by the market's
  ///      `maxSelfPricedTtl`; lowering the cap, to 0: off, applies to quotes already posted) or pegged on fresh reports.
  function _quoting(uint marketId, OnchainBook.Spline memory sp, int indexTicks) internal view returns (bool) {
    if (!sp.active) return false;
    uint ttl = sp.ttl;
    if (sp.selfPriced) {
      uint cap = s.maxSelfPricedTtl[marketId];
      if (cap < ttl) ttl = cap;
    } else if (indexTicks == OnchainBookLib.NO_PEG) {
      return false;
    }
    return block.timestamp <= uint(sp.updatedAt) + ttl;
  }

  function _loadMaker(
    OnchainBook.Market memory m,
    uint marketId,
    uint accountId,
    bool isBid,
    int indexTicks,
    uint pending
  ) internal view returns (MakerState memory mk) {
    mk.accountId = accountId;
    mk.done = true;
    OnchainBook.Spline memory sp = s._splines[marketId][accountId];
    if (!_quoting(marketId, sp, indexTicks)) return mk;

    mk.owner = subAccounts.ownerOf(accountId);
    if (mk.owner != sp.owner) return mk;
    if (m.engine.liquidation().isAuctionLive(accountId)) return mk;

    // Skew from the position at the start of the take, clamped, not recomputed between levels (B7).
    int posLots = subAccounts.getBalance(accountId, m.future, m.subId) / int(m.lotSize);
    // Lots this call has already settled but storage does not show (quote's re-plan): a bid buys, an ask sells.
    posLots += isBid ? int(pending) : -int(pending);
    int skew = posLots * int(uint(sp.skewTicksPerLot));
    int maxSkew = int(uint(sp.maxSkewTicks));
    if (skew > maxSkew) skew = maxSkew;
    if (skew < -maxSkew) skew = -maxSkew;
    mk.midTicks = (sp.selfPriced ? int(0) : indexTicks) + sp.offsetTicks - skew;
    mk.halfSpreadTicks = sp.halfSpreadTicks;
    mk.curveId = isBid ? sp.bidCurve : sp.askCurve;

    OnchainBook.Region[] storage curve = s._curves[mk.owner][mk.curveId];
    uint consumed = OnchainBookLib.consumedNow(s.cursors[marketId][accountId][isBid], sp.refillLotsPerSecond) + pending;
    for (uint r; r < curve.length; ++r) {
      uint lots = curve[r].lots;
      if (consumed >= lots) {
        consumed -= lots;
        continue;
      }
      if (mk.region == 0 && mk.regionLotsLeft == 0) {
        mk.region = uint8(r);
        mk.regionLotsLeft = lots - consumed;
        mk.done = false;
      }
      mk.curveLotsLeft += lots - consumed;
      consumed = 0;
    }
    _limit(mk, s.limits[marketId][accountId], isBid, posLots);
  }

  /// @dev Long and short limits (V3-3, Phoenix's max_position_size): a bid may buy up to maxLong less the position,
  ///      an ask sell up to maxShort plus it, from the position at the start of the take (with quote's pending lots).
  ///      0/0 is reduce-only; unset, no limit.
  function _limit(MakerState memory mk, OnchainBook.Limits memory lim, bool isBid, int posLots) internal pure {
    if (!lim.set) return;
    int room = isBid ? int(uint(lim.maxLongLots)) - posLots : int(uint(lim.maxShortLots)) + posLots;
    uint cap = room > 0 ? uint(room) : 0;
    if (mk.curveLotsLeft > cap) mk.curveLotsLeft = cap;
    if (mk.regionLotsLeft > cap) mk.regionLotsLeft = cap;
    if (cap == 0) mk.done = true;
  }

  /// @dev The maker with the best current level (a tie goes to registration order; `_fillSplineLevel` then shares the
  ///      level among every maker at that price). Levels at a non-positive price are not quoted.
  function _best(MakerState[] memory makers, bool isBuy) internal view returns (uint best, int bestTicks) {
    best = type(uint).max;
    for (uint i; i < makers.length; ++i) {
      if (makers[i].done) continue;
      int p = _levelTicks(makers[i], isBuy);
      if (p <= 0) continue;
      if (best == type(uint).max || (isBuy ? p < bestTicks : p > bestTicks)) {
        best = i;
        bestTicks = p;
      }
    }
  }

  function _levelTicks(MakerState memory mk, bool isBuy) internal view returns (int) {
    uint32 off = s._curves[mk.owner][mk.curveId][mk.region].offsetTicks;
    int away = int(uint(mk.halfSpreadTicks)) + int(uint(off));
    return isBuy ? mk.midTicks + away : mk.midTicks - away;
  }

  function _advance(MakerState memory mk, uint lots) internal view {
    mk.regionLotsLeft -= lots;
    mk.curveLotsLeft -= lots;
    if (mk.regionLotsLeft > 0) return;
    if (mk.curveLotsLeft == 0) {
      mk.done = true;
      return;
    }
    mk.region += 1;
    // never past the curve's lots left, which a position limit may have cut (V3-3)
    uint next = s._curves[mk.owner][mk.curveId][mk.region].lots;
    mk.regionLotsLeft = next < mk.curveLotsLeft ? next : mk.curveLotsLeft;
  }

  /// @dev The position leg of one counterparty's fills: the future, with its average price in `assetData`, as
  ///      `TradeModule` builds a dated-future transfer (B5).
  function _leg(
    OnchainBook.TakeOrder memory o,
    OnchainBook.Market memory m,
    uint accountId,
    uint lots,
    uint notionalTicks
  ) internal pure returns (ISubAccounts.AssetTransfer memory) {
    return ISubAccounts.AssetTransfer({
      fromAcc: o.isBuy ? accountId : o.takerAccountId,
      toAcc: o.isBuy ? o.takerAccountId : accountId,
      asset: m.future,
      subId: m.subId,
      amount: (lots * m.lotSize).toInt256(),
      assetData: bytes32(notionalTicks * m.tickSize / lots)
    });
  }

  function _feeLeg(uint takerAccountId, uint fee) internal view returns (ISubAccounts.AssetTransfer memory) {
    return ISubAccounts.AssetTransfer({
      fromAcc: takerAccountId,
      toAcc: s.feeRecipient,
      asset: cash,
      subId: 0,
      amount: fee.toInt256(),
      assetData: bytes32(0)
    });
  }

  /// @dev Every counterparty with lots, then one fee leg for the sum of their fees.
  function _batch(
    OnchainBook.TakeOrder memory o,
    OnchainBook.Market memory m,
    MakerState[] memory makers,
    Pass memory p,
    uint n
  ) internal view returns (ISubAccounts.AssetTransfer[] memory batch) {
    batch = new ISubAccounts.AssetTransfer[](n + 1);
    uint k;
    uint fee;
    for (uint i; i < makers.length; ++i) {
      MakerState memory mk = makers[i];
      if (mk.filledLots == 0) continue;
      batch[k++] = _leg(o, m, mk.accountId, mk.filledLots, mk.notionalTicks);
      fee += _cpFee(m, mk.filledLots, mk.notionalTicks);
    }
    for (uint c; c < p.cpN; ++c) {
      Cp memory cp = p.cps[c];
      if (cp.lots == 0) continue;
      batch[k++] = _leg(o, m, cp.accountId, cp.lots, cp.notionalTicks);
      fee += _cpFee(m, cp.lots, cp.notionalTicks);
    }
    if (fee > 0) batch[k++] = _feeLeg(o.takerAccountId, fee);
    assembly {
      mstore(batch, k)
    }
  }

  /// @dev One counterparty's fills and the taker fee on them, in one batch. Emits MakerSkipped on a revert, which
  ///      changes nothing stored.
  function _settleOne(
    OnchainBook.TakeOrder memory o,
    OnchainBook.Market memory m,
    uint accountId,
    uint lots,
    uint notionalTicks
  ) internal returns (bool ok) {
    uint fee = _cpFee(m, lots, notionalTicks);
    ISubAccounts.AssetTransfer[] memory batch = new ISubAccounts.AssetTransfer[](fee > 0 ? 2 : 1);
    batch[0] = _leg(o, m, accountId, lots, notionalTicks);
    if (fee > 0) batch[1] = _feeLeg(o.takerAccountId, fee);
    if (gasleft() < s.gasFloor) revert OnchainBook.OB_GasFloor();
    bytes memory reason;
    (ok, reason) = _submit(batch, o.managerData);
    if (!ok) emit OnchainBook.MakerSkipped(o.marketId, accountId, reason);
  }

  /// @dev Submit a batch; false on a revert. Out of gas is not a real revert. In this frame it leaves about 1/64 of
  ///      the gas; below it (the manager hook, the viewer, a managerData receiver) it surfaces as a revert with no
  ///      data, after the batch took nearly all it was given. The taker chose the gas and can make the batch heavy
  ///      through its own account or managerData, so skipping here would let it pick which counterparties fill (B5a):
  ///      the take reverts. An empty revert that did not use the gas up (a feed with no code, a return too short to
  ///      decode, in one counterparty's margin check) is that counterparty's failure: skipped, as any other, so it
  ///      cannot freeze the side.
  function _submit(ISubAccounts.AssetTransfer[] memory batch, bytes memory managerData)
    internal
    returns (bool, bytes memory)
  {
    uint gasBefore = gasleft();
    try subAccounts.submitTransfers(batch, managerData) {
      return (true, "");
    } catch (bytes memory reason) {
      uint used = gasBefore - gasleft();
      if (gasleft() <= gasBefore / 63 || (reason.length == 0 && used >= gasBefore * 9 / 10)) {
        revert OnchainBook.OB_BatchOutOfGas();
      }
      return (false, reason);
    }
  }

  function _chargeCash(uint accountId, uint amount, bytes memory managerData) internal {
    subAccounts.submitTransfer(_feeLeg(accountId, amount), managerData);
  }

  /// @dev Taker fee on one counterparty's fills, at their average price.
  function _cpFee(OnchainBook.Market memory m, uint lots, uint notionalTicks) internal view returns (uint) {
    return OnchainBookLib.fee(m, lots * m.lotSize, notionalTicks * m.tickSize / lots);
  }

  /// @dev Whether any of `t` would fill now: the take's own walk, with the taker's own quotes passed over.
  function _crosses(OnchainBook.Market memory m, OnchainBook.TakeOrder memory t, address owner_)
    internal
    view
    returns (bool)
  {
    t.selfTradeMode = OnchainBook.SelfTradeMode.DecrementTake;
    Pass memory p = _pass(t, m);
    MakerState[] memory makers = _walk(m, t, owner_, p);
    if (p.touchN > 0) return true;
    for (uint i; i < makers.length; ++i) {
      if (makers[i].filledLots > 0) return true;
    }
    return false;
  }

  /////////////
  // Helpers //
  /////////////

  function _market(uint marketId) internal view returns (OnchainBook.Market storage) {
    return s.market(marketId);
  }

  function _authorize(uint accountId) internal view returns (address) {
    return OnchainBookLib.authorize(subAccounts, accountId);
  }

  function _allowanceCovers(uint accountId, IAsset asset, uint subId, bool positive, uint amount)
    internal
    view
    returns (bool)
  {
    return OnchainBookLib.allowanceCovers(subAccounts, accountId, asset, subId, positive, amount);
  }

  function _reducible(OnchainBook.Market memory m, uint accountId, bool buys) internal view returns (uint) {
    return s.reducible(subAccounts, m, accountId, buys);
  }

  function _priorityTax() internal view returns (uint) {
    uint rate = s.priorityTaxRate;
    if (rate == 0 || tx.gasprice <= block.basefee) return 0;
    return (tx.gasprice - block.basefee) * rate;
  }
}
