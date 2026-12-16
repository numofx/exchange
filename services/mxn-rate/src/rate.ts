/**
 * The MXN reference price for the MXNB OnchainBook maker's divergence guard: USD per MXN, 18 dp.
 *
 * The engine's only MXN price is the index itself (engine market 3's ChainlinkSpotFeed on Chainlink MXN / USD), and
 * the book maker refuses to compare the index with itself. This reads Bitso's public usd_mxn order book instead, a
 * venue the index does not read: it catches a broken or stale Chainlink feed, and a forward gone wrong.
 *
 * USD / MXN, not MXNB: the future settles on the MXN / USD index, so MXNB's own peg does not price it (Bitso's
 * mxnb_mxn trades at 1, 2026-12-16).
 */
export const BITSO_TICKER_URL = 'https://api.bitso.com/v3/ticker/?book=usd_mxn';

export type Reading = {
  /** USD per MXN, 18 dp, as a decimal string: what the book maker reads. */
  usd_per_base_e18: string;
  /** Unix seconds of the successful read. */
  observed_at: number;
  mxn_per_usd: number;
  bid: number;
  ask: number;
  provider: 'bitso:usd_mxn';
};

/** A plausible MXN per USD: outside this the reading is refused, not served. */
export const MXN_PER_USD_MIN = 10;
export const MXN_PER_USD_MAX = 40;
/** A wider book than this is not a price: refused. Bitso's usd_mxn quotes ~0.5 bps (2026-12-16). */
export const MAX_SPREAD_BPS = 50;

/** Bitso's ticker body. Numbers arrive as strings. */
export type Ticker = { success?: boolean; payload?: { book?: string; bid?: string; ask?: string } };

export function reading(t: Ticker, nowMs: number): Reading {
  const p = t.payload;
  if (!t.success || !p || p.book !== 'usd_mxn') throw new Error(`not a usd_mxn ticker: ${JSON.stringify(t).slice(0, 200)}`);
  const bid = Number(p.bid);
  const ask = Number(p.ask);
  if (!(bid > 0) || !(ask > 0)) throw new Error(`usd_mxn bid ${p.bid} / ask ${p.ask} is not a two-sided book`);
  if (bid > ask) throw new Error(`usd_mxn is crossed: bid ${bid} > ask ${ask}`);
  const mid = (bid + ask) / 2;
  const spreadBps = ((ask - bid) / mid) * 1e4;
  if (spreadBps > MAX_SPREAD_BPS) throw new Error(`usd_mxn spread ${spreadBps.toFixed(1)} bps is over ${MAX_SPREAD_BPS}`);
  if (mid < MXN_PER_USD_MIN || mid > MXN_PER_USD_MAX) {
    throw new Error(`MXN per USD ${mid} is outside ${MXN_PER_USD_MIN}..${MXN_PER_USD_MAX}`);
  }
  // 1e18 / mid: exact enough for a guard measured in tens of bps (a double carries ~15 significant digits).
  return {
    usd_per_base_e18: BigInt(Math.round(1e18 / mid)).toString(),
    observed_at: Math.floor(nowMs / 1000),
    mxn_per_usd: mid,
    bid,
    ask,
    provider: 'bitso:usd_mxn',
  };
}

export async function fetchTicker(fetchImpl: typeof fetch = fetch): Promise<Ticker> {
  const res = await fetchImpl(BITSO_TICKER_URL, { signal: AbortSignal.timeout(5000) });
  if (!res.ok) throw new Error(`Bitso answered ${res.status}`);
  return (await res.json()) as Ticker;
}
