// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

/**
 * @title OnchainBookEngineLayout
 * @notice The three slots OnchainBook's bases occupy (Ownable's `_owner`, Ownable2Step's `_pendingOwner`,
 *         ReentrancyGuard's `_status`), declared without their code, so an engine the book runs by DELEGATECALL lays out
 *         `OnchainBook.State` where the book does and carries no owner functions of its own. Never touched by an engine:
 *         the book's guard and owner are the book's. scripts/check-book-layout.sh compares every engine's layout with
 *         the book's.
 */
abstract contract OnchainBookEngineLayout {
  address private _owner;
  address private _pendingOwner;
  uint private _status;
}
