import assert from 'node:assert/strict';
import test from 'node:test';

import { buildApp } from './app.js';
import { DEFAULT_LOGS_FROM_BLOCK, LOGS_CHUNK, SettlementCanary, SRM_WHITELIST_CHECKPOINT, to18 } from './canary.js';
import type { AppConfig } from './config.js';
import type { ExecuteMatchResponse } from './types.js';

/** The scan's head in the fakes: the deploy block, so a whitelist scan is one getLogs call. */
const SCAN_HEAD = DEFAULT_LOGS_FROM_BLOCK;

const MANAGER = '0x3195Bd7e02d93982bCF8b34DF5B941fFCaE1E49b' as const;

const config: AppConfig = {
  port: 8081,
  host: '127.0.0.1',
  rpcUrl: 'http://127.0.0.1:0',
  sendRpcUrl: 'http://127.0.0.1:0',
  privateKey: `0x${'11'.repeat(32)}`,
  chainId: 8453,
  executorAddress: '0x19E7E376E7C213B7E7e7e46cc70A5dD086DAff2A',
  dryRun: true,
  waitForReceipt: false,
  receiptTimeoutMs: 60_000,
  withdrawalAssetAddresses: [],
  withdrawalReceiptTimeoutMs: 30_000,
  withdrawalMaxGasWeiPerHour: 2_000_000_000_000_000n,
};

const CASH_ = '0x6B232A2155Bd0C9bf741dB4cf8E7e8A0176A6fc6';
const USDC_ = '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913';
const CNGN_ = '0x46C85152bFe9f96829aA94755D9f915F9B10EF5F';

/**
 * A chain where every solvency invariant holds. The margin-focused tests below delegate to this
 * for anything that is not getMargin, so a failure there means what the test name says rather
 * than "the fixture did not stub cashAsset".
 */
function healthyInvariantRead(a: { address: string; functionName: string }): unknown {
  switch (a.functionName) {
    case 'cashAsset': return CASH_;
    case 'wrappedAsset': return a.address === CASH_ ? USDC_ : CNGN_;
    case 'decimals': return 6;
    case 'balanceOf': return a.address === USDC_ ? 5_000_000n : 5_000_000_000n;
    case 'totalSupply': return 5_000_000_000_000_000_000n;
    case 'totalBorrow': return 0n;
    case 'netSettledCash': return 0n;
    case 'accruedSmFees': return 0n;
    case 'totalPosition': return 5_000_000_000_000_000_000_000n;
    // The configured account exists, sits under MANAGER and holds something.
    case 'subAccounts': return '0x7019244E25FA416e6Ca2ed2F3cA25277aef72843';
    case 'manager': return MANAGER;
    case 'getMarginAndMarkToMarket': return [0n, 660n * 10n ** 18n];
    // No issuer has paused a token or frozen anything.
    case 'paused': case 'isBlacklisted': case 'isBlackListed': return false;
    default: throw new Error(`unexpected call ${a.functionName}`);
  }
}

function canaryWith(readContract: () => Promise<unknown>, accountIds = [15]) {
  return new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    accountIds,
    intervalMs: 60_000,
    client: {
      getBlockNumber: async () => SCAN_HEAD,
      getLogs: async () => [{ args: { asset: '0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493' } }],
      readContract: async (a: { address: string; functionName: string }) =>
        a.functionName === 'getMargin' ? readContract() : healthyInvariantRead(a),
    } as never,
  });
}

const CASH = '0x6B232A2155Bd0C9bf741dB4cf8E7e8A0176A6fc6';
const USDC = '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913';
const WRAPPER = '0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493';
const CNGN = '0x46C85152bFe9f96829aA94755D9f915F9B10EF5F';
const SUBACCOUNTS = '0x7019244E25FA416e6Ca2ed2F3cA25277aef72843';
const VAULT = '0x1dcA42ab54Bd3862853A821F84B29BF65245F435';
const MODULE = '0x44813aD30b2fFC1bB2871Eed9b19F63c8196eD1c';
const MAXU = (1n << 256n) - 1n;

/** A canary with the fee path configured; overrides break exactly one of its two invariants. */
function feeCanary(o: { owner?: string; allowance?: bigint; accrued?: bigint; quoteAsset?: string } = {}) {
  return new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    accountIds: [15],
    intervalMs: 60_000,
    announceOnStart: false,
    feeRecipient: {
      accountId: 99n,
      expectedOwner: VAULT as `0x\${string}`,
      module: MODULE as `0x\${string}`,
      quoteAsset: (o.quoteAsset ?? WRAPPER) as `0x\${string}`,
    },
    client: {
      getBlockNumber: async () => SCAN_HEAD,
      getLogs: async () => [],
      readContract: async (a: { address: string; functionName: string }) => {
        switch (a.functionName) {
          case 'getMargin': return 0n;
          case 'subAccounts': return SUBACCOUNTS;
          case 'ownerOf': return o.owner ?? VAULT;
          case 'positiveAssetAllowance':
            if (o.quoteAsset === CASH_) throw new Error('allowance read on a cash quote asset');
            return o.allowance ?? MAXU;
          case 'getBalance': return o.accrued ?? 0n;
          default: return healthyInvariantRead(a);
        }
      },
    } as never,
  });
}

/** A chain where every invariant holds, overridable per-call to break exactly one of them. */
type Borrowers = { last: bigint; stored: Record<string, bigint>; owed: Record<string, bigint>; maintenance: Record<string, bigint> };

const PERP = '0xc74efc8b4808803dbcf439e76fde076d56625b8e';
const PINNED_BLOCK = 52_420_278n;

