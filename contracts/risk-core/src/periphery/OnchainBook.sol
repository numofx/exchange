// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "openzeppelin/access/Ownable2Step.sol";
import "openzeppelin/utils/ReentrancyGuard.sol";
import "openzeppelin/utils/math/SafeCast.sol";
import "openzeppelin/utils/math/Math.sol";

import {FifoBookLib} from "./FifoBookLib.sol";
import {OnchainBookLib} from "./OnchainBookLib.sol";
import {OnchainBookTaker} from "./OnchainBookTaker.sol";
import {ISubAccounts} from "../interfaces/ISubAccounts.sol";
import {IAllowances} from "../interfaces/IAllowances.sol";
import {IAsset} from "../interfaces/IAsset.sol";
import {IFutureAsset} from "../interfaces/IFutureAsset.sol";
import {IFutureAssetV3} from "../interfaces/IFutureAssetV3.sol";
import {IDutchAuction} from "../interfaces/IDutchAuction.sol";
import {StreamsIndexAdapter} from "../feeds/StreamsIndexAdapter.sol";

/// @dev EurcIndexFeed's adapter: the book pegs to the reports the future's band check reads.
interface IIndexFeedAdapter {
  function adapter() external view returns (address);
}

/// @dev The two manager reads a maker check needs. Both exist on MarginEngine (BaseManager.liquidation, getMargin).
interface IOnchainBookManager {
  function liquidation() external view returns (IDutchAuction);
  function getMargin(uint accountId, bool isInitial) external view returns (int);
}

interface IOnchainBookManagerWhitelist {
  function whitelistedManager(address manager) external view returns (bool);
}

/// @dev The MarginEngine's futures requirement for a series' market: what a resting order must leave margin for.
interface IOnchainBookEngineParams {
  struct AssetDetail {
    bool isWhitelisted;
    uint8 assetType;
    uint marketId;
  }

  function assetDetails(address asset) external view returns (AssetDetail memory);
  function futureMarginRequirements(uint marketId) external view returns (uint mmReq, uint imReq);
}

/**
 * @title OnchainBook
 * @notice On-chain matching for dated futures (docs/eurc-usdc-futures-spec.md, Part B). Makers quote with curves pegged
 *         to the Data Streams index and repriced by one update; anyone takes against them directly and atomically.
 *         Runs beside `Matching`: makers and takers use their own subaccounts, outside `Matching`, and grant this
 *         contract allowances on the future and on cash (B3). Once granted, this code is the only thing protecting
 *         those accounts.
 *
 *         Prices are in ticks of `tickSize` (18 dp quote per base). Sizes are in lots of `lotSize` (the future's
 *         18 dp position units; one contract is 1e18). A maker's mid is `index + offsetTicks - skew`; its bid curve
 *         sits `halfSpreadTicks + region offset` below it and its ask curve the same above.
 *
 *         Settlement of a fill is the transfer `TradeModule` builds for a dated future (B5): the position, with the
 *         fill price in `assetData` and no quote leg, plus the taker fee in cash. A take settles every counterparty in
 *         one `submitTransfers`; if that batch reverts, it falls back to one batch per counterparty, each in
 *         `try/catch`, so one failing counterparty cannot freeze the market (B5a, scope "Gas").
 *
 *         v3 (docs/onchain-fifo-book-scope.md): resting limit orders beside the splines, in one take. Price first; at
 *         an equal price splines fill before resting orders, and resting orders by time. Resting orders live in
 *         `FifoBookLib`; anyone may rest one from an account under the market's engine that is not a spline maker
 *         there. The engine reserves no margin for them, so a post must leave initial margin for all of the
 *         account's resting orders (`_ordersCovered`), and anyone may purge an account's orders once it does not
 *         (`pokeOrders`). Resting makers pay no fee.
 *
 *         Two contracts: this one, the deployed address, holds the admin, maker and order-management code and the
 *         views; `take`, `quote`, `placeOrder` and `changeOrder` run `OnchainBookTaker`'s code by DELEGATECALL in this
 *         contract's storage (EIP-170). The taker engine is created here, so the pair is fixed at deployment.
 */
