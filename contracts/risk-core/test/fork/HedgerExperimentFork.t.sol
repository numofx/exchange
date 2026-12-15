// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {IAllowances} from "../../src/interfaces/IAllowances.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {OnchainBook} from "../../src/periphery/OnchainBook.sol";
import {FifoBookLib} from "../../src/periphery/FifoBookLib.sol";

/**
 * The hedge experiment's plan, rehearsed on Base at a pinned block (2026-12-15), nothing sent:
 *   1. #60's half spread widened 103 -> 303 ticks (as the book maker would send it after the env change);
 *   2. a hedger account (bounded allowances, $400) rests a PostOnly sell of 150 lots at #60's best ask before the
 *      widening (H), expiring in 1 h;
 *   3. a 75-lot lock (a $50 Earn lock at 1x) fills from the hedger alone, at H; the fill reconciles three ways;
 *   4. a lock bigger than what is left spills into #60 in the same transaction, inside the Earn card's 0.5% bound;
 *   5. the abort case: #60 repriced down to H wins the tie, and the hedger fills nothing.
 * The order's 1 h expiry is checked as stored; an expired order being skipped is OnchainBookFifo.t.sol's
 * testAnExpiredOrderIsSkippedAndRemoved (a fork warped 1 h has a stale index, and the book rightly stops quoting).
 * The lock is a FillOrKill placeOrder from the taker's own account: the same _placeOrder -> _take path the
 * BookCustodian's act reaches (OnchainBookTaker.sol:197).
 */