function invariantCanary(
  overrides: Record<string, bigint> = {},
  wrappers = [WRAPPER],
  borrowers?: Borrowers,
  settled: { unsettled?: Record<string, bigint>; blocksRead?: unknown[] } = {},
  issuer: { paused?: string[]; frozen?: { by: string; address: string }[]; depositModule?: `0x${string}`; reads?: string[] } = {},
  managers: { other?: `0x${string}`[]; credits?: Record<string, bigint> } = {},
) {
  const v = {
    cashHeld: 5_000_000n, // 5 USDC at 6dp
    cashSupply: 5_000_000_000_000_000_000n, // 5 cash at 18dp
    cashBorrow: 0n,
    cashSettled: 0n,
    cashSmFees: 0n,
    wrapperHeld: 5_000_000_000n, // 5000 cNGN at 6dp
    wrapperCredited: 5_000_000_000_000_000_000_000n, // 5000 at 18dp
    ...overrides,
  };
  return new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    otherManagers: managers.other,
    accountIds: [15],
    intervalMs: 60_000,
    announceOnStart: false,
    depositModule: issuer.depositModule,
    client: {
      getLogs: async () => [...wrappers.map((asset) => ({ args: { asset, assetType: 3 } })), { args: { asset: PERP, assetType: 2 } }],
      getBlockNumber: async () => PINNED_BLOCK,
      readContract: async (a: { address: string; functionName: string; args?: readonly unknown[]; blockNumber?: bigint }) => {
        const id = String(a.args?.[0]);
        if (['netSettledCash', 'getUnsettledAndUnrealizedCash'].includes(a.functionName)) settled.blocksRead?.push([a.functionName, a.blockNumber]);
        if (a.address === PERP) {
          // A perp is not a wrapper: wrappedAsset reverts on it, as on chain.
          if (a.functionName === 'getUnsettledAndUnrealizedCash') return settled.unsettled?.[id] ?? 0n;
          throw new Error('execution reverted');
        }
        switch (a.functionName) {
          // getMargin(id, true) is the settlement probe; getMargin(id, false) a borrower's maintenance.
          case 'getMargin': return a.args?.[1] === false ? borrowers!.maintenance[id] : 0n;
          case 'lastAccountId': return borrowers?.last ?? 3n;
          case 'getBalance': return borrowers!.stored[id] ?? 0n;
          case 'calculateBalanceWithInterest': return -borrowers!.owed[id];
          case 'cashAsset': return CASH;
          case 'wrappedAsset': return a.address === CASH ? USDC : CNGN;
          case 'decimals': return 6;
          case 'balanceOf': return a.address === USDC ? v.cashHeld : v.wrapperHeld;
          case 'totalSupply': return v.cashSupply;
          case 'totalBorrow': return v.cashBorrow;
          case 'netSettledCash': return v.cashSettled;
          case 'accruedSmFees': return v.cashSmFees;
          case 'totalPosition':
            return managers.credits ? (managers.credits[String(a.args?.[0]).toLowerCase()] ?? 0n) : v.wrapperCredited;
          case 'subAccounts': case 'manager': case 'getMarginAndMarkToMarket': return healthyInvariantRead(a);
          case 'paused':
            issuer.reads?.push(`${a.address} paused`);
            return (issuer.paused ?? []).includes(a.address);
          case 'isBlacklisted': case 'isBlackListed':
            issuer.reads?.push(`${a.address} ${a.functionName} ${String(a.args?.[0])}`);
            return (issuer.frozen ?? []).some((f) => f.by === a.address && f.address === a.args?.[0]);
          default: throw new Error(`unexpected call ${a.functionName}`);
        }
      },
    } as never,
  });
}

type Sent = { url: string; text: string };

function alertingCanary(
  healthy: () => boolean,
  opts: { repeatAfter?: number; failPost?: boolean; announceOnStart?: boolean } = {},
) {
  const sent: Sent[] = [];
  const canary = new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    accountIds: [15],
    intervalMs: 60_000,
    alertWebhookUrl: 'https://hooks.example.invalid/abc',
    alertRepeatAfterChecks: opts.repeatAfter ?? 30,
    announceOnStart: opts.announceOnStart ?? false,
    client: {
      getBlockNumber: async () => SCAN_HEAD,
      getLogs: async () => [{ args: { asset: '0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493' } }],
      readContract: async (a: { address: string; functionName: string }) => {
        if (a.functionName !== 'getMargin') return healthyInvariantRead(a);
        if (!healthy()) throw new Error('reverted: BLF_DataTooOld()');
        return 0n;
      },
    } as never,
    postAlert: async (url: string, text: string) => {
      if (opts.failPost) throw new Error('webhook 500');
      sent.push({ url, text });
    },
  });
  return { canary, sent };
}

test('a healthy manager reports ok with no failures', async () => {
  const snapshot = await canaryWith(async () => 0n).check();

  assert.equal(snapshot.ok, true);
  assert.deepEqual(snapshot.failures, []);
  assert.equal(snapshot.consecutive_failures, 0);
  assert.equal(snapshot.manager, MANAGER);
  assert.ok(snapshot.checked_at);
});

test('a reverting getMargin is reported as a failure, with the selector kept', async () => {
  const canary = canaryWith(async () => {
    throw new Error(
      'The contract function "getMargin" reverted.\n\nError: BLF_DataTooOld()\n0x1141796d\nmore noise',
    );
  });

  const snapshot = await canary.check();
  assert.equal(snapshot.ok, false);
  assert.equal(snapshot.failures.length, 1);
  assert.equal(snapshot.failures[0]!.account_id, 15);
  assert.match(snapshot.failures[0]!.error, /getMargin|BLF_DataTooOld|0x1141796d/);
});

test('consecutive_failures counts checks and resets on recovery', async () => {
  let healthy = false;
  const canary = canaryWith(async () => {
    if (!healthy) throw new Error('reverted');
    return 0n;
  });

  await canary.check();
  await canary.check();
  assert.equal(canary.snapshot().consecutive_failures, 2);

  healthy = true;
  await canary.check();
  assert.equal(canary.snapshot().ok, true);
  assert.equal(canary.snapshot().consecutive_failures, 0);
});

