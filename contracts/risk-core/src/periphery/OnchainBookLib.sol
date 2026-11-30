// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "openzeppelin/utils/math/Math.sol";

import {FifoBookLib} from "./FifoBookLib.sol";
import {OnchainBook, IIndexFeedAdapter, IOnchainBookEngineParams} from "./OnchainBook.sol";
import {ISubAccounts} from "../interfaces/ISubAccounts.sol";
import {IAllowances} from "../interfaces/IAllowances.sol";
import {IAsset} from "../interfaces/IAsset.sol";

/**
 * @title OnchainBookLib
 * @notice The helpers both of the book's contracts use (OnchainBook and OnchainBookTaker), on the book's `State`.
 *         Internal: compiled into each, one source.
 */
library OnchainBookLib {
  using FifoBookLib for FifoBookLib.Book;

  /// @dev `peg`'s answer when the reports are too old for pegged splines: they do not quote, self-priced ones may
  int internal constant NO_PEG = type(int).min;
  /// @dev Distinct resting-order accounts settled in one take (scope: with at most 8 spline makers, 16 counterparties,
  ///      ~7M gas settled)
  uint internal constant MAX_RESTING_COUNTERPARTIES = 8;
  /// @dev Resting orders filled, and resting orders dropped (expired, self-trade, nothing to reduce), in one round
  uint internal constant MAX_ORDERS_TOUCHED = 64;
  /// @dev Resting-order accounts one take may leave out (a reverted settlement) or purge (a failure on chain)
  uint internal constant MAX_RESTING_FAILURES = 16;
  /// @dev Resting orders read in one round, filled or passed over
  uint internal constant MAX_ORDERS_VISITED = 256;

  function purge(OnchainBook.State storage s, uint marketId, uint accountId, OnchainBook.OrderRemoval why) internal {
    FifoBookLib.Account storage a = s._fifo[marketId].accounts[accountId];
    uint32[] memory bids = a.bids;
    uint32[] memory asks = a.asks;
    for (uint i; i < bids.length; ++i) {
      emit OnchainBook.OrderRemoved(marketId, bids[i], accountId, why);
    }
    for (uint i; i < asks.length; ++i) {
      emit OnchainBook.OrderRemoved(marketId, asks[i], accountId, why);
    }
    if (bids.length + asks.length > 0) s._fifo[marketId].removeAll(accountId);
  }

  /**
   * @dev Whether the account's initial margin covers its resting orders as if every one filled: the engine's futures
   *      requirement on their notional, plus twice the index band for the fill price against the mark (a fill is
   *      inside the band, the mark near the index). Reduce-only orders only cut the position, so only the band part.
   *      Gross, never netted against the position: conservative.
   */
  function ordersCovered(OnchainBook.State storage s, OnchainBook.Market memory m, uint marketId, uint accountId)
    internal
    view
    returns (bool)
  {
    FifoBookLib.Account storage a = s._fifo[marketId].accounts[accountId];
    uint n = a.notionalTicks;
    uint r = a.reduceNotionalTicks;
    if (n == 0 && r == 0) return true;
    IOnchainBookEngineParams e = IOnchainBookEngineParams(address(m.engine));
    (, uint imReq) = e.futureMarginRequirements(e.assetDetails(address(m.future)).marketId);
    uint band2 = 2 * m.future.markIndexBand(m.expiry);
    uint unit = m.tickSize * m.future.contractSize();
    uint req = Math.mulDiv(n * m.lotSize, unit, 1e36) * (imReq + band2) / 1e18 + Math.mulDiv(r * m.lotSize, unit, 1e36)
      * band2 / 1e18;
    int margin = m.engine.getMargin(accountId, true);
    return margin >= 0 && uint(margin) >= req;
  }

  function hasOrders(OnchainBook.State storage s, uint marketId, uint accountId) internal view returns (bool) {
    FifoBookLib.Account storage a = s._fifo[marketId].accounts[accountId];
    return a.bids.length + a.asks.length > 0;
  }

  function deactivate(OnchainBook.State storage s, uint marketId, uint accountId, OnchainBook.DeactivationReason reason)
    internal
  {
    s._splines[marketId][accountId].active = false;
    emit OnchainBook.MakerDeactivated(marketId, accountId, reason);
  }

  /// @dev The index in ticks, and whether both streams' stored reports are within `takeMaxAge` (B6a).
  /// @dev `indexTicks` is NO_PEG when the reports are too old for pegged splines; `live` is false once the future's
  ///      index has been rotated away from this market's adapter, which stops every spline, self-priced included.
  function peg(OnchainBook.State storage s, OnchainBook.Market memory m, uint marketId)
    internal
    view
    returns (bool live, int indexTicks)
  {
    // No adapter: no reports to peg to, so pegged splines never quote. The market is live while the future reads the
    // index feed it read at listing; once that is rotated, the band check prices another index: quote nothing.
    if (address(m.adapter) == address(0)) return (address(m.future.indexFeed()) == s.indexFeedOf[marketId], NO_PEG);
    // The future's index can be rotated (FutureAsset.proposeIndexFeed, timelocked). Once it reads another adapter,
    // this market is not the one the band check prices: quote nothing (a market on the new adapter replaces it).
    if (IIndexFeedAdapter(address(m.future.indexFeed())).adapter() != address(m.adapter)) return (false, 0);
    live = true;
    indexTicks = NO_PEG;
    (uint base, uint64 baseAt) = m.adapter.latest(m.adapter.baseFeedId());
    (uint quote, uint64 quoteAt) = m.adapter.latest(m.adapter.quoteFeedId());
    if (baseAt == 0 || quoteAt == 0 || quote == 0) return (true, NO_PEG);
    uint oldest = baseAt < quoteAt ? baseAt : quoteAt;
    if (block.timestamp > oldest && block.timestamp - oldest > m.takeMaxAge) return (true, NO_PEG);
    indexTicks = int(base * 1e18 / quote / m.tickSize);
  }

  /// @dev The future's own fill check (FutureAsset._checkInsideIndexBand), so the walk stops where the chain would
  ///      refuse.
  function insideBand(uint price, uint index, uint band) internal pure returns (bool) {
    if (band == 0) return true;
    uint diff = price > index ? price - index : index - price;
    return diff * 1e18 <= index * band;
  }

  function consumedNow(OnchainBook.Cursor memory c, uint refillPerSecond) internal view returns (uint) {
    uint refilled = (block.timestamp - c.at) * refillPerSecond;
    return c.consumedLots > refilled ? c.consumedLots - refilled : 0;
  }

  /// @dev Taker fee on a fill's notional, rounded up: amount x contract size x price x rate.
  function fee(OnchainBook.Market memory m, uint amount, uint price) internal view returns (uint) {
    if (m.takerFeeRate == 0) return 0;
    uint notional = amount * m.future.contractSize() / 1e18 * price / 1e18;
    return (notional * m.takerFeeRate + 1e18 - 1) / 1e18;
  }

  /// @dev Whether this contract may move `amount` of `asset` in the given direction on `accountId`: as owner or
  ///      operator, or from subId plus asset allowances, as SubAccounts spends them.
  function allowanceCovers(
    ISubAccounts subAccounts,
    uint accountId,
    IAsset asset,
    uint subId,
    bool positive,
    uint amount
  ) internal view returns (bool) {
    address owner_ = subAccounts.ownerOf(accountId);
    if (subAccounts.isApprovedForAll(owner_, address(this)) || subAccounts.getApproved(accountId) == address(this)) {
      return true;
    }
    IAllowances a = IAllowances(address(subAccounts));
    uint subIdAllowance = positive
      ? a.positiveSubIdAllowance(accountId, owner_, asset, subId, address(this))
      : a.negativeSubIdAllowance(accountId, owner_, asset, subId, address(this));
    uint assetAllowance = positive
      ? a.positiveAssetAllowance(accountId, owner_, asset, address(this))
      : a.negativeAssetAllowance(accountId, owner_, asset, address(this));
    if (subIdAllowance >= amount) return true;
    // SubAccounts adds the two with checked arithmetic (Allowances._spendAbsAllowance): a sum that overflows reverts
    // there, so it covers nothing here.
    return assetAllowance <= type(uint).max - subIdAllowance && subIdAllowance + assetAllowance >= amount;
  }

  /// @dev The caller must own the account or be approved for it; returns the owner.
  function authorize(ISubAccounts subAccounts, uint accountId) internal view returns (address owner_) {
    owner_ = subAccounts.ownerOf(accountId);
    if (
      msg.sender != owner_ && !subAccounts.isApprovedForAll(owner_, msg.sender)
        && subAccounts.getApproved(accountId) != msg.sender
    ) revert OnchainBook.OB_NotAuthorized();
  }

  /// @dev Lots of the account's position a fill in this direction would reduce: a bid buys back a short.
  function reducible(
    OnchainBook.State storage,
    ISubAccounts subAccounts,
    OnchainBook.Market memory m,
    uint accountId,
    bool buys
  ) internal view returns (uint) {
    int pos = subAccounts.getBalance(accountId, m.future, m.subId) / int(m.lotSize);
    if (buys) return pos < 0 ? uint(-pos) : 0;
    return pos > 0 ? uint(pos) : 0;
  }

  function market(OnchainBook.State storage s, uint marketId) internal view returns (OnchainBook.Market storage m) {
    m = s.markets[marketId];
    if (address(m.future) == address(0)) revert OnchainBook.OB_InvalidMarket();
  }
}
