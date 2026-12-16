import assert from 'node:assert/strict';
import { test } from 'node:test';

import { handler, refresh, type State } from './main.js';
import type { Ticker } from './rate.js';

const ok: Ticker = { success: true, payload: { book: 'usd_mxn', bid: '19.916', ask: '19.917' } };

test('503 before the first reading, 200 after, 503 once it ages out', async () => {
  let now = 1_797_400_000_000;
  const state: State = {};
  const route = handler(state, 300, () => now);
  assert.equal(route('/usd-per-mxn').status, 503);
  await refresh(state, async () => ok, () => now);
  const r = route('/usd-per-mxn');
  assert.equal(r.status, 200);
  assert.equal((r.body as { provider: string }).provider, 'bitso:usd_mxn');
  now += 301_000;
  assert.equal(route('/usd-per-mxn').status, 503);
  assert.equal(route('/healthz').status, 200);
  assert.equal(route('/other').status, 404);
});

test('a failed refresh keeps the last reading until it ages out, and reports the error', async () => {
  let now = 1_797_400_000_000;
  const state: State = {};
  const route = handler(state, 300, () => now);
  await refresh(state, async () => ok, () => now);
  now += 200_000;
  await refresh(state, async () => { throw new Error('Bitso answered 502'); }, () => now);
  assert.equal(route('/usd-per-mxn').status, 200, 'still inside 300 s of the good reading');
  now += 101_000;
  const r = route('/usd-per-mxn');
  assert.equal(r.status, 503);
  assert.equal((r.body as { last_error: string }).last_error, 'Bitso answered 502');
});

test('a bad ticker never replaces the good reading', async () => {
  const now = 1_797_400_000_000;
  const state: State = {};
  await refresh(state, async () => ok, () => now);
  await refresh(state, async () => ({ success: true, payload: { book: 'usd_mxn', bid: '20', ask: '19' } }), () => now + 1000);
  assert.equal(state.last?.bid, 19.916);
  assert.match(state.lastError ?? '', /crossed/);
});
