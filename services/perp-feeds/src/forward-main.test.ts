import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { keccak256, toHex } from 'viem';
import { privateKeyToAccount } from 'viem/accounts';

import { loadForwardConfig } from './forward-config.js';
import { checkIndexSource, coverDeficit, obtainSigner, postsReports } from './forward-main.js';

const config = loadForwardConfig({
  RPC_URL: 'http://127.0.0.1:8545',
  RELAYER_KEY: keccak256(toHex('relayer')),
  FORWARD_SIGNER_KMS_KEY_ID: 'arn:aws:kms:us-east-1:1:key/forward',
  DATA_SUBMITTER: '0x00000000000000000000000000000000000000A0',
  INDEX_FEED: '0x00000000000000000000000000000000000000A1',
  FORWARD_FEED: '0x00000000000000000000000000000000000000A4',
  FUTURE_ASSET: '0x00000000000000000000000000000000000000F0',
  FUTURE_MANAGER: '0x00000000000000000000000000000000000000E9',
  FUTURE_SUB_ID: '1796047200',
  CARRY: '0',
});

describe('forward signer at startup', () => {
  it('keeps trying KMS, alerting each failure, instead of crashing', async () => {
    const alerts: string[] = [];
    let calls = 0;
    const signer = privateKeyToAccount(keccak256(toHex('kms-stand-in')));
    const got = await obtainSigner(
      config,
      async (key) => void alerts.push(key),
      async () => {
        calls++;
        if (calls < 3) throw new Error('AccessDeniedException: kms:GetPublicKey');
        return signer;
      },
      0,
    );
    assert.equal(got.address, signer.address);
    assert.equal(calls, 3);
    assert.deepEqual(alerts, ['forward-signer-unavailable', 'forward-signer-unavailable']);
  });

  it('gives up only when told to, after alerting', async () => {
    const alerts: string[] = [];
    await assert.rejects(
      () => obtainSigner(config, async (key) => void alerts.push(key), async () => Promise.reject(new Error('KMS down')), 0, 1),
      /KMS down/,
    );
    assert.deepEqual(alerts, ['forward-signer-unavailable']);
  });
});

describe('VM pool deficit cover', () => {
  it('alerts a pass that throws, and does not take the loop down with it', async () => {
    const alerts: string[] = [];
    await coverDeficit({ coverPoolDeficit: async () => Promise.reject(new Error('rpc down')) }, async (key) => void alerts.push(key));
    assert.deepEqual(alerts, ['pool-deficit-error']);
  });
});

describe('index source', () => {
  const FEED = `0x${'33'.repeat(20)}` as const;
  // a feed that answers only the getters it has: a StreamsIndexAdapter's index answers adapter(), a ChainlinkSpotFeed aggregator()
  const feed = (answers: string[]) => ({
    read: async <T>(_address: unknown, _abi: unknown, fn: string): Promise<T> => {
      if (!answers.includes(fn)) throw new Error('execution reverted');
      return `0x${'44'.repeat(20)}` as T;
    },
  });
  const streams = feed(['adapter']);
  const chainlink = feed(['aggregator']);
  const signed = feed(['requiredSigners']);
  const v3 = (INDEX_SOURCE: 'streams' | 'chainlink' | 'signed') => ({ FUTURE_VERSION: 'v3' as const, INDEX_SOURCE, INDEX_FEED: FEED });

  it('posts reports only for a streams v3 index', () => {
    assert.equal(postsReports({ FUTURE_VERSION: 'v3', INDEX_SOURCE: 'streams' }), true);
    assert.equal(postsReports({ FUTURE_VERSION: 'v3', INDEX_SOURCE: 'chainlink' }), false);
    assert.equal(postsReports({ FUTURE_VERSION: 'v3', INDEX_SOURCE: 'signed' }), false);
    assert.equal(postsReports({ FUTURE_VERSION: 'v2', INDEX_SOURCE: 'streams' }), false);
  });

  it('accepts each source on its own kind of feed', async () => {
    await checkIndexSource(v3('streams'), streams as never);
    await checkIndexSource(v3('chainlink'), chainlink as never);
    await checkIndexSource(v3('signed'), signed as never);
  });

  it('refuses a signed feed under another name, and another feed named signed', async () => {
    await assert.rejects(checkIndexSource(v3('streams'), signed as never), /INDEX_SOURCE=streams/);
    await assert.rejects(checkIndexSource(v3('chainlink'), signed as never), /INDEX_SOURCE=chainlink/);
    await assert.rejects(checkIndexSource(v3('signed'), streams as never), /INDEX_SOURCE=signed/);
    await assert.rejects(checkIndexSource(v3('signed'), chainlink as never), /INDEX_SOURCE=signed/);
    await assert.rejects(checkIndexSource(v3('signed'), feed(['requiredSigners', 'adapter']) as never));
  });

  it('refuses a Data Streams index named chainlink: no one would post, and it would go stale', async () => {
    await assert.rejects(checkIndexSource(v3('chainlink'), streams as never), /INDEX_SOURCE=chainlink/);
  });

  it('refuses a Chainlink feed named streams, and a feed that answers both or neither', async () => {
    await assert.rejects(checkIndexSource(v3('streams'), chainlink as never), /INDEX_SOURCE=streams/);
    await assert.rejects(checkIndexSource(v3('streams'), feed(['adapter', 'aggregator']) as never));
    await assert.rejects(checkIndexSource(v3('chainlink'), feed([]) as never));
  });

  it('checks nothing before v3', async () => {
    await checkIndexSource({ FUTURE_VERSION: 'v2', INDEX_SOURCE: 'streams', INDEX_FEED: FEED }, feed([]) as never);
  });
});
