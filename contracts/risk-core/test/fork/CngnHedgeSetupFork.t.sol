// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20Metadata} from "openzeppelin/token/ERC20/extensions/IERC20Metadata.sol";

import {SubAccounts} from "../../src/SubAccounts.sol";
import {IAllowances} from "../../src/interfaces/IAllowances.sol";
import {CashAsset} from "../../src/assets/CashAsset.sol";
import {MarginEngine} from "../../src/risk-managers/MarginEngine.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {OnchainBook} from "../../src/periphery/OnchainBook.sol";
import {CngnHedgeSetup} from "../../scripts/cngn-hedge-setup.s.sol";

/// scripts/cngn-hedge-setup.s.sol run on Base at a pinned block, nothing sent: its resting sell is filled by a buyer
/// while its account holds no USDC, which the taker-side tests in CngnMarginedShortFork.t.sol do not show.
contract CngnHedgeSetupFork is Test {
  OnchainBook constant BOOK = OnchainBook(0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1);
  SubAccounts constant SUBACCOUNTS = SubAccounts(0x7019244E25FA416e6Ca2ed2F3cA25277aef72843);
  CashAsset constant CASH = CashAsset(0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272);
  IAsset constant FUTURE = IAsset(0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75);
  MarginEngine constant ENGINE = MarginEngine(0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950);
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  uint constant SUB_ID = 1798725600;

  address buyer = makeAddr("earn buyer");

  function testTheRestingSellFillsWithNoUsdcInTheAccount() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), 72_516_000);
    vm.setEnv("REHEARSE", "true");
    vm.setEnv("HEDGE_MODE", "rest");
    (uint acc, uint orderId) = new CngnHedgeSetup().run();
    assertEq(SUBACCOUNTS.getBalance(acc, CASH, 0), 0, "no USDC");
    uint price = uint(BOOK.order(2, orderId).tick) * 1e10;

    uint buyerAcc = SUBACCOUNTS.createAccount(buyer, IManager(address(ENGINE)));
    deal(USDC, buyer, 1_000e6);
    vm.startPrank(buyer);
    IERC20Metadata(USDC).approve(address(CASH), 1_000e6);
    CASH.deposit(buyerAcc, 1_000e6);
    IAllowances.AssetAllowance[] memory a = new IAllowances.AssetAllowance[](2);
    a[0] = IAllowances.AssetAllowance(FUTURE, type(uint).max, type(uint).max);
    a[1] = IAllowances.AssetAllowance(IAsset(address(CASH)), type(uint).max, type(uint).max);
    SUBACCOUNTS.setAssetAllowances(buyerAcc, address(BOOK), a);
    // at the order's own price, so nothing else on the book can fill it
    (uint filled,,) = BOOK.placeOrder(
      OnchainBook.PlaceOrder({
        marketId: 2,
        accountId: buyerAcc,
        isBuy: true,
        amount: 1e18,
        price: price,
        orderType: OnchainBook.OrderType.FillOrKill,
        reduceOnly: false,
        expiry: 0,
        maxFee: 10e18,
        deadline: uint64(block.timestamp),
        maxLevels: 20,
        selfTradeMode: OnchainBook.SelfTradeMode.Abort,
        managerData: ""
      }),
      ""
    );
    vm.stopPrank();
    assertEq(filled, 1e18);
    assertEq(SUBACCOUNTS.getBalance(acc, FUTURE, SUB_ID), -1e18, "hedged in full by the resting order");
    ENGINE.settleAccount(acc);
    assertGt(ENGINE.getMargin(acc, true), 0, "above initial margin");
    console2.log("sold at", price);
    console2.log("cash after the fill (USDC 1e18)", SUBACCOUNTS.getBalance(acc, CASH, 0));
  }
}
