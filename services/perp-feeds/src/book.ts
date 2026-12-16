import { parseUnits, type Address } from 'viem';

import type { RestingOrder } from './mark-targets.js';

type PresentedOrder = {
  side: 'buy' | 'sell';
  limit_price: string;
  desired_amount: string;
  filled_amount: string;
  expiry?: number;
  status?: string;
};

type BookResponse = { bids?: PresentedOrder[]; asks?: PresentedOrder[]; resting?: unknown; read_at?: unknown };

/**
 * NEVER /book-depth. That is the OnchainBook's quote() ladder, self-priced splines included, and a self-priced
 * maker quotes around the forward this keeper publishes (market-maker onchainbook/plan.go: the mid is the forward
 * itself). Marking from it reads the last mark back, moved only by the maker's inventory skew, and lets a taker steer
 * the next mark by trading against the maker. /book is Matching's signed resting orders: independent of the mark.
 * parseBook refuses a depth-shaped body outright, so a wrong URL or a markets-service change marks to carry.
 */
export const BOOK_PATH = '/book';

/**
 * The perp's resting orders from markets-service, in engine terms (USDC per cNGN, NGN amounts). The
 * book endpoint returns engine prices and amounts as decimals, the same shape spot's raw fields
 * have; the perp has no display inversion at this layer.
 */
export async function fetchPerpBook(
  marketsServiceUrl: string,
  perp: Address,
  nowSec: number,
  fetchImpl: typeof fetch = fetch,
): Promise<RestingOrder[]> {
  return fetchBook(marketsServiceUrl, perp, 0n, nowSec, fetchImpl);
}

/** Any asset's resting orders, in its engine terms. A dated future's sub id is its expiry. */
export async function fetchBook(
  marketsServiceUrl: string,
  asset: Address,
  subId: bigint,
  nowSec: number,
  fetchImpl: typeof fetch = fetch,
): Promise<RestingOrder[]> {
  const url = `${marketsServiceUrl}${BOOK_PATH}?asset_address=${asset}&sub_id=${subId}`;
  const response = await fetchImpl(url, { headers: { accept: 'application/json' }, signal: AbortSignal.timeout(8_000) });
  if (!response.ok) throw new Error(`markets-service book returned ${response.status}`);
  return parseBook((await response.json()) as BookResponse, nowSec);
}

export function parseBook(body: BookResponse, nowSec: number): RestingOrder[] {
  if (body.resting !== undefined || body.read_at !== undefined) {
    throw new Error('a /book-depth body, not /book: its ladder is the self-priced quote around this keeper\'s own forward');
  }
  const orders = [...(body.bids ?? []), ...(body.asks ?? [])];
  const resting: RestingOrder[] = [];
  for (const order of orders) {
    if (typeof order.limit_price !== 'string' || typeof order.desired_amount !== 'string' || typeof order.filled_amount !== 'string') {
      throw new Error(`not a /book order (no limit_price / desired_amount / filled_amount): ${JSON.stringify(order).slice(0, 160)}`);
    }
    // An order past its expiry no longer matches; the book can list it until it is swept.
    if (order.expiry !== undefined && order.expiry <= nowSec) continue;
    if (order.status !== undefined && order.status !== 'active') continue;
    const remaining = parseUnits(order.desired_amount, 18) - parseUnits(order.filled_amount, 18);
    if (remaining <= 0n) continue;
    resting.push({ side: order.side, price: parseUnits(order.limit_price, 18), remaining });
  }
  return resting;
}
