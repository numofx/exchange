// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {IAllowances} from "../../src/interfaces/IAllowances.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {OnchainBook} from "../../src/periphery/OnchainBook.sol";
import {DeployOnchainBookV3} from "../../scripts/deploy-onchain-book-v3.s.sol";
import {BookCustodian, ICustodianAsset} from "../../src/periphery/BookCustodian.sol";

/**
 * deploy-onchain-book-v3.s.sol against Base after the 31DEC26 roll: its exact deploy (one book, EURC market 1 with
 * its adapter, cNGN market 2 without) and postconditions, the vault's setup and enable batches as the script writes
 * them, then on the live engine: a self-priced take on each pair, and a resting order posted and filled. The world
 * before the deploy, so the block is pinned (CLAUDE.md). Requires BASE_RPC_URL.
 */
contract OnchainBookV3DeployFork is Test {
  /// @dev After both 31DEC26 series were listed and their v2 book markets enabled (2026-12-01 ~12:30 UTC)
  uint constant FORK_BLOCK = 64_690_000;
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  address constant EURC_MAKER = 0x3448ac0A3283951A2AFD5B3A582329ECA43CB47B;
  address constant CNGN_MAKER = 0x7b96cFc1C909318Ed55F50ABD7D2EFC52f1eBE4d;
  address constant DEPLOYER = address(0xde9107e3);
  uint constant EURC_EXPIRY = 1798729200;
  uint constant CNGN_EXPIRY = 1798725600;
  /// @dev The live custodian (BOOK_CUSTODIAN.json), owned by the vault
  BookCustodian constant CUSTODIAN = BookCustodian(0xD8EBF2216Fd4ECA79272E76ad22131592EA0dfd6);

  DeployOnchainBookV3 script;
  DeployOnchainBookV3.Params params;
  OnchainBook book;
  SubAccounts sa;

  function setUp() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), FORK_BLOCK);
    script = new DeployOnchainBookV3();
    vm.setEnv("EURC_EXPIRY", vm.toString(EURC_EXPIRY));
    vm.setEnv("CNGN_EXPIRY", vm.toString(CNGN_EXPIRY));
    vm.setEnv("EURC_TAKER_FEE_RATE", vm.toString(uint(5e14)));
    vm.setEnv("CNGN_TAKER_FEE_RATE", vm.toString(uint(1.5e15)));
    vm.setEnv("EURC_MAKER_OWNER", vm.toString(EURC_MAKER));
    vm.setEnv("CNGN_MAKER_OWNER", vm.toString(CNGN_MAKER));
    params = script.loadParams();
    vm.startPrank(DEPLOYER);
    book = script.deploy(params);
    vm.stopPrank();
    sa = SubAccounts(params.subAccounts);
  }

  function _vault(bytes memory data) internal {
    vm.prank(params.vault);
    (bool ok, bytes memory ret) = address(book).call(data);
    if (!ok) {
      assembly {
        revert(add(ret, 32), mload(ret))
      }
    }
  }

  /// The setup batch as the script writes it, read back from its own JSON.
  function _setup() internal {
    bytes memory raw = vm.parseJson(script.vaultActionsJson(address(book), params));
    Action[] memory actions = abi.decode(raw, (Action[]));
    assertEq(actions.length, script.vaultActionCount());
    for (uint i; i < actions.length; ++i) {
      assertEq(actions[i].to, address(book));
      assertEq(actions[i].digest, keccak256(abi.encodePacked(actions[i].to, keccak256(actions[i].data))));
      _vault(actions[i].data);
    }
  }

  function _enable() internal {
    bytes memory raw = vm.parseJson(script.enableActionsJson(address(book), params));
    Action[] memory actions = abi.decode(raw, (Action[]));
    assertEq(actions.length, script.enableActionCount());
    for (uint i; i < actions.length; ++i) {
      _vault(actions[i].data);
    }
  }

  /// JSON objects decode with their keys in alphabetical order
  struct Action {
    bytes data;
    string description;
    bytes32 digest;
    address to;
    string value;
  }

  function testThePostconditionsHold() public view {
    script.assertDeployment(book, params, DEPLOYER);
    assertEq(params.eurc.subId, EURC_EXPIRY);
    assertEq(params.cngn.subId, CNGN_EXPIRY);
    assertEq(
      address(book.markets(1).adapter), 0x9E9aB6ee5ccf0b050Eba0b64Ce9429334D49FfEB, "EURC prices off its adapter"
    );
    assertEq(address(book.markets(2).adapter), address(0), "cNGN has none");
    assertEq(book.indexFeedOf(2), 0xFaC420d160C7c219A72DC676971670980bAC20a5);
    assertEq(script.symbolOf(params.eurc), "EURC-31DEC26");
    assertEq(script.symbolOf(params.cngn), "cNGN-31DEC26");
  }

  function testAUsedDeployerMustBeNamed() public {
    vm.expectRevert(
      bytes("deployer key must be single use: it has sent transactions before (name it in USED_DEPLOYER to accept)")
    );
    script.checkDeployer(params, DEPLOYER, 7, address(0));
    script.checkDeployer(params, DEPLOYER, 7, DEPLOYER);
    vm.expectRevert(bytes("deployer is a maker owner"));
    script.checkDeployer(params, CNGN_MAKER, 0, address(0));
  }

  /// The bounds a mistyped env would cross, on an edited copy (tests share the process environment).
  function testTheBoundsHold() public {
    DeployOnchainBookV3.Params memory p = params;
    p.cngn.tickSize = 1e15;
    vm.expectRevert(bytes("cNGN tick: 1 to 1e12"));
    script.checkParams(p);
    p = _fresh();
    p.eurc.takerFeeRate = 0.02e18;
    vm.expectRevert(bytes("EURC fee over 1%: give it 18dp (5 bps is 5e14)"));
    script.checkParams(p);
    p = _fresh();
    p.cngn.makerOwner = address(0);
    vm.expectRevert(bytes("set cNGN_MAKER_OWNER"));
    script.checkParams(p);
    p = _fresh();
    p.eurc.indexFeed = address(0xfeed);
    vm.expectRevert(bytes("EURC: the future's index is not the artifact's"));
    script.checkParams(p);
    p = _fresh();
    p.cngn.minLots = 0;
    vm.expectRevert(bytes("cNGN MIN_LOTS: 1 to 1,000"));
    script.checkParams(p);
    script.checkParams(params);
  }

  /// A series the future has not listed is refused by name (no next expiry is listed at this block).
  function testAnUnlistedSeriesIsRefused() public {
    DeployOnchainBookV3.Params memory p = script.loadChainParams(uint64(EURC_EXPIRY + 31 days), uint64(CNGN_EXPIRY));
    vm.expectRevert(bytes("EURC: the series is not listed, or settled"));
    script.checkParams(p);
  }

  /// Setup, then nothing fills until enable; then a self-priced take on each pair through the live engine.
  function testSetupThenEnableThenBothPairsFill() public {
    _setup();
    assertEq(book.owner(), params.vault);
    assertTrue(book.makerAllowed(EURC_MAKER) && book.makerAllowed(CNGN_MAKER));

    uint eurcMaker = _account(EURC_MAKER, 5_000e6);
    uint cngnMaker = _account(CNGN_MAKER, 5_000e6);
    uint taker = _account(address(0xb0b), 5_000e6);
    _quote(EURC_MAKER, eurcMaker, 1, params.eurc);
    _quote(CNGN_MAKER, cngnMaker, 2, params.cngn);

    vm.prank(address(0xb0b));
    vm.expectRevert(OnchainBook.OB_MarketDisabled.selector);
    book.take(_takeOrder(1, taker, 5), "");

    _enable();
    for (uint id = 1; id <= 2; ++id) {
      vm.prank(address(0xb0b));
      (uint filled,) = book.take(_takeOrder(id, taker, 5), "");
      assertEq(filled, 5e15, "a self-priced take fills, no reports attached");
    }
    assertEq(sa.getBalance(taker, IAsset(params.eurc.future), params.eurc.subId), int(5e15));
    assertEq(sa.getBalance(taker, IAsset(params.cngn.future), params.cngn.subId), int(5e15));
  }

  /// v3's half on the live engine: a resting cNGN bid (margined at post), then a sell that fills it before any spline.
  function testARestingOrderPostsAndFills() public {
    _setup();
    _enable();
    uint cngnMaker = _account(CNGN_MAKER, 5_000e6);
    _quote(CNGN_MAKER, cngnMaker, 2, params.cngn);
    uint bidder = _account(address(0xa11ce), 5_000e6);
    uint seller = _account(address(0xb0b), 5_000e6);
    uint index = _index(params.cngn);
    uint price = (index / params.cngn.tickSize) * params.cngn.tickSize; // at the index: above the spline's bid

    OnchainBook.PlaceOrder memory q = OnchainBook.PlaceOrder({
      marketId: 2,
      accountId: bidder,
      isBuy: true,
      amount: 50 * 1e15,
      price: price,
      orderType: OnchainBook.OrderType.PostOnly,
      reduceOnly: false,
      expiry: 0,
      maxFee: 0,
      deadline: uint64(block.timestamp),
      maxLevels: 255,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
    vm.prank(address(0xa11ce));
    (uint filled,, uint orderId) = book.placeOrder(q, "");
    assertEq(filled, 0);
    assertGt(orderId, 0, "rested");
    assertEq(book.liveOrders(2), 1);

    OnchainBook.TakeOrder memory o = _takeOrder(2, seller, 30);
    o.isBuy = false;
    o.limitPrice = 0;
    vm.prank(address(0xb0b));
    (uint got, uint avg) = book.take(o, "");
    assertEq(got, 30e15);
    assertEq(avg, price, "the resting bid, at its price");
    assertEq(sa.getBalance(bidder, IAsset(params.cngn.future), params.cngn.subId), int(30e15));
    assertEq(sa.getBalance(cngnMaker, IAsset(params.cngn.future), params.cngn.subId), 0, "the spline untouched");
    assertEq(book.liveOrders(2), 1, "20 lots still rest");
  }

  /// A dust order is refused at the market's minimum.
  function testUnderTheMinimumIsRefused() public {
    _setup();
    _enable();
    uint bidder = _account(address(0xa11ce), 5_000e6);
    OnchainBook.PlaceOrder memory q = OnchainBook.PlaceOrder({
      marketId: 1,
      accountId: bidder,
      isBuy: true,
      amount: 9 * 1e15,
      price: 1e18,
      orderType: OnchainBook.OrderType.PostOnly,
      reduceOnly: false,
      expiry: 0,
      maxFee: 0,
      deadline: uint64(block.timestamp),
      maxLevels: 255,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
    vm.prank(address(0xa11ce));
    vm.expectRevert();
    book.placeOrder(q, "");
  }

  ///////////////////////////////////////////
  // the live BookCustodian: app users' path //
  ///////////////////////////////////////////

  /// The vault allows the v3 book on the live custodian only through its 48-hour queue: as a Book (takes) and a Module
  /// (`act` -> `onAct`, resting orders). The cutover waits on this; the makers move after it.
  function testTheCustodianAllowsTheBookOnlyAfterItsDelay() public {
    vm.startPrank(params.vault);
    CUSTODIAN.queue(BookCustodian.Kind.Book, address(book));
    CUSTODIAN.queue(BookCustodian.Kind.Module, address(book));
    vm.expectRevert(BookCustodian.BC_TooEarly.selector);
    CUSTODIAN.enable(BookCustodian.Kind.Book, address(book));
    vm.warp(block.timestamp + 48 hours);
    CUSTODIAN.enable(BookCustodian.Kind.Book, address(book));
    CUSTODIAN.enable(BookCustodian.Kind.Module, address(book));
    vm.stopPrank();
    assertTrue(CUSTODIAN.allowed(BookCustodian.Kind.Book, address(book)));
    assertTrue(CUSTODIAN.allowed(BookCustodian.Kind.Module, address(book)));
  }

  /// On the live custodian: A rests a cNGN ask through `act` (persisting its grant), B buys through `act` (IOC) and fills
  /// it at A's price before the spline; then B takes the spline through `BookCustodian.take`.
  function testAppUsersTradeThroughTheLiveCustodian() public {
    _setup();
    _enable();
    _allowOnCustodian();
    uint cngnMaker = _account(CNGN_MAKER, 5_000e6);
    _quote(CNGN_MAKER, cngnMaker, 2, params.cngn);
    (uint aPk, uint bPk) = (0xA11CE5, 0xB0B5);
    uint accA = _custodied(vm.addr(aPk));
    uint accB = _custodied(vm.addr(bPk));
    uint tick = params.cngn.tickSize;
    uint price = (_index(params.cngn) / tick + 10) * tick; // inside the spline's ask (20 ticks out)
    // an order's price is a tick under 2^24 (0.167 USDC on cNGN): a limit far through the book is refused, unlike a take's

    _act(
      aPk,
      accA,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accA, false, 30, price, OnchainBook.OrderType.PostOnly)),
      0,
      30e15,
      0,
      true
    );
    (, uint32[] memory asks) = book.ordersOf(2, accA);
    assertEq(asks.length, 1, "A's ask rests");

    _act(
      bPk,
      accB,
      OnchainBook.CustodianAction.Place,
      abi.encode(_po(accB, true, 30, price + 50 * tick, OnchainBook.OrderType.ImmediateOrCancel)),
      30e15,
      0,
      1_000e18,
      false
    );
    assertEq(sa.getBalance(accB, IAsset(params.cngn.future), params.cngn.subId), int(30e15));
    assertEq(
      sa.getBalance(accA, IAsset(params.cngn.future), params.cngn.subId), -int(30e15), "filled on A's persisted grant"
    );
    assertEq(sa.getBalance(cngnMaker, IAsset(params.cngn.future), params.cngn.subId), 0, "before the spline");

    BookCustodian.Take memory t = BookCustodian.Take({
      accountId: accB,
      book: address(book),
      marketId: 2,
      isBuy: true,
      amount: 20e15,
      limitPrice: 1e18,
      minFill: 0,
      maxFee: 1_000e18,
      deadline: uint64(block.timestamp),
      maxLevels: 255,
      reduceOnly: false,
      nonce: 77
    });
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(bPk, CUSTODIAN.takeDigest(t));
    (uint filled,) = CUSTODIAN.take(t, abi.encodePacked(r, s, v), "");
    assertEq(filled, 20e15);
    assertEq(sa.getBalance(cngnMaker, IAsset(params.cngn.future), params.cngn.subId), -int(20e15), "the spline");
  }

  /// Through the queue as the vault will, then back to the fork's time so the index is fresh.
  function _allowOnCustodian() internal {
    uint t0 = block.timestamp;
    vm.startPrank(params.vault);
    CUSTODIAN.queue(BookCustodian.Kind.Book, address(book));
    CUSTODIAN.queue(BookCustodian.Kind.Module, address(book));
    vm.warp(t0 + 48 hours);
    CUSTODIAN.enable(BookCustodian.Kind.Book, address(book));
    CUSTODIAN.enable(BookCustodian.Kind.Module, address(book));
    vm.stopPrank();
    vm.warp(t0);
  }

  function _custodied(address wallet) internal returns (uint acc) {
    acc = CUSTODIAN.openAccount(wallet, IManager(params.engine));
    deal(USDC, wallet, 1_000e6);
    vm.startPrank(wallet);
    IERC20Metadata(USDC).approve(address(CUSTODIAN), type(uint).max);
    CUSTODIAN.deposit(acc, ICustodianAsset(params.cash), 1_000e6);
    vm.stopPrank();
  }

  uint custodianNonce;

  function _act(
    uint pk,
    uint acc,
    OnchainBook.CustodianAction action,
    bytes memory args,
    uint positive,
    uint negative,
    uint fee,
    bool persist
  ) internal {
    uint n = (positive + negative > 0 ? 1 : 0) + (fee > 0 ? 1 : 0);
    BookCustodian.Grant[] memory g = new BookCustodian.Grant[](n);
    if (positive + negative > 0) g[0] = BookCustodian.Grant(params.cngn.future, params.cngn.subId, positive, negative);
    if (fee > 0) g[n - 1] = BookCustodian.Grant(params.cash, 0, 0, fee);
    BookCustodian.Action memory x = BookCustodian.Action({
      accountId: acc,
      module: address(book),
      data: abi.encode(action, args),
      grants: g,
      persist: persist,
      nonce: ++custodianNonce,
      deadline: uint64(block.timestamp)
    });
    (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, CUSTODIAN.actDigest(x));
    CUSTODIAN.act(x, abi.encodePacked(r, s, v));
  }

  function _po(uint acc, bool isBuy, uint lots, uint price, OnchainBook.OrderType t)
    internal
    view
    returns (OnchainBook.PlaceOrder memory)
  {
    return OnchainBook.PlaceOrder({
      marketId: 2,
      accountId: acc,
      isBuy: isBuy,
      amount: lots * 1e15,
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

  ////////////
  // helpers //
  ////////////

  function _fresh() internal view returns (DeployOnchainBookV3.Params memory) {
    return params;
  }

  function _index(DeployOnchainBookV3.MarketParams memory m) internal view returns (uint index) {
    (index,) = FutureAssetLike(m.future).indexFeed().getSpot();
  }

  /// One self-priced region of 1,000 lots each side at the index, 20 ticks of half spread.
  function _quote(address owner, uint acc, uint marketId, DeployOnchainBookV3.MarketParams memory m) internal {
    OnchainBook.Region[] memory r = new OnchainBook.Region[](1);
    r[0] = OnchainBook.Region(1000, 0);
    vm.startPrank(owner);
    book.setCurve(1, r);
    book.registerMaker(marketId, acc);
    OnchainBook.SplineUpdate[] memory u = new OnchainBook.SplineUpdate[](1);
    u[0] = OnchainBook.SplineUpdate(marketId, acc, int32(int(_index(m) / m.tickSize)), 20, 1, 1, 0, 0, 0, 60, 1, true);
    book.updateSplines(u);
    vm.stopPrank();
  }

  function _takeOrder(uint marketId, uint acc, uint lots) internal view returns (OnchainBook.TakeOrder memory) {
    return OnchainBook.TakeOrder({
      marketId: marketId,
      takerAccountId: acc,
      isBuy: true,
      amount: lots * 1e15,
      limitPrice: 10e18,
      minFill: 0,
      maxFee: 1_000e18,
      deadline: uint64(block.timestamp),
      maxLevels: 255,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
  }

  function _account(address owner, uint usdc) internal returns (uint acc) {
    acc = sa.createAccount(owner, IManager(params.engine));
    deal(USDC, owner, usdc);
    vm.startPrank(owner);
    IERC20Metadata(USDC).approve(params.cash, usdc);
    CashAsset(params.cash).deposit(acc, usdc);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](3);
    a[0] = IAllowances.AssetAllowance(IAsset(params.eurc.future), type(uint).max, type(uint).max);
    a[1] = IAllowances.AssetAllowance(IAsset(params.cngn.future), type(uint).max, type(uint).max);
    a[2] = IAllowances.AssetAllowance(IAsset(params.cash), type(uint).max, type(uint).max);
    sa.setAssetAllowances(acc, address(book), a);
    vm.stopPrank();
  }
}

interface SpotLike {
  function getSpot() external view returns (uint, uint);
}

interface FutureAssetLike {
  function indexFeed() external view returns (SpotLike);
}
