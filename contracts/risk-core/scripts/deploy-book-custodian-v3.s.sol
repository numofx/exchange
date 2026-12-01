// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import {ISubAccounts} from "../src/interfaces/ISubAccounts.sol";
import {IAsset} from "../src/interfaces/IAsset.sol";
import {BookCustodian} from "../src/periphery/BookCustodian.sol";

import {DeployBookCustodian, ICustodianDeployEngine} from "./deploy-book-custodian.s.sol";

/**
 * @title DeployBookCustodianV3
 *
 * @dev A second BookCustodian (the same contract, docs/book-custodian-spec.md) for OnchainBook v3, owned by the vault
 *      from the constructor. Owner's decision 2026-12-01: not to wait out the first custodian's 48 h queue for v3
 *      (it unlocks Thu 2026-12-03 14:04 UTC); a constructor allowlist takes effect at once. Its 7 accounts held 31.85
 *      USDC in all (#64, the owner's), no positions: nothing of anyone else's is stranded, and each wallet can `exit`
 *      the first custodian at any time. Initial allowlist:
 *        - Manager: MarginEngine v2
 *        - OnchainBook v3 (ONCHAIN_BOOK_V3.json) as Book (takes), Module (`act` -> `onAct`: resting orders) and
 *          KeyModule (the same, signed by the wallet's trading key, as the first custodian's takes already may be)
 *        - Deposit assets: cash and the EURC escrow, as the first custodian
 *      Not the v2 books: nothing trades there since the cutover. Everything later goes through the 48 h queue.
 *      Writes BOOK_CUSTODIAN_V3.json; BOOK_CUSTODIAN.json (the first) is kept.
 *
 * Usage (a used key named in USED_DEPLOYER is fine: the custodian holds nothing until accounts open):
 *   forge script scripts/deploy-book-custodian-v3.s.sol --rpc-url $BASE_RPC_URL --account <keystore> \
 *     --sender <address> --broadcast
 */
contract DeployBookCustodianV3 is DeployBookCustodian {
  string internal constant ARTIFACT_NAME_V3 = "BOOK_CUSTODIAN_V3";
  address internal constant FORGE_DEFAULT_SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;

  function run() external override {
    loadAndCheck();
    if (msg.sender == FORGE_DEFAULT_SENDER) revert("run with --account <keystore> --sender <address>");
    if (msg.sender == EXPECTED_VAULT) revert("deployer is the vault");
    if (vm.exists(
        string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), "/", ARTIFACT_NAME_V3, ".json")
      )) {
      revert("BOOK_CUSTODIAN_V3.json exists: move the record aside deliberately");
    }
    deployer = msg.sender;
    uint deployerNonce = vm.getNonce(deployer);
    vm.startBroadcast();
    BookCustodian custodian = deploy();
    vm.stopBroadcast();
    assertDeployment(custodian);
    _writeArtifact(custodian, deployerNonce);
  }

  function loadAndCheck() public override {
    // the engine, cash and deposit assets as the first custodian; the book is v3 alone
    super.loadAndCheck();
    delete books;
    books.push(vm.parseJsonAddress(_readDeploymentFile("ONCHAIN_BOOK_V3"), ".book"));
    _checkBook(books[0]);
    if (vm.parseJsonUint(_readDeploymentFile("ONCHAIN_BOOK_V3"), ".version") != 3) {
      revert("ONCHAIN_BOOK_V3.json is not v3");
    }
  }

  function _checkBook(address book) internal view {
    if (book.code.length == 0) revert("the v3 book has no code");
    (bool ok, bytes memory ret) = book.staticcall(abi.encodeWithSignature("subAccounts()"));
    if (!ok || abi.decode(ret, (address)) != subAccounts) revert("the v3 book is on other SubAccounts");
    (ok, ret) = book.staticcall(abi.encodeWithSignature("cash()"));
    if (!ok || abi.decode(ret, (address)) != cash) revert("the v3 book charges fees in another cash");
    (ok, ret) = book.staticcall(abi.encodeWithSignature("owner()"));
    if (!ok || abi.decode(ret, (address)) != EXPECTED_VAULT) revert("the v3 book is not owned by the vault");
    // onAct is what Module and KeyModule call: the book must be v3
    (ok,) = book.staticcall(abi.encodeWithSignature("orders()"));
    if (!ok) revert("the book has no orders engine: not v3");
  }

  function initialAllowlist()
    public
    view
    override
    returns (BookCustodian.Kind[] memory kinds, address[] memory targets)
  {
    uint n = 1 + 3 + assets.length;
    kinds = new BookCustodian.Kind[](n);
    targets = new address[](n);
    (kinds[0], targets[0]) = (BookCustodian.Kind.Manager, engine);
    (kinds[1], targets[1]) = (BookCustodian.Kind.Book, books[0]);
    (kinds[2], targets[2]) = (BookCustodian.Kind.Module, books[0]);
    (kinds[3], targets[3]) = (BookCustodian.Kind.KeyModule, books[0]);
    for (uint i; i < assets.length; ++i) {
      (kinds[4 + i], targets[4 + i]) = (BookCustodian.Kind.Asset, assets[i]);
    }
  }

  function assertDeployment(BookCustodian c) public view override {
    if (address(c.subAccounts()) != subAccounts) revert("subAccounts mismatch");
    if (address(c.cash()) != cash) revert("cash mismatch");
    if (c.owner() != EXPECTED_VAULT) revert("owner is not the vault");
    if (c.pendingOwner() != address(0)) revert("a pending owner is set");
    if (c.paused()) revert("paused at deploy");
    if (!c.allowed(BookCustodian.Kind.Manager, engine)) revert("engine not allowed");
    if (!c.allowed(BookCustodian.Kind.Book, books[0])) revert("v3 not allowed as a book");
    if (!c.allowed(BookCustodian.Kind.Module, books[0])) revert("v3 not allowed as a module");
    if (!c.allowed(BookCustodian.Kind.KeyModule, books[0])) revert("v3 not allowed as a key module");
    for (uint i; i < assets.length; ++i) {
      if (!c.allowed(BookCustodian.Kind.Asset, assets[i])) revert("an asset is not allowed");
    }
    if (c.DELAY() != 48 hours || c.GRACE() != 7 days) revert("timelock constants");
  }

  function _writeArtifact(BookCustodian c, uint deployerNonce) internal override {
    string memory k = "book-custodian-v3";
    vm.serializeAddress(k, "custodian", address(c));
    vm.serializeAddress(k, "subAccounts", subAccounts);
    vm.serializeAddress(k, "cash", cash);
    vm.serializeAddress(k, "owner", EXPECTED_VAULT);
    vm.serializeAddress(k, "engine", engine);
    vm.serializeAddress(k, "books", books);
    vm.serializeAddress(k, "modules", books);
    vm.serializeAddress(k, "keyModules", books);
    vm.serializeAddress(k, "assets", assets);
    vm.serializeAddress(k, "deployer", deployer);
    vm.serializeUint(k, "deployerNonce", deployerNonce);
    string memory out = vm.serializeUint(k, "deployBlock", block.number);
    _writeToDeployments(ARTIFACT_NAME_V3, out);
  }
}
