// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {SubAccounts} from "../src/SubAccounts.sol";
import {FutureAsset} from "../src/assets/FutureAsset.sol";
import {ChainlinkSpotFeed, IAggregatorV3} from "../src/feeds/ChainlinkSpotFeed.sol";
import {MarginEngine} from "../src/risk-managers/MarginEngine.sol";
import {NumoForwardFeed} from "../src/feeds/NumoForwardFeed.sol";
import {NumoSpotFeed} from "../src/feeds/NumoSpotFeed.sol";
import {IFutureAsset} from "../src/interfaces/IFutureAsset.sol";
import {IFutureAssetV3} from "../src/interfaces/IFutureAssetV3.sol";
import {ISpotFeed} from "../src/interfaces/ISpotFeed.sol";
import {IForwardFeed} from "../src/interfaces/IForwardFeed.sol";
import {IMarginEngine} from "../src/interfaces/IMarginEngine.sol";

import {Utils, IOwnable2Step} from "./utils.sol";

interface ITradeModuleFuturesMxnb {
  function quoteAsset() external view returns (address);
  function owner() external view returns (address);
  function isDatedFutureAsset(address asset) external view returns (bool);
}

interface IOnchainBookMxnb {
  function owner() external view returns (address);
  function nextMarketId() external view returns (uint);
}

/**
 * @title DeployMxnbFuture
 *
 * @dev The MXNB-31DEC26 future (decided 2026-12-15): a new FutureAsset on a NEW market of MarginEngine v2 (market 3,
 *      MXN), traded on the v3 OnchainBook. American terms: USDC per MXNB, one contract CONTRACT_SIZE MXNB (1,000),
 *      orders in lots of 100 MXNB, VM in USDC. Margin IM 15% / MM 10%, as EURC's. Uncapped (owner's decision).
 *
 * @dev THE INDEX is Chainlink MXN / USD on Base (0x9e8E…00bd, 8 decimals), read through a ChainlinkSpotFeed with a
 *      3-hour staleness limit, as market 2's EURC spot feed. It is fiat MXN, not MXNB: on 2026-12-15 MXNB traded about
 *      1% rich to it on Aerodrome. Measured on 2026-12-15: updates every 12 minutes at the median, at most 1 hour apart,
 *      weekends included (432 rounds, 10 days). The same feed is market 3's spot feed: the engine reads every held
 *      market's spot feed for margin (MarginEngine._getMarketMargin), so market 3 must have one before anything fills.
 *
 * @dev DEPLOYED CLOSED. The future has cap 0, is on no market and not on the TradeModule. Three vault batches follow:
 *      SETUP     accept the future, its forward feed and the index feed; createMarket("MXN") (must come out 3);
 *                setOraclesForMarket(3, index, 0, 0); whitelistAsset(future, 3, Future); setFutureMarginRequirements.
 *      ENABLE    the future on the TradeModule, then its cap (uncapped).
 *      BOOK      createMarket on the v3 OnchainBook (disabled), its params, the self-priced TTL cap, order params.
 *                The book's market id is read at deploy (nextMarketId) and re-checked by the proposer.
 *
 * @dev EXPIRY 2026-12-31 16:00 UTC (1798732800): cNGN holds 14:00 and EURC 15:00 (a shared subId couples close-outs).
 *      Last trade 15:30. Fixing parameters are EURC v3's production values: window 30 min, max sample gap 2 min,
 *      recovery delay 1 h, feed timelock 24 h.
 *
 * Usage (a fresh keystore account, or a used one named in USED_DEPLOYER):
 *   FORWARD_SIGNER=<forward key> FUTURE_OI_UNCAPPED=true forge script scripts/deploy-mxnb-future.s.sol \
 *     --rpc-url $BASE_RPC_URL --account <keystore> --broadcast
 */