test('every configured account is checked, not just the first', async () => {
  const seen: bigint[] = [];
  const canary = new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    accountIds: [15, 16],
    intervalMs: 60_000,
    client: {
      getBlockNumber: async () => SCAN_HEAD,
      getLogs: async () => [],
      readContract: async (a: { address: string; functionName: string; args?: unknown[] }) => {
        if (a.functionName !== 'getMargin') return healthyInvariantRead(a);
        seen.push((a.args as [bigint, boolean])[0]);
        throw new Error('reverted');
      },
    } as never,
  });

  const snapshot = await canary.check();
  assert.deepEqual(seen, [15n, 16n]);
  assert.deepEqual(snapshot.failures.map((f) => f.account_id), [15, 16]);
});

test('ok is null before the first check, so unknown never reads as healthy', () => {
  assert.equal(canaryWith(async () => 0n).snapshot().ok, null);
});

test('/healthz reports the canary but still returns 200 when it is failing', async () => {
  const canary = canaryWith(async () => {
    throw new Error('reverted');
  });
  await canary.check();

  const app = buildApp({
    config,
    executor: {
      execute: async (): Promise<ExecuteMatchResponse> => ({ accepted: true, tx_hash: 'dry-run' }),
    },
    matchingAddress: '0x00000000000000000000000000000000000000aa',
    tradeModuleAddress: '0x00000000000000000000000000000000000000bb',
    canary,
  });

  const response = await app.inject({ method: 'GET', url: '/healthz' });
  // 200 is the decision, not an oversight: replacing this container does not refresh an oracle.
  assert.equal(response.statusCode, 200);
  assert.equal(response.json().settlement_canary.ok, false);

  await app.close();
});

test('a failure sends exactly one alert, not one per check', async () => {
  const { canary, sent } = alertingCanary(() => false);

  await canary.check();
  await canary.check();
  await canary.check();

  assert.equal(sent.length, 1, 'edge-triggered: an alert every interval is the same as none');
  assert.match(sent[0]!.text, /NUMO SETTLEMENT HALTED/);
  assert.match(sent[0]!.text, /BLF_DataTooOld/);
  assert.match(sent[0]!.text, /subaccount 15/);
});

test('recovery sends a second alert so silence is never ambiguous', async () => {
  let healthy = false;
  const { canary, sent } = alertingCanary(() => healthy);

  await canary.check();
  healthy = true;
  await canary.check();

  assert.equal(sent.length, 2);
  assert.match(sent[1]!.text, /RECOVERED/);
});

test('a sustained outage re-alerts, so one dropped webhook is not silence forever', async () => {
  const { canary, sent } = alertingCanary(() => false, { repeatAfter: 3 });

  for (let i = 0; i < 7; i++) await canary.check();

  // checks 1 (broke), 3 and 6 (repeats)
  assert.equal(sent.length, 3);
});

test('a webhook that is down does not stop the canary checking', async () => {
  const { canary, sent } = alertingCanary(() => false, { failPost: true });

  const snapshot = await canary.check();

  assert.equal(sent.length, 0);
  assert.equal(snapshot.ok, false, 'the check itself still completed and recorded the failure');
});

test('no webhook configured means no alert attempt and no crash', async () => {
  const canary = canaryWith(async () => {
    throw new Error('reverted');
  });
  const snapshot = await canary.check();
  assert.equal(snapshot.ok, false);
});

// Found by a production drill: a canary failure fixed by a redeploy produced no recovery
// message at all, because recovery is a within-process transition and the replacement process
// starts with ok = null. The operator saw HALTED then silence. Since redeploying IS the usual
// repair, that gap swallowed the common case.
test('a healthy start-up announces, so a redeploy-shaped recovery is never silent', async () => {
  const { canary, sent } = alertingCanary(() => true, { announceOnStart: true });

  await canary.check();

  assert.equal(sent.length, 1);
  assert.match(sent[0]!.text, /CANARY STARTED/);
  assert.match(sent[0]!.text, /subaccount\(s\) 15/);
});

test('start-up announcement happens once, not on every subsequent healthy check', async () => {
  const { canary, sent } = alertingCanary(() => true, { announceOnStart: true });

  await canary.check();
  await canary.check();
  await canary.check();

  assert.equal(sent.length, 1);
});

test('a failing start-up sends the halt alert, not the start-up notice', async () => {
  const { canary, sent } = alertingCanary(() => false, { announceOnStart: true });

  await canary.check();

  assert.equal(sent.length, 1);
  assert.match(sent[0]!.text, /SETTLEMENT HALTED/);
});

// 6dp tokens against 18dp ledgers: comparing raw numbers would make a fully-backed wrapper
// look 1e12 short, so the scaling IS the check.
test('to18 restates a 6dp balance at ledger scale', () => {
  assert.equal(to18(5_000_000_000n, 6), 5_000_000_000_000_000_000_000n);
  assert.equal(to18(1n, 18), 1n);
  assert.throws(() => to18(1n, 24), /refusing to round down/);
});

test('a fully backed venue reports ok with no invariant failures', async () => {
  const snapshot = await invariantCanary().check();
  assert.equal(snapshot.ok, true);
  assert.deepEqual(snapshot.invariant_failures, []);
});

test('cash held below cash supply is caught', async () => {
  const snapshot = await invariantCanary({ cashHeld: 2n }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /UNDER-BACKED/);
});

// netSettledCash is SUBTRACTED by CashAsset's own _getTotalCash, so settled cash reduces what
// must be backed. Checking `held >= totalSupply` instead would be permanently red on any venue
// that has settled asymmetrically -- red for a reason nobody can act on.
test('settled cash reduces the backing requirement rather than breaching it', async () => {
  const snapshot = await invariantCanary({
    cashSupply: 1_005_000_000_000_000_000_000n, // 1005 of supply
    cashSettled: 1_000_000_000_000_000_000_000n, // 1000 of it settled
    cashHeld: 5_000_000n, // 5 real USDC backs the remaining 5
  }).check();
  assert.equal(snapshot.ok, true, snapshot.invariant_failures.join(' '));
});

