// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {VmSafe} from "forge-std/Vm.sol";

import {SubAccounts} from "../src/SubAccounts.sol";
import {FutureAsset} from "../src/assets/FutureAsset.sol";
import {MarginEngine} from "../src/risk-managers/MarginEngine.sol";
import {NumoForwardFeed} from "../src/feeds/NumoForwardFeed.sol";
import {NumoSpotFeed} from "../src/feeds/NumoSpotFeed.sol";
import {IFutureAsset} from "../src/interfaces/IFutureAsset.sol";
import {IFutureAssetV3} from "../src/interfaces/IFutureAssetV3.sol";
import {ISpotFeed} from "../src/interfaces/ISpotFeed.sol";
import {IForwardFeed} from "../src/interfaces/IForwardFeed.sol";
import {IMarginEngine} from "../src/interfaces/IMarginEngine.sol";

import {Utils, IOwnable2Step} from "./utils.sol";

interface ITradeModuleFuturesCngn {
  function quoteAsset() external view returns (address);
  function owner() external view returns (address);
  function isDatedFutureAsset(address asset) external view returns (bool);
}

interface IOnchainBookCngn {
  function owner() external view returns (address);
  function nextMarketId() external view returns (uint);
}

/**
 * @title DeployCngnFutureV3
 *
 * @dev cNGN futures on the v3 FutureAsset, on a NEW engine market (4) beside the live v2 cNGN-31DEC26 in market 1: an
 *      engine market holds one future, and v2's has open interest. cNGN posted in market 1 margins both
 *      (test/fork/CngnFutureV3Fork.t.sol). One contract is 1,000,000 cNGN, margin 25% / 15%, cap, marks and fee all v2's.
 *
 * @dev TWO SERIES on the one asset:
 *        cNGN-31MAR27  2027-03-31 14:00 UTC (1806501600)
 *        cNGN-31DEC26  2026-12-31 17:00 UTC (1798736400), left out with INCLUDE_DEC=false
 *      No other market may list the same expiry (a shared subId couples the close-outs): on 31 December v2 has 14:00,
 *      EURC 15:00 and MXNB 16:00. Two assets then both read "cNGN-31DEC26": key them by asset address and subId.
 *
 * @dev REUSED, not deployed: the cNGN index and v2's forward feed, which stores a forward per expiry and is already the
 *      vault's, with the forward relayer as its signer. The keeper must publish the new expiries to it.
 *
 * @dev DEPLOYED CLOSED: cap 0, on no market, not on the TradeModule. Three vault batches follow:
 *      SETUP   accept the future; createMarket (must come out 4); its oracles; list the future on it; its margin
 *      ENABLE  the future on the TradeModule, then its cap
 *      BOOK    each series on the v3 OnchainBook, disabled, with its params (market ids read at deploy)
 *      Enabling a book market is its own later step, once a maker quotes it.
 *
 * Usage:
 *   Rehearse (no --broadcast: nothing sent, no artifact written):
 *     USED_DEPLOYER=<deployer> forge script scripts/deploy-cngn-future-v3.s.sol --rpc-url $BASE_RPC_URL --sender <deployer>
 *   Send: the same with --account <keystore> --broadcast --slow
 */
