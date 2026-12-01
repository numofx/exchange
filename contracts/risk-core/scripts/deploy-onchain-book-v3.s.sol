// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import {SubAccounts} from "../src/SubAccounts.sol";
import {ISubAccounts} from "../src/interfaces/ISubAccounts.sol";
import {IAsset} from "../src/interfaces/IAsset.sol";
import {IFutureAsset} from "../src/interfaces/IFutureAsset.sol";
import {IFutureAssetV3} from "../src/interfaces/IFutureAssetV3.sol";
import {IMarginEngine} from "../src/interfaces/IMarginEngine.sol";
import {IManager} from "../src/interfaces/IManager.sol";
import {FutureAsset} from "../src/assets/FutureAsset.sol";
import {MarginEngine} from "../src/risk-managers/MarginEngine.sol";
import {StreamsIndexAdapter} from "../src/feeds/StreamsIndexAdapter.sol";
import {EurcIndexFeed} from "../src/feeds/EurcIndexFeed.sol";
import {OnchainBook, IOnchainBookManager} from "../src/periphery/OnchainBook.sol";
import {OnchainBookDeployer} from "../src/periphery/OnchainBookDeployer.sol";
import {OnchainBookRouter, IRouterCash} from "../src/periphery/OnchainBookRouter.sol";

import {Utils} from "./utils.sol";

interface ITradeModuleV3 {
  function feeRecipient() external view returns (uint);
  function matching() external view returns (address);
}

/**
 * @title DeployOnchainBookV3
 *
 * @dev OnchainBook v3 (resting FIFO orders matched with splines in one take; docs/onchain-book-v3-spec.md) with its
 *      router: ONE book for both pairs (owner, 2026-12-01: the Phoenix shape, one program with a book per market),
 *      replacing the v2 EURC book (ONCHAIN_BOOK_V2) and the cNGN book (ONCHAIN_BOOK_CNGN), which stay on chain and are
 *      disabled by the vault once the makers have moved.
 *
 *        market 1  EURC on the EURC FutureAsset v3 (EURC_FUTURE_V3.json), EURC_EXPIRY, priced off its adapter
 *        market 2  cNGN on the cNGN FutureAsset (MARGIN_ENGINE_V2.json), CNGN_EXPIRY, no adapter (self-priced only)
 *
 *      Both under MarginEngine v2, one cash asset, one fee account (the TradeModule's, read live): each is checked.
 *      Each market is created as its pair's v2 script created it (deploy-onchain-book.s.sol, -cngn.s.sol), with the
 *      same checks; what is new is the resting orders' minimum and cap (setOrderParams), set while the deployer owns
 *      the book, as the self-priced cap.
 *
 * @dev DEPLOYED CLOSED. Both markets `enabled = false`, the book nominated to the vault. Setup (VAULT_ACTIONS): accept
 *      ownership, allow both makers. Enable (ENABLE_VAULT_ACTIONS): each market's parameters with `enabled = true`.
 *      Writes ONCHAIN_BOOK_V3*.json and refuses to overwrite them.
 *
 * @dev The fees have no default (the instruments registry's, checked again by the proposer), nor do the makers' owners.
 *
 * Usage (a fresh key, or a used one named in USED_DEPLOYER):
 *   EURC_EXPIRY=1798729200 CNGN_EXPIRY=1798725600 EURC_TAKER_FEE_RATE=500000000000000 \
 *   CNGN_TAKER_FEE_RATE=1500000000000000 EURC_MAKER_OWNER=<addr> CNGN_MAKER_OWNER=<addr> \
 *     forge script scripts/deploy-onchain-book-v3.s.sol --rpc-url $BASE_RPC_URL --account <keystore> --broadcast
 */