test('a real backing shortfall is still caught once settled cash is excluded', async () => {
  const snapshot = await invariantCanary({
    cashSupply: 1_005_000_000_000_000_000_000n,
    cashSettled: 1_000_000_000_000_000_000_000n,
    cashHeld: 1_000_000n, // only 1 real USDC against 5 of backed cash
  }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /UNDER-BACKED/);
});

// Borrowing is cross-margin working, not a failure (account 27, 2026-10-10: cNGN collateral, -0.007365 cash
// after its first perp trade's fee; both canaries paged on it). What fails is a borrower the manager would not cover.
const E18 = 10n ** 18n;

test('a borrower above maintenance margin is fine (account 27, 2026-10-10, real numbers)', async () => {
  const snapshot = await invariantCanary({ cashBorrow: 7_365_454_709_765_709n }, [WRAPPER], {
    last: 27n,
    stored: { '26': 372n * E18, '27': -7_365_454_709_765_709n },
    owed: { '27': 7_366_247_165_066_985n },
    maintenance: { '27': 1_463_972_743_057_649_929n },
  }).check();
  assert.deepEqual(snapshot.invariant_failures, []);
  assert.equal(snapshot.ok, true);
});

test('a borrower below maintenance margin is caught', async () => {
  const snapshot = await invariantCanary({ cashBorrow: 3n * E18 }, [WRAPPER], {
    last: 2n, stored: { '2': -3n * E18 }, owed: { '2': 3n * E18 }, maintenance: { '2': -E18 / 2n },
  }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /subaccount 2 borrows 3\.000000 and is BELOW MAINTENANCE/);
});

test('borrow that no account accounts for is caught', async () => {
  const snapshot = await invariantCanary({ cashBorrow: 7n * E18 }, [WRAPPER], {
    last: 2n, stored: { '2': -3n * E18 }, owed: { '2': 3n * E18 }, maintenance: { '2': E18 },
  }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /a borrower is unaccounted for/);
});

test('interest not yet in totalBorrow is within tolerance', async () => {
  const snapshot = await invariantCanary({ cashBorrow: 100n * E18 }, [WRAPPER], {
    last: 1n, stored: { '1': -100n * E18 }, owed: { '1': 100n * E18 + E18 / 2n }, maintenance: { '1': E18 },
  }).check();
  assert.deepEqual(snapshot.invariant_failures, []);
});

// Tokens sent straight to the wrapper, bypassing deposit(): balance moves, credited position
// does not. Verified against a real Base fork as well as here.
test('a wrapper holding more than it credited is caught', async () => {
  const snapshot = await invariantCanary({ wrapperHeld: 5_250_000_000n }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /BACKING MISMATCH/);
  assert.match(snapshot.invariant_failures.join(' '), /without deposit\(\)/);
});

test('a wrapper crediting more than it holds is caught', async () => {
  const snapshot = await invariantCanary({ wrapperHeld: 1n }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /BACKING MISMATCH/);
});

test('a backing failure alerts under its own headline, not the halt one', async () => {
  const sent: string[] = [];
  const canary = invariantCanary({ wrapperHeld: 5_250_000_000n });
  (canary as unknown as { options: Record<string, unknown> }).options.alertWebhookUrl = 'https://x.invalid';
  (canary as unknown as { postAlert: unknown }).postAlert = async (_u: string, t: string) => {
    sent.push(t);
  };

  await canary.check();

  assert.equal(sent.length, 1);
  assert.match(sent[0]!, /COLLATERAL BACKING FAILURE/);
  assert.doesNotMatch(sent[0]!, /SETTLEMENT HALTED/);
});

// The pin is the baseline of a zero-sum check: netSettledCash + every account's unsettled perp PnL must equal it.
// Perp trading moves netSettledCash by design (2026-10-10: 0 -> -0.000599 -> +0.000156 over two trades, both
// canaries red), so the pin alone could not tell trading from printing.
function pinned(baseline: bigint, settledCash: bigint, unsettled: Record<string, bigint>, blocksRead?: unknown[]) {
  const canary = invariantCanary({ cashSettled: settledCash }, [WRAPPER], undefined, { unsettled, blocksRead });
  (canary as unknown as { options: Record<string, unknown> }).options.expectedNetSettledCash = baseline;
  return canary;
}

test('settled cash that perp PnL accounts for is not a failure (block 52420278, real numbers)', async () => {
  const snapshot = await pinned(0n, 155_777_905_523_754n, {
    '1': -10_943_022_000_000_000n,
    '2': 10_619_464_000_000_000n,
    '3': -155_777_905_523_754n + 10_943_022_000_000_000n - 10_619_464_000_000_000n,
  }).check();
  assert.deepEqual(snapshot.invariant_failures, []);
});

test('cash a manager printed, which no perp position accounts for, is caught', async () => {
  const snapshot = await pinned(1_000n, 2_000n * 10n ** 18n, {}).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /SETTLED CASH UNACCOUNTED/);
});

test('the pin is the settled cash no perp explains, and perp PnL is measured from it', async () => {
  // A baseline well above the rounding tolerance, so ignoring it cannot pass by accident.
  const snapshot = await pinned(7n * 10n ** 18n, 7n * 10n ** 18n + 5n * 10n ** 18n, { '1': -5n * 10n ** 18n }).check();
  assert.deepEqual(snapshot.invariant_failures, []);
});

test('the zero-sum reads are pinned to one block', async () => {
  const reads: [string, unknown][] = [];
  await pinned(0n, 0n, {}, reads as unknown[]).check();
  const unsettled = reads.filter(([fn]) => fn === 'getUnsettledAndUnrealizedCash');
  assert.equal(unsettled.length, 3, 'one per account');
  assert.ok(unsettled.every(([, block]) => block === PINNED_BLOCK), 'every unsettled-PnL read at the pinned block');
  // The backing check reads netSettledCash at latest; the zero-sum check must read its own at the same pinned block.
  assert.ok(reads.some(([fn, block]) => fn === 'netSettledCash' && block === PINNED_BLOCK), 'netSettledCash read at the pinned block');
});