contract DeployCngnFutureV3 is Utils {
  string internal constant ARTIFACT_NAME = "CNGN_FUTURE_V3";
  address internal constant EXPECTED_VAULT = 0x1dcA42ab54Bd3862853A821F84B29BF65245F435;
  address internal constant FORGE_DEFAULT_SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;
  uint internal constant CNGN_MARKET = 1; // v2's future and the cNGN collateral
  uint public constant MARKET_ID = 4; // NGN 1, EUR 2, MXN 3
  string internal constant MARKET_NAME = "NGN-V3";

  uint64 public constant MAR_EXPIRY = 1806501600; // Wed 2027-03-31 14:00 UTC
  uint64 public constant DEC_EXPIRY = 1798736400; // Thu 2026-12-31 17:00 UTC

  uint internal constant CONTRACT_SIZE = 1_000_000e18;
  uint internal constant IM_REQ = 0.25e18;
  uint internal constant MM_REQ = 0.15e18;
  uint internal constant OI_CAP = 30e18;
  uint internal constant MAX_MARK_DEVIATION = 0.05e18;
  uint internal constant MAX_MARK_DELAY = 10 minutes;
  uint internal constant MAX_MARK_INDEX_DEVIATION = 0.1e18;
  uint internal constant MIN_MARK_INDEX_DEVIATION = 0.01e18;
  uint internal constant BAND_NARROWING_PERIOD = 14 days;
  uint internal constant MIN_MARK_INTERVAL = 1 hours;

  /// @dev v3's production values (EURC, MXNB)
  uint internal constant FEED_TIMELOCK = 24 hours;
  uint public constant FIXING_WINDOW = 30 minutes;
  uint internal constant MAX_SAMPLE_GAP = 2 minutes;
  uint internal constant RECOVERY_DELAY = 1 hours;

  /// @dev NGN's rate over USD's a year, as the v2 keeper read it on 2026-12-02. CARRY overrides: set it to today's.
  int internal constant DEFAULT_CARRY = 0.1222e18;
  int internal constant MAX_CARRY = 0.3e18;
  /// @dev USD per NGN: 0.00067 on 2026-12-19; a value outside this is not it
  uint internal constant MIN_INDEX = 0.0003e18;
  uint internal constant MAX_INDEX = 0.0015e18;
  /// @dev Time to set up the keeper, maker and app before the series is worth listing
  uint internal constant MIN_LEAD = 3 days;

  /// @dev v2's book market 2: tick 1e-8 USDC, lot 1,000 cNGN, 15 bps, 20 lots minimum
  uint internal constant BOOK_TICK = 1e10;
  uint internal constant BOOK_LOT = 1e15;
  uint public constant BOOK_TAKER_FEE = 0.0015e18;
  uint32 internal constant BOOK_TAKE_MAX_AGE = 1;
  uint32 internal constant BOOK_MAX_TTL = 3600;
  uint16 internal constant BOOK_MAX_MAKERS = 10;
  uint32 internal constant BOOK_SELF_PRICED_TTL_CAP = 60;
  uint32 internal constant BOOK_MIN_LOTS = 20;
  uint32 internal constant BOOK_MAX_ORDERS = 1000;

  struct Series {
    string symbol;
    uint64 expiry;
    uint initialMark;
    uint bookMarketId;
  }

  struct Params {
    address subAccounts;
    address vault;
    address engine;
    address cash;
    address tradeModule;
    address book;
    address indexFeed;
    address forwardFeed;
    int carry;
    Series[] series;
  }

  struct Action {
    string description;
    address to;
    bytes data;
  }

  function run() external {
    Params memory p = loadChainParams(vm.envOr("CARRY", DEFAULT_CARRY), vm.envOr("INCLUDE_DEC", true));
    checkParams(p);
    checkDeployer(p, msg.sender, vm.getNonce(msg.sender), vm.envOr("USED_DEPLOYER", address(0)));

    vm.startBroadcast(msg.sender);
    FutureAsset future = deploy(p);
    vm.stopBroadcast();

    assertDeployment(future, p);
    if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) _writeArtifacts(future, p);
  }

  // ---------------------------------------------------------------------------------------------
  // inputs
  // ---------------------------------------------------------------------------------------------

  /// @dev Chain reads and defaults; no environment, no checks. The fork test builds on this.
  function loadChainParams(int carry, bool includeDec) public view returns (Params memory p) {
    string memory v2 = _readDeploymentFile("MARGIN_ENGINE_V2");
    p.subAccounts = vm.parseJsonAddress(_readDeploymentFile("core"), ".subAccounts");
    p.vault = EXPECTED_VAULT;
    p.engine = vm.parseJsonAddress(v2, ".manager");
    p.cash = vm.parseJsonAddress(v2, ".cash");
    p.tradeModule = vm.parseJsonAddress(v2, ".tradeModule");
    p.indexFeed = vm.parseJsonAddress(v2, ".indexFeed");
    p.forwardFeed = vm.parseJsonAddress(v2, ".forwardFeed");
    p.book = vm.parseJsonAddress(_readDeploymentFile("ONCHAIN_BOOK_V3"), ".book");
    p.carry = carry;

    uint nextBookMarket = IOnchainBookCngn(p.book).nextMarketId();
    p.series = new Series[](includeDec ? 2 : 1);
    p.series[0] = Series("cNGN-31MAR27", MAR_EXPIRY, fairForward(p, MAR_EXPIRY), nextBookMarket);
    if (includeDec) p.series[1] = Series("cNGN-31DEC26", DEC_EXPIRY, fairForward(p, DEC_EXPIRY), nextBookMarket + 1);
  }

  function checkDeployer(Params memory p, address deployer, uint nonce, address usedDeployer) public view {
    if (deployer == FORGE_DEFAULT_SENDER) revert("run with --account <keystore> and --sender: no sender given");
    if (nonce > 1 && deployer != usedDeployer) {
      revert("deployer key must be single use: it has sent transactions before (name it in USED_DEPLOYER to accept)");
    }
    if (deployer == p.vault) revert("deployer is the vault");
    if (NumoSpotFeed(p.indexFeed).isSigner(deployer)) revert("deployer signs the cNGN index");
    if (NumoForwardFeed(p.forwardFeed).isSigner(deployer)) revert("deployer signs the forward");
  }

  /// @dev Each check is a way the deployment lands and then cannot be attached, trade, or settle.
  function checkParams(Params memory p) public view {
    if (p.subAccounts.code.length == 0) revert("subAccounts has no code - wrong chain?");
    MarginEngine engine = MarginEngine(p.engine);
    if (engine.owner() != p.vault) revert("engine is not owned by the vault");
    if (engine.lastMarketId() != MARKET_ID - 1) revert("the next engine market would not be 4");
    if (address(engine.cashAsset()) != p.cash) revert("engine cash is not the artifact's");
    (ISpotFeed spot,,) = engine.getMarketFeeds(CNGN_MARKET);
    if (address(spot) != p.indexFeed) revert("market 1 does not price cNGN on this index");
    (uint factor,) = engine.baseMarginParams(CNGN_MARKET);
    if (factor == 0 || !engine.borrowingEnabled()) revert("cNGN would not margin a short");
    if (ITradeModuleFuturesCngn(p.tradeModule).quoteAsset() != p.cash) revert("trade module quote is not cash");
    if (ITradeModuleFuturesCngn(p.tradeModule).owner() != p.vault) revert("trade module not owned by the vault");
    if (IOnchainBookCngn(p.book).owner() != p.vault) revert("book not owned by the vault");

    NumoForwardFeed forward = NumoForwardFeed(p.forwardFeed);
    if (forward.owner() != p.vault) revert("forward feed not owned by the vault");
    if (address(forward.spotFeed()) != p.indexFeed) revert("forward feed is not on the index");

    uint index = indexPrice(p);
    if (index < MIN_INDEX || index > MAX_INDEX) revert("index is not a USD per NGN price");
    if (p.carry > MAX_CARRY || p.carry < 0) revert("CARRY outside 0 to 30% a year (18 dp)");
    if (p.series.length == 0) revert("no series");
    for (uint i; i < p.series.length; ++i) {
      Series memory s = p.series[i];
      if (s.expiry < block.timestamp + MIN_LEAD) revert("a series expires within 3 days (INCLUDE_DEC=false?)");
      if (s.expiry > block.timestamp + forward.maxExpiry()) revert("expiry past the forward feed's limit");
      if (_outside(s.initialMark, index, MAX_MARK_INDEX_DEVIATION)) revert("initial mark outside the index band");
      for (uint id = 1; id <= engine.lastMarketId(); ++id) {
        IFutureAsset other = IFutureAsset(address(engine.assetMap(id, IMarginEngine.AssetType.Future)));
        if (address(other) != address(0) && other.futureContracts(uint96(s.expiry)).listed) {
          revert("another market lists this expiry: closeOutExpired would couple them");
        }
      }
    }
  }

  function indexPrice(Params memory p) public view returns (uint index) {
    (index,) = ISpotFeed(p.indexFeed).getSpot();
  }

  /// @dev index / (1 + carry x tau), as the keeper marks a series with no book to read
  function fairForward(Params memory p, uint64 expiry) public view returns (uint) {
    if (expiry <= block.timestamp) return indexPrice(p); // checkParams refuses it
    int tau = int(uint(expiry) - block.timestamp);
    return indexPrice(p) * 1e18 / uint(1e18 + p.carry * tau / 365 days);
  }

  function _outside(uint price, uint reference_, uint band) internal pure returns (bool) {
    uint diff = price > reference_ ? price - reference_ : reference_ - price;
    return diff * 1e18 > reference_ * band;
  }

  // ---------------------------------------------------------------------------------------------
  // deployment: public so the fork test deploys exactly what the script deploys
  // ---------------------------------------------------------------------------------------------

  function deploy(Params memory p) public returns (FutureAsset future) {
    MarginEngine engine = MarginEngine(p.engine);
    future = new FutureAsset(SubAccounts(p.subAccounts), CONTRACT_SIZE, ISpotFeed(p.indexFeed), FEED_TIMELOCK);
    future.setWhitelistManager(p.engine, true);
    future.setTotalPositionCap(engine, 0);
    future.setMarkBounds(MAX_MARK_DEVIATION, MAX_MARK_DELAY);
    future.setForwardFeed(IForwardFeed(p.forwardFeed), MIN_MARK_INTERVAL);
    future.setIndexParams(
      MAX_MARK_INDEX_DEVIATION,
      MIN_MARK_INDEX_DEVIATION,
      BAND_NARROWING_PERIOD,
      FIXING_WINDOW,
      MAX_SAMPLE_GAP,
      RECOVERY_DELAY
    );
    for (uint i; i < p.series.length; ++i) {
      future.setContract(p.series[i].expiry, p.series[i].expiry - uint64(FIXING_WINDOW), p.series[i].initialMark);
    }
    future.transferOwnership(p.vault);
  }

  function assertDeployment(FutureAsset future, Params memory p) public view {
    MarginEngine engine = MarginEngine(p.engine);
    if (IOwnable2Step(address(future)).pendingOwner() != p.vault) revert("future not nominated to the vault");
    if (future.contractSize() != CONTRACT_SIZE) revert("contract size");
    if (!future.whitelistedManager(p.engine)) revert("future does not whitelist the engine");
    if (future.totalPositionCap(engine) != 0) revert("future must deploy closed (cap 0)");
    if (address(future.indexFeed()) != p.indexFeed) revert("index feed");
    if (address(future.forwardFeed()) != p.forwardFeed) revert("forward feed");
    if (future.feedTimelock() != FEED_TIMELOCK) revert("feed timelock");
    for (uint i; i < p.series.length; ++i) {
      uint subId = p.series[i].expiry;
      IFutureAsset.FutureContract memory c = future.futureContracts(subId);
      if (!c.listed || c.expiry != subId || c.markPrice != p.series[i].initialMark) revert("series not listed");
      if (c.lastTradeTime != subId - FIXING_WINDOW) revert("last trade time");
      IFutureAssetV3.FixingParams memory f = future.seriesFixing(subId);
      if (f.fixingWindow != FIXING_WINDOW || f.maxSampleGap != MAX_SAMPLE_GAP || f.recoveryDelay != RECOVERY_DELAY) {
        revert("series fixing");
      }
    }
    // nothing the vault owns is changed by the deployer
    if (engine.lastMarketId() != MARKET_ID - 1) revert("engine markets changed before the vault batch");
    if (ITradeModuleFuturesCngn(p.tradeModule).isDatedFutureAsset(address(future))) {
      revert("on the TradeModule already");
    }
  }

  // ---------------------------------------------------------------------------------------------
  // vault actions: each (to, data), so the fork test sends exactly what the vault will
  // ---------------------------------------------------------------------------------------------

  /// @dev The market gets its spot feed before the future: the engine reads a held market's spot for margin.
  function setupActions(FutureAsset future, Params memory p) public pure returns (Action[] memory a) {
    a = new Action[](5);
    a[0] = Action("cngnFutureV3.acceptOwnership()", address(future), abi.encodeWithSignature("acceptOwnership()"));
    a[1] = Action(
      "engineV2.createMarket(NGN-V3) [becomes market 4]",
      p.engine,
      abi.encodeWithSignature("createMarket(string)", MARKET_NAME)
    );
    a[2] = Action(
      "engineV2.setOraclesForMarket(4, cngnIndex, 0, 0)",
      p.engine,
      abi.encodeWithSignature(
        "setOraclesForMarket(uint256,address,address,address)", MARKET_ID, p.indexFeed, address(0), address(0)
      )
    );
    a[3] = Action(
      "engineV2.whitelistAsset(cngnFutureV3, 4, Future) [cap 0]",
      p.engine,
      abi.encodeWithSignature(
        "whitelistAsset(address,uint256,uint8)", address(future), MARKET_ID, uint8(IMarginEngine.AssetType.Future)
      )
    );
    a[4] = Action(
      "engineV2.setFutureMarginRequirements(4, 15%, 25%) [MM / IM, market 1's]",
      p.engine,
      abi.encodeWithSignature("setFutureMarginRequirements(uint256,uint256,uint256)", MARKET_ID, MM_REQ, IM_REQ)
    );
  }

  /// @dev TradeModule first: until it is registered a fill carries no price; with the cap still 0 nothing fills between.
  function enableActions(FutureAsset future, Params memory p) public pure returns (Action[] memory a) {
    a = new Action[](2);
    a[0] = Action(
      "tradeModule.setDatedFutureAsset(cngnFutureV3, true) [fills carry their price to the future]",
      p.tradeModule,
      abi.encodeWithSignature("setDatedFutureAsset(address,bool)", address(future), true)
    );
    a[1] = Action(
      "cngnFutureV3.setTotalPositionCap(engineV2, 30 contracts) [opens it]",
      address(future),
      abi.encodeWithSignature("setTotalPositionCap(address,uint256)", p.engine, OI_CAP)
    );
  }

  /// @dev Four a series, in order: createMarket hands out ids in sequence.
  function bookActions(FutureAsset future, Params memory p) public pure returns (Action[] memory a) {
    a = new Action[](4 * p.series.length);
    for (uint i; i < p.series.length; ++i) {
      Series memory s = p.series[i];
      string memory label = string.concat(" [", s.symbol, " v3, market ", vm.toString(s.bookMarketId), "]");
      a[4 * i] = Action(
        string.concat("book.createMarket", label),
        p.book,
        abi.encodeWithSignature(
          "createMarket(address,uint96,address,address,uint256,uint256)",
          address(future),
          uint96(s.expiry),
          p.engine,
          address(0),
          BOOK_TICK,
          BOOK_LOT
        )
      );
      a[4 * i + 1] = Action(
        string.concat("book.setMarketParams, 15 bps, disabled", label),
        p.book,
        abi.encodeWithSignature(
          "setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)",
          s.bookMarketId,
          BOOK_TAKER_FEE,
          BOOK_TAKE_MAX_AGE,
          BOOK_MAX_TTL,
          BOOK_MAX_MAKERS,
          false
        )
      );
      a[4 * i + 2] = Action(
        string.concat("book.setSelfPricedTtlCap, 60 s", label),
        p.book,
        abi.encodeWithSignature("setSelfPricedTtlCap(uint256,uint32)", s.bookMarketId, BOOK_SELF_PRICED_TTL_CAP)
      );
      a[4 * i + 3] = Action(
        string.concat("book.setOrderParams, 20 lots, 1000 orders", label),
        p.book,
        abi.encodeWithSignature("setOrderParams(uint256,uint32,uint32)", s.bookMarketId, BOOK_MIN_LOTS, BOOK_MAX_ORDERS)
      );
    }
  }

  // ---------------------------------------------------------------------------------------------
  // artifacts
  // ---------------------------------------------------------------------------------------------

  function _writeArtifacts(FutureAsset future, Params memory p) internal {
    string memory series = "[";
    for (uint i; i < p.series.length; ++i) {
      Series memory s = p.series[i];
      series = string.concat(
        series,
        i == 0 ? "" : ",",
        string.concat('{"symbol":"', s.symbol, '","subId":', vm.toString(uint(s.expiry))),
        string.concat(',"initialMark":', vm.toString(s.initialMark)),
        string.concat(',"bookMarketId":', vm.toString(s.bookMarketId), "}")
      );
    }
    string memory json = string.concat(
      string.concat('{"future":"', vm.toString(address(future)), '","indexFeed":"', vm.toString(p.indexFeed)),
      string.concat('","forwardFeed":"', vm.toString(p.forwardFeed), '","manager":"', vm.toString(p.engine)),
      string.concat('","book":"', vm.toString(p.book), '","deployer":"', vm.toString(msg.sender)),
      string.concat('","deployerNonce":', vm.toString(vm.getNonce(msg.sender))),
      string.concat(',"marketId":', vm.toString(MARKET_ID), ',"carry":', vm.toString(p.carry)),
      string.concat(',"series":', series, "]}")
    );
    _writeToDeployments(ARTIFACT_NAME, json);
    _writeToDeployments(string.concat(ARTIFACT_NAME, "_VAULT_ACTIONS"), actionsJson(setupActions(future, p)));
    _writeToDeployments(string.concat(ARTIFACT_NAME, "_ENABLE_VAULT_ACTIONS"), actionsJson(enableActions(future, p)));
    _writeToDeployments(string.concat(ARTIFACT_NAME, "_BOOK_VAULT_ACTIONS"), actionsJson(bookActions(future, p)));
  }

  /// @dev Digest is keccak(to ‖ keccak(data)), as the v2 scripts'.
  function actionsJson(Action[] memory a) public pure returns (string memory json) {
    json = "[";
    for (uint i; i < a.length; ++i) {
      json = string.concat(
        json,
        string.concat(i == 0 ? "" : ",", '{"description":"', a[i].description, '","to":"', vm.toString(a[i].to)),
        string.concat('","value":"0","data":"', vm.toString(a[i].data), '","digest":"'),
        string.concat(vm.toString(keccak256(abi.encodePacked(a[i].to, keccak256(a[i].data)))), '"}')
      );
    }
    json = string.concat(json, "]");
  }
}