contract DeployMxnbFuture is Utils {
  uint public constant UNCAPPED = type(uint).max;
  string internal constant ARTIFACT_NAME = "MXNB_FUTURE";
  string internal constant VAULT_ACTIONS_NAME = "MXNB_FUTURE_VAULT_ACTIONS";
  string internal constant ENABLE_ACTIONS_NAME = "MXNB_FUTURE_ENABLE_VAULT_ACTIONS";
  string internal constant BOOK_ACTIONS_NAME = "MXNB_FUTURE_BOOK_VAULT_ACTIONS";

  address internal constant EXPECTED_VAULT = 0x1dcA42ab54Bd3862853A821F84B29BF65245F435;
  address internal constant FORGE_DEFAULT_SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;
  /// @dev v2 lists NGN (1) and EUR (2); SETUP's createMarket makes MXN 3
  uint internal constant MARKETS_BEFORE = 2;
  uint internal constant MARKET_ID = 3;
  string internal constant MARKET_NAME = "MXN";

  /// @dev Chainlink MXN / USD on Base (USD per MXN, 8 dp), and its staleness limit: market 2's EURC feed's (3 h)
  address internal constant MXN_USD_AGGREGATOR = 0x9e8Ee77c76d4fa41306056D1C3196AF5da1600bd;
  uint64 internal constant INDEX_HEARTBEAT = 3 hours;

  uint64 internal constant DEFAULT_EXPIRY = 1798732800; // Thu 2026-12-31 16:00 UTC
  uint internal constant DEFAULT_CONTRACT_SIZE = 1_000e18;
  uint internal constant DEFAULT_FUTURE_IM_REQ = 0.15e18;
  uint internal constant DEFAULT_FUTURE_MM_REQ = 0.1e18;
  /// @dev MXN's rate over USD's, about 3.5% a year (Banxico ~7.25% over US bills ~3.75%): the forward without a book
  ///      is index / (1 + carry x tau). Over 16 days it moves the initial mark by ~0.15%.
  int internal constant DEFAULT_CARRY = 0.035e18;

  uint internal constant MAX_MARK_DEVIATION = 0.02e18;
  uint internal constant MAX_MARK_DELAY = 10 minutes;
  uint internal constant MAX_MARK_INDEX_DEVIATION = 0.03e18;
  uint internal constant MIN_MARK_INDEX_DEVIATION = 0.005e18;
  uint internal constant BAND_NARROWING_PERIOD = 14 days;
  uint internal constant MIN_MARK_INTERVAL = 1 hours;
  uint64 internal constant FORWARD_HEARTBEAT = 2 hours;

  uint internal constant DEFAULT_FEED_TIMELOCK = 24 hours;
  uint internal constant DEFAULT_FIXING_WINDOW = 30 minutes;
  uint internal constant DEFAULT_MAX_SAMPLE_GAP = 2 minutes;
  uint internal constant DEFAULT_RECOVERY_DELAY = 1 hours;

  uint internal constant DEFAULT_INITIAL_MARK_TOLERANCE = 0.01e18;
  uint internal constant MAX_CARRY = 0.2e18;
  /// @dev USD per MXN: 0.05 on 2026-12-15; a value outside this is not MXN / USD
  uint internal constant MIN_INDEX = 0.03e18;
  uint internal constant MAX_INDEX = 0.08e18;

  /// @dev The v3 book's market: tick 1e-6 USDC (~0.2 bp at 0.05), lot 100 MXNB (0.1 contract), 2 lots minimum,
  ///      fee 5 bps (EURC's), cNGN's take age, TTL and maker count; opened disabled
  uint internal constant BOOK_TICK = 1e12;
  uint internal constant BOOK_LOT = 0.1e18;
  uint internal constant BOOK_TAKER_FEE = 0.0005e18;
  uint32 internal constant BOOK_TAKE_MAX_AGE = 1;
  uint32 internal constant BOOK_MAX_TTL = 3600;
  uint16 internal constant BOOK_MAX_MAKERS = 10;
  uint32 internal constant BOOK_SELF_PRICED_TTL_CAP = 60;
  uint32 internal constant BOOK_MIN_LOTS = 2;
  uint32 internal constant BOOK_MAX_ORDERS = 1000;

  struct Params {
    address subAccounts;
    address vault;
    address engine;
    address cash;
    address tradeModule;
    address book;
    address cngnIndexFeed;
    uint bookMarketId;
    uint64 expiry;
    uint64 lastTradeTime;
    uint contractSize;
    uint initialMark;
    int carry;
    uint initialMarkTolerance;
    uint imReq;
    uint mmReq;
    uint futureOICap;
    uint feedTimelock;
    uint fixingWindow;
    uint maxSampleGap;
    uint recoveryDelay;
    address forwardSigner;
  }

  struct Deployment {
    ChainlinkSpotFeed indexFeed;
    FutureAsset future;
    NumoForwardFeed forwardFeed;
    uint96 subId;
  }

  function run() external {
    Params memory params = loadParams();
    checkDeployer(params, msg.sender, vm.getNonce(msg.sender), vm.envOr("USED_DEPLOYER", address(0)));

    vm.startBroadcast();
    Deployment memory d = deploy(params);
    vm.stopBroadcast();

    assertDeployment(d, params);
    _writeArtifacts(d, params);
  }

  // ---------------------------------------------------------------------------------------------
  // inputs
  // ---------------------------------------------------------------------------------------------

  function loadParams() public view returns (Params memory params) {
    params = loadChainParams();
    params.expiry = uint64(vm.envOr("EXPIRY", uint(params.expiry)));
    params.fixingWindow = vm.envOr("FIXING_WINDOW", params.fixingWindow);
    params.lastTradeTime = uint64(vm.envOr("LAST_TRADE_TIME", uint(params.expiry - params.fixingWindow)));
    params.contractSize = vm.envOr("CONTRACT_SIZE", params.contractSize);
    params.carry = vm.envOr("CARRY", params.carry);
    params.initialMarkTolerance = vm.envOr("INITIAL_MARK_TOLERANCE", params.initialMarkTolerance);
    params.imReq = vm.envOr("FUTURE_IM_REQ", params.imReq);
    params.mmReq = vm.envOr("FUTURE_MM_REQ", params.mmReq);
    params.futureOICap = resolveOICap(vm.envOr("FUTURE_OI_UNCAPPED", false), vm.envOr("FUTURE_OI_CAP", uint(0)));
    params.feedTimelock = vm.envOr("FEED_TIMELOCK", params.feedTimelock);
    params.maxSampleGap = vm.envOr("MAX_SAMPLE_GAP", params.maxSampleGap);
    params.recoveryDelay = vm.envOr("RECOVERY_DELAY", params.recoveryDelay);
    params.forwardSigner = vm.envAddress("FORWARD_SIGNER");
    params.initialMark = vm.envOr("INITIAL_MARK", fairForward(params));

    checkParams(params);
  }

  /// @dev Exactly one of a cap or "uncapped": never a silent default either way.
  function resolveOICap(bool uncapped, uint cap) public pure returns (uint) {
    if (uncapped == (cap != 0)) revert("set exactly one of FUTURE_OI_CAP or FUTURE_OI_UNCAPPED=true");
    return uncapped ? UNCAPPED : cap;
  }

  /// @dev Chain reads and defaults; no environment, no checks. The fork test builds on this.
  function loadChainParams() public view returns (Params memory params) {
    string memory v2 = _readDeploymentFile("MARGIN_ENGINE_V2");
    params.subAccounts = vm.parseJsonAddress(_readDeploymentFile("core"), ".subAccounts");
    params.vault = EXPECTED_VAULT;
    params.engine = vm.parseJsonAddress(v2, ".manager");
    params.cash = vm.parseJsonAddress(v2, ".cash");
    params.tradeModule = vm.parseJsonAddress(v2, ".tradeModule");
    params.cngnIndexFeed = vm.parseJsonAddress(v2, ".indexFeed");
    params.book = vm.parseJsonAddress(_readDeploymentFile("ONCHAIN_BOOK_V3"), ".book");
    params.bookMarketId = IOnchainBookMxnb(params.book).nextMarketId();

    params.expiry = DEFAULT_EXPIRY;
    params.fixingWindow = DEFAULT_FIXING_WINDOW;
    params.lastTradeTime = DEFAULT_EXPIRY - uint64(DEFAULT_FIXING_WINDOW);
    params.contractSize = DEFAULT_CONTRACT_SIZE;
    params.carry = DEFAULT_CARRY;
    params.initialMarkTolerance = DEFAULT_INITIAL_MARK_TOLERANCE;
    params.imReq = DEFAULT_FUTURE_IM_REQ;
    params.mmReq = DEFAULT_FUTURE_MM_REQ;
    params.feedTimelock = DEFAULT_FEED_TIMELOCK;
    params.maxSampleGap = DEFAULT_MAX_SAMPLE_GAP;
    params.recoveryDelay = DEFAULT_RECOVERY_DELAY;
  }

  function checkDeployer(Params memory params, address deployer, uint nonce, address usedDeployer) public view {
    if (deployer == FORGE_DEFAULT_SENDER) revert("run with --account <keystore> (or --private-key): no sender given");
    if (nonce > 1 && deployer != usedDeployer) {
      revert("deployer key must be single use: it has sent transactions before (name it in USED_DEPLOYER to accept)");
    }
    if (deployer == params.vault) revert("deployer is the vault");
    if (NumoSpotFeed(params.cngnIndexFeed).isSigner(deployer)) revert("deployer signs the cNGN index");
    if (deployer == params.forwardSigner) revert("deployer signs the forward");
  }

  /// @dev Each check is a way the deployment lands and then cannot be attached, trade, or settle.
  function checkParams(Params memory params) public view {
    if (params.subAccounts.code.length == 0) revert("subAccounts has no code - wrong chain?");
    if (MXN_USD_AGGREGATOR.code.length == 0) revert("MXN / USD aggregator has no code - wrong chain?");
    MarginEngine engine = MarginEngine(params.engine);
    if (engine.owner() != params.vault) revert("v2 engine is not owned by the vault");
    if (engine.lastMarketId() != MARKETS_BEFORE) revert("v2 must list exactly NGN and EUR: MXN would not be market 3");
    if (address(engine.cashAsset()) != params.cash) revert("engine cash is not the artifact's");
    if (ITradeModuleFuturesMxnb(params.tradeModule).quoteAsset() != params.cash) revert("trade module quote is not cash");
    if (ITradeModuleFuturesMxnb(params.tradeModule).owner() != params.vault) revert("trade module not owned by vault");
    if (IOnchainBookMxnb(params.book).owner() != params.vault) revert("book not owned by the vault");

    if (params.fixingWindow < 15 minutes || params.fixingWindow > 1 days) revert("FIXING_WINDOW out of range");
    if (params.maxSampleGap < 1 minutes || params.maxSampleGap * 4 > params.fixingWindow) {
      revert("MAX_SAMPLE_GAP: 1 minute to a quarter of the window");
    }
    if (params.recoveryDelay > 6 hours) revert("RECOVERY_DELAY over the contract's 6-hour bound");
    if (params.feedTimelock < 1 hours) revert("FEED_TIMELOCK under an hour");

    if (params.expiry <= block.timestamp + params.fixingWindow) revert("expiry too soon");
    if (params.lastTradeTime >= params.expiry || params.lastTradeTime > params.expiry - params.fixingWindow) {
      revert("last trade must be no later than the fixing window's start");
    }
    _checkNoSharedSeries(engine, params.expiry);
    if (params.contractSize == 0) revert("CONTRACT_SIZE is zero");
    if (BOOK_LOT > 1e18) revert("lot over one contract");
    if (params.futureOICap != UNCAPPED && (params.futureOICap == 0 || params.futureOICap % 2e18 != 0)) {
      revert("FUTURE_OI_CAP must be a positive, even number of whole contracts (it counts both sides)");
    }
    if (params.mmReq == 0 || params.mmReq > params.imReq || params.imReq >= 1e18) {
      revert("futures margin: need 0 < MM <= IM < 100%");
    }
    if (params.mmReq < 0.01e18) revert("FUTURE_MM_REQ under 1%: give it 18dp (0.04e18 for 4%)");

    if (params.forwardSigner == address(0)) revert("FORWARD_SIGNER is zero");
    if (params.forwardSigner == params.vault) revert("FORWARD_SIGNER must not be the vault");
    if (NumoSpotFeed(params.cngnIndexFeed).isSigner(params.forwardSigner)) {
      revert("FORWARD_SIGNER must not also sign the cNGN index");
    }
    uint ref = referencePrice();
    if (ref < MIN_INDEX || ref > MAX_INDEX) revert("reference is not a USD per MXN price");
    if (params.carry > int(MAX_CARRY) || params.carry < -int(MAX_CARRY)) revert("CARRY over 20% a year either way");
    if (params.initialMark == 0) revert("INITIAL_MARK is zero");
    if (params.initialMarkTolerance == 0 || params.initialMarkTolerance > MAX_MARK_INDEX_DEVIATION) {
      revert("INITIAL_MARK_TOLERANCE out of range");
    }
    if (_outside(params.initialMark, fairForward(params), params.initialMarkTolerance)) {
      revert("INITIAL_MARK is outside the band around index / (1 + carry * tau)");
    }
  }

  function _checkNoSharedSeries(MarginEngine engine, uint64 expiry) internal view {
    for (uint id = 1; id <= engine.lastMarketId(); ++id) {
      IFutureAsset other = IFutureAsset(address(engine.assetMap(id, IMarginEngine.AssetType.Future)));
      if (address(other) == address(0)) continue;
      if (other.futureContracts(uint96(expiry)).listed) {
        revert("EXPIRY is a series another market lists: closeOutExpired would couple them");
      }
    }
  }

  /// @dev USD per MXN, 18 dp, read the way the index feed will read it (fresh within INDEX_HEARTBEAT)
  function referencePrice() public view returns (uint) {
    (, int answer,, uint updatedAt,) = IAggregatorV3(MXN_USD_AGGREGATOR).latestRoundData();
    if (answer <= 0) revert("MXN / USD answered nothing");
    if (block.timestamp > updatedAt + INDEX_HEARTBEAT) revert("MXN / USD is stale");
    return uint(answer) * 1e18 / 10 ** IAggregatorV3(MXN_USD_AGGREGATOR).decimals();
  }

  function fairForward(Params memory params) public view returns (uint) {
    uint ref = referencePrice();
    int tau = int(uint(params.expiry - block.timestamp));
    int denominator = 1e18 + params.carry * tau / 365 days;
    if (denominator <= 0) revert("carry x tau at or under -100%");
    return ref * 1e18 / uint(denominator);
  }

  function _outside(uint price, uint reference_, uint band) internal pure returns (bool) {
    uint diff = price > reference_ ? price - reference_ : reference_ - price;
    return diff * 1e18 > reference_ * band;
  }

  // ---------------------------------------------------------------------------------------------
  // deployment: public so the fork test deploys exactly what the script deploys
  // ---------------------------------------------------------------------------------------------

  function deploy(Params memory params) public returns (Deployment memory d) {
    MarginEngine engine = MarginEngine(params.engine);
    d.indexFeed = new ChainlinkSpotFeed(IAggregatorV3(MXN_USD_AGGREGATOR), INDEX_HEARTBEAT);

    d.future = new FutureAsset(SubAccounts(params.subAccounts), params.contractSize, d.indexFeed, params.feedTimelock);
    d.future.setWhitelistManager(address(engine), true);
    d.future.setTotalPositionCap(engine, 0);
    d.future.setMarkBounds(MAX_MARK_DEVIATION, MAX_MARK_DELAY);
    d.forwardFeed = new NumoForwardFeed(d.indexFeed);
    d.forwardFeed.setHeartbeat(FORWARD_HEARTBEAT);
    d.forwardFeed.addSigner(params.forwardSigner, true);
    d.forwardFeed.setRequiredSigners(1);
    d.future.setForwardFeed(IForwardFeed(address(d.forwardFeed)), MIN_MARK_INTERVAL);
    d.future.setIndexParams(
      MAX_MARK_INDEX_DEVIATION,
      MIN_MARK_INDEX_DEVIATION,
      BAND_NARROWING_PERIOD,
      params.fixingWindow,
      params.maxSampleGap,
      params.recoveryDelay
    );
    d.subId = d.future.setContract(params.expiry, params.lastTradeTime, params.initialMark);

    d.future.transferOwnership(params.vault);
    d.forwardFeed.transferOwnership(params.vault);
    d.indexFeed.transferOwnership(params.vault);
  }

  function ownedContracts(Deployment memory d) public pure returns (address[] memory owned) {
    owned = new address[](3);
    owned[0] = address(d.future);
    owned[1] = address(d.forwardFeed);
    owned[2] = address(d.indexFeed);
  }

  // ---------------------------------------------------------------------------------------------
  // postconditions
  // ---------------------------------------------------------------------------------------------

  function assertDeployment(Deployment memory d, Params memory params) public view {
    address[] memory owned = ownedContracts(d);
    for (uint i = 0; i < owned.length; i++) {
      if (IOwnable2Step(owned[i]).pendingOwner() != params.vault) revert("contract not nominated to vault");
    }
    MarginEngine engine = MarginEngine(params.engine);
    if (address(d.indexFeed.aggregator()) != MXN_USD_AGGREGATOR) revert("index aggregator");
    if (d.indexFeed.heartbeat() != INDEX_HEARTBEAT) revert("index heartbeat");
    (uint spot,) = d.indexFeed.getSpot();
    if (spot != referencePrice()) revert("index does not read MXN / USD");
    if (d.future.contractSize() != params.contractSize) revert("contract size");
    if (!d.future.whitelistedManager(address(engine))) revert("future does not whitelist the engine");
    if (d.future.totalPositionCap(engine) != 0) revert("future must deploy closed (cap 0)");
    if (address(d.future.indexFeed()) != address(d.indexFeed)) revert("future index not the MXN index");
    if (d.future.feedTimelock() != params.feedTimelock) revert("feed timelock");
    IFutureAssetV3.FixingParams memory sf = d.future.seriesFixing(d.subId);
    if (sf.fixingWindow != params.fixingWindow || sf.maxSampleGap != params.maxSampleGap) revert("series fixing");
    if (sf.recoveryDelay != params.recoveryDelay) revert("series recovery delay");
    if (address(d.future.forwardFeed()) != address(d.forwardFeed)) revert("future does not read the forward feed");
    if (address(d.forwardFeed.spotFeed()) != address(d.indexFeed)) revert("forward feed is not on the index");
    if (!d.forwardFeed.isSigner(params.forwardSigner)) revert("forward feed missing its signer");
    if (d.forwardFeed.isSigner(msg.sender)) revert("deployer signs the forward feed");
    IFutureAsset.FutureContract memory c = d.future.futureContracts(d.subId);
    if (!c.listed || c.expiry != params.expiry || c.markPrice != params.initialMark) revert("contract not listed");
    if (c.lastTradeTime != params.lastTradeTime) revert("last trade time");
    if (d.subId != params.expiry) revert("subId is not the expiry");

    // Nothing the vault owns is changed by the deployer.
    if (engine.lastMarketId() != MARKETS_BEFORE) revert("engine markets changed before the vault batch");
    if (ITradeModuleFuturesMxnb(params.tradeModule).isDatedFutureAsset(address(d.future))) {
      revert("future on the TradeModule before enable");
    }
  }

  // ---------------------------------------------------------------------------------------------
  // artifacts
  // ---------------------------------------------------------------------------------------------

  function _writeArtifacts(Deployment memory d, Params memory params) internal {
    string memory obj = "mxnb-future";
    vm.serializeAddress(obj, "future", address(d.future));
    vm.serializeAddress(obj, "indexFeed", address(d.indexFeed));
    vm.serializeAddress(obj, "indexAggregator", MXN_USD_AGGREGATOR);
    vm.serializeUint(obj, "indexHeartbeat", INDEX_HEARTBEAT);
    vm.serializeAddress(obj, "forwardFeed", address(d.forwardFeed));
    vm.serializeAddress(obj, "forwardSigner", params.forwardSigner);
    vm.serializeAddress(obj, "deployer", msg.sender);
    vm.serializeUint(obj, "deployerNonce", vm.getNonce(msg.sender));
    vm.serializeAddress(obj, "manager", params.engine);
    vm.serializeString(obj, "symbol", "MXNB-31DEC26");
    vm.serializeString(obj, "units", "USDC per MXNB; contractSize in MXNB; VM in USDC cash");
    vm.serializeUint(obj, "futureMMReq", params.mmReq);
    vm.serializeUint(obj, "futureIMReq", params.imReq);
    vm.serializeUint(obj, "maxMarkDeviation", MAX_MARK_DEVIATION);
    vm.serializeUint(obj, "maxMarkDelay", MAX_MARK_DELAY);
    vm.serializeUint(obj, "maxMarkIndexDeviation", MAX_MARK_INDEX_DEVIATION);
    vm.serializeUint(obj, "minMarkIndexDeviation", MIN_MARK_INDEX_DEVIATION);
    vm.serializeUint(obj, "bandNarrowingPeriod", BAND_NARROWING_PERIOD);
    vm.serializeUint(obj, "feedTimelock", params.feedTimelock);
    vm.serializeUint(obj, "fixingWindow", params.fixingWindow);
    vm.serializeUint(obj, "maxSampleGap", params.maxSampleGap);
    vm.serializeUint(obj, "recoveryDelay", params.recoveryDelay);
    vm.serializeUint(obj, "minMarkInterval", MIN_MARK_INTERVAL);
    vm.serializeUint(obj, "forwardHeartbeat", FORWARD_HEARTBEAT);
    vm.serializeUint(obj, "marketId", MARKET_ID);
    vm.serializeAddress(obj, "book", params.book);
    vm.serializeUint(obj, "bookMarketId", params.bookMarketId);
    vm.serializeUint(obj, "bookTick", BOOK_TICK);
    vm.serializeUint(obj, "bookLot", BOOK_LOT);
    vm.serializeUint(obj, "bookTakerFee", BOOK_TAKER_FEE);
    vm.serializeUint(obj, "bookTakeMaxAge", BOOK_TAKE_MAX_AGE);
    vm.serializeUint(obj, "bookMaxTtl", BOOK_MAX_TTL);
    vm.serializeUint(obj, "bookMaxMakers", BOOK_MAX_MAKERS);
    vm.serializeUint(obj, "bookSelfPricedTtlCap", BOOK_SELF_PRICED_TTL_CAP);
    vm.serializeUint(obj, "bookMinLots", BOOK_MIN_LOTS);
    vm.serializeUint(obj, "bookMaxOrders", BOOK_MAX_ORDERS);
    vm.serializeUint(obj, "subId", d.subId);
    vm.serializeUint(obj, "expiry", params.expiry);
    // listing marks the series at this time: a mark after it is the keeper's
    vm.serializeUint(obj, "listedAt", d.future.futureContracts(d.subId).lastMarkTime);
    vm.serializeUint(obj, "lastTradeTime", params.lastTradeTime);
    vm.serializeUint(obj, "contractSize", params.contractSize);
    vm.serializeUint(obj, "initialMark", params.initialMark);
    vm.serializeInt(obj, "carry", params.carry);
    vm.serializeUint(obj, "referenceAtDeploy", referencePrice());
    vm.serializeAddress(obj, "cash", params.cash);
    vm.serializeAddress(obj, "tradeModule", params.tradeModule);
    string memory json = vm.serializeUint(obj, "futureOICap", params.futureOICap);
    _writeToDeployments(ARTIFACT_NAME, json);

    _writeToDeployments(VAULT_ACTIONS_NAME, vaultActionsJson(d, params));
    _writeToDeployments(ENABLE_ACTIONS_NAME, enableActionsJson(d, params));
    _writeToDeployments(BOOK_ACTIONS_NAME, bookActionsJson(d, params));
  }

  // ---------------------------------------------------------------------------------------------
  // vault actions: each (to, data), so the fork test sends exactly what the vault will
  // ---------------------------------------------------------------------------------------------

  struct Action {
    string description;
    address to;
    bytes data;
  }

  /// @dev Accept the three; create market 3 and give it the index as its spot feed BEFORE the future is on it (the
  ///      engine reads a held market's spot feed for margin); list the future; set its margin. Opens nothing.
  function vaultActions(Deployment memory d, Params memory params) public pure returns (Action[] memory a) {
    address[] memory owned = ownedContracts(d);
    a = new Action[](7);
    for (uint i = 0; i < owned.length; i++) {
      a[i] = Action("acceptOwnership() [MXNB future]", owned[i], abi.encodeWithSignature("acceptOwnership()"));
    }
    a[3] = Action(
      "engineV2.createMarket(MXN) [becomes market 3]",
      params.engine,
      abi.encodeWithSignature("createMarket(string)", MARKET_NAME)
    );
    a[4] = Action(
      "engineV2.setOraclesForMarket(3, mxnIndex, 0, 0) [MXN / USD as market 3's spot]",
      params.engine,
      abi.encodeWithSignature(
        "setOraclesForMarket(uint256,address,address,address)", MARKET_ID, address(d.indexFeed), address(0), address(0)
      )
    );
    a[5] = Action(
      "engineV2.whitelistAsset(mxnbFuture, 3, Future) [cap 0]",
      params.engine,
      abi.encodeWithSignature(
        "whitelistAsset(address,uint256,uint8)", address(d.future), MARKET_ID, uint8(IMarginEngine.AssetType.Future)
      )
    );
    a[6] = Action(
      string.concat(
        "engineV2.setFutureMarginRequirements(3, ",
        vm.toString(params.mmReq),
        ", ",
        vm.toString(params.imReq),
        ") [MXN futures MM / IM]"
      ),
      params.engine,
      abi.encodeWithSignature("setFutureMarginRequirements(uint256,uint256,uint256)", MARKET_ID, params.mmReq, params.imReq)
    );
  }

  /// @dev TradeModule first: until it is registered a fill carries no price; with the cap still 0 nothing fills between.
  function enableActions(Deployment memory d, Params memory params) public pure returns (Action[] memory a) {
    a = new Action[](2);
    a[0] = Action(
      "tradeModule.setDatedFutureAsset(mxnbFuture, true) [fills carry their price to the future]",
      params.tradeModule,
      abi.encodeWithSignature("setDatedFutureAsset(address,bool)", address(d.future), true)
    );
    a[1] = Action(
      string.concat("mxnbFuture.setTotalPositionCap(engineV2, ", vm.toString(params.futureOICap), ") [opens it]"),
      address(d.future),
      abi.encodeWithSignature("setTotalPositionCap(address,uint256)", params.engine, params.futureOICap)
    );
  }

  /// @dev The series on the v3 book as market `bookMarketId`, disabled; enabling is its own step, after a maker quotes.
  function bookActions(Deployment memory d, Params memory params) public pure returns (Action[] memory a) {
    string memory id = vm.toString(params.bookMarketId);
    a = new Action[](4);
    a[0] = Action(
      string.concat("book.createMarket(mxnbFuture, ", vm.toString(uint(d.subId)), ", engineV2, 0, 1e12, 0.1e18) [market ", id, "]"),
      params.book,
      abi.encodeWithSignature(
        "createMarket(address,uint96,address,address,uint256,uint256)",
        address(d.future),
        d.subId,
        params.engine,
        address(0),
        BOOK_TICK,
        BOOK_LOT
      )
    );
    a[1] = Action(
      string.concat("book.setMarketParams(", id, ", 5 bps, 1, 3600, 10, false) [disabled]"),
      params.book,
      abi.encodeWithSignature(
        "setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)",
        params.bookMarketId,
        BOOK_TAKER_FEE,
        BOOK_TAKE_MAX_AGE,
        BOOK_MAX_TTL,
        BOOK_MAX_MAKERS,
        false
      )
    );
    a[2] = Action(
      string.concat("book.setSelfPricedTtlCap(", id, ", 60)"),
      params.book,
      abi.encodeWithSignature("setSelfPricedTtlCap(uint256,uint32)", params.bookMarketId, BOOK_SELF_PRICED_TTL_CAP)
    );
    a[3] = Action(
      string.concat("book.setOrderParams(", id, ", 2, 1000)"),
      params.book,
      abi.encodeWithSignature("setOrderParams(uint256,uint32,uint32)", params.bookMarketId, BOOK_MIN_LOTS, BOOK_MAX_ORDERS)
    );
  }

  function vaultActionsJson(Deployment memory d, Params memory params) public pure returns (string memory) {
    return _json(vaultActions(d, params));
  }

  function enableActionsJson(Deployment memory d, Params memory params) public pure returns (string memory) {
    return _json(enableActions(d, params));
  }

  function bookActionsJson(Deployment memory d, Params memory params) public pure returns (string memory) {
    return _json(bookActions(d, params));
  }

  function _json(Action[] memory a) internal pure returns (string memory json) {
    json = "[";
    for (uint i = 0; i < a.length; i++) {
      json = string.concat(json, i == 0 ? "" : ",", _action(a[i].description, a[i].to, a[i].data));
    }
    json = string.concat(json, "]");
  }

  /// @dev Digest is keccak(to ‖ keccak(data)), as the v2 scripts'.
  function _action(string memory description, address to, bytes memory data) internal pure returns (string memory) {
    return string.concat(
      '{"description":"',
      description,
      '","to":"',
      vm.toString(to),
      '","value":"0","data":"',
      vm.toString(data),
      '","digest":"',
      vm.toString(keccak256(abi.encodePacked(to, keccak256(data)))),
      '"}'
    );
  }
}
