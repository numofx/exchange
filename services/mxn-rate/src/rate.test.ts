import assert from 'node:assert/strict';
import { test } from 'node:test';

import { MAX_SPREAD_BPS, reading, type Ticker } from './rate.js';

const t = (bid: string, ask: string, book = 'usd_mxn'): Ticker => ({ success: true, payload: { book, bid, ask } });
const NOW = 1_797_400_000_000;

test('USD per MXN is 1e18 over the mid', () => {
  const r = reading(t('19.916', '19.917'), NOW);
  assert.equal(r.mxn_per_usd, 19.9165);
  assert.equal(r.usd_per_base_e18, BigInt(Math.round(1e18 / 19.9165)).toString());
  assert.ok(Math.abs(Number(r.usd_per_base_e18) / 1e18 - 0.0502096) < 1e-6);
  assert.equal(r.observed_at, NOW / 1000);
});

test('refuses a one-sided, crossed or wide book', () => {
  assert.throws(() => reading(t('0', '19.9'), NOW), /two-sided/);
  assert.throws(() => reading(t('19.9', ''), NOW), /two-sided/);
  assert.throws(() => reading(t('20.0', '19.9'), NOW), /crossed/);
  const wide = 19.9 * (1 + (MAX_SPREAD_BPS + 1) / 1e4);
  assert.throws(() => reading(t('19.9', String(wide)), NOW), /spread/);
});

test('refuses an implausible rate, another book, or an error body', () => {
  assert.throws(() => reading(t('1.0', '1.0'), NOW), /outside/);
  assert.throws(() => reading(t('99', '99'), NOW), /outside/);
  assert.throws(() => reading(t('19.9', '19.9', 'usdt_mxn'), NOW), /not a usd_mxn/);
  assert.throws(() => reading({ success: false }, NOW), /not a usd_mxn/);
});
