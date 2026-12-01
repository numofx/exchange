import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  carryFrom18,
  computeCarry,
  discountToYield,
  latestNgnBill,
  latestUsdBill,
  parseCbnDate,
  tenorDays,
  type CbnAuctionRow,
} from './carry-rate.js';

// Rows as https://www.cbn.gov.ng/api/GetAllSecuritiesNTB served them on 2026-12-01, out of date order as served.
const row = (auctionDate: string, tenor: string, rate: string): CbnAuctionRow => ({
  auctionDate,
  securityType: 'NTB',
  tenor,
  auction: 'Primary Market',
  rate,
});
const cbnRows: CbnAuctionRow[] = [
  row('November-11-2026', '182DAY', '15.7900'),
  row('November-25-2026', '182 DAY', '16.1400'),
  row('November-25-2026', '364', '16.6000'),
  row('November-25-2026', '91DAY', '16.0000'),
  row('November-04-2026', '91DAY', '15.4000'),
  row('October-14-2026', '91Day', '15.5000'),
];
const fredCsv = 'observation_date,DTB3\n2026-11-24,4.18\n2026-11-25,4.16\n2026-11-26,\n2026-11-27,4.17\n2026-11-30,4.21\n';
const now = new Date('2026-12-01T12:00:00Z');

describe('parsing', () => {
  it('reads the CBN date and tenor spellings', () => {
    assert.equal(parseCbnDate('November-25-2026'), '2026-11-25');
    assert.equal(parseCbnDate('March-4-2027'), '2027-03-04');
    assert.equal(parseCbnDate('25-11-2026'), null);
    for (const label of ['91DAY', '91Day', '91 DAY', ' 91 ']) assert.equal(tenorDays(label), 91);
    assert.equal(tenorDays('364'), 364);
    assert.equal(tenorDays('91-day bill'), null);
  });
  it('takes the latest 91-day primary auction, whatever the serving order', () => {
    assert.deepEqual(latestNgnBill(cbnRows), { date: '2026-11-25', discountRate: 0.16 });
  });
  it('skips secondary-market and non-NTB rows', () => {
    const rows = [{ ...row('December-01-2026', '91DAY', '30.0000'), auction: 'Secondary Market' }, ...cbnRows];
    assert.equal(latestNgnBill(rows).date, '2026-11-25');
  });
  it('takes the latest FRED print, skipping holidays', () => {
    assert.deepEqual(latestUsdBill(fredCsv), { date: '2026-11-30', discountRate: 0.0421 });
    assert.deepEqual(latestUsdBill('observation_date,DTB3\n2026-11-25,4.16\n2026-11-26,.\n'), { date: '2026-11-25', discountRate: 0.0416 });
  });
  it('refuses empty sources', () => {
    assert.throws(() => latestNgnBill([row('November-25-2026', '182DAY', '16')]), /no primary-market 91-day/);
    assert.throws(() => latestUsdBill('observation_date,DTB3\n'), /no DTB3/);
  });
});

describe('computeCarry', () => {
  const ngn = latestNgnBill(cbnRows);
  const usd = latestUsdBill(fredCsv);

  it('turns discount rates into yields on their own day counts', () => {
    assert.ok(Math.abs(discountToYield(0.16, 91, 365) - 0.166648) < 1e-6);
    assert.ok(Math.abs(discountToYield(0.0421, 91, 360) - 0.042553) < 1e-6);
  });

  it('gives the carry the forward formula needs, to a basis point, in the keeper format', () => {
    const result = computeCarry(ngn, usd, 0.118, now);
    assert.ok(result.ok, JSON.stringify(result));
    // (1 + 0.166648 * 91/365) / (1 + 0.042553 * 91/360) - 1, over 91/365: 0.122189
    assert.equal(result.carry, 0.1222);
    assert.equal(result.carry18, '122200000000000000');
    assert.equal(result.stepBps, 42);
  });

  it('refuses a step over the limit unless forced', () => {
    const refused = computeCarry(ngn, usd, 0.09, now);
    assert.ok(!refused.ok && /step limit/.test(refused.reason));
    assert.ok(computeCarry(ngn, usd, 0.09, now, undefined, true).ok);
  });

  it('refuses stale prints', () => {
    const old = computeCarry({ date: '2026-10-14', discountRate: 0.155 }, usd, 0.118, now);
    assert.ok(!old.ok && /NGN 91-day auction 2026-10-14/.test(old.reason));
    const usdOld = computeCarry(ngn, { date: '2026-11-20', discountRate: 0.042 }, 0.118, now);
    assert.ok(!usdOld.ok && /US 3-month/.test(usdOld.reason));
  });

  it('refuses a carry outside its bounds, forced or not', () => {
    const inverted = computeCarry({ date: '2026-11-25', discountRate: 0.03 }, usd, null, now, undefined, true);
    assert.ok(!inverted.ok && /outside/.test(inverted.reason));
    const absurd = computeCarry({ date: '2026-11-25', discountRate: 0.6 }, usd, null, now, undefined, true);
    assert.ok(!absurd.ok && /outside/.test(absurd.reason));
  });

  it('reads the current CARRY back', () => {
    assert.equal(carryFrom18('118000000000000000'), 0.118);
    assert.throws(() => carryFrom18('0.118'), /not an 18dp integer/);
  });
});