test('no pin configured means netSettledCash is not checked at all', async () => {
  const snapshot = await invariantCanary({ cashSettled: 99_999n }).check();
  assert.equal(snapshot.ok, true, snapshot.invariant_failures.join(' '));
});

// The fee subaccount changing owner voids the grant silently: setAssetAllowances keys it by
// ownerOf(accountId), so a transfer makes every fee-bearing fill revert with nothing in any
// balance to show why.
test('a fee subaccount that changed owner is caught', async () => {
  const s = await feeCanary({ owner: '0x000000000000000000000000000000000000dEaD' }).check();
  assert.equal(s.ok, false);
  assert.match(s.invariant_failures.join(' '), /OWNER CHANGED/);
});

test('a missing fee allowance is caught', async () => {
  const s = await feeCanary({ allowance: 0n }).check();
  assert.equal(s.ok, false);
  assert.match(s.invariant_failures.join(' '), /NO positive/);
});

// Allowances decrement on every spend with no max-value exemption, so a finite grant is a
// scheduled outage rather than a smaller version of an unbounded one.
test('a finite fee allowance is caught before it runs out', async () => {
  const s = await feeCanary({ allowance: 1_000n }).check();
  assert.equal(s.ok, false);
  assert.match(s.invariant_failures.join(' '), /finite/);
});

// A CashAsset credit needs no allowance (CashAsset.handleAdjustment asks for one only on a
// negative amount), so the unified stack's fee account 22 holds a zero grant and still collects.
// Requiring one there would page "every fee-bearing fill reverts" while fills settle.
test('a cash-quoted fee path is healthy with no allowance at all', async () => {
  const s = await feeCanary({ quoteAsset: CASH_, allowance: 0n }).check();
  assert.equal(s.ok, true, s.invariant_failures.join(' '));
});

test('a cash-quoted fee path still catches an owner change', async () => {
  const s = await feeCanary({ quoteAsset: CASH_, owner: '0x000000000000000000000000000000000000dEaD' }).check();
  assert.equal(s.ok, false);
  assert.match(s.invariant_failures.join(' '), /OWNER CHANGED/);
});

test('a cash-quoted fee path still reports accrual', async () => {
  const s = await feeCanary({ quoteAsset: CASH_, accrued: 419_272_648_378_819_691n }).check();
  assert.equal(s.fee_accrued, '419272648378819691');
});

test('a correctly configured fee path is not a failure', async () => {
  const s = await feeCanary().check();
  assert.equal(s.ok, true, s.invariant_failures.join(' '));
});

test('the fee account balance is reported, so accrual is visible without an RPC call', async () => {
  // 0.175 wrapped USDC — 25 bps on a 70 USDC notional, the fee from one live-sized fill.
  const s = await feeCanary({ accrued: 175_000_000_000_000_000n }).check();
  assert.equal(s.fee_accrued, '175000000000000000');
});

test('zero accrual is reported, not treated as a fault', async () => {
  // A quiet book accrues nothing. Paging on that would train everyone to ignore the canary,
  // which is the failure mode it exists to avoid.
  const s = await feeCanary({ accrued: 0n }).check();
  assert.equal(s.fee_accrued, '0');
  assert.equal(s.ok, true, s.invariant_failures.join(' '));
});

test('an unconfigured fee path reports no accrual rather than zero', async () => {
  // Zero would assert the venue has collected nothing. Null says nobody looked — the difference
  // matters on the morning somebody asks whether fees are actually live.
  const s = await invariantCanary().check();
  assert.equal(s.fee_accrued, null);
});

test('no fee recipient configured means the fee path is not checked', async () => {
  const s = await invariantCanary().check();
  assert.equal(s.ok, true, s.invariant_failures.join(' '));
});

// A pinned exception must keep the invariant's teeth: healthy at exactly the pinned delta,
// red the moment it moves in either direction. See tx 0xfcf33112… — 5 USDC transferred straight
// to the wrapped-USDC contract, unrecoverable, so the delta is permanent and has to be pinned
// rather than tolerated.
test('a wrapper at exactly its pinned delta is healthy', async () => {
  const canary = invariantCanary({ wrapperHeld: 5_250_000_000n });
  (canary as unknown as { options: Record<string, unknown> }).options.wrapperDeltaExceptions = {
    [WRAPPER.toLowerCase()]: 250_000_000_000_000_000_000n,
  };
  const s = await canary.check();
  assert.equal(s.ok, true, s.invariant_failures.join(' '));
});

test('a pinned wrapper that moves off its delta is caught', async () => {
  const canary = invariantCanary({ wrapperHeld: 5_250_000_001n });
  (canary as unknown as { options: Record<string, unknown> }).options.wrapperDeltaExceptions = {
    [WRAPPER.toLowerCase()]: 250_000_000_000_000_000_000n,
  };
  const s = await canary.check();
  assert.equal(s.ok, false);
  assert.match(s.invariant_failures.join(' '), /pinned at/);
  assert.match(s.invariant_failures.join(' '), /MOVED/);
});

test('an exception for one wrapper does not excuse another', async () => {
  const canary = invariantCanary({ wrapperHeld: 5_250_000_000n });
  (canary as unknown as { options: Record<string, unknown> }).options.wrapperDeltaExceptions = {
    '0x000000000000000000000000000000000000dead': 250_000_000_000_000_000_000n,
  };
  const s = await canary.check();
  assert.equal(s.ok, false);
  assert.match(s.invariant_failures.join(' '), /without deposit\(\)/);
});

