// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {WrappedERC20Asset} from "../../src/assets/WrappedERC20Asset.sol";
import {FutureAssetV2} from "../../src/legacy/v2/FutureAssetV2.sol";
import {MarginEngine} from "../../src/risk-managers/MarginEngine.sol";
import {IMarginEngine} from "../../src/interfaces/IMarginEngine.sol";
import {ISpotFeed} from "../../src/interfaces/ISpotFeed.sol";

/**
 * The live cNGN hedge taken to expiry: account 79, short one contract of cNGN-31DEC26 against 1,000,000 cNGN, opened
 * by scripts/cngn-hedge-setup.s.sol on 2026-12-19 (tx 0x6a2bb14e…c85c) and already owing about $2. On Base at a pinned
 * block just after the sale, nothing sent.
 *
 * What it pins: the series settles and the short closes out with the loan still open, whichever way the naira went; no
 * cNGN is sold; and all of the cNGN comes out once the loan is repaid, not before.
 *
 * Modelled: the index jumps to its final price for the fixing window and the samples are taken on time. This series is
 * the v2 asset, which has no recovery window: if sampling breaks, only its owner can settle it (setSettlementPrice),
 * which is not covered here. The stable feed is held at 1.
 */
contract CngnHedgeExpiryFork is Test {
  uint constant FORK_BLOCK = 72_664_400;

  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  CashAsset constant CASH = CashAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  FutureAssetV2 constant FUTURE = FutureAssetV2(0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75);
  WrappedERC20Asset constant BASE = WrappedERC20Asset(0x37c976bb5d4887a714ef19AF6B83e34fe2f37c98);
  MarginEngine constant ENGINE = MarginEngine(0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950);
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  address constant CNGN = 0x46C85152bFe9f96829aA94755D9f915F9B10EF5F;

  uint96 constant SUB_ID = 1798725600; // cNGN-31DEC26
  uint constant ACC = 79;
  uint constant HEDGED = 1_000_000; // whole cNGN, posted and sold

  address holder;
  uint index0;

  function setUp() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), FORK_BLOCK);
    holder = SUBACCOUNTS.ownerOf(ACC);
    (index0,) = FUTURE.indexFeed().getSpot();
    assertEq(SUBACCOUNTS.getBalance(ACC, FUTURE, SUB_ID), -1e18, "the live short");
    assertEq(SUBACCOUNTS.getBalance(ACC, BASE, 0), int(HEDGED * 1e18), "the live collateral");
    assertLt(_cash(), 0, "the live loan");
  }

  function _cash() internal view returns (int) {
    return SUBACCOUNTS.getBalance(ACC, CASH, 0);
  }

  /// Settle the series at `price` and close the short, as anyone may.
  function _expireAt(uint price) internal {
    vm.mockCall(
      address(FUTURE.indexFeed()), abi.encodeWithSelector(ISpotFeed.getSpot.selector), abi.encode(price, 1e18)
    );
    vm.mockCall(
      address(ENGINE.stableFeed()), abi.encodeWithSelector(ISpotFeed.getSpot.selector), abi.encode(1e18, 1e18)
    );
    uint window = FUTURE.fixingWindow();
    uint step = FUTURE.maxSampleGap() / 2;
    for (uint t = SUB_ID - window; t < SUB_ID; t += step) {
      vm.warp(t);
      FUTURE.recordFixingSample(SUB_ID);
    }
    vm.warp(SUB_ID);
    FUTURE.recordFixingSample(SUB_ID);
    vm.warp(SUB_ID + 1);

    vm.startPrank(makeAddr("anyone"));
    FUTURE.fixSettlementFromIndex(SUB_ID);
    assertEq(FUTURE.futureContracts(SUB_ID).markPrice, price, "fixed at the index");

    CASH.accrueInterest();
    ENGINE.settleInterest(ACC);
    int before = _cash();
    int pending = FUTURE.getPendingVM(ACC, SUB_ID);
    ENGINE.closeOutExpired(ACC, SUB_ID); // before any other holder, the maker that owes or is owed included
    vm.stopPrank();

    assertEq(SUBACCOUNTS.getBalance(ACC, FUTURE, SUB_ID), 0, "closed out");
    assertEq(_cash() - before, pending, "paid the last VM and nothing else");
    assertEq(SUBACCOUNTS.getBalance(ACC, BASE, 0), int(HEDGED * 1e18), "no cNGN sold");
  }

  function _withdrawAllCngn() internal {
    uint before = IERC20Metadata(CNGN).balanceOf(holder);
    vm.prank(holder);
    BASE.withdraw(ACC, HEDGED * 1e6, holder);
    assertEq(IERC20Metadata(CNGN).balanceOf(holder) - before, HEDGED * 1e6, "all the cNGN is out");
  }

  /// The naira up 20%: the loss stays a loan after the close-out, and the cNGN is held until it is repaid.
  function testExpiryWithTheNairaUpLeavesALoanThatFreesTheCngnOnceRepaid() public {
    _expireAt(index0 * 12 / 10);
    int loan = _cash();
    assertLt(loan, -int(HEDGED * index0 * 19 / 100), "the rise is owed");
    assertGt(ENGINE.getMargin(ACC, true), 0, "still well collateralised");

    vm.prank(holder);
    vm.expectRevert(IMarginEngine.SRM_PortfolioBelowMargin.selector);
    BASE.withdraw(ACC, HEDGED * 1e6, holder);

    uint repay = uint(-loan) / 1e12 + 1;
    deal(USDC, holder, repay);
    vm.startPrank(holder);
    IERC20Metadata(USDC).approve(address(CASH), repay);
    CASH.deposit(ACC, repay);
    vm.stopPrank();
    assertGe(_cash(), 0, "repaid");
    _withdrawAllCngn();
    console2.log("USDC to repay (6 dp):", repay);
  }

  /// The naira down 20%: the gain clears the loan and leaves in USDC, with all of the cNGN.
  function testExpiryWithTheNairaDownPaysOutUsdcAndTheCngn() public {
    _expireAt(index0 * 8 / 10);
    int cash = _cash();
    assertGt(cash, int(HEDGED * index0 * 19 / 100), "the fall is paid");
    _withdrawAllCngn();

    uint out = uint(cash) / 1e12;
    uint before = IERC20Metadata(USDC).balanceOf(holder);
    vm.prank(holder);
    CASH.withdraw(ACC, out, holder);
    assertEq(IERC20Metadata(USDC).balanceOf(holder) - before, out, "real USDC out");
    console2.log("USDC out (6 dp):", out);
  }
}
