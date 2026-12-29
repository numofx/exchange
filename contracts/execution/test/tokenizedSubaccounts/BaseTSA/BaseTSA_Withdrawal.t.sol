pragma solidity ^0.8.18;

import "../utils/LBTSATestUtils.sol";
/*
Withdrawals:
- ✅withdrawals are processed sequentially
- ✅withdrawals are blocked when there is a liquidation
- ✅only shareKeeper can process withdrawals before the withdrawal delay
- ✅withdrawals can be processed by anyone if not processed in time
- ✅cannot be processed if no funds available for withdraw
- ✅can be processed partially if not enough funds available
- ✅withdrawals cannot be processed if already processed
- ✅can have multiple processed in one transaction, will stop once no funds available
- ✅can have multiple processed in one transaction, will stop once withdrawal delay is not met
- ✅withdrawals will be scaled by the withdrawScale
- withdrawals will collect fees correctly (before totalSupply is changed)
*/

contract BaseTSA_WithdrawalTests is LBTSATestUtils {
  function setUp() public override {
    super.setUp();
    deployPredeposit(address(0));
    upgradeToLBTSA();
    setupLBTSA();
  }

  function testWithdrawals() public {
    _depositToTSA(1000 * MARKET_UNIT);

    // withdrawals are processed sequentially

    lbtsa.requestWithdrawal(100 * MARKET_UNIT);
    lbtsa.requestWithdrawal(200 * MARKET_UNIT);
    lbtsa.requestWithdrawal(300 * MARKET_UNIT);

    // totalSupply includes pending withdrawals
    assertEq(lbtsa.totalPendingWithdrawals(), 600 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 1000 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 0);

    lbtsa.processWithdrawalRequests(1);
    assertEq(lbtsa.totalPendingWithdrawals(), 500 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 900 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 100 * MARKET_UNIT);

    lbtsa.processWithdrawalRequests(1);
    assertEq(lbtsa.totalPendingWithdrawals(), 300 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 700 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 300 * MARKET_UNIT);

    lbtsa.processWithdrawalRequests(1);
    assertEq(lbtsa.totalPendingWithdrawals(), 0);
    assertEq(lbtsa.totalSupply(), 400 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 600 * MARKET_UNIT);
  }

  function testWithdrawalReverts() public {
    _depositToTSA(1000 * MARKET_UNIT);

    // withdrawals are blocked when there is a liquidation
    uint w1 = lbtsa.requestWithdrawal(100 * MARKET_UNIT);
    uint w2 = lbtsa.requestWithdrawal(200 * MARKET_UNIT);
    uint w3 = lbtsa.requestWithdrawal(300 * MARKET_UNIT);

    uint auctionId = _createInsolventAuction();
    assertTrue(auction.getIsWithdrawBlocked());

    vm.expectRevert(BaseTSA.BTSA_Blocked.selector);
    lbtsa.processWithdrawalRequests(1);

    // clear auction
    _clearAuction(auctionId);

    // only shareKeeper can process withdrawals before the withdrawal delay
    vm.prank(address(0xaa));
    vm.expectRevert(BaseTSA.BTSA_OnlyShareKeeper.selector);
    lbtsa.processWithdrawalRequests(1);

    // nothing happened, check state
    assertEq(lbtsa.totalPendingWithdrawals(), 600 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 1000 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 0);

    lbtsa.processWithdrawalRequests(1);

    // check state
    assertEq(lbtsa.totalPendingWithdrawals(), 500 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 900 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 100 * MARKET_UNIT);

    // cannot be processed if no funds available for withdraw
    _executeDeposit(900 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(tsa)), 0);

    lbtsa.processWithdrawalRequests(1);

    // check state
    assertEq(lbtsa.totalPendingWithdrawals(), 500 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 900 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 100 * MARKET_UNIT);

    // can be processed partially if not enough funds available

    // partially withdraw, so 50 can be filled of the withdrawal request
    _executeWithdrawal(50 * MARKET_UNIT);

    lbtsa.processWithdrawalRequests(1);

    BaseTSA.WithdrawalRequest memory withdrawReq = lbtsa.queuedWithdrawal(w2);
    assertEq(withdrawReq.amountShares, 150 * MARKET_UNIT);
    assertEq(withdrawReq.assetsReceived, 50 * MARKET_UNIT);

    // check state
    assertEq(lbtsa.totalPendingWithdrawals(), 450 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 850 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 150 * MARKET_UNIT);

    // withdrawals cannot be processed if already processed
    _executeWithdrawal(350 * MARKET_UNIT);

    lbtsa.processWithdrawalRequests(2);

    // check state
    // 100 remaining for w3
    assertEq(lbtsa.totalPendingWithdrawals(), 100 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 500 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 500 * MARKET_UNIT);

    withdrawReq = lbtsa.queuedWithdrawal(w2);
    assertEq(withdrawReq.amountShares, 0);
    assertEq(withdrawReq.assetsReceived, 200 * MARKET_UNIT);

    withdrawReq = lbtsa.queuedWithdrawal(w3);
    assertEq(withdrawReq.amountShares, 100 * MARKET_UNIT);
    assertEq(withdrawReq.assetsReceived, 200 * MARKET_UNIT);
  }

  function testWithdrawalMultiple() public {
    _depositToTSA(1000 * MARKET_UNIT);

    // can have multiple processed in one transaction, will stop once no funds available
    lbtsa.requestWithdrawal(100 * MARKET_UNIT);
    vm.warp(block.timestamp + 1 days);
    lbtsa.requestWithdrawal(200 * MARKET_UNIT);
    vm.warp(block.timestamp + 2 days);
    lbtsa.requestWithdrawal(300 * MARKET_UNIT);

    vm.warp(block.timestamp + 5 days);

    lbtsa.processWithdrawalRequests(2);

    // check state
    assertEq(lbtsa.totalPendingWithdrawals(), 300 * MARKET_UNIT);
    assertEq(lbtsa.totalSupply(), 700 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);
    assertEq(markets[MARKET].erc20.balanceOf(address(this)), 300 * MARKET_UNIT);
  }

  function testWithdrawScale() public {
    _depositToTSA(1000 * MARKET_UNIT);

    BaseTSA.TSAParams memory params = lbtsa.getTSAParams();
    params.withdrawScale = 0.9e18;
    lbtsa.setTSAParams(params);

    uint w1 = lbtsa.requestWithdrawal(100 * MARKET_UNIT);
    uint w2 = lbtsa.requestWithdrawal(200 * MARKET_UNIT);
    uint w3 = lbtsa.requestWithdrawal(300 * MARKET_UNIT);

    lbtsa.processWithdrawalRequests(3);

    // Each withdrawal will get half of the requested amount, meaning future ones will
    // get more and more

    assertEq(lbtsa.totalPendingWithdrawals(), 0);
    assertEq(lbtsa.totalSupply(), 400 * MARKET_UNIT);
    assertEq(lbtsa.balanceOf(address(this)), 400 * MARKET_UNIT);

    BaseTSA.WithdrawalRequest memory withdrawReq = lbtsa.queuedWithdrawal(w1);
    assertEq(withdrawReq.amountShares, 0);
    assertEq(withdrawReq.assetsReceived, 90 * MARKET_UNIT);

    withdrawReq = lbtsa.queuedWithdrawal(w2);
    assertEq(withdrawReq.amountShares, 0);
    // (200 * 0.9 / 900) * 910
    assertApproxEqAbs(withdrawReq.assetsReceived, 182 * MARKET_UNIT, 0.000001e18);

    withdrawReq = lbtsa.queuedWithdrawal(w3);
    assertEq(withdrawReq.amountShares, 0);
    // (300 * 0.9 / 700) * 728
    assertApproxEqAbs(withdrawReq.assetsReceived, 2808 * MARKET_UNIT / 10, 0.000001e18);

    assertApproxEqAbs(markets[MARKET].erc20.balanceOf(address(this)), 5528 * MARKET_UNIT / 10, 0.000001e18);
  }

  function testWithdrawReverts() public {
    vm.expectRevert(BaseTSA.BTSA_InsufficientBalance.selector);
    lbtsa.requestWithdrawal(100 * MARKET_UNIT);

    vm.expectRevert(BaseTSA.BTSA_InvalidWithdrawalAmount.selector);
    lbtsa.requestWithdrawal(0);
  }
}