test('/healthz reports the canary as disabled when none is wired', async () => {
  const app = buildApp({
    config,
    executor: {
      execute: async (): Promise<ExecuteMatchResponse> => ({ accepted: true, tx_hash: 'dry-run' }),
    },
    matchingAddress: '0x00000000000000000000000000000000000000aa',
    tradeModuleAddress: '0x00000000000000000000000000000000000000bb',
  });

  const body = (await app.inject({ method: 'GET', url: '/healthz' })).json();
  assert.equal(body.settlement_canary.enabled, false);
  assert.equal(body.settlement_canary.ok, null);

  await app.close();
});

/** A healthy chain except for what `account` says about the configured account. */
function accountCanary(
  account: { manager?: string; value?: bigint },
  opts: { heartbeatUrl?: string; ping?: (url: string) => Promise<void>; postAlert?: (u: string, t: string) => Promise<void> } = {},
) {
  return new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    accountIds: [26],
    intervalMs: 60_000,
    announceOnStart: false,
    alertWebhookUrl: opts.postAlert ? 'https://hooks.example.invalid/abc' : undefined,
    postAlert: opts.postAlert,
    heartbeatUrl: opts.heartbeatUrl,
    ping: opts.ping,
    client: {
      getBlockNumber: async () => SCAN_HEAD,
      getLogs: async () => [],
      readContract: async (a: { address: string; functionName: string }) => {
        if (a.functionName === 'getMargin') return 0n;
        if (a.functionName === 'manager' && account.manager !== undefined) return account.manager;
        if (a.functionName === 'getMarginAndMarkToMarket' && account.value !== undefined) return [0n, account.value];
        return healthyInvariantRead(a);
      },
    } as never,
  });
}

// getMargin passes on all three of these, which is exactly why they must fail on their own.
test('an account that does not exist fails the canary', async () => {
  const s = await accountCanary({ manager: '0x0000000000000000000000000000000000000000' }).check();
  assert.equal(s.ok, false);
  assert.match(s.config_failures.join(' '), /does not exist/);
});

test('an account under another manager fails the canary', async () => {
  const s = await accountCanary({ manager: '0xDE0423D0a1E15536265C9513d2e0c10DAb5835D4' }).check();
  assert.equal(s.ok, false);
  assert.match(s.config_failures.join(' '), /is under manager/);
});

test('an account holding nothing fails the canary', async () => {
  const s = await accountCanary({ value: 0n }).check();
  assert.equal(s.ok, false);
  assert.match(s.config_failures.join(' '), /under the \$10\.000000 floor/);
});

// Account 15 after the cutover: 0.000781 USD by its manager's mark-to-market. Non-zero, so a
// zero test passed it; the floor does not.
test('a dusty account below the floor fails the canary', async () => {
  const s = await accountCanary({ value: 781_421_734_097_779n }).check();
  assert.equal(s.ok, false);
  assert.match(s.config_failures.join(' '), /worth \$0\.000781, under the \$10\.000000 floor/);
});

test('an account at the floor passes', async () => {
  const s = await accountCanary({ value: 10n * 10n ** 18n }).check();
  assert.equal(s.ok, true, s.config_failures.join(' '));
});

test('a misconfigured canary alerts under its own headline', async () => {
  const sent: string[] = [];
  await accountCanary({ value: 0n }, { postAlert: async (_u, t) => { sent.push(t); } }).check();
  assert.match(sent[0] ?? '', /^NUMO SETTLEMENT CANARY MISCONFIGURED/);
});

test('a healthy check pings the heartbeat URL, a failing one pings /fail', async () => {
  const pinged: string[] = [];
  const ping = async (url: string) => { pinged.push(url); };
  await accountCanary({}, { heartbeatUrl: 'https://hc-ping.com/abc', ping }).check();
  await accountCanary({ value: 0n }, { heartbeatUrl: 'https://hc-ping.com/abc', ping }).check();
  assert.deepEqual(pinged, ['https://hc-ping.com/abc', 'https://hc-ping.com/abc/fail']);
});

test('a heartbeat service that is down does not stop the canary', async () => {
  const s = await accountCanary({}, {
    heartbeatUrl: 'https://hc-ping.com/abc',
    ping: async () => { throw new Error('503'); },
  }).check();
  assert.equal(s.ok, true);
});

// Issuer controls (token-controls.ts): a paused token or a frozen custody contract stops every holder, so it pages.
const CNGN_ADMIN = '0x2a7483194a651b398582c9a935f793ec2dee2fa7';
const DEPOSIT_MODULE = '0x6540f8d9Eb599b045C05E45cb6a5B1730a806658' as const;

test('each issuer is asked in its own way, about the cash and every wrapper, and the deposit module when configured', async () => {
  const reads: string[] = [];
  const snapshot = await invariantCanary({}, [WRAPPER], undefined, {}, { depositModule: DEPOSIT_MODULE, reads }).check();
  assert.equal(snapshot.ok, true, snapshot.invariant_failures.join('; '));
  assert.deepEqual(reads.sort(), [
    `${CNGN} paused`,
    `${CNGN_ADMIN} isBlackListed ${DEPOSIT_MODULE}`,
    `${CNGN_ADMIN} isBlackListed ${WRAPPER}`,
    `${USDC} isBlacklisted ${CASH}`,
    `${USDC} isBlacklisted ${DEPOSIT_MODULE}`,
    `${USDC} paused`,
  ].sort());
});

test('a paused token pages', async () => {
  const snapshot = await invariantCanary({}, [WRAPPER], undefined, {}, { paused: [USDC] }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /USDC .* is PAUSED by its issuer/);
});

test('Circle freezing the cash pages, though the cash is not a whitelisted wrapper', async () => {
  const snapshot = await invariantCanary({}, [WRAPPER], undefined, {}, { frozen: [{ by: USDC, address: CASH }] }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), new RegExp(`USDC's issuer has FROZEN the venue's custody contract ${CASH}`));
});

test('cNGN freezing the escrow pages, read from its admin contract', async () => {
  const snapshot = await invariantCanary({}, [WRAPPER], undefined, {}, { frozen: [{ by: CNGN_ADMIN, address: WRAPPER }] }).check();
  assert.equal(snapshot.ok, false);
  assert.match(snapshot.invariant_failures.join(' '), /cNGN's issuer has FROZEN the venue's custody contract/);
});