contract OnchainBook is Ownable2Step, ReentrancyGuard {
  using SafeCast for uint;
  using SafeCast for int;
  using FifoBookLib for FifoBookLib.Book;
  using OnchainBookLib for State;

  uint public constant MAX_REGIONS = 10;
  /// @dev At a 1 gwei priority fee, at most 10 USDC (18 dp) of tax a take
  uint public constant MAX_PRIORITY_TAX_RATE = 1e10;
  /// @dev Distinct resting-order accounts settled in one take (scope: with at most 8 spline makers, 16 counterparties,
  ///      ~7M gas settled)
  uint public constant MAX_RESTING_COUNTERPARTIES = OnchainBookLib.MAX_RESTING_COUNTERPARTIES;
  /// @dev Resting orders filled, and resting orders dropped (expired, self-trade, nothing to reduce), in one round
  uint public constant MAX_ORDERS_TOUCHED = OnchainBookLib.MAX_ORDERS_TOUCHED;
  /// @dev Resting-order accounts one take may leave out (a reverted settlement) or purge (a failure on chain)
  uint public constant MAX_RESTING_FAILURES = OnchainBookLib.MAX_RESTING_FAILURES;
  /// @dev Resting orders a take reads in one round, filled or passed over
  uint public constant MAX_ORDERS_VISITED = OnchainBookLib.MAX_ORDERS_VISITED;

  /////////////
  // Structs //
  /////////////

  struct Market {
    IFutureAssetV3 future;
    /// @dev the margin engine every maker account must be under; the only manager this contract ever calls
    IOnchainBookManager engine;
    uint96 subId;
    uint64 expiry;
    uint64 lastTradeTime;
    StreamsIndexAdapter adapter;
    /// @dev quote per base, 18 dp, per tick
    uint tickSize;
    /// @dev position units per lot
    uint lotSize;
    /// @dev taker fee as a fraction of notional, 18 dp
    uint takerFeeRate;
    /// @dev splines quote only while both streams' stored reports are at most this old (B6a)
    uint32 takeMaxAge;
    uint32 maxTtl;
    uint16 maxMakers;
    bool enabled;
  }

  /// @dev One region of a curve: `lots` available at `offsetTicks` beyond the half spread.
  struct Region {
    uint32 lots;
    uint32 offsetTicks;
  }

  struct Spline {
    int32 offsetTicks;
    uint32 halfSpreadTicks;
    uint16 bidCurve;
    uint16 askCurve;
    uint32 skewTicksPerLot;
    uint32 maxSkewTicks;
    uint32 refillLotsPerSecond;
    uint40 updatedAt;
    uint32 ttl;
    uint64 seq;
    bool active;
    /// @dev the account's owner when the spline was written: a transfer of the account takes the spline down, so a
    ///      new owner (allowlisted or not) quotes only through its own update
    address owner;
    /// @dev self-priced (spec C3): `offsetTicks` is the mid itself, quoting without fresh reports until the earlier of
    ///      its ttl and the market's `maxSelfPricedTtl`; pegged: the mid is index + `offsetTicks`, quoting only on
    ///      reports at most `takeMaxAge` old
    bool selfPriced;
  }

  /// @dev `splines()`'s return: Spline without `selfPriced`, v1's getter layout
  struct SplineView {
    int32 offsetTicks;
    uint32 halfSpreadTicks;
    uint16 bidCurve;
    uint16 askCurve;
    uint32 skewTicksPerLot;
    uint32 maxSkewTicks;
    uint32 refillLotsPerSecond;
    uint40 updatedAt;
    uint32 ttl;
    uint64 seq;
    bool active;
    address owner;
  }

  struct SplineUpdate {
    uint marketId;
    uint accountId;
    int32 offsetTicks;
    uint32 halfSpreadTicks;
    uint16 bidCurve;
    uint16 askCurve;
    uint32 skewTicksPerLot;
    uint32 maxSkewTicks;
    uint32 refillLotsPerSecond;
    uint32 ttl;
    uint64 seq;
    /// @dev see Spline.selfPriced; `offsetTicks` is then the mid, positive
    bool selfPriced;
  }

  /// @dev Lots taken from the top of one side of a spline, refilling at `refillLotsPerSecond` (B7).
  struct Cursor {
    uint64 consumedLots;
    uint40 at;
  }

  enum SelfTradeMode {
    Abort,
    DecrementTake,
    /// @dev cancel a crossing resting order of the taker's owner and go on; a crossing spline is DecrementTake's
    CancelResting
  }

  enum OrderType {
    /// @dev take what crosses, rest the rest
    Limit,
    /// @dev rest it all, or revert if any of it would take
    PostOnly,
    /// @dev take what crosses, drop the rest
    ImmediateOrCancel,
    /// @dev take it all or revert
    FillOrKill
  }

  struct PlaceOrder {
    uint marketId;
    uint accountId;
    bool isBuy;
    /// @dev position units; rounded down to whole lots
    uint amount;
    /// @dev the limit, 18 dp: a multiple of the market's tick
    uint price;
    OrderType orderType;
    /// @dev only ever reduce the account's position: clamped to it when placed and again at each fill
    bool reduceOnly;
    /// @dev 0: rests until cancelled or the series' last trade time
    uint64 expiry;
    /// @dev on the part that takes, as TakeOrder
    uint maxFee;
    uint64 deadline;
    uint16 maxLevels;
    SelfTradeMode selfTradeMode;
    bytes managerData;
  }

  /// @dev An order to rest, as `_post` takes it and the taker engine returns it.
  struct Rest {
    uint marketId;
    uint accountId;
    address owner;
    bool isBid;
    uint tick;
    uint lots;
    uint64 expiry;
    bool reduceOnly;
  }

  /// @dev Resting orders, per market. `maxOrders` 0 (the default) is off: nothing may rest.
  struct OrderParams {
    uint32 minLots;
    uint32 maxOrders;
  }

  /// @dev What `onAct` does, for BookCustodian's action modules
  enum CustodianAction {
    Place,
    Cancel,
    Change,
    CancelAll
  }

  enum OrderRemoval {
    Cancelled,
    Expired,
    SelfTrade,
    /// @dev reduce-only with no position left to reduce
    NothingToReduce,
    /// @dev the account was transferred, is in an auction, lacks the book's allowance or the margin for its orders
    Purged
  }

  struct TakeOrder {
    uint marketId;
    uint takerAccountId;
    bool isBuy;
    /// @dev position units; rounded down to whole lots
    uint amount;
    /// @dev worst acceptable price, 18 dp
    uint limitPrice;
    /// @dev revert if less is filled, position units
    uint minFill;
    /// @dev fee plus priority-fee tax, in cash (18 dp); revert if exceeded
    uint maxFee;
    uint64 deadline;
    uint16 maxLevels;
    SelfTradeMode selfTradeMode;
    bytes managerData;
  }

  enum DeactivationReason {
    AllowanceTooLow,
    AuctionLive,
    BelowInitialMargin
  }

  ///////////////
  // Variables //
  ///////////////

  /// @dev Every stored variable of the book, in one struct, so the taker engine (OnchainBookTaker), which runs in this
  ///      contract's storage, declares the same layout by declaring this struct in the same place: after the same
  ///      bases, as its only variable.
  struct State {


    uint feeRecipient;
    /// @dev minimum gas left before each maker's settlement call (B5a, the 63/64 rule)
    uint gasFloor;
    /// @dev cash (18 dp) charged per wei of priority fee per gas; 0 is off (B8)
    uint priorityTaxRate;

    uint nextMarketId;
    mapping(uint marketId => Market) markets;
    mapping(uint marketId => uint[] accountIds) _makers;
    mapping(uint marketId => mapping(uint accountId => bool)) isRegistered;
    mapping(uint marketId => mapping(uint accountId => Spline)) _splines;
    /// @notice The longest a self-priced spline quotes after its update (spec C3); 0, the default: self-priced quoting is
    ///         off. Kept out of `Market` so the `markets` getter, which the indexer decodes, is the same as v1's.
    mapping(uint marketId => uint32) maxSelfPricedTtl;
    /// @dev A market listed with no adapter (an index that is not a Data Streams pair, cNGN's signed spot feed): the index
    ///      feed the future read at listing. Such a market quotes only self-priced splines, and only while the future
    ///      still reads this feed. Zero for a market with an adapter. Kept outside Market so `markets()` keeps its layout.
    mapping(uint marketId => address) indexFeedOf;
    mapping(uint marketId => mapping(uint accountId => mapping(bool isBid => Cursor))) cursors;

    mapping(address owner => mapping(uint16 curveId => Region[])) _curves;
    mapping(address owner => bool) makerAllowed;

    mapping(uint marketId => FifoBookLib.Book) _fifo;
    mapping(uint marketId => OrderParams) orderParams;
  }

  ISubAccounts public immutable subAccounts;
  IAsset public immutable cash;
  /// @notice The OnchainBookTaker this book runs its takes, quotes and order placing through
  address public immutable taker;

  /// @dev The book's only stored variable (with Ownable2Step's and ReentrancyGuard's).
  State internal s;

  ////////////
  // Events //
  ////////////

  event MarketCreated(uint indexed marketId, address future, uint96 subId, address adapter);
  event SelfPricedTtlCapSet(uint indexed marketId, uint32 cap);
  event MarketParamsSet(
    uint indexed marketId, uint takerFeeRate, uint32 takeMaxAge, uint32 maxTtl, uint16 maxMakers, bool enabled
  );
  event FeeRecipientSet(uint feeRecipient);
  event GasFloorSet(uint gasFloor);
  event PriorityTaxRateSet(uint rate);
  event MakerAllowedSet(address indexed owner, bool allowed);
  event MakerRemoved(uint indexed marketId, uint indexed accountId);

  event CurvesSet(address indexed owner, uint16 indexed curveId, Region[] regions);
  event SplineRegistered(uint indexed marketId, uint indexed accountId);
  event SplineUpdated(uint indexed marketId, uint indexed accountId, uint64 seq);
  event SplineCancelled(uint indexed marketId, uint indexed accountId);
  event Fill(
    uint indexed marketId,
    uint indexed takerAccountId,
    uint indexed makerAccountId,
    bool isBuy,
    uint amount,
    uint price,
    uint fee
  );
  event TakeExecuted(
    uint indexed marketId, uint indexed takerAccountId, bool isBuy, uint filled, uint avgPrice, uint fee
  );
  event MakerSkipped(uint indexed marketId, uint indexed accountId, bytes reason);
  event MakerDeactivated(uint indexed marketId, uint indexed accountId, DeactivationReason reason);

  event OrderParamsSet(uint indexed marketId, uint32 minLots, uint32 maxOrders);
  event OrderPosted(
    uint indexed marketId,
    uint indexed orderId,
    uint indexed accountId,
    bool isBid,
    uint price,
    uint amount,
    uint64 expiry,
    bool reduceOnly
  );
  /// @notice An order's size cut in place, keeping its priority (`newOrderId` == `orderId`), or a larger size or a new
  ///         expiry, which moves it to the back of its level as `newOrderId`.
  event OrderChanged(uint indexed marketId, uint indexed orderId, uint newOrderId, uint amount, uint64 expiry);
  event OrderRemoved(uint indexed marketId, uint indexed orderId, uint indexed accountId, OrderRemoval reason);
  /// @notice One resting order's part of a take; the take's `Fill` for that account sums them.
  event OrderFilled(uint indexed marketId, uint indexed orderId, uint indexed accountId, uint amount, uint price);

  ////////////
  // Errors //
  ////////////

  error OB_InvalidMarket();
  error OB_InvalidParams();
  error OB_MarketDisabled();
  error OB_TradingClosed();
  error OB_Expired();
  error OB_NotAuthorized();
  error OB_MakerNotAllowed();
  error OB_TooManyMakers();
  error OB_AlreadyRegistered();
  error OB_NotRegistered();
  error OB_InvalidCurve();
  error OB_StaleSeq();
  error OB_CrossedSpline();
  error OB_InvalidTtl();
  error OB_InvalidMid();
  /// @dev a pegged spline, or a report, on a market listed with no adapter
  error OB_NoAdapter();
  error OB_TakerAllowanceTooLow();
  error OB_FeeTooHigh();
  error OB_BelowMinFill();
  error OB_SelfTrade();
  error OB_GasFloor();
  error OB_WrongManager();
  error OB_BatchOutOfGas();
  error OB_OrdersDisabled();
  error OB_InvalidOrder();
  error OB_TooManyOrders();
  error OB_WouldTake();
  error OB_NotReducing();
  error OB_InsufficientMargin();
  error OB_AuctionLive();
  /// @dev a spline maker's account cannot rest orders in the same market, nor an account with orders register
  error OB_MakerAccount();

  /// @notice A spline as v1's public getter returned it: a static struct encodes as its 12 fields in order, so the
  ///         book-maker and the vault proposer decode it unchanged. `isSelfPriced` reads the field v2 adds.
  function splines(uint marketId, uint accountId) external view returns (SplineView memory v) {
    Spline storage sp = s._splines[marketId][accountId];
    v.offsetTicks = sp.offsetTicks;
    v.halfSpreadTicks = sp.halfSpreadTicks;
    v.bidCurve = sp.bidCurve;
    v.askCurve = sp.askCurve;
    v.skewTicksPerLot = sp.skewTicksPerLot;
    v.maxSkewTicks = sp.maxSkewTicks;
    v.refillLotsPerSecond = sp.refillLotsPerSecond;
    v.updatedAt = sp.updatedAt;
    v.ttl = sp.ttl;
    v.seq = sp.seq;
    v.active = sp.active;
    v.owner = sp.owner;
  }

  function isSelfPriced(uint marketId, uint accountId) external view returns (bool) {
    return s._splines[marketId][accountId].selfPriced;
  }

  constructor(ISubAccounts subAccounts_, IAsset cash_, uint feeRecipient_) Ownable(msg.sender) {
    subAccounts = subAccounts_;
    cash = cash_;
    s.feeRecipient = feeRecipient_;
    s.nextMarketId = 1;
    taker = address(new OnchainBookTaker(subAccounts_, cash_));
  }

  ///////////
  // Admin //
  ///////////

  function createMarket(
    IFutureAssetV3 future,
    uint96 subId,
    IOnchainBookManager engine,
    StreamsIndexAdapter adapter,
    uint tickSize,
    uint lotSize
  ) external onlyOwner returns (uint marketId) {
    IFutureAsset.FutureContract memory c = future.futureContracts(subId);
    address feed = address(future.indexFeed());
    if (
      !c.listed || c.settled || feed == address(0) || tickSize == 0 || lotSize == 0
        || !IOnchainBookManagerWhitelist(address(future)).whitelistedManager(address(engine))
        || (address(adapter) != address(0) && IIndexFeedAdapter(feed).adapter() != address(adapter))
    ) revert OB_InvalidParams();
    marketId = s.nextMarketId++;
    if (address(adapter) == address(0)) s.indexFeedOf[marketId] = feed;
    Market storage m = s.markets[marketId];
    m.future = future;
    m.engine = engine;
    m.subId = subId;
    m.expiry = c.expiry;
    m.lastTradeTime = c.lastTradeTime;
    m.adapter = adapter;
    m.tickSize = tickSize;
    m.lotSize = lotSize;
    emit MarketCreated(marketId, address(future), subId, address(adapter));
  }

  /// @notice A market opens only through here, after its parameters are set.
  function setMarketParams(
    uint marketId,
    uint takerFeeRate,
    uint32 takeMaxAge,
    uint32 maxTtl,
    uint16 maxMakers,
    bool enabled
  ) external onlyOwner {
    Market storage m = _market(marketId);
    if (takerFeeRate > 0.01e18 || takeMaxAge == 0 || maxTtl == 0 || maxMakers == 0) revert OB_InvalidParams();
    m.takerFeeRate = takerFeeRate;
    m.takeMaxAge = takeMaxAge;
    m.maxTtl = maxTtl;
    m.maxMakers = maxMakers;
    m.enabled = enabled;
    emit MarketParamsSet(marketId, takerFeeRate, takeMaxAge, maxTtl, maxMakers, enabled);
  }

  /// @notice The longest a self-priced spline quotes after its update (spec C3, decided 60 s). 0 turns self-priced
  ///         quoting off, at once: splines already posted stop quoting too. At most the market's `maxTtl`.
  function setSelfPricedTtlCap(uint marketId, uint32 cap) external onlyOwner {
    Market storage m = _market(marketId);
    if (cap > m.maxTtl) revert OB_InvalidParams();
    s.maxSelfPricedTtl[marketId] = cap;
    emit SelfPricedTtlCapSet(marketId, cap);
  }

  /// @notice Resting orders on a market: the smallest, and how many may rest at once (at most 65,535). `maxOrders` 0
  ///         stops new posts; orders already resting stay, fillable and cancellable.
  function setOrderParams(uint marketId, uint32 minLots, uint32 maxOrders) external onlyOwner {
    _market(marketId);
    if (minLots == 0 || maxOrders > type(uint16).max) revert OB_InvalidParams();
    s.orderParams[marketId] = OrderParams(minLots, maxOrders);
    emit OrderParamsSet(marketId, minLots, maxOrders);
  }

  function setFeeRecipient(uint feeRecipient_) external onlyOwner {
    s.feeRecipient = feeRecipient_;
    emit FeeRecipientSet(feeRecipient_);
  }

  function setGasFloor(uint gasFloor_) external onlyOwner {
    s.gasFloor = gasFloor_;
    emit GasFloorSet(gasFloor_);
  }

  function setPriorityTaxRate(uint rate) external onlyOwner {
    if (rate > MAX_PRIORITY_TAX_RATE) revert OB_InvalidParams();
    s.priorityTaxRate = rate;
    emit PriorityTaxRateSet(rate);
  }

  function setMakerAllowed(address owner_, bool allowed) external onlyOwner {
    s.makerAllowed[owner_] = allowed;
    emit MakerAllowedSet(owner_, allowed);
  }

  /// @notice Remove a maker from a market's list, keeping the others' registration order.
  function removeMaker(uint marketId, uint accountId) external onlyOwner {
    if (!s.isRegistered[marketId][accountId]) revert OB_NotRegistered();
    uint[] storage list = s._makers[marketId];
    uint n = list.length;
    uint i;
    while (list[i] != accountId) ++i;
    for (; i + 1 < n; ++i) {
      list[i] = list[i + 1];
    }
    list.pop();
    s.isRegistered[marketId][accountId] = false;
    s._splines[marketId][accountId].active = false;
    emit MakerRemoved(marketId, accountId);
  }

  ///////////
  // Maker //
  ///////////

  /// @notice Store a curve under the caller. Offsets must not decrease; each region holds at least one lot.
  function setCurve(uint16 curveId, Region[] calldata regions) external nonReentrant {
    if (regions.length == 0 || regions.length > MAX_REGIONS) revert OB_InvalidCurve();
    Region[] storage stored = s._curves[msg.sender][curveId];
    while (stored.length > 0) stored.pop();
    uint32 prev;
    for (uint i; i < regions.length; ++i) {
      if (regions[i].lots == 0 || regions[i].offsetTicks < prev) revert OB_InvalidCurve();
      prev = regions[i].offsetTicks;
      stored.push(regions[i]);
    }
    emit CurvesSet(msg.sender, curveId, regions);
  }

  function registerMaker(uint marketId, uint accountId) external nonReentrant {
    Market storage m = _market(marketId);
    address owner_ = _authorize(accountId);
    if (!s.makerAllowed[owner_]) revert OB_MakerNotAllowed();
    if (s.isRegistered[marketId][accountId]) revert OB_AlreadyRegistered();
    if (s.hasOrders(marketId, accountId)) revert OB_MakerAccount();
    // Every take calls into a maker's manager: only the market's engine, never one the maker chose. Checked once:
    // SubAccounts sets an account's manager at creation and has no way to change it.
    if (address(subAccounts.manager(accountId)) != address(m.engine)) revert OB_WrongManager();
    if (s._makers[marketId].length >= m.maxMakers) revert OB_TooManyMakers();
    s._makers[marketId].push(accountId);
    s.isRegistered[marketId][accountId] = true;
    emit SplineRegistered(marketId, accountId);
  }

  /// @notice Reprice any number of splines. Each update's seq must exceed the stored one; it resets both cursors and
  ///         reactivates the spline.
  function updateSplines(SplineUpdate[] calldata updates) external nonReentrant {
    for (uint i; i < updates.length; ++i) {
      _updateSpline(updates[i]);
    }
  }

  function cancelSpline(uint marketId, uint accountId) external nonReentrant {
    _authorize(accountId);
    s._splines[marketId][accountId].active = false;
    emit SplineCancelled(marketId, accountId);
  }

  /// @notice Anyone may switch off a maker that is below initial margin, in an auction, or has withdrawn its
  ///         allowance. Position-reducing fills are held only to maintenance, but deactivating here is simpler (B5a).
  function poke(uint marketId, uint accountId) external nonReentrant {
    Market storage m = _market(marketId);
    Spline storage sp = s._splines[marketId][accountId];
    if (!sp.active) return;
    IOnchainBookManager mgr = m.engine;
    if (mgr.liquidation().isAuctionLive(accountId)) {
      s.deactivate(marketId, accountId, DeactivationReason.AuctionLive);
    } else if (mgr.getMargin(accountId, true) < 0) {
      s.deactivate(marketId, accountId, DeactivationReason.BelowInitialMargin);
    } else if (
      !_allowanceCovers(accountId, m.future, m.subId, true, m.lotSize)
        || !_allowanceCovers(accountId, m.future, m.subId, false, m.lotSize)
    ) {
      s.deactivate(marketId, accountId, DeactivationReason.AllowanceTooLow);
    }
  }

  ///////////////////////////////
  // Taker (OnchainBookTaker)  //
  ///////////////////////////////

  /**
   * @notice Take against the market's splines and resting orders, best price first; at an equal price splines in
   *         registration order, then resting orders by time. The walk stops at the limit, the index band, `maxLevels`
   *         or a full fill. `optionalReport` is abi.encode(bytes[]) of Data Streams reports, posted to the index before
   *         anything else.
   */
  function take(TakeOrder calldata, bytes calldata) external nonReentrant returns (uint filled, uint avgPrice) {
    return abi.decode(_delegate(msg.data), (uint, uint));
  }

  /**
   * @notice What `take(o, "")` would do now if every settlement succeeds: the same walk, the same rounds (a counterparty
   *         whose allowance no longer covers its fill is left out and the take re-planned without it), the same fee
   *         and tax, and the same reverts (disabled, closed, expired, taker allowance, `maxFee`, `minFill`). It cannot
   *         see a settlement that reverts on margin: that counterparty's lots would go to the others in `take`'s next
   *         round. A reduce-only resting order is clamped to the position stored before the take, in every round.
   *         `takerAccountId` 0 is a price quote with no account: no self-trade or allowance check. The priority tax
   *         reads the call's gas price, so quote with the priority fee you will send. Reports are not posted: a quote
   *         reads the stored index, as a take without reports does.
   * @return filled position units, as `take` returns them
   * @return avgPrice quote per base, 18 dp; 0 when nothing fills
   * @return fee taker fee and priority tax, in cash
   * @return makerCount how many counterparty settlements, splines and resting orders: each costs ~410–610k gas (B10)
   */
  function quote(TakeOrder calldata o) external view returns (uint filled, uint avgPrice, uint fee, uint makerCount) {
    (bool ok, bytes memory ret) = address(this).staticcall(abi.encodeCall(this.relayQuote, (o)));
    if (!ok) _bubble(ret);
    return abi.decode(ret, (uint, uint, uint, uint));
  }

  /// @notice `quote`'s way into the taker engine: a view cannot DELEGATECALL, so `quote` static-calls this. Only this
  ///         contract may call it.
  function relayQuote(TakeOrder calldata o) external returns (uint, uint, uint, uint) {
    if (msg.sender != address(this)) revert OB_NotAuthorized();
    _forward(abi.encodeCall(OnchainBookTaker.quote, (o)));
  }

  ////////////
  // Orders //
  ////////////

  /**
   * @notice Place an order for `q.accountId`: take what crosses (unless PostOnly), then rest the rest (Limit, PostOnly)
   *         or drop it (ImmediateOrCancel, FillOrKill). A reduce-only order is first clamped to the position. The
   *         caller must own the account or be its owner's operator. A PostOnly order reads the stored index and posts
   *         no reports. Returns what filled and the resting order's id, 0 if nothing rests.
   */
  function placeOrder(PlaceOrder calldata, bytes calldata)
    external
    nonReentrant
    returns (uint filled, uint avgPrice, uint orderId)
  {
    return _placed(_delegate(msg.data));
  }

  /// @dev The taker engine took what crosses and returned what is left to rest; post it here.
  function _placed(bytes memory ret) internal returns (uint filled, uint avgPrice, uint orderId) {
    Rest memory r;
    (filled, avgPrice, r) = abi.decode(ret, (uint, uint, Rest));
    if (r.lots > 0) orderId = _post(s.markets[r.marketId], r);
  }

  /**
   * @notice Change an order's size or expiry. A smaller size with the same expiry is cut in place and keeps its
   *         priority; a larger size or a new expiry is a new order at the back of its level, with every check a post
   *         makes. 0 cancels. Returns the order's id afterwards, 0 when cancelled.
   */
  function changeOrder(uint marketId, uint orderId, uint amount, uint64 expiry)
    external
    nonReentrant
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
    if (r.lots == 0 || (onlyAccount != 0 && r.accountId != onlyAccount)) revert OB_InvalidOrder();
    address owner_ = _authorize(r.accountId);
    Market memory m = _market(marketId);
    uint lots = amount / m.lotSize;
    if (lots == 0) {
      emit OrderRemoved(marketId, id, r.accountId, OrderRemoval.Cancelled);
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
        Rest(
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
    emit OrderChanged(marketId, id, newOrderId, lots * m.lotSize, expiry);
  }

  function cancelOrder(uint marketId, uint orderId) external nonReentrant {
    _cancelOrder(marketId, orderId, 0);
  }

  function _cancelOrder(uint marketId, uint orderId, uint onlyAccount) internal {
    uint32 id = orderId.toUint32();
    FifoBookLib.Book storage b = s._fifo[marketId];
    FifoBookLib.Order storage r = b.orders[id];
    uint accountId = r.accountId;
    if (r.lots == 0 || (onlyAccount != 0 && accountId != onlyAccount)) revert OB_InvalidOrder();
    _authorize(accountId);
    emit OrderRemoved(marketId, id, accountId, OrderRemoval.Cancelled);
    b.remove(id);
  }

  function cancelAllOrders(uint marketId, uint accountId) external nonReentrant {
    _authorize(accountId);
    s.purge(marketId, accountId, OrderRemoval.Cancelled);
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
  function onAct(uint accountId, address, address, bytes calldata data) external nonReentrant {
    _authorize(accountId);
    (CustodianAction action, bytes memory args) = abi.decode(data, (CustodianAction, bytes));
    if (action == CustodianAction.Place) {
      _placed(_delegate(abi.encodeCall(OnchainBookTaker.placeOrderFor, (accountId, args))));
    } else if (action == CustodianAction.Cancel) {
      (uint marketId, uint orderId) = abi.decode(args, (uint, uint));
      _cancelOrder(marketId, orderId, accountId);
    } else if (action == CustodianAction.Change) {
      (uint marketId, uint orderId, uint amount, uint64 expiry) = abi.decode(args, (uint, uint, uint, uint64));
      _changeOrder(marketId, orderId, amount, expiry, accountId);
    } else {
      s.purge(abi.decode(args, (uint)), accountId, OrderRemoval.Cancelled);
    }
  }

  /// @notice Anyone may purge an account's resting orders once they cannot fill: the account changed hands since it
  ///         posted, is in an auction, has withdrawn the book's allowance, or no longer holds the initial margin its
  ///         orders need (`OnchainBookLib.ordersCovered`). Returns whether it purged.
  function pokeOrders(uint marketId, uint accountId) external nonReentrant returns (bool) {
    if (!s.hasOrders(marketId, accountId)) return false;
    Market memory m = _market(marketId);
    FifoBookLib.Account storage a = s._fifo[marketId].accounts[accountId];
    if (
      subAccounts.ownerOf(accountId) == a.owner && !m.engine.liquidation().isAuctionLive(accountId)
        && (a.bids.length == 0 || _allowanceCovers(accountId, m.future, m.subId, true, m.lotSize))
        && (a.asks.length == 0 || _allowanceCovers(accountId, m.future, m.subId, false, m.lotSize))
        && s.ordersCovered(m, marketId, accountId)
    ) return false;
    s.purge(marketId, accountId, OrderRemoval.Purged);
    return true;
  }

  /// @dev Rest an order, with every check a resting order needs: the market takes them, the account is one a fill may
  ///      call (the market's engine, not in an auction, not a spline maker here), the book may move its position, and
  ///      it holds the initial margin for all of its resting orders.
  function _post(Market memory m, Rest memory q) internal returns (uint id) {
    OrderParams memory op = s.orderParams[q.marketId];
    FifoBookLib.Book storage b = s._fifo[q.marketId];
    if (op.maxOrders == 0) revert OB_OrdersDisabled();
    if (b.live >= op.maxOrders) revert OB_TooManyOrders();
    if (q.expiry != 0 && q.expiry <= block.timestamp) revert OB_Expired();
    if (q.reduceOnly) {
      uint room = _reducible(m, q.accountId, q.isBid);
      if (room == 0) revert OB_NotReducing();
      if (q.lots > room) q.lots = room;
    }
    if (q.lots < op.minLots) revert OB_InvalidOrder();
    if (s.isRegistered[q.marketId][q.accountId]) revert OB_MakerAccount();
    // Every fill calls into the account's manager: only the market's engine, never one the poster chose (as makers)
    if (address(subAccounts.manager(q.accountId)) != address(m.engine)) revert OB_WrongManager();
    if (m.engine.liquidation().isAuctionLive(q.accountId)) revert OB_AuctionLive();
    if (!_allowanceCovers(q.accountId, m.future, m.subId, q.isBid, q.lots * m.lotSize)) {
      revert OB_TakerAllowanceTooLow();
    }

    FifoBookLib.Account storage a = b.accounts[q.accountId];
    if (a.owner != q.owner) {
      // A previous owner's orders can never fill: clear them before the new owner's
      s.purge(q.marketId, q.accountId, OrderRemoval.Purged);
      a.owner = q.owner;
    }
    id = b.insert(q.accountId, q.isBid, q.tick, q.lots, q.expiry, q.reduceOnly);
    if (!s.ordersCovered(m, q.marketId, q.accountId)) revert OB_InsufficientMargin();
    emit OrderPosted(
      q.marketId, id, q.accountId, q.isBid, q.tick * m.tickSize, q.lots * m.lotSize, q.expiry, q.reduceOnly
    );
  }

  /// @dev Lots of the account's position a fill in this direction would reduce.
  function _reducible(Market memory m, uint accountId, bool buys) internal view returns (uint) {
    return s.reducible(subAccounts, m, accountId, buys);
  }

  /// @dev The market, refusing it once it is off or past its last trade time, as a take does.
  function _openMarket(uint marketId) internal view returns (Market memory m) {
    m = _market(marketId);
    if (!m.enabled) revert OB_MarketDisabled();
    if (block.timestamp >= m.lastTradeTime) revert OB_TradingClosed();
  }

  /////////////
  // Helpers //
  /////////////

  function _updateSpline(SplineUpdate calldata u) internal {
    Market storage m = _market(u.marketId);
    address owner_ = _authorize(u.accountId);
    if (!s.isRegistered[u.marketId][u.accountId]) revert OB_NotRegistered();
    if (!s.makerAllowed[owner_]) revert OB_MakerNotAllowed();
    if (u.ttl == 0 || u.ttl > m.maxTtl) revert OB_InvalidTtl();
    if (u.selfPriced) {
      if (u.ttl > s.maxSelfPricedTtl[u.marketId]) revert OB_InvalidTtl();
      if (u.offsetTicks <= 0) revert OB_InvalidMid();
    } else if (address(m.adapter) == address(0)) {
      revert OB_NoAdapter();
    }
    Region[] storage bid = s._curves[owner_][u.bidCurve];
    Region[] storage ask = s._curves[owner_][u.askCurve];
    if (bid.length == 0 || ask.length == 0) revert OB_InvalidCurve();
    // Best bid below best ask: 2 x half spread plus both first offsets must be positive.
    if (2 * uint(u.halfSpreadTicks) + bid[0].offsetTicks + ask[0].offsetTicks == 0) revert OB_CrossedSpline();

    Spline storage sp = s._splines[u.marketId][u.accountId];
    if (u.seq <= sp.seq) revert OB_StaleSeq();
    sp.offsetTicks = u.offsetTicks;
    sp.halfSpreadTicks = u.halfSpreadTicks;
    sp.bidCurve = u.bidCurve;
    sp.askCurve = u.askCurve;
    sp.skewTicksPerLot = u.skewTicksPerLot;
    sp.maxSkewTicks = u.maxSkewTicks;
    sp.refillLotsPerSecond = u.refillLotsPerSecond;
    sp.updatedAt = uint40(block.timestamp);
    sp.ttl = u.ttl;
    sp.seq = u.seq;
    sp.active = true;
    sp.owner = owner_;
    sp.selfPriced = u.selfPriced;
    delete s.cursors[u.marketId][u.accountId][true];
    delete s.cursors[u.marketId][u.accountId][false];
    emit SplineUpdated(u.marketId, u.accountId, u.seq);
  }

  function _delegate(bytes memory data) internal returns (bytes memory ret) {
    bool ok;
    (ok, ret) = taker.delegatecall(data);
    if (!ok) _bubble(ret);
  }

  /// @dev Run `data` in the taker engine and return its return data as this call's, unread. Its assembly `return`
  ///      ends the call at once: never from a function with a modifier that has code after `_`, such as
  ///      `nonReentrant`, which would never release its guard (seen 2026-11-30, every take after the first refused).
  function _forward(bytes memory data) internal {
    bytes memory ret = _delegate(data);
    assembly {
      return(add(ret, 32), mload(ret))
    }
  }

  function _bubble(bytes memory ret) internal pure {
    assembly {
      revert(add(ret, 32), mload(ret))
    }
  }

  function _market(uint marketId) internal view returns (Market storage) {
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

  ///////////
  // Views //
  ///////////

  function feeRecipient() external view returns (uint) {
    return s.feeRecipient;
  }

  /// @notice Minimum gas left before each settlement call (B5a, the 63/64 rule)
  function gasFloor() external view returns (uint) {
    return s.gasFloor;
  }

  /// @notice Cash (18 dp) charged per wei of priority fee per gas; 0 is off (B8)
  function priorityTaxRate() external view returns (uint) {
    return s.priorityTaxRate;
  }

  function nextMarketId() external view returns (uint) {
    return s.nextMarketId;
  }

  /// @notice The 13 static words v1's public getter returned
  function markets(uint marketId) external view returns (Market memory) {
    return s.markets[marketId];
  }

  function isRegistered(uint marketId, uint accountId) external view returns (bool) {
    return s.isRegistered[marketId][accountId];
  }

  function maxSelfPricedTtl(uint marketId) external view returns (uint32) {
    return s.maxSelfPricedTtl[marketId];
  }

  function indexFeedOf(uint marketId) external view returns (address) {
    return s.indexFeedOf[marketId];
  }

  function cursors(uint marketId, uint accountId, bool isBid) external view returns (uint64 consumedLots, uint40 at) {
    Cursor storage c = s.cursors[marketId][accountId][isBid];
    return (c.consumedLots, c.at);
  }

  function makerAllowed(address owner_) external view returns (bool) {
    return s.makerAllowed[owner_];
  }

  function orderParams(uint marketId) external view returns (uint32 minLots, uint32 maxOrders) {
    OrderParams storage p = s.orderParams[marketId];
    return (p.minLots, p.maxOrders);
  }

  function makers(uint marketId) external view returns (uint[] memory) {
    return s._makers[marketId];
  }

  function curve(address owner_, uint16 curveId) external view returns (Region[] memory) {
    return s._curves[owner_][curveId];
  }

  function order(uint marketId, uint orderId) external view returns (FifoBookLib.Order memory) {
    return s._fifo[marketId].orders[orderId.toUint32()];
  }

  /// @notice A resting level: its oldest and newest order and the lots resting there.
  function level(uint marketId, bool isBid, uint tick) external view returns (FifoBookLib.Level memory) {
    return (isBid ? s._fifo[marketId].bids : s._fifo[marketId].asks).levels[tick];
  }

  /// @notice The first resting level from `fromTick` inclusive, worsening: down the bids, up the asks. Walk the depth
  ///         from the top with `fromTick` max (bids) or 0 (asks), then the found tick -1 / +1.
  function nextLevel(uint marketId, bool isBid, uint fromTick) external view returns (bool found, uint tick) {
    return s._fifo[marketId].next(isBid, fromTick);
  }

  function ordersOf(uint marketId, uint accountId) external view returns (uint32[] memory bids, uint32[] memory asks) {
    FifoBookLib.Account storage a = s._fifo[marketId].accounts[accountId];
    return (a.bids, a.asks);
  }

  function liveOrders(uint marketId) external view returns (uint) {
    return s._fifo[marketId].live;
  }
}
