import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import type { Address } from 'viem';

import { BOOK_PATH, fetchBook, parseBook } from './book.js';

const FUTURE = '0x48C99AE6Cb20AF12ea676C4eB32147AC2429926e' as Address;
const SUB_ID = 1_798_732_800n;
const NOW = 1_797_414_000;

// /book-depth for MXNB-31DEC26 on 2026-12-16 (trimmed): the OnchainBook's quote() ladder, built from #77's self-priced
// spline, whose mid is the keeper's own forward.
const depthBody = {
  market: 'MXNB-31DEC26',
  book: '0x22b2c34c49cf124d2eb8303f76b480470f36d3d1',
  market_id: '3',
  bids: [{ contracts: '0.5', filled: '0.5', avg_price: '0.050134', fee: '0.0125335' }],
  asks: [{ contracts: '0.5', filled: '0.5', avg_price: '0.050234', fee: '0.0125585' }],
  read_at: NOW,
  resting: { bids: [], asks: [] },
};

const bookBody = {
  bids: [{ side: 'buy', limit_price: '0.0501', desired_amount: '2', filled_amount: '0.5', status: 'active' }],
  asks: [{ side: 'sell', limit_price: '0.0503', desired_amount: '1', filled_amount: '0', expiry: NOW + 60 }],
};

const json = (body: unknown) => new Response(JSON.stringify(body), { status: 200, headers: { 'content-type': 'application/json' } });

describe('futures book: Matching resting orders, never the self-priced quote', () => {
  it('requests /book for the series, not /book-depth', async () => {
    const urls: string[] = [];
    await fetchBook('https://api.example', FUTURE, SUB_ID, NOW, async (url) => {
      urls.push(String(url));
      return json(bookBody);
    });
    assert.equal(urls.length, 1);
    const url = new URL(urls[0]);
    assert.equal(url.pathname, '/book');
    assert.equal(BOOK_PATH, '/book');
    assert.equal(url.searchParams.get('asset_address'), FUTURE);
    assert.equal(url.searchParams.get('sub_id'), String(SUB_ID));
  });

  it('refuses a /book-depth body: the publisher then marks to carry', async () => {
    assert.throws(() => parseBook(depthBody as never, NOW), /book-depth/);
    await assert.rejects(() => fetchBook('https://api.example', FUTURE, SUB_ID, NOW, async () => json(depthBody)), /book-depth/);
  });

  it('refuses ladder rungs served as /book orders, even without the depth markers', () => {
    const { bids, asks } = depthBody;
    assert.throws(() => parseBook({ bids, asks } as never, NOW), /not a \/book order/);
  });

  it('reads Matching resting orders as before', () => {
    const orders = parseBook(bookBody as never, NOW);
    assert.deepEqual(
      orders.map((o) => [o.side, o.price, o.remaining]),
      [
        ['buy', 50_100_000_000_000_000n, 1_500_000_000_000_000_000n],
        ['sell', 50_300_000_000_000_000n, 1_000_000_000_000_000_000n],
      ],
    );
    assert.deepEqual(parseBook({ bids: undefined, asks: undefined }, NOW), [], 'an empty book is no orders');
  });
});