test('a frozen deposit module pages when deposits are on, and is not read when they are off', async () => {
  const frozen = [{ by: USDC, address: DEPOSIT_MODULE }];
  const on = await invariantCanary({}, [WRAPPER], undefined, {}, { frozen, depositModule: DEPOSIT_MODULE }).check();
  assert.equal(on.ok, false);
  assert.match(on.invariant_failures.join(' '), /FROZEN the venue's deposit module/);
  const off = await invariantCanary({}, [WRAPPER], undefined, {}, { frozen }).check();
  assert.equal(off.ok, true, off.invariant_failures.join('; '));
});


// ---- Since the MarginEngine cutover (2026-10-13) the cNGN wrapper credits two managers ----

const ENGINE = '0xA19E296021c9DF25b90D96C2A0793CC3D0800758' as const;
const STRANGER = '0x00000000000000000000000000000000000000Ee' as const;

// Base, 2026-10-19: the wrapper held 401,131.96585 cNGN against 5,000 credited to the SRM and 396,131.96585 to the
// MarginEngine. Counting only the SRM read that as 396,131.96585 cNGN moved without deposit().
const BACKING = { held: 401_131_965_850n, srm: 5_000n * 10n ** 18n, engine: 396_131_965_850n * 10n ** 12n };

test('wrapper backing is summed across the configured managers (Base, 2026-10-19, real numbers)', async () => {
  const credits = { [MANAGER.toLowerCase()]: BACKING.srm, [ENGINE.toLowerCase()]: BACKING.engine };
  const both = await invariantCanary({ wrapperHeld: BACKING.held }, [WRAPPER], undefined, {}, {}, { other: [ENGINE], credits }).check();
  assert.deepEqual(both.invariant_failures, []);
  // The same chain with only the SRM configured is the false alarm the canary raised for five days.
  const srmOnly = await invariantCanary({ wrapperHeld: BACKING.held }, [WRAPPER], undefined, {}, {}, { credits }).check();
  assert.match(srmOnly.invariant_failures.join(' '), /BACKING MISMATCH.*delta 396131\.96585/);
});

test('a manager outside the configured set holding a position still breaks wrapper backing', async () => {
  const credits = { [MANAGER.toLowerCase()]: BACKING.srm, [ENGINE.toLowerCase()]: BACKING.engine - 10n ** 18n, [STRANGER.toLowerCase()]: 10n ** 18n };
  const snapshot = await invariantCanary({ wrapperHeld: BACKING.held }, [WRAPPER], undefined, {}, {}, { other: [ENGINE], credits }).check();
  assert.match(snapshot.invariant_failures.join(' '), /BACKING MISMATCH/);
});

function managedAccountCanary(managerOf: Record<number, string>, other: `0x${string}`[] = [ENGINE]) {
  const calls: string[] = [];
  const canary = new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    otherManagers: other,
    accountIds: Object.keys(managerOf).map(Number),
    intervalMs: 60_000,
    announceOnStart: false,
    client: {
      getBlockNumber: async () => SCAN_HEAD,
      getLogs: async () => [],
      readContract: async (a: { address: string; functionName: string; args?: readonly unknown[] }) => {
        if (a.functionName === 'manager') return managerOf[Number(a.args?.[0])];
        if (a.functionName === 'getMargin' || a.functionName === 'getMarginAndMarkToMarket') {
          calls.push(`${a.functionName}(${String(a.args?.[0])}) on ${a.address}`);
        }
        if (a.functionName === 'getMargin') return 0n;
        return healthyInvariantRead(a);
      },
    } as never,
  });
  return { canary, calls };
}

test('an account under the MarginEngine is probed through the MarginEngine, not the SRM', async () => {
  const { canary, calls } = managedAccountCanary({ 32: ENGINE, 26: MANAGER });
  const snapshot = await canary.check();
  assert.deepEqual(snapshot.config_failures, []);
  assert.ok(calls.includes(`getMargin(32) on ${ENGINE}`), calls.join('; '));
  assert.ok(calls.includes(`getMarginAndMarkToMarket(32) on ${ENGINE}`), calls.join('; '));
  assert.ok(calls.includes(`getMargin(26) on ${MANAGER}`), calls.join('; '));
  assert.ok(!calls.some((c) => c.startsWith('getMargin(32)') && c.endsWith(MANAGER)), 'account 32 was probed on the SRM');
});

test('an account under a manager outside the configured set is still a configuration failure', async () => {
  const { canary } = managedAccountCanary({ 32: STRANGER });
  const snapshot = await canary.check();
  assert.match(snapshot.config_failures.join(' '), /subaccount 32 is under manager .* the canary is not watching it/);
  // and without the MarginEngine configured, an engine account is not watched either
  const unlisted = await managedAccountCanary({ 32: ENGINE }, []).canary.check();
  assert.match(unlisted.config_failures.join(' '), /subaccount 32 is under manager/);
});

// 2026-11-17: every invariant check reported "failed to run" on every pass. The whitelist scan is eth_getLogs from
// block 0 to latest, which mainnet.base.org refuses ("request limit reached") while a keyed endpoint answers it; and
// cash backing, wrapper backing and issuer controls all start with that scan. It goes through the logs client.
test('the whitelist scan uses the logs client: a refused full-range getLogs on the read RPC no longer blinds the invariants', async () => {
  const canary = new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    accountIds: [15],
    intervalMs: 60_000,
    client: {
      getBlockNumber: async () => SCAN_HEAD,
      getLogs: async () => { throw new Error('request limit reached'); },
      readContract: async (a: { address: string; functionName: string }) =>
        a.functionName === 'getMargin' ? 0n : healthyInvariantRead(a),
    } as never,
    logsClient: { getBlockNumber: async () => SCAN_HEAD, getLogs: async () => [{ args: { asset: '0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493' } }] } as never,
  });
  const snapshot = await canary.check();
  assert.deepEqual(snapshot.invariant_failures, [], snapshot.invariant_failures.join('; '));
});

