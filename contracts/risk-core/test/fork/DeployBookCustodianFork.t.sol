// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import "forge-std/Test.sol";
import {IERC20} from "openzeppelin/token/ERC20/IERC20.sol";

import {ISubAccounts} from "../../src/interfaces/ISubAccounts.sol";
import {IManager} from "../../src/interfaces/IManager.sol";
import {IBaseManager} from "../../src/interfaces/IBaseManager.sol";
import {IAsset} from "../../src/interfaces/IAsset.sol";
import {BookCustodian, ICustodianAsset} from "../../src/periphery/BookCustodian.sol";
import {DeployBookCustodian} from "../../scripts/deploy-book-custodian.s.sol";

interface IPausable {
  function adjustmentsPaused() external view returns (bool);
}

/**
 * deploy-book-custodian.s.sol's exact sequence: the preconditions it checks hold on chain, the deployment passes its own
 * assertions, and the deployed custodian opens, funds and returns an account under engine v2. That needs a working
 * engine, so it is pinned to OPEN_BLOCK, before the managers were paused on 2027-01-01 (OPS_BOX_CHANGES.md).
 * The paused world is asserted at head: it goes red if any manager is unpaused. Requires BASE_RPC_URL.
 */
contract DeployBookCustodianFork is Test {
  address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
  address constant VAULT = 0x1dcA42ab54Bd3862853A821F84B29BF65245F435;
  address constant ENGINE_V2 = 0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950;
  address constant ENGINE_V1 = 0xA19E296021c9DF25b90D96C2A0793CC3D0800758;
  address constant PERP_MANAGER = 0xDE0423D0a1E15536265C9513d2e0c10DAb5835D4;
  /// @dev 2026-12-29: deposits and withdrawals open
  uint constant OPEN_BLOCK = 76_990_000;

  function testTheScriptDeploysAWorkingCustodian() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"), OPEN_BLOCK);
    DeployBookCustodian script = new DeployBookCustodian();
    script.loadAndCheck();
    BookCustodian c = script.deploy();
    script.assertDeployment(c);

    (BookCustodian.Kind[] memory kinds, address[] memory targets) = script.initialAllowlist();
    assertEq(kinds.length, 5, "engine, two books, two assets");
    assertEq(c.owner(), VAULT);

    address wallet = makeAddr("deploy check wallet");
    deal(USDC, wallet, 100e6);
    vm.startPrank(wallet);
    uint id = c.openAccount(wallet, IManager(targets[0]));
    IERC20(USDC).approve(address(c), 100e6);
    c.deposit(id, ICustodianAsset(address(c.cash())), 100e6);
    c.withdraw(id, ICustodianAsset(address(c.cash())), 40e6);
    c.exit(id);
    vm.stopPrank();
    ISubAccounts sa = c.subAccounts();
    assertEq(sa.ownerOf(id), wallet);
    assertEq(sa.getBalance(id, c.cash(), 0), 60e18);
    assertEq(IERC20(USDC).balanceOf(wallet), 40e6);
  }

  /// At head: all three managers the cash contract accepts are paused, and a new custodian cannot take a deposit.
  function testManagersArePausedAtHead() public {
    vm.createSelectFork(vm.envString("BASE_RPC_URL"));
    assertTrue(IPausable(ENGINE_V2).adjustmentsPaused(), "MarginEngine v2 is not paused");
    assertTrue(IPausable(ENGINE_V1).adjustmentsPaused(), "MarginEngine v1 is not paused");
    assertTrue(IPausable(PERP_MANAGER).adjustmentsPaused(), "the perp manager is not paused");

    DeployBookCustodian script = new DeployBookCustodian();
    script.loadAndCheck();
    BookCustodian c = script.deploy();
    address wallet = makeAddr("paused check wallet");
    deal(USDC, wallet, 100e6);
    vm.startPrank(wallet);
    uint id = c.openAccount(wallet, IManager(ENGINE_V2));
    IERC20(USDC).approve(address(c), 100e6);
    ICustodianAsset cash = ICustodianAsset(address(c.cash()));
    vm.expectRevert(IBaseManager.BM_AdjustmentsPaused.selector);
    c.deposit(id, cash, 100e6);
    vm.stopPrank();
  }
}
