// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "openzeppelin/utils/math/SafeCast.sol";

import {FifoBookLib} from "./FifoBookLib.sol";
import {OnchainBook} from "./OnchainBook.sol";
import {OnchainBookLib} from "./OnchainBookLib.sol";
import {OnchainBookEngineLayout} from "./OnchainBookEngineLayout.sol";
import {OnchainBookTaker} from "./OnchainBookTaker.sol";
import {ISubAccounts} from "../interfaces/ISubAccounts.sol";
import {IAsset} from "../interfaces/IAsset.sol";

/**
 * @title OnchainBookOrders
 * @notice The OnchainBook's resting-order management: posting what a take left to rest, cancel, change, pokeOrders and
 *         BookCustodian's `onAct`. Run by DELEGATECALL from the book, in its storage, under its reentrancy guard (the
 *         book, its taker engine and this together exceed EIP-170). Refuses a direct call. Docs are on the book's
 *         functions of the same name.
 *
 * @dev Storage: OnchainBookEngineLayout, then `OnchainBook.State`, and nothing else (scripts/check-book-layout.sh).
 */
contract OnchainBookOrders is OnchainBookEngineLayout {
  using SafeCast for uint;
  using FifoBookLib for FifoBookLib.Book;
  using OnchainBookLib for OnchainBook.State;

  ISubAccounts public immutable subAccounts;
  IAsset public immutable cash;
  /// @notice The taker engine `onAct`'s Place takes through, as the book does
  OnchainBookTaker public immutable taker;
  address private immutable self;

  OnchainBook.State internal s;

  constructor(ISubAccounts subAccounts_, IAsset cash_, OnchainBookTaker taker_) {
    subAccounts = subAccounts_;
    cash = cash_;
    taker = taker_;
    self = address(this);
  }

  /// @dev Only in the book's frame: called directly, this contract's own storage is empty and its guard unheld.
  modifier delegated() {
    if (address(this) == self) revert OnchainBook.OB_NotAuthorized();
    _;
  }

  ////////////
  // Orders //
  ////////////

  /// @notice OnchainBook.placeOrder's second half: post what the taker engine left to rest (`takerRet`, its return).
  function post(bytes calldata takerRet) external delegated returns (uint filled, uint avgPrice, uint orderId) {
    return _placed(takerRet);
  }

  /// @dev The taker engine took what crosses and returned what is left to rest; post it here.
  function _placed(bytes memory ret) internal returns (uint filled, uint avgPrice, uint orderId) {
    OnchainBook.Rest memory r;
    (filled, avgPrice, r) = abi.decode(ret, (uint, uint, OnchainBook.Rest));
    if (r.lots > 0) orderId = _post(s.markets[r.marketId], r);
  }

  /**
   * @notice Change an order's size or expiry. A smaller size with the same expiry is cut in place and keeps its
   *         priority; a larger size or a new expiry is a new order at the back of its level, with every check a post
   *         makes. 0 cancels. Returns the order's id afterwards, 0 when cancelled.
   */
  function changeOrder(uint marketId, uint orderId, uint amount, uint64 expiry)
    external
    delegated
    returns (uint newOrderId)
  {
    return _changeOrder(marketId, orderId, amount, expiry, 0);
  }

  /// @dev `onlyAccount` nonzero: the order must be that account's (onAct, where the caller owns many accounts).
  function _changeOrder(uint marketId, uint orderId, uint amount, uint64 expiry, uint onlyAccount)
    internal
    returns (uint newOrderId)
  {
    uint32 id = orderId.toUint32();
    FifoBookLib.Book storage b = s._fifo[marketId];
    FifoBookLib.Order memory r = b.orders[id];
    if (r.lots == 0 || (onlyAccount != 0 && r.accountId != onlyAccount)) revert OnchainBook.OB_InvalidOrder();
    address owner_ = _authorize(r.accountId);
    OnchainBook.Market memory m = _market(marketId);
    uint lots = amount / m.lotSize;
    if (lots == 0) {
      emit OnchainBook.OrderRemoved(marketId, id, r.accountId, OnchainBook.OrderRemoval.Cancelled);
      b.remove(id);
      return 0;
    }
    if (lots <= r.lots && expiry == r.expiry) {
      if (lots < r.lots) b.reduce(id, r.lots - lots);
      newOrderId = id;
    } else {
      m = _openMarket(marketId);
      b.remove(id);
      newOrderId = _post(
        m,
        OnchainBook.Rest(
          marketId,
          r.accountId,
          owner_,
          r.flags & FifoBookLib.FLAG_BID != 0,
          r.tick,
          lots,
          expiry,
          r.flags & FifoBookLib.FLAG_REDUCE_ONLY != 0
        )
      );
      lots = b.orders[uint32(newOrderId)].lots;
    }
    emit OnchainBook.OrderChanged(marketId, id, newOrderId, lots * m.lotSize, expiry);
  }

  function cancelOrder(uint marketId, uint orderId) external delegated {
    _cancelOrder(marketId, orderId, 0);
  }

  function _cancelOrder(uint marketId, uint orderId, uint onlyAccount) internal {
    uint32 id = orderId.toUint32();
    FifoBookLib.Book storage b = s._fifo[marketId];
    FifoBookLib.Order storage r = b.orders[id];
    uint accountId = r.accountId;
    if (r.lots == 0 || (onlyAccount != 0 && accountId != onlyAccount)) revert OnchainBook.OB_InvalidOrder();
    _authorize(accountId);
    emit OnchainBook.OrderRemoved(marketId, id, accountId, OnchainBook.OrderRemoval.Cancelled);
    b.remove(id);
  }

  function cancelAllOrders(uint marketId, uint accountId) external delegated {
    _authorize(accountId);
    s.purge(marketId, accountId, OnchainBook.OrderRemoval.Cancelled);
  }

  /**
   * @notice BookCustodian's module entry (`IBookCustodianModule.onAct`): the custodian, as owner of `accountId`, calls
   *         this from `act` after the wallet (or its trading key) signed `data` and the grants for this book. `data` is
   *         `abi.encode(CustodianAction, bytes)`: Place `(PlaceOrder)` (any type: ImmediateOrCancel is a take that
   *         leaves a resting order's persisted grant intact, where `BookCustodian.take` would zero it), Cancel
   *         `(marketId, orderId)`, Change `(marketId, orderId, amount, expiry)`, CancelAll `(marketId)`.
   *
   *         The caller must own the account, as for every order function. And because a custodian owns many, every
   *         action is held to `accountId`, the one the wallet signed for: a place for another account, or a cancel or
   *         change of another account's order, reverts. A resting order fills later only while the custodian keeps
   *         this book's grant on the account (`act` with `persist`); `clearGrants` or `exit` takes that away, and the
   *         next take that reaches the orders purges them.
   */
  function onAct(uint accountId, address, address, bytes calldata data) external delegated {
    _authorize(accountId);
    (OnchainBook.CustodianAction action, bytes memory args) = abi.decode(data, (OnchainBook.CustodianAction, bytes));
    if (action == OnchainBook.CustodianAction.Place) {
      _placed(_delegate(abi.encodeCall(OnchainBookTaker.placeOrderFor, (accountId, args))));
    } else if (action == OnchainBook.CustodianAction.Cancel) {
      (uint marketId, uint orderId) = abi.decode(args, (uint, uint));
      _cancelOrder(marketId, orderId, accountId);
    } else if (action == OnchainBook.CustodianAction.Change) {
      (uint marketId, uint orderId, uint amount, uint64 expiry) = abi.decode(args, (uint, uint, uint, uint64));
      _changeOrder(marketId, orderId, amount, expiry, accountId);
    } else {
      s.purge(abi.decode(args, (uint)), accountId, OnchainBook.OrderRemoval.Cancelled);
    }
  }

  /// @notice Anyone may purge an account's resting orders once they cannot fill: the account changed hands since it
  ///         posted, is in an auction, has withdrawn the book's allowance, or no longer holds the initial margin its
  ///         orders need (`OnchainBookLib.ordersCovered`). Returns whether it purged.
  function pokeOrders(uint marketId, uint accountId) external delegated returns (bool) {
    if (!s.hasOrders(marketId, accountId)) return false;
    OnchainBook.Market memory m = _market(marketId);
    FifoBookLib.Account storage a = s._fifo[marketId].accounts[accountId];
    if (
      subAccounts.ownerOf(accountId) == a.owner && !m.engine.liquidation().isAuctionLive(accountId)
        && (a.bids.length == 0 || _allowanceCovers(accountId, m.future, m.subId, true, m.lotSize))
        && (a.asks.length == 0 || _allowanceCovers(accountId, m.future, m.subId, false, m.lotSize))
        && s.ordersCovered(m, marketId, accountId)
    ) return false;
    s.purge(marketId, accountId, OnchainBook.OrderRemoval.Purged);
    return true;
  }

  /// @dev Rest an order, with every check a resting order needs: the market takes them, the account is one a fill may
  ///      call (the market's engine, not in an auction, not a spline maker here), the book may move its position, and
  ///      it holds the initial margin for all of its resting orders.
  function _post(OnchainBook.Market memory m, OnchainBook.Rest memory q) internal returns (uint id) {
    OnchainBook.OrderParams memory op = s.orderParams[q.marketId];
    FifoBookLib.Book storage b = s._fifo[q.marketId];
    if (op.maxOrders == 0) revert OnchainBook.OB_OrdersDisabled();
    if (b.live >= op.maxOrders) revert OnchainBook.OB_TooManyOrders();
    if (q.expiry != 0 && q.expiry <= block.timestamp) revert OnchainBook.OB_Expired();
    if (q.reduceOnly) {
      uint room = _reducible(m, q.accountId, q.isBid);
      if (room == 0) revert OnchainBook.OB_NotReducing();
      if (q.lots > room) q.lots = room;
    }
    if (q.lots < op.minLots) revert OnchainBook.OB_InvalidOrder();
    if (s.isRegistered[q.marketId][q.accountId]) revert OnchainBook.OB_MakerAccount();
    // Every fill calls into the account's manager: only the market's engine, never one the poster chose (as makers)
    if (address(subAccounts.manager(q.accountId)) != address(m.engine)) revert OnchainBook.OB_WrongManager();
    if (m.engine.liquidation().isAuctionLive(q.accountId)) revert OnchainBook.OB_AuctionLive();
    if (!_allowanceCovers(q.accountId, m.future, m.subId, q.isBid, q.lots * m.lotSize)) {
      revert OnchainBook.OB_TakerAllowanceTooLow();
    }

    FifoBookLib.Account storage a = b.accounts[q.accountId];
    if (a.owner != q.owner) {
      // A previous owner's orders can never fill: clear them before the new owner's
      s.purge(q.marketId, q.accountId, OnchainBook.OrderRemoval.Purged);
      a.owner = q.owner;
    }
    id = b.insert(q.accountId, q.isBid, q.tick, q.lots, q.expiry, q.reduceOnly);
    if (!s.ordersCovered(m, q.marketId, q.accountId)) revert OnchainBook.OB_InsufficientMargin();
    emit OnchainBook.OrderPosted(
      q.marketId, id, q.accountId, q.isBid, q.tick * m.tickSize, q.lots * m.lotSize, q.expiry, q.reduceOnly
    );
  }

  /// @dev Lots of the account's position a fill in this direction would reduce.
  function _reducible(OnchainBook.Market memory m, uint accountId, bool buys) internal view returns (uint) {
    return s.reducible(subAccounts, m, accountId, buys);
  }

  /// @dev The market, refusing it once it is off or past its last trade time, as a take does.
  function _openMarket(uint marketId) internal view returns (OnchainBook.Market memory m) {
    m = _market(marketId);
    if (!m.enabled) revert OnchainBook.OB_MarketDisabled();
    if (block.timestamp >= m.lastTradeTime) revert OnchainBook.OB_TradingClosed();
  }

  /////////////
  // Helpers //
  /////////////

  function _delegate(bytes memory data) internal returns (bytes memory ret) {
    bool ok;
    (ok, ret) = address(taker).delegatecall(data);
    if (!ok) {
      assembly {
        revert(add(ret, 32), mload(ret))
      }
    }
  }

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
}
