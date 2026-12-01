/**
 * The cNGN futures carry from published bill rates: the CBN's 91-day Nigerian Treasury Bill stop rate over the US
 * 3-month bill. The keeper marks a series with no book to `index / (1 + CARRY * tau)` (forward-targets.ts), and the
 * OnchainBook maker quotes that forward as its mid, so this one figure is the whole curve until takers trade.
 *
 * Both sources quote a discount rate: the CBN's `rate` (its `trueYield` is served as 0) on actual/365, FRED's DTB3 on
 * actual/360. Each is turned into a simple-interest yield over 91 days, and the carry is the simple annual rate that
 * the forward formula needs for their ratio:
 *
 *   1 + carry * t = (1 + ngnYield * t) / (1 + usdYield * t360),  t = 91/365, t360 = 91/360
 *
 * It is read from sources nothing on-chain checks, so every rule that bounds it is here: a stale auction or US print,
 * a result outside [minCarry, maxCarry], or a step from the current carry over maxStepBps is refused.
 */

export const TENOR_DAYS = 91;
const DAY_MS = 86_400_000;

/** One row of https://www.cbn.gov.ng/api/GetAllSecuritiesNTB, as served (every field a string but id). */
export type CbnAuctionRow = {
  auctionDate: string;
  securityType?: string;
  tenor: string;
  auction?: string;
  rate: string;
};

export type BillPrint = { date: string; discountRate: number };

export type CarryRules = {
  /** An NGN 91-day auction older than this is refused: the CBN skips the tenor some weeks (2026-11-11 had none). */
  maxNgnAgeDays: number;
  /** A US print older than this is refused (FRED skips holidays and weekends). */
  maxUsdAgeDays: number;
  minCarry: number;
  maxCarry: number;
  /** Largest move from the current carry in one update, in bps of APR; a larger one needs --force. */
  maxStepBps: number;
};

export const DEFAULT_CARRY_RULES: CarryRules = {
  maxNgnAgeDays: 35,
  maxUsdAgeDays: 7,
  minCarry: 0,
  maxCarry: 0.4,
  maxStepBps: 200,
};

const MONTHS = ['january', 'february', 'march', 'april', 'may', 'june', 'july', 'august', 'september', 'october', 'november', 'december'];

/** "November-25-2026" -> "2026-11-25"; null for anything else. */
export function parseCbnDate(value: string): string | null {
  const match = /^([A-Za-z]+)-(\d{1,2})-(\d{4})$/.exec(value.trim());
  if (match === null) return null;
  const month = MONTHS.indexOf(match[1].toLowerCase());
  if (month < 0) return null;
  return `${match[3]}-${String(month + 1).padStart(2, '0')}-${match[2].padStart(2, '0')}`;
}

/** The tenor in days, from labels the CBN spells "91DAY", "91Day", "182 DAY" or a bare "364". */
export function tenorDays(value: string): number | null {
  const match = /^\s*(\d+)\s*(day)?\s*$/i.exec(value);
  return match === null ? null : Number(match[1]);
}

/** The latest primary-market 91-day NTB stop rate, as a fraction. */
export function latestNgnBill(rows: readonly CbnAuctionRow[]): BillPrint {
  let best: BillPrint | null = null;
  for (const row of rows) {
    if (row.securityType !== undefined && row.securityType !== 'NTB') continue;
    if (row.auction !== undefined && row.auction !== 'Primary Market') continue;
    if (tenorDays(row.tenor) !== TENOR_DAYS) continue;
    const date = parseCbnDate(row.auctionDate);
    const rate = Number(row.rate);
    if (date === null || !Number.isFinite(rate) || rate <= 0) continue;
    if (best === null || date > best.date) best = { date, discountRate: rate / 100 };
  }
  if (best === null) throw new Error('CBN served no primary-market 91-day NTB auction');
  return best;
}

/** The latest FRED DTB3 print ("observation_date,DTB3" CSV, "." or empty on holidays), as a fraction. */
export function latestUsdBill(csv: string): BillPrint {
  let best: BillPrint | null = null;
  for (const line of csv.trim().split(/\r?\n/).slice(1)) {
    const [date, value] = line.split(',');
    const rate = Number(value);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(date ?? '') || value === undefined || value.trim() === '' || !Number.isFinite(rate)) continue;
    if (best === null || date > best.date) best = { date, discountRate: rate / 100 };
  }
  if (best === null) throw new Error('FRED served no DTB3 print');
  return best;
}

/** A discount rate's simple-interest yield over `days` on `basis`-day years. */
export function discountToYield(discountRate: number, days: number, basis: number): number {
  return discountRate / (1 - (discountRate * days) / basis);
}

export type CarryResult =
  | {
      ok: true;
      /** The carry, rounded to a basis point. */
      carry: number;
      /** The same in the keeper's CARRY format: 18dp, as a decimal string. */
      carry18: string;
      ngn: BillPrint & { yield: number };
      usd: BillPrint & { yield: number };
      stepBps: number | null;
    }
  | { ok: false; reason: string };

function ageDays(date: string, now: Date): number {
  return (now.getTime() - Date.parse(`${date}T00:00:00Z`)) / DAY_MS;
}

/** The carry from the two prints, or why it is refused. `current` is the live CARRY as a fraction, null if unknown. */
export function computeCarry(
  ngn: BillPrint,
  usd: BillPrint,
  current: number | null,
  now: Date,
  rules: CarryRules = DEFAULT_CARRY_RULES,
  force = false,
): CarryResult {
  const ngnAge = ageDays(ngn.date, now);
  if (ngnAge > rules.maxNgnAgeDays) return { ok: false, reason: `NGN 91-day auction ${ngn.date} is ${ngnAge.toFixed(1)} days old` };
  const usdAge = ageDays(usd.date, now);
  if (usdAge > rules.maxUsdAgeDays) return { ok: false, reason: `US 3-month print ${usd.date} is ${usdAge.toFixed(1)} days old` };

  const ngnYield = discountToYield(ngn.discountRate, TENOR_DAYS, 365);
  const usdYield = discountToYield(usd.discountRate, TENOR_DAYS, 360);
  const t = TENOR_DAYS / 365;
  const raw = ((1 + ngnYield * t) / (1 + (usdYield * TENOR_DAYS) / 360) - 1) / t;
  const bps = Math.round(raw * 10_000);
  const carry = bps / 10_000;

  if (!(carry >= rules.minCarry && carry <= rules.maxCarry)) {
    return { ok: false, reason: `carry ${(carry * 100).toFixed(2)}% is outside [${rules.minCarry * 100}%, ${rules.maxCarry * 100}%]` };
  }
  const stepBps = current === null ? null : Math.round((carry - current) * 10_000);
  if (stepBps !== null && Math.abs(stepBps) > rules.maxStepBps && !force) {
    return { ok: false, reason: `carry moves ${stepBps} bps from ${(current! * 100).toFixed(2)}%, over the ${rules.maxStepBps} bps step limit` };
  }
  return {
    ok: true,
    carry,
    carry18: (BigInt(bps) * 10n ** 14n).toString(),
    ngn: { ...ngn, yield: ngnYield },
    usd: { ...usd, yield: usdYield },
    stepBps,
  };
}

/** A CARRY value (18dp decimal string) as a fraction. */
export function carryFrom18(value: string): number {
  if (!/^-?\d+$/.test(value.trim())) throw new Error(`CARRY ${JSON.stringify(value)} is not an 18dp integer`);
  return Number(BigInt(value.trim())) / 1e18;
}