contract DeployOnchainBookV3 is Utils {
  string internal constant ARTIFACT_NAME = "ONCHAIN_BOOK_V3";
  string internal constant VAULT_ACTIONS_NAME = "ONCHAIN_BOOK_V3_VAULT_ACTIONS";
  string internal constant ENABLE_ACTIONS_NAME = "ONCHAIN_BOOK_V3_ENABLE_VAULT_ACTIONS";
  uint internal constant BOOK_VERSION = 3;

  address internal constant EXPECTED_VAULT = 0x1dcA42ab54Bd3862853A821F84B29BF65245F435;
  address internal constant FORGE_DEFAULT_SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;

  /// @dev The book's markets, in creation order
  uint internal constant EURC = 1;
  uint internal constant CNGN = 2;
  /// @dev The engine's markets for each future
  uint internal constant ENGINE_MARKET_EURC = 2;
  uint internal constant ENGINE_MARKET_CNGN = 1;

  /// @dev Per pair, as the v2 books run them (EURC: B15; cNGN: 1e10 is 0.15 bps at 0.00069)
  uint internal constant EURC_TICK_SIZE = 1e12;
  uint internal constant CNGN_TICK_SIZE = 1e10;
  uint internal constant LOT_SIZE = 1e15;
  uint32 internal constant TAKE_MAX_AGE = 1;
  uint32 internal constant DEFAULT_MAX_TTL = 1 hours;
  uint16 internal constant DEFAULT_MAX_MAKERS = 10;
  uint internal constant DEFAULT_GAS_FLOOR = 700_000;
  uint32 internal constant DEFAULT_SELF_PRICED_TTL_CAP = 60;
  /// @dev Resting orders: the smallest (EURC 10 EURC, ~$11; cNGN 20,000 cNGN, ~$14), so dust cannot use up a take's
  ///      MAX_ORDERS_VISITED; and how many may rest on a market at once
  uint32 internal constant DEFAULT_EURC_MIN_LOTS = 10;
  uint32 internal constant DEFAULT_CNGN_MIN_LOTS = 20;
  uint32 internal constant DEFAULT_MAX_ORDERS = 1000;

  uint internal constant MAX_EURC_TICK_SIZE = 1e15;
  uint internal constant MAX_CNGN_TICK_SIZE = 1e12;
  uint internal constant MAX_TAKER_FEE_RATE = 0.01e18;
  uint32 internal constant MAX_TTL_LIMIT = 1 days;
  uint16 internal constant MAX_MAKERS_LIMIT = 10;
  uint32 internal constant MAX_SELF_PRICED_TTL_CAP = 60;
  uint internal constant MIN_GAS_FLOOR = 600_000;
  /// @dev ~$1,000 of the smallest order on either pair: above it a typo, not a choice
  uint32 internal constant MAX_MIN_LOTS = 1000;
  uint internal constant MIN_LEAD = 2 hours;
  uint internal constant UNSET = type(uint).max;

  struct MarketParams {
    string base;
    address future;
    address adapter;
    address indexFeed;
    uint engineMarket;
    uint96 subId;
    uint64 expiry;
    uint64 lastTradeTime;
    uint tickSize;
    uint takerFeeRate;
    uint32 minLots;
    uint32 maxOrders;
    address makerOwner;
  }

  struct Params {
    address subAccounts;
    address vault;
    address engine;
    address cash;
    address tradeModule;
    uint feeRecipient;
    uint32 maxTtl;
    uint16 maxMakers;
    uint gasFloor;
    uint32 selfPricedTtlCap;
    MarketParams eurc;
    MarketParams cngn;
  }

  function run() external {
    Params memory params = loadParams();
    checkDeployer(params, msg.sender, vm.getNonce(msg.sender), vm.envOr("USED_DEPLOYER", address(0)));
    if (vm.exists(_deploymentPath(ARTIFACT_NAME))) {
      revert("ONCHAIN_BOOK_V3.json exists: a v3 book is deployed on this chain; move the record aside deliberately");
    }

    vm.startBroadcast();
    OnchainBook book = deploy(params);
    OnchainBookRouter router = new OnchainBookRouter(book, IRouterCash(params.cash));
    vm.stopBroadcast();

    assertDeployment(book, params, msg.sender);
    if (address(router.book()) != address(book) || address(router.cash()) != params.cash) revert("router");
    if (address(router.subAccounts()) != params.subAccounts) revert("router subAccounts");
    _writeArtifacts(book, router, params);
  }

  // ---------------------------------------------------------------------------------------------
  // inputs
  // ---------------------------------------------------------------------------------------------

  function loadParams() public view returns (Params memory params) {
    params = loadChainParams(
      _unixTime(resolveRequired(vm.envOr("EURC_EXPIRY", UNSET), "EURC_EXPIRY")),
      _unixTime(resolveRequired(vm.envOr("CNGN_EXPIRY", UNSET), "CNGN_EXPIRY"))
    );
    params.maxTtl = uint32(vm.envOr("MAX_TTL", uint(params.maxTtl)));
    params.maxMakers = uint16(vm.envOr("MAX_MAKERS", uint(params.maxMakers)));
    params.gasFloor = vm.envOr("GAS_FLOOR", params.gasFloor);
    params.selfPricedTtlCap = uint32(vm.envOr("SELF_PRICED_TTL_CAP", uint(params.selfPricedTtlCap)));
    params.eurc.takerFeeRate = resolveRequired(vm.envOr("EURC_TAKER_FEE_RATE", UNSET), "EURC_TAKER_FEE_RATE");
    params.cngn.takerFeeRate = resolveRequired(vm.envOr("CNGN_TAKER_FEE_RATE", UNSET), "CNGN_TAKER_FEE_RATE");
    params.eurc.minLots = uint32(vm.envOr("EURC_MIN_LOTS", uint(params.eurc.minLots)));
    params.cngn.minLots = uint32(vm.envOr("CNGN_MIN_LOTS", uint(params.cngn.minLots)));
    params.eurc.maxOrders = uint32(vm.envOr("MAX_ORDERS", uint(params.eurc.maxOrders)));
    params.cngn.maxOrders = params.eurc.maxOrders;
    params.eurc.makerOwner = vm.envOr("EURC_MAKER_OWNER", address(0));
    params.cngn.makerOwner = vm.envOr("CNGN_MAKER_OWNER", address(0));
    checkParams(params);
  }

  function resolveRequired(uint value, string memory name) public pure returns (uint) {
    if (value == UNSET) revert(string.concat("set ", name, ": it has no default"));
    return value;
  }

  /// @dev Chain reads, the series' artifacts and defaults; no environment, no checks. The fork test builds on this.
  function loadChainParams(uint64 eurcExpiry, uint64 cngnExpiry) public view returns (Params memory params) {
    string memory eurc = _readDeploymentFile("EURC_FUTURE_V3");
    string memory cngn = _readDeploymentFile("MARGIN_ENGINE_V2");
    params.subAccounts = vm.parseJsonAddress(_readDeploymentFile("core"), ".subAccounts");
    params.vault = EXPECTED_VAULT;
    params.engine = vm.parseJsonAddress(eurc, ".manager");
    params.cash = vm.parseJsonAddress(eurc, ".cash");
    params.tradeModule = vm.parseJsonAddress(eurc, ".tradeModule");
    if (
      vm.parseJsonAddress(cngn, ".manager") != params.engine || vm.parseJsonAddress(cngn, ".cash") != params.cash
        || vm.parseJsonAddress(cngn, ".tradeModule") != params.tradeModule
    ) revert("the EURC and cNGN series are not on one engine, cash and TradeModule: one book cannot hold both");
    params.feeRecipient = ITradeModuleV3(params.tradeModule).feeRecipient();
    params.maxTtl = DEFAULT_MAX_TTL;
    params.maxMakers = DEFAULT_MAX_MAKERS;
    params.gasFloor = DEFAULT_GAS_FLOOR;
    params.selfPricedTtlCap = DEFAULT_SELF_PRICED_TTL_CAP;

    params.eurc = _series("EURC", vm.parseJsonAddress(eurc, ".future"), eurcExpiry, ENGINE_MARKET_EURC, EURC_TICK_SIZE);
    params.eurc.adapter = vm.parseJsonAddress(eurc, ".adapter");
    params.eurc.indexFeed = vm.parseJsonAddress(eurc, ".indexFeed");
    params.eurc.minLots = DEFAULT_EURC_MIN_LOTS;
    params.cngn = _series("cNGN", vm.parseJsonAddress(cngn, ".future"), cngnExpiry, ENGINE_MARKET_CNGN, CNGN_TICK_SIZE);
    params.cngn.indexFeed = vm.parseJsonAddress(cngn, ".indexFeed");
    params.cngn.minLots = DEFAULT_CNGN_MIN_LOTS;
  }

  function _series(string memory base, address future, uint64 expiry, uint engineMarket, uint tickSize)
    internal
    view
    returns (MarketParams memory m)
  {
    m.base = base;
    m.future = future;
    m.engineMarket = engineMarket;
    m.expiry = expiry;
    m.subId = FutureAsset(future).getSubId(expiry);
    m.lastTradeTime = FutureAsset(future).futureContracts(m.subId).lastTradeTime;
    m.tickSize = tickSize;
    m.takerFeeRate = UNSET;
    m.maxOrders = DEFAULT_MAX_ORDERS;
  }

  function checkDeployer(Params memory params, address deployer, uint nonce, address usedDeployer) public pure {
    if (deployer == FORGE_DEFAULT_SENDER) revert("run with --account <keystore> (or --private-key): no sender given");
    if (nonce > 1 && deployer != usedDeployer) {
      revert("deployer key must be single use: it has sent transactions before (name it in USED_DEPLOYER to accept)");
    }
    if (deployer == params.vault) revert("deployer is the vault");
    if (deployer == params.eurc.makerOwner || deployer == params.cngn.makerOwner) revert("deployer is a maker owner");
  }

  /// @dev Each check is a way the book lands and then cannot be opened, quotes off the wrong price, or holds power
  ///      over the engine it should not. The per-pair checks are the v2 scripts'.
  function checkParams(Params memory params) public view {
    if (params.subAccounts.code.length == 0) revert("subAccounts has no code - wrong chain?");
    MarginEngine engine = MarginEngine(params.engine);
    if (engine.owner() != params.vault) revert("the engine is not owned by the vault");
    if (address(engine.subAccounts()) != params.subAccounts) revert("engine is on another SubAccounts");
    if (address(engine.cashAsset()) != params.cash) revert("engine cash is not the series artifacts'");
    if (params.feeRecipient == 0) revert("the TradeModule has no fee recipient");
    if (address(SubAccounts(params.subAccounts).manager(params.feeRecipient)) == address(0)) {
      revert("the fee recipient account does not exist");
    }
    if (params.maxTtl == 0 || params.maxTtl > MAX_TTL_LIMIT) revert("MAX_TTL: 1 s to 1 day");
    if (params.maxMakers == 0 || params.maxMakers > MAX_MAKERS_LIMIT) revert("MAX_MAKERS: 1 to 10 (B10)");
    if (params.gasFloor < MIN_GAS_FLOOR) revert("GAS_FLOOR under 600,000 skips honest makers (B5a, B10)");
    if (
      params.selfPricedTtlCap == 0 || params.selfPricedTtlCap > MAX_SELF_PRICED_TTL_CAP
        || params.selfPricedTtlCap > params.maxTtl
    ) revert("SELF_PRICED_TTL_CAP: 1 to 60 s (C6), and no more than MAX_TTL");

    _checkSeries(params, params.eurc);
    _checkSeries(params, params.cngn);

    // EURC prices off the reports its future band-checks with: the same adapter, behind the future's index
    if (address(EurcIndexFeed(params.eurc.indexFeed).adapter()) != params.eurc.adapter) {
      revert("the EURC index's adapter is not the artifact's");
    }
    if (TAKE_MAX_AGE > EurcIndexFeed(params.eurc.indexFeed).indexMaxAge()) revert("TAKE_MAX_AGE over the index's");
    if (params.eurc.tickSize == 0 || params.eurc.tickSize > MAX_EURC_TICK_SIZE) revert("EURC tick: 1 to 1e15");
    // cNGN has no adapter: a self-priced mid is bounded by the future's own band only
    if (FutureAsset(params.cngn.future).markIndexBand(params.cngn.expiry) == 0) {
      revert("the cNGN future has no index band: a self-priced mid is unbounded");
    }
    if (params.cngn.tickSize == 0 || params.cngn.tickSize > MAX_CNGN_TICK_SIZE) revert("cNGN tick: 1 to 1e12");
  }

  function _checkSeries(Params memory params, MarketParams memory m) internal view {
    MarginEngine engine = MarginEngine(params.engine);
    if (address(engine.assetMap(m.engineMarket, IMarginEngine.AssetType.Future)) != m.future) {
      revert(string.concat("the engine's ", m.base, " future is not the artifact's"));
    }
    FutureAsset future = FutureAsset(m.future);
    if (!future.whitelistedManager(params.engine)) {
      revert(string.concat(m.base, ": the future does not whitelist the engine"));
    }
    IFutureAsset.FutureContract memory c = future.futureContracts(m.subId);
    if (!c.listed || c.settled) revert(string.concat(m.base, ": the series is not listed, or settled"));
    if (c.expiry != m.expiry || future.getSubId(m.expiry) != m.subId) {
      revert(string.concat(m.base, ": not the expiry"));
    }
    if (c.lastTradeTime != m.lastTradeTime) revert(string.concat(m.base, ": last trade is not the future's"));
    if (block.timestamp + MIN_LEAD >= c.lastTradeTime) revert(string.concat(m.base, ": under 2 hours to last trade"));
    if (future.totalPositionCap(IManager(params.engine)) == 0) revert(string.concat(m.base, ": the series is closed"));
    if (address(future.indexFeed()) != m.indexFeed) {
      revert(string.concat(m.base, ": the future's index is not the artifact's"));
    }

    if (m.takerFeeRate > MAX_TAKER_FEE_RATE) {
      revert(string.concat(m.base, " fee over 1%: give it 18dp (5 bps is 5e14)"));
    }
    if (m.minLots == 0 || m.minLots > MAX_MIN_LOTS) revert(string.concat(m.base, " MIN_LOTS: 1 to 1,000"));
    if (m.maxOrders == 0 || m.maxOrders > type(uint16).max) revert("MAX_ORDERS: 1 to 65,535");
    if (m.makerOwner == address(0)) revert(string.concat("set ", m.base, "_MAKER_OWNER"));
    if (m.makerOwner == params.vault) revert(string.concat(m.base, " maker owner is the vault"));
    if (m.makerOwner == ITradeModuleV3(params.tradeModule).matching()) {
      revert(string.concat(m.base, " maker owner is Matching: the book cannot reach accounts Matching holds (B3)"));
    }
  }

  // ---------------------------------------------------------------------------------------------
  // deployment: public so the fork test deploys exactly what the script deploys
  // ---------------------------------------------------------------------------------------------

  function deploy(Params memory params) public returns (OnchainBook book) {
    book = OnchainBookDeployer.deploy(ISubAccounts(params.subAccounts), IAsset(params.cash), params.feeRecipient);
    _createMarket(book, params, params.eurc, EURC);
    _createMarket(book, params, params.cngn, CNGN);
    book.setGasFloor(params.gasFloor);
    book.transferOwnership(params.vault);
  }

  function _createMarket(OnchainBook book, Params memory params, MarketParams memory m, uint expectedId) internal {
    uint id = book.createMarket(
      IFutureAssetV3(m.future),
      m.subId,
      IOnchainBookManager(params.engine),
      StreamsIndexAdapter(m.adapter),
      m.tickSize,
      LOT_SIZE
    );
    if (id != expectedId) revert(string.concat(m.base, " is not the book's expected market"));
    book.setMarketParams(id, m.takerFeeRate, TAKE_MAX_AGE, params.maxTtl, params.maxMakers, false);
    book.setSelfPricedTtlCap(id, params.selfPricedTtlCap);
    book.setOrderParams(id, m.minLots, m.maxOrders);
  }

  // ---------------------------------------------------------------------------------------------
  // postconditions
  // ---------------------------------------------------------------------------------------------

  function assertDeployment(OnchainBook book, Params memory params, address deployer) public view {
    if (book.pendingOwner() != params.vault) revert("book not nominated to the vault");
    if (address(book.subAccounts()) != params.subAccounts) revert("book subAccounts");
    if (address(book.cash()) != params.cash) revert("book cash");
    if (book.feeRecipient() != params.feeRecipient) revert("book fee recipient");
    if (book.gasFloor() != params.gasFloor) revert("book gas floor");
    if (book.priorityTaxRate() != 0) revert("book priority tax");
    if (book.nextMarketId() != CNGN + 1) revert("the book lists two markets");
    _assertMarket(book, params, params.eurc, EURC);
    _assertMarket(book, params, params.cngn, CNGN);
    if (
      book.makerAllowed(params.eurc.makerOwner) || book.makerAllowed(params.cngn.makerOwner)
        || book.makerAllowed(deployer)
    ) revert("a maker allowed before the vault");

    // B4: the engine grants the book nothing
    MarginEngine e = MarginEngine(params.engine);
    if (e.trustedRiskAssessor(address(book))) revert("the book is a trustedRiskAssessor");
    if (e.feeBypassedCaller(address(book))) revert("the book is a feeBypassedCaller");
  }

  function _assertMarket(OnchainBook book, Params memory params, MarketParams memory p, uint id) internal view {
    OnchainBook.Market memory m = book.markets(id);
    if (address(m.future) != p.future || address(m.engine) != params.engine || m.subId != p.subId) {
      revert(string.concat(p.base, " market series"));
    }
    if (m.lastTradeTime != p.lastTradeTime || address(m.adapter) != p.adapter) {
      revert(string.concat(p.base, " market"));
    }
    if (m.tickSize != p.tickSize || m.lotSize != LOT_SIZE || m.takerFeeRate != p.takerFeeRate) {
      revert(string.concat(p.base, " market tick, lot or fee"));
    }
    if (m.takeMaxAge != TAKE_MAX_AGE || m.maxTtl != params.maxTtl || m.maxMakers != params.maxMakers) {
      revert(string.concat(p.base, " market params"));
    }
    if (m.enabled) revert(string.concat(p.base, " must deploy closed"));
    if (book.maxSelfPricedTtl(id) != params.selfPricedTtlCap) revert(string.concat(p.base, " self-priced cap"));
    (uint32 minLots, uint32 maxOrders) = book.orderParams(id);
    if (minLots != p.minLots || maxOrders != p.maxOrders) revert(string.concat(p.base, " order params"));
  }

  // ---------------------------------------------------------------------------------------------
  // artifacts
  // ---------------------------------------------------------------------------------------------

  function symbolOf(MarketParams memory m) public pure returns (string memory) {
    return string.concat(m.base, "-", _expiryCode(m.expiry));
  }

  function _unixTime(uint t) internal pure returns (uint64) {
    if (t > type(uint64).max) revert("an expiry is not a unix time");
    return uint64(t);
  }

  function _deploymentPath(string memory name) internal view returns (string memory) {
    return string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), "/", name, ".json");
  }

  function _writeArtifacts(OnchainBook book, OnchainBookRouter router, Params memory params) internal {
    string memory obj = "onchain-book-v3";
    vm.serializeAddress(obj, "book", address(book));
    vm.serializeUint(obj, "version", BOOK_VERSION);
    vm.serializeAddress(obj, "taker", book.taker());
    vm.serializeAddress(obj, "orders", book.orders());
    vm.serializeAddress(obj, "router", address(router));
    vm.serializeUint(obj, "deployBlock", block.number);
    vm.serializeAddress(obj, "deployer", msg.sender);
    vm.serializeUint(obj, "deployerNonce", vm.getNonce(msg.sender));
    vm.serializeAddress(obj, "subAccounts", params.subAccounts);
    vm.serializeAddress(obj, "manager", params.engine);
    vm.serializeAddress(obj, "cash", params.cash);
    vm.serializeAddress(obj, "tradeModule", params.tradeModule);
    vm.serializeUint(obj, "feeRecipient", params.feeRecipient);
    vm.serializeUint(obj, "lotSize", LOT_SIZE);
    vm.serializeUint(obj, "takeMaxAge", TAKE_MAX_AGE);
    vm.serializeUint(obj, "maxTtl", params.maxTtl);
    vm.serializeUint(obj, "maxMakers", params.maxMakers);
    vm.serializeUint(obj, "gasFloor", params.gasFloor);
    vm.serializeUint(obj, "priorityTaxRate", 0);
    vm.serializeUint(obj, "selfPricedTtlCap", params.selfPricedTtlCap);
    vm.serializeString(obj, "eurc", _marketJson(params.eurc, EURC));
    vm.serializeString(obj, "cngn", _marketJson(params.cngn, CNGN));
    string memory json = vm.serializeString(
      obj, "units", "tickSize in USDC per base (18 dp); lotSize in contracts (18 dp); fee of notional (18 dp)"
    );
    _writeToDeployments(ARTIFACT_NAME, json);
    _writeToDeployments(VAULT_ACTIONS_NAME, vaultActionsJson(address(book), params));
    _writeToDeployments(ENABLE_ACTIONS_NAME, enableActionsJson(address(book), params));
  }

  /// @dev One market as a JSON object (nested into the artifact by serializeString, which embeds valid JSON as is).
  function _marketJson(MarketParams memory m, uint id) internal returns (string memory) {
    string memory k = string.concat("onchain-book-v3-market-", vm.toString(id));
    vm.serializeUint(k, "bookMarketId", id);
    vm.serializeString(k, "symbol", symbolOf(m));
    vm.serializeAddress(k, "future", m.future);
    vm.serializeAddress(k, "adapter", m.adapter);
    vm.serializeAddress(k, "indexFeed", m.indexFeed);
    vm.serializeUint(k, "subId", m.subId);
    vm.serializeUint(k, "expiry", m.expiry);
    vm.serializeUint(k, "lastTradeTime", m.lastTradeTime);
    vm.serializeUint(k, "tickSize", m.tickSize);
    vm.serializeUint(k, "takerFeeRate", m.takerFeeRate);
    vm.serializeUint(k, "minLots", m.minLots);
    vm.serializeUint(k, "maxOrders", m.maxOrders);
    return vm.serializeAddress(k, "makerOwner", m.makerOwner);
  }

  /// @dev Accept the book; allow both makers. Opens nothing: both markets stay disabled.
  function vaultActionsJson(address book, Params memory params) public pure returns (string memory) {
    return string.concat(
      "[",
      _action("acceptOwnership() [OnchainBook v3]", book, abi.encodeWithSignature("acceptOwnership()")),
      ",",
      _allowMaker(book, params.eurc),
      ",",
      _allowMaker(book, params.cngn),
      "]"
    );
  }

  function _allowMaker(address book, MarketParams memory m) internal pure returns (string memory) {
    return _action(
      string.concat("book.setMakerAllowed(", vm.toString(m.makerOwner), ", true) [", m.base, " maker]"),
      book,
      abi.encodeWithSignature("setMakerAllowed(address,bool)", m.makerOwner, true)
    );
  }

  function vaultActionCount() public pure returns (uint) {
    return 3;
  }

  /// @dev Each market's deployed parameters again, enabled: the actions that let a take fill.
  function enableActionsJson(address book, Params memory params) public pure returns (string memory) {
    return
      string.concat("[", _enable(book, params, params.eurc, EURC), ",", _enable(book, params, params.cngn, CNGN), "]");
  }

  function _enable(address book, Params memory params, MarketParams memory m, uint id)
    internal
    pure
    returns (string memory)
  {
    return _action(
      string.concat("book.setMarketParams(", vm.toString(id), ", ..., enabled = true) [opens ", symbolOf(m), "]"),
      book,
      enableCalldata(params, m, id)
    );
  }

  function enableCalldata(Params memory params, MarketParams memory m, uint id) public pure returns (bytes memory) {
    return abi.encodeWithSignature(
      "setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)",
      id,
      m.takerFeeRate,
      TAKE_MAX_AGE,
      params.maxTtl,
      params.maxMakers,
      true
    );
  }

  function enableActionCount() public pure returns (uint) {
    return 2;
  }

  /// @dev Digest is keccak(to ‖ keccak(data)), as deploy-onchain-book.s.sol's.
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
