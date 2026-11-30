// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.18;

import {OnchainBook} from "./OnchainBook.sol";
import {OnchainBookTaker} from "./OnchainBookTaker.sol";
import {OnchainBookOrders} from "./OnchainBookOrders.sol";
import {ISubAccounts} from "../interfaces/ISubAccounts.sol";
import {IAsset} from "../interfaces/IAsset.sol";

/**
 * @title OnchainBookDeployer
 * @notice Deploys an OnchainBook with its two engines, wired as the book's constructor checks: the taker, the order
 *         engine on that taker, then the book on both. Internal: the deploy scripts and tests compile it in, so every
 *         book is built the same way. The caller owns the book.
 */
library OnchainBookDeployer {
  function deploy(ISubAccounts subAccounts, IAsset cash, uint feeRecipient) internal returns (OnchainBook book) {
    OnchainBookTaker taker = new OnchainBookTaker(subAccounts, cash);
    OnchainBookOrders orders = new OnchainBookOrders(subAccounts, cash, taker);
    book = new OnchainBook(subAccounts, cash, feeRecipient, taker, orders);
  }
}
