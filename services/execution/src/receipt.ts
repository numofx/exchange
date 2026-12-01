import type { Hash, PublicClient, TransactionReceipt } from 'viem';

/**
 * Waits for a transaction's receipt until `timeout`, then throws viem's WaitForTransactionReceiptTimeoutError as
 * before.
 *
 * `checkReplacement` is off. Behind a load-balanced RPC (mainnet.base.org) viem's replacement check fails on a
 * transaction that landed: one node returns the mined transaction while the next has no receipt for it yet. viem
 * then reads the block, takes the transaction itself for its own "replacement", asks a lagging node for that receipt
 * again, and throws TransactionReceiptNotFoundError a second or so after the send. The relay reported a landed call
 * as a 500, and the stop-loss watcher read that as "not submitted" and re-armed a stop that had filled. With the
 * check off, a receipt that is not there yet is polled again on the next block, the same as a pending transaction.
 *
 * This executor never replaces its own transactions (one serial queue, no speed-ups), so there is no replacement to
 * detect.
 */
export function waitForReceipt(
  client: Pick<PublicClient, 'waitForTransactionReceipt'>,
  hash: Hash,
  timeout: number,
): Promise<TransactionReceipt> {
  return client.waitForTransactionReceipt({ hash, timeout, checkReplacement: false });
}