contract HedgerExperimentFork is Test {
  uint constant FORK_BLOCK = 70_860_000;

  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  CashAsset constant CASH = CashAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  IAsset constant FUTURE = IAsset(0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75);
  address constant ENGINE = 0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950;
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  uint constant MARKET = 2;
  uint constant SUB_ID = 1798725600; // cNGN-31DEC26
  uint constant MAKER = 60;

  uint constant TICK = 1e10;
  uint constant LOT = 1e15;
  uint constant BOUND_BPS = 50; // swap-app lib/futures-lock.ts PRICE_BOUND_BPS
  uint32 constant WIDE = 303;
  uint constant ORDER_LOTS = 150;
  uint constant ORDER_TTL = 1 hours;

  bytes32 constant ORDER_FILLED = keccak256("OrderFilled(uint256,uint256,uint256,uint256,uint256)");
  bytes32 constant FILL = keccak256("Fill(uint256,uint256,uint256,bool,uint256,uint256,uint256)");

  address hedger = makeAddr("hedger");
  address taker = makeAddr("taker");
  uint hedgerAcc;
  uint takerAcc;
  uint h; // the hedger's ask: #60's best ask before the widening
  uint orderId;

  function setUp() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), FORK_BLOCK);
    h = _bestAsk();
    _respline(0, WIDE);

    // the hedger: $400, the book allowed to sell 1 contract and to move cash for variation margin, nothing more
    hedgerAcc = SUBACCOUNTS.createAccount(hedger, IManager(ENGINE));
    _fund(hedger, hedgerAcc, 400e6);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(FUTURE, 0, ORDER_LOTS * LOT);
    a[1] = IAllowances.AssetAllowance(IAsset(address(CASH)), 400e18, 400e18);
    vm.prank(hedger);
    SUBACCOUNTS.setAssetAllowances(hedgerAcc, address(BOOK), a);
    vm.prank(hedger);
    (,, orderId) = BOOK.placeOrder(_po(hedgerAcc, false, ORDER_LOTS, h, OnchainBook.OrderType.PostOnly, ORDER_TTL), "");

    // the lock's account, as the custodian's would be: funded, the book allowed both ways
    takerAcc = SUBACCOUNTS.createAccount(taker, IManager(ENGINE));
    _fund(taker, takerAcc, 2_000e6);
    IAllowances.AssetAllowance[] memory t = new IAllowances.AssetAllowance[](2);
    t[0] = IAllowances.AssetAllowance(FUTURE, type(uint).max, type(uint).max);
    t[1] = IAllowances.AssetAllowance(IAsset(address(CASH)), type(uint).max, type(uint).max);
    vm.prank(taker);
    SUBACCOUNTS.setAssetAllowances(takerAcc, address(BOOK), t);
  }

  /////////////
  // Helpers //
  /////////////

  function _spline() internal view returns (OnchainBook.SplineView memory) {
    return BOOK.splines(MARKET, MAKER);
  }

  /// #60's spline re-sent as the book maker would: its mid moved by `midDelta` ticks, the given half spread.
  function _respline(int32 midDelta, uint32 halfSpread) internal {
    OnchainBook.SplineView memory sp = _spline();
    OnchainBook.SplineUpdate[] memory u = new OnchainBook.SplineUpdate[](1);
    u[0] = OnchainBook.SplineUpdate({
      marketId: MARKET,
      accountId: MAKER,
      offsetTicks: sp.offsetTicks + midDelta,
      halfSpreadTicks: halfSpread,
      bidCurve: sp.bidCurve,
      askCurve: sp.askCurve,
      skewTicksPerLot: sp.skewTicksPerLot,
      maxSkewTicks: sp.maxSkewTicks,
      refillLotsPerSecond: sp.refillLotsPerSecond,
      ttl: 60,
      seq: sp.seq + 1,
      selfPriced: true // #60 is self-priced (MM_BOOK_SELF_PRICED); the getter does not return it
    });
    vm.prank(sp.owner);
    BOOK.updateSplines(u);
  }

  function _fund(address owner, uint acc, uint usdc) internal {
    deal(USDC, owner, usdc);
    vm.startPrank(owner);
    IERC20Metadata(USDC).approve(address(CASH), usdc);
    CASH.deposit(acc, usdc);
    vm.stopPrank();
  }

  function _po(uint acc, bool isBuy, uint lots, uint price, OnchainBook.OrderType t, uint ttl)
    internal
    view
    returns (OnchainBook.PlaceOrder memory)
  {
    return OnchainBook.PlaceOrder({
      marketId: MARKET,
      accountId: acc,
      isBuy: isBuy,
      amount: lots * LOT,
      price: price,
      orderType: t,
      reduceOnly: false,
      expiry: ttl == 0 ? 0 : uint64(block.timestamp + ttl),
      maxFee: 1_000e18,
      deadline: uint64(block.timestamp),
      maxLevels: 20,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
  }

  function _takeOrder(uint lots) internal view returns (OnchainBook.TakeOrder memory) {
    return OnchainBook.TakeOrder({
      marketId: MARKET,
      takerAccountId: takerAcc,
      isBuy: true,
      amount: lots * LOT,
      limitPrice: type(uint).max / 2,
      minFill: 0,
      maxFee: 1_000e18,
      deadline: uint64(block.timestamp),
      maxLevels: 20,
      selfTradeMode: OnchainBook.SelfTradeMode.Abort,
      managerData: ""
    });
  }

  function _bestAsk() internal view returns (uint avg) {
    (, avg,,) = BOOK.quote(_takeOrder(1));
  }

  /// An Earn lock: quoted, bounded 0.5% above the quote (on the tick, rounded down), FillOrKill.
  function _lock(uint lots) internal returns (uint filled, uint avg, uint limit) {
    (, uint quoted,,) = BOOK.quote(_takeOrder(lots));
    limit = quoted * (10_000 + BOUND_BPS) / 10_000 / TICK * TICK;
    vm.prank(taker);
    (filled, avg,) = BOOK.placeOrder(_po(takerAcc, true, lots, limit, OnchainBook.OrderType.FillOrKill, 0), "");
  }

  function _pos(uint acc) internal view returns (int) {
    return SUBACCOUNTS.getBalance(acc, FUTURE, SUB_ID);
  }

  /// The three counts the hedger reconciles: OrderFilled amounts, the order's lots gone, and its position.
  function _reconcile(Vm.Log[] memory logs) internal view returns (uint fromEvents) {
    for (uint i; i < logs.length; ++i) {
      if (logs[i].emitter != address(BOOK) || logs[i].topics[0] != ORDER_FILLED) continue;
      if (uint(logs[i].topics[3]) != hedgerAcc) continue;
      (uint amount,) = abi.decode(logs[i].data, (uint, uint));
      fromEvents += amount;
    }
    uint fromOrder = (ORDER_LOTS - BOOK.order(MARKET, orderId).lots) * LOT;
    assertEq(fromEvents, fromOrder, "OrderFilled vs the order's lots");
    assertEq(-_pos(hedgerAcc), int(fromEvents), "OrderFilled vs the SubAccounts position");
  }

  function _fillsFrom(Vm.Log[] memory logs, uint maker) internal pure returns (uint n) {
    for (uint i; i < logs.length; ++i) {
      if (logs[i].topics[0] == FILL && uint(logs[i].topics[3]) == maker) ++n;
    }
  }

  ///////////
  // Setup //
  ///////////

  function testSetupWidensTheSplineAndRestsTheHedgersAsk() public view {
    assertEq(_spline().halfSpreadTicks, WIDE);
    assertEq(_bestAsk(), h, "the hedger's ask is the book's best");
    FifoBookLib.Order memory o = BOOK.order(MARKET, orderId);
    assertEq(o.lots, ORDER_LOTS);
    assertEq(o.expiry, block.timestamp + ORDER_TTL);
    // #60's ask, past the hedger's level, sits 200 ticks out: inside the lock's bound
    (, uint avgPast,,) = BOOK.quote(_takeOrder(ORDER_LOTS + 1));
    uint splineAsk = avgPast * (ORDER_LOTS + 1) - h * ORDER_LOTS;
    // the average is floored to the wei, so the recovered price is within ORDER_LOTS + 1 wei
    assertApproxEqAbs(splineAsk, h + 200 * TICK, ORDER_LOTS + 1, "#60's best ask moved 200 ticks out");
    assertLt(splineAsk, h * (10_000 + BOUND_BPS) / 10_000, "inside the 0.5% bound");
  }

  //////////////////
  // First lock   //
  //////////////////

  /// $50 at 1x is ~75 lots: all from the hedger, at its price; #60 untouched; three counts agree.
  function testASmallLockFillsFromTheHedgerAlone() public {
    int makerBefore = _pos(MAKER);
    vm.recordLogs();
    (uint filled, uint avg,) = _lock(75);
    Vm.Log[] memory logs = vm.getRecordedLogs();
    assertEq(filled, 75 * LOT);
    assertEq(avg, h);
    assertEq(_pos(MAKER), makerBefore, "#60 untouched");
    assertEq(_fillsFrom(logs, MAKER), 0, "no Fill from #60");
    assertEq(_fillsFrom(logs, hedgerAcc), 1, "one Fill from the hedger");
    assertEq(_reconcile(logs), 75 * LOT);
    assertEq(_pos(takerAcc), int(75 * LOT));
  }

  /// A lock bigger than the order: the order in full, then #60, in one transaction, inside the bound.
  function testABiggerLockSpillsIntoTheSplineInsideTheBound() public {
    int makerBefore = _pos(MAKER);
    vm.recordLogs();
    (uint filled, uint avg, uint limit) = _lock(ORDER_LOTS + 100);
    Vm.Log[] memory logs = vm.getRecordedLogs();
    assertEq(filled, (ORDER_LOTS + 100) * LOT);
    assertLe(avg, limit);
    assertEq(_reconcile(logs), ORDER_LOTS * LOT, "the whole order");
    assertEq(_pos(MAKER) - makerBefore, -int(100 * LOT), "the rest from #60");
    assertEq(_fillsFrom(logs, MAKER), 1);
  }

  ///////////
  // Abort //
  ///////////

  /// #60's mid falls 200 ticks before the lock lands: its ask reaches H, wins the tie, and the hedger fills nothing.
  /// The lock still goes through. This is the "Fill from #60" abort.
  function testASplineRepricedToTheHedgersAskWinsTheTie() public {
    _respline(-200, WIDE);
    assertEq(_bestAsk(), h, "#60's ask now equals the hedger's");
    vm.recordLogs();
    (uint filled,,) = _lock(75);
    Vm.Log[] memory logs = vm.getRecordedLogs();
    assertEq(filled, 75 * LOT);
    assertEq(_fillsFrom(logs, MAKER), 1, "#60 filled");
    assertEq(_fillsFrom(logs, hedgerAcc), 0, "the hedger did not");
    assertEq(_reconcile(logs), 0);
  }
}
