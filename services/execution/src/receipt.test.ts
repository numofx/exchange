import test from 'node:test';
import assert from 'node:assert/strict';

import {
  TransactionReceiptNotFoundError,
  WaitForTransactionReceiptTimeoutError,
  createPublicClient,
  custom,
  type Hash,
} from 'viem';
import { base } from 'viem/chains';

import { waitForReceipt } from './receipt.js';

const HASH: Hash = `0x${'ab'.repeat(32)}`;
const FROM = '0x971cd37fa58e4d5f6cd5fb3b7fe7daaf735f2e9c';
const TO = '0x082e3ad31d198fe4e04bd7ade5320b380dfa062c';
const MINED = 0x100n;
const hex = (n: bigint) => `0x${n.toString(16)}`;

const transaction = {
  hash: HASH, from: FROM, to: TO, nonce: '0x7', value: '0x0', input: '0x', gas: '0x5208',
  gasPrice: '0x1', maxFeePerGas: '0x1', maxPriorityFeePerGas: '0x1', type: '0x2', chainId: '0x2105',
  blockHash: `0x${'cd'.repeat(32)}`, blockNumber: hex(MINED), transactionIndex: '0x0',
  v: '0x0', r: `0x${'11'.repeat(32)}`, s: `0x${'22'.repeat(32)}`, yParity: '0x0', accessList: [],
};
const receipt = {
  transactionHash: HASH, from: FROM, to: TO, status: '0x1', blockHash: transaction.blockHash,
  blockNumber: hex(MINED), transactionIndex: '0x0', gasUsed: '0x5208', cumulativeGasUsed: '0x5208',
  effectiveGasPrice: '0x1', logs: [], logsBloom: `0x${'00'.repeat(256)}`, type: '0x2', contractAddress: null,
};
const block = {
  number: hex(MINED), hash: transaction.blockHash, parentHash: `0x${'00'.repeat(32)}`, timestamp: '0x1',
  nonce: '0x0000000000000000', difficulty: '0x0', gasLimit: '0x1', gasUsed: '0x1', miner: TO, extraData: '0x',
  logsBloom: receipt.logsBloom, sha3Uncles: `0x${'00'.repeat(32)}`, stateRoot: `0x${'00'.repeat(32)}`,
  receiptsRoot: `0x${'00'.repeat(32)}`, transactionsRoot: `0x${'00'.repeat(32)}`, size: '0x1', uncles: [],
  baseFeePerGas: '0x1', mixHash: `0x${'00'.repeat(32)}`, totalDifficulty: '0x0', transactions: [transaction],
};

/**
 * A load-balanced RPC as it looked on 2026-12-01 (mainnet.base.org): the transaction is mined and served, the head is
 * past it, but the node answering eth_getTransactionReceipt lags and has no receipt for the first `lagging` asks.
 * `lagging: Infinity` never serves one.
 */
function laggingNode(lagging: number) {
  let head = MINED + 1n;
  let receiptAsks = 0;
  return createPublicClient({
    chain: base,
    pollingInterval: 5,
    transport: custom({
      async request({ method }: { method: string }) {
        switch (method) {
          case 'eth_blockNumber':
            head += 1n;
            return hex(head);
          case 'eth_getTransactionByHash':
            return transaction;
          case 'eth_getBlockByNumber':
            return block;
          case 'eth_getTransactionReceipt':
            receiptAsks += 1;
            return receiptAsks > lagging ? receipt : null;
          default:
            throw new Error(`unexpected ${method}`);
        }
      },
    }),
  });
}

test('viem by default throws on a landed transaction whose receipt a lagging node does not have yet', async () => {
  // The failure itself, so a viem upgrade that fixes or changes it shows up here rather than in production.
  await assert.rejects(
    laggingNode(3).waitForTransactionReceipt({ hash: HASH, timeout: 2_000 }),
    TransactionReceiptNotFoundError,
  );
});

test('waitForReceipt keeps polling a lagging node until the receipt is served', async () => {
  const got = await waitForReceipt(laggingNode(3), HASH, 2_000);
  assert.equal(got.status, 'success');
  assert.equal(got.transactionHash, HASH);
  assert.equal(got.blockNumber, MINED);
});

test('waitForReceipt still times out when no receipt ever comes', async () => {
  await assert.rejects(waitForReceipt(laggingNode(Infinity), HASH, 300), WaitForTransactionReceiptTimeoutError);
});