// 2026-11-18: the keyed endpoint is publicnode now, which refuses eth_getLogs over 50,000 blocks. The whitelist scan
// walks chunks from the SRM's deploy block, never asks for more than that, finds every entry once, and a pass that
// fails mid-scan resumes where it stopped.
test('the whitelist scan walks 30k-block chunks from the deploy block and resumes after a failure', async () => {
  const from = DEFAULT_LOGS_FROM_BLOCK;
  const head = from + 4n * LOGS_CHUNK + 123n;
  const wrapper = '0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493';
  const at = [from, from + LOGS_CHUNK, head]; // one entry at each end and on a chunk boundary
  const asked: [bigint, bigint][] = [];
  let failAt: bigint | undefined = from + 2n * LOGS_CHUNK;
  const logsClient = {
    getBlockNumber: async () => head,
    getLogs: async (q: { fromBlock: bigint; toBlock: bigint }) => {
      assert.ok(q.fromBlock >= from && q.toBlock <= head && q.toBlock - q.fromBlock + 1n <= 30_000n, `refused ${q.fromBlock}..${q.toBlock}`);
      if (failAt !== undefined && q.fromBlock >= failAt) throw new Error('timeout');
      asked.push([q.fromBlock, q.toBlock]);
      return at.filter((b) => b >= q.fromBlock && b <= q.toBlock).map(() => ({ args: { asset: wrapper, assetType: 3 } }));
    },
  };
  const canary = new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: MANAGER,
    accountIds: [15],
    intervalMs: 60_000,
    client: {
      getBlockNumber: async () => head,
      getLogs: async () => { throw new Error('the read client is not the scan client'); },
      readContract: async (a: { address: string; functionName: string }) =>
        a.functionName === 'getMargin' ? 0n : healthyInvariantRead(a),
    } as never,
    logsClient: logsClient as never,
  });
  const first = await canary.check();
  assert.ok(first.invariant_failures.some((f) => f.includes('timeout')), first.invariant_failures.join('; '));
  assert.equal(asked.length, 2, 'two chunks before the failure');
  failAt = undefined;
  const second = await canary.check();
  assert.deepEqual(second.invariant_failures, [], second.invariant_failures.join('; '));
  assert.equal(asked.length, 5, 'resumed: three more chunks, not five from the start');
  assert.equal(asked[2][0], from + 2n * LOGS_CHUNK);
  assert.equal(asked.at(-1)?.[1], head);
});

// 2026-12-16 09:17 to 12-19: publicnode refused every archive range, so a task that had to scan from the deploy block
// never ran its backing or issuer checks. Broken: an RPC that refuses anything older than its recent window turns the
// canary red. Fixed: from a checkpoint the scan reads only recent blocks, and the checkpoint's entries are checked.
test('an archive-refusing RPC turns the scan red; from a checkpoint it reads only recent blocks and goes green', async () => {
  const head = DEFAULT_LOGS_FROM_BLOCK + 10_000_000n;
  const wrapper = '0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493';
  const asked: [bigint, bigint][] = [];
  const archiveRefusing = {
    getBlockNumber: async () => head,
    getLogs: async (q: { fromBlock: bigint; toBlock: bigint }) => {
      asked.push([q.fromBlock, q.toBlock]);
      if (q.fromBlock < head - 50_000n) throw new Error('Invalid parameters were provided to the RPC method.');
      return [];
    },
  };
  const build = (whitelistCheckpoint?: { manager: `0x${string}`; block: bigint; entries: { asset: `0x${string}`; assetType: number }[] }) =>
    new SettlementCanary({
      rpcUrl: config.rpcUrl,
      chainId: config.chainId,
      manager: MANAGER,
      accountIds: [15],
      intervalMs: 60_000,
      whitelistCheckpoint,
      client: {
        getBlockNumber: async () => head,
        getLogs: async () => { throw new Error('the read client is not the scan client'); },
        readContract: async (a: { address: string; functionName: string }) =>
          a.functionName === 'getMargin' ? 0n : healthyInvariantRead(a),
      } as never,
      logsClient: archiveRefusing as never,
    });

  const red = await build().check();
  assert.ok(red.invariant_failures.some((f) => f.includes('wrapper backing check failed to run')), red.invariant_failures.join('; '));

  asked.length = 0;
  const checkpoint = { manager: MANAGER, block: head - 1_000n, entries: [{ asset: wrapper as `0x${string}`, assetType: 3 }] };
  const green = await build(checkpoint).check();
  assert.deepEqual(green.invariant_failures, [], green.invariant_failures.join('; '));
  assert.deepEqual(asked, [[head - 999n, head]], 'one chunk, from just after the checkpoint');
});

test('the live SRM starts from its recorded whitelist checkpoint, not its deploy block', async () => {
  const head = SRM_WHITELIST_CHECKPOINT.block + 10n;
  const asked: bigint[] = [];
  const canary = new SettlementCanary({
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: SRM_WHITELIST_CHECKPOINT.manager,
    accountIds: [15],
    intervalMs: 60_000,
    client: {
      getBlockNumber: async () => head,
      getLogs: async () => [],
      readContract: async (a: { address: string; functionName: string }) =>
        a.functionName === 'getMargin' ? 0n : healthyInvariantRead(a),
    } as never,
    logsClient: { getBlockNumber: async () => head, getLogs: async (q: { fromBlock: bigint }) => { asked.push(q.fromBlock); return []; } } as never,
  });
  await canary.check();
  assert.ok(asked.length > 0 && asked.every((b) => b === SRM_WHITELIST_CHECKPOINT.block + 1n), `asked from ${asked.join(', ')}`);
  assert.ok(SRM_WHITELIST_CHECKPOINT.entries.length > 0, 'the checkpoint carries the whitelist');
});
