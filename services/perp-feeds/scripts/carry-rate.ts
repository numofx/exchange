/**
 * The cNGN futures carry from the latest CBN 91-day NTB auction and the US 3-month bill (src/carry-rate.ts), checked
 * against the live value and, with --write, put to SSM for the keeper (run-with-ssm-forward.sh reads it when the
 * env file sets CARRY_SSM_NAME). Run it from the laptop after each CBN auction (about every two weeks):
 *
 *   pnpm --filter perp-feeds carry-rate                 # print the carry, the sources and the step
 *   pnpm --filter perp-feeds carry-rate --write         # also put it to /numo/feeds/<name>
 *   ... --current 118000000000000000                    # the live CARRY when SSM has none yet (the env file's)
 *   ... --force                                         # past the step limit (never past the bounds)
 *
 * A written value reaches the mark only when the keeper restarts (systemctl restart numo-future-feeds-v2@<series>);
 * record that in OPS_BOX_CHANGES.md the same day.
 */
import { execFileSync } from 'node:child_process';
import { parseArgs } from 'node:util';

import { carryFrom18, computeCarry, latestNgnBill, latestUsdBill, type CbnAuctionRow } from '../src/carry-rate.js';

const CBN_URL = 'https://www.cbn.gov.ng/api/GetAllSecuritiesNTB';
const FRED_URL = 'https://fred.stlouisfed.org/graph/fredgraph.csv?id=DTB3';

const { values } = parseArgs({
  options: {
    name: { type: 'string', default: 'carry_cngn' },
    prefix: { type: 'string', default: '/numo/feeds' },
    region: { type: 'string', default: process.env.AWS_REGION ?? 'us-east-1' },
    current: { type: 'string' },
    write: { type: 'boolean', default: false },
    force: { type: 'boolean', default: false },
  },
});
const parameter = `${values.prefix}/${values.name}`;

async function get(url: string): Promise<string> {
  const response = await fetch(url, { signal: AbortSignal.timeout(60_000) });
  if (!response.ok) throw new Error(`${url}: HTTP ${response.status}`);
  return response.text();
}

function ssmCurrent(): string | null {
  try {
    return execFileSync(
      'aws',
      ['ssm', 'get-parameter', '--name', parameter, '--query', 'Parameter.Value', '--output', 'text', '--region', values.region],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] },
    ).trim();
  } catch (error) {
    if (String((error as { stderr?: string }).stderr).includes('ParameterNotFound')) return null;
    throw error;
  }
}

const pct = (value: number) => `${(value * 100).toFixed(2)}%`;

const [cbn, fred] = await Promise.all([get(CBN_URL), get(FRED_URL)]);
const ngn = latestNgnBill(JSON.parse(cbn) as CbnAuctionRow[]);
const usd = latestUsdBill(fred);

const current18 = values.current ?? ssmCurrent();
const current = current18 === null ? null : carryFrom18(current18);
const result = computeCarry(ngn, usd, current, new Date(), undefined, values.force);

console.log(`NGN 91-day NTB  ${ngn.date}  stop ${pct(ngn.discountRate)}  (${CBN_URL})`);
console.log(`US 3-month bill ${usd.date}  ${pct(usd.discountRate)}  (FRED DTB3)`);
console.log(`current CARRY   ${current === null ? 'unknown (pass --current, or none in SSM yet)' : `${pct(current)}  (${values.current === undefined ? parameter : '--current'})`}`);
if (!result.ok) {
  console.error(`refused: ${result.reason}`);
  process.exit(1);
}
console.log(`yields          NGN ${pct(result.ngn.yield)}, US ${pct(result.usd.yield)}`);
console.log(`carry           ${pct(result.carry)}  CARRY=${result.carry18}${result.stepBps === null ? '' : `  (${result.stepBps >= 0 ? '+' : ''}${result.stepBps} bps)`}`);

if (!values.write) {
  console.log('not written (pass --write)');
} else if (current18 === result.carry18) {
  console.log(`${parameter} already holds it; nothing written`);
} else {
  execFileSync(
    'aws',
    ['ssm', 'put-parameter', '--name', parameter, '--type', 'String', '--overwrite', '--value', result.carry18, '--region', values.region],
    { stdio: ['ignore', 'ignore', 'inherit'] },
  );
  console.log(`wrote ${parameter} = ${result.carry18}; restart the keeper for it to reach the mark`);
}
