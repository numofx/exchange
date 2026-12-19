import { createPublicClient, defineChain, http, type PublicClient } from 'viem';
import type { AppConfig } from './config.js';
import { TOKEN_CONTROLS_ABI, tokenControlFailures } from './token-controls.js';

/**
 * Periodically asks the risk manager to price a real subaccount.
 *
 * The failure this exists to catch is a *silent* one. On 2026-09-01 the feed signer ran
 * out of gas, the spot feed went stale, and every settlement reverted `BLF_DataTooOld` for
 * 6.8 days without anything noticing: the services were healthy, the API answered, orders
 * matched, and only the on-chain leg failed. It was found by accident.
 *
 * `getMargin` is the cheapest call that walks the same path a settlement does — it reads
 * every spot feed for every market the account holds a position in — so a revert here means
 * the book cannot settle, whatever the reason. That is strictly more than a feed-staleness
 * check: a bad feed repoint, a market misconfiguration or a paused asset all surface too.
 *
 * Deliberately NOT part of container liveness by default. A stale oracle is not fixed by
 * restarting this process, and failing the ALB health check over one would take the API
 * down and flap tasks while the real problem sits off-box. See SETTLEMENT_CANARY_FAILS_HEALTHCHECK.
 */

const INVARIANT_ABI = [
  ...TOKEN_CONTROLS_ABI,
  { type: 'function', name: 'cashAsset', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'wrappedAsset', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'decimals', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint8' }] },
  {
    type: 'function', name: 'balanceOf', stateMutability: 'view',
    inputs: [{ name: 'account', type: 'address' }], outputs: [{ type: 'uint256' }],
  },
  { type: 'function', name: 'totalSupply', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'totalBorrow', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'netSettledCash', stateMutability: 'view', inputs: [], outputs: [{ type: 'int256' }] },
  { type: 'function', name: 'accruedSmFees', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  {
    type: 'function', name: 'totalPosition', stateMutability: 'view',
    inputs: [{ name: 'manager', type: 'address' }], outputs: [{ type: 'uint256' }],
  },
  {
    type: 'function', name: 'subAccounts', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }],
  },
  {
    type: 'function', name: 'ownerOf', stateMutability: 'view',
    inputs: [{ name: 'tokenId', type: 'uint256' }], outputs: [{ type: 'address' }],
  },
  {
    type: 'function', name: 'positiveAssetAllowance', stateMutability: 'view',
    inputs: [
      { name: 'accountId', type: 'uint256' },
      { name: 'owner', type: 'address' },
      { name: 'asset', type: 'address' },
      { name: 'delegate', type: 'address' },
    ],
    outputs: [{ type: 'uint256' }],
  },
  {
    type: 'function', name: 'manager', stateMutability: 'view',
    inputs: [{ name: 'accountId', type: 'uint256' }], outputs: [{ type: 'address' }],
  },
  {
    type: 'function', name: 'getMarginAndMarkToMarket', stateMutability: 'view',
    inputs: [{ name: 'accountId', type: 'uint256' }, { name: 'isInitial', type: 'bool' }, { name: 'scenarioId', type: 'uint256' }],
    outputs: [{ type: 'int256' }, { type: 'int256' }],
  },
  {
    type: 'function', name: 'getBalance', stateMutability: 'view',
    inputs: [
      { name: 'accountId', type: 'uint256' },
      { name: 'asset', type: 'address' },
      { name: 'subId', type: 'uint256' },
    ],
    outputs: [{ type: 'int256' }],
  },
  { type: 'function', name: 'lastAccountId', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  {
    type: 'function', name: 'calculateBalanceWithInterest', stateMutability: 'view',
    inputs: [{ name: 'accountId', type: 'uint256' }], outputs: [{ type: 'int256' }],
  },
  {
    type: 'function', name: 'getMargin', stateMutability: 'view',
    inputs: [{ name: 'accountId', type: 'uint256' }, { name: 'isInitial', type: 'bool' }], outputs: [{ type: 'int256' }],
  },
  {
    type: 'function', name: 'getUnsettledAndUnrealizedCash', stateMutability: 'view',
    inputs: [{ name: 'accountId', type: 'uint256' }], outputs: [{ type: 'int256' }],
  },
] as const;

/** IStandardManager.AssetType.Perpetual, as AssetWhitelisted reports it. */
const ASSET_TYPE_PERPETUAL = 2;
/**
 * netSettledCash and the perps' unsettled PnL, read at one pinned block, agree to the wei (verified at Base blocks
 * 52418900, 52419874 and 52420278); this only absorbs per-account rounding.
 */
const SETTLED_CASH_TOLERANCE = 10n ** 12n;

/**
 * Settled cash must be accounted for by perp positions, because perp PnL is zero-sum. Every perp trade realizes the
 * account's PnL and funding against the mark and pays it into cash through the manager, which records it in
 * netSettledCash (BaseManager._applyCashDelta). Positions sum to zero across accounts, so what has been paid out is
 * exactly minus what every account has yet to be paid (getUnsettledAndUnrealizedCash). netSettledCash + that sum must
 * equal the baseline -- the settled cash no perp explains. A manager printing or burning cash breaks it; trading does
 * not, which the old pin did not know and went red on the first perp trade that realized PnL (2026-10-10).
 * `read` must be pinned to one block: the mark moves between blocks and the sum is exact only within one.
 * Mirrors check_settled_cash in contracts/risk-core/scripts/ops/check_settlement_canary.py.
 */
export async function checkSettledCash(
  read: InvariantRead,
  manager: `0x${string}`,
  cash: `0x${string}`,
  perps: readonly `0x${string}`[],
  baseline: bigint,
): Promise<string[]> {
  const settled = await read<bigint>(cash, 'netSettledCash');
  const subAccounts = await read<`0x${string}`>(manager, 'subAccounts');
  const last = await read<bigint>(subAccounts, 'lastAccountId');
  if (last > MAX_ENUMERATED_ACCOUNTS) {
    return [`cash ${cash} netSettledCash unverified: ${last} accounts, more than the ${MAX_ENUMERATED_ACCOUNTS} this check enumerates`];
  }
  let unsettled = 0n;
  for (const perp of perps) {
    for (let account = 1n; account <= last; account++) {
      unsettled += await read<bigint>(perp, 'getUnsettledAndUnrealizedCash', [account]);
    }
  }
  const gap = settled + unsettled - baseline;
  if ((gap < 0n ? -gap : gap) > SETTLED_CASH_TOLERANCE) {
    return [
      `cash ${cash} SETTLED CASH UNACCOUNTED: netSettledCash ${fmt(settled)} + unsettled perp PnL ${fmt(unsettled)} = ` +
        `${fmt(settled + unsettled)}, baseline ${fmt(baseline)} (gap ${fmt(gap)}) — cash settled that no perp position ` +
        `accounts for: a manager printed or burned cash`,
    ];
  }
  return [];
}

/**
 * Borrowing cash is how cross-margin works: an account that posts cNGN can run its USDC cash below
 * zero (account 27, 2026-10-10: -0.007365 after its first perp trade's fee). What must never happen
 * is a borrower the manager would not cover. Every account is enumerated, which is complete by
 * construction; past this many, borrowers should be found from balance events instead.
 */
const MAX_ENUMERATED_ACCOUNTS = 2000n;
/**
 * Interest reaches totalBorrow lazily (on the next adjustment) and an account's balance on read,
 * so the two drift slightly. The sum check exists for a borrower the scan missed, so it tolerates
 * interest timing and nothing material: 1% of totalBorrow, or one cent.
 */
const BORROW_SUM_TOLERANCE_BPS = 100n;
const BORROW_SUM_TOLERANCE_ABS = 10n ** 16n;

type InvariantRead = <T>(address: `0x${string}`, functionName: string, args?: readonly unknown[]) => Promise<T>;

/**
 * Borrowed cash is fine while every borrower passes maintenance margin. Every account from 1 to
 * lastAccountId is read, so none can be missed, and the borrow found must add up to totalBorrow
 * (within interest timing), so a scan that did miss one goes red instead of passing. Mirrors
 * check_borrowers in contracts/risk-core/scripts/ops/check_settlement_canary.py.
 */
export async function checkBorrowers(read: InvariantRead, manager: `0x${string}`, cash: `0x${string}`, borrow: bigint): Promise<string[]> {
  const out: string[] = [];
  const subAccounts = await read<`0x${string}`>(manager, 'subAccounts');
  const last = await read<bigint>(subAccounts, 'lastAccountId');
  if (last > MAX_ENUMERATED_ACCOUNTS) {
    return [
      `cash ${cash} totalBorrow is ${fmt(borrow)} across ${last} accounts, more than the ` +
        `${MAX_ENUMERATED_ACCOUNTS} this check enumerates -- borrowers are unverified`,
    ];
  }
  let found = 0n;
  for (let account = 1n; account <= last; account++) {
    const stored = await read<bigint>(subAccounts, 'getBalance', [account, cash, 0n]);
    if (stored >= 0n) continue;
    const owed = -(await read<bigint>(cash, 'calculateBalanceWithInterest', [account]));
    found += owed;
    const accountManager = await read<`0x${string}`>(subAccounts, 'manager', [account]);
    const maintenance = await read<bigint>(accountManager, 'getMargin', [account, false]);
    if (maintenance < 0n) {
      out.push(
        `cash ${cash}: subaccount ${account} borrows ${fmt(owed)} and is BELOW MAINTENANCE margin by ` +
          `${fmt(-maintenance)} under ${accountManager} -- borrowed cash not covered`,
      );
    }
  }
  const tolerance = (borrow * BORROW_SUM_TOLERANCE_BPS) / 10_000n > BORROW_SUM_TOLERANCE_ABS
    ? (borrow * BORROW_SUM_TOLERANCE_BPS) / 10_000n
    : BORROW_SUM_TOLERANCE_ABS;
  const gap = found > borrow ? found - borrow : borrow - found;
  if (gap > tolerance) {
    out.push(`cash ${cash} totalBorrow is ${fmt(borrow)} but the ${last} accounts borrow ${fmt(found)} -- a borrower is unaccounted for`);
  }
  return out;
}

/**
 * SolidRPC (RPC_URL) answers eth_getLogs over at most 30,000 blocks, at any depth. publicnode refuses any range that
 * reaches back past its recent window without a paid token (2026-12: HTTP 403, -32602 "Archive requests require a
 * personal token", which viem reports as "Invalid parameters"), so the scan never goes there.
 */
export const LOGS_CHUNK = 29_999n;
/** The live SRM 0xDE04…35D4's deploy block (eth_getCode bisection, 2026-11-18). */
export const DEFAULT_LOGS_FROM_BLOCK = 51_998_433n;

export type WhitelistCheckpoint = {
  manager: `0x${string}`;
  /** The last block the entries cover: the scan resumes at block + 1. */
  block: bigint;
  entries: readonly { asset: `0x${string}`; assetType: number }[];
};

/**
 * The live SRM's whole AssetWhitelisted history, scanned 2026-12-19 over SolidRPC from its deploy block to 72,469,362
 * (683 calls of 30,000 blocks). A new task scans only from there. An asset whitelisted later is still found: the scan
 * covers everything after `block`.
 */
export const SRM_WHITELIST_CHECKPOINT: WhitelistCheckpoint = {
  manager: '0xDE0423D0a1E15536265C9513d2e0c10DAb5835D4',
  block: 72_469_362n,
  entries: [
    { asset: '0xC74EfC8B4808803dBCF439E76Fde076d56625b8E', assetType: 2 }, // block 51,998,433, market 1: the perp
    { asset: '0x37c976bb5d4887a714ef19AF6B83e34fe2f37c98', assetType: 3 }, // block 52,113,004, market 1
  ],
};

const ASSET_WHITELISTED_EVENT = {
  type: 'event',
  name: 'AssetWhitelisted',
  inputs: [
    { name: 'asset', type: 'address', indexed: false },
    { name: 'marketId', type: 'uint256', indexed: false },
    { name: 'assetType', type: 'uint8', indexed: false },
  ],
} as const;

const GET_MARGIN_ABI = [
  {
    type: 'function',
    name: 'getMargin',
    stateMutability: 'view',
    inputs: [
      { name: 'accountId', type: 'uint256' },
      { name: 'isInitial', type: 'bool' },
    ],
    outputs: [{ name: 'margin', type: 'int256' }],
  },
] as const;

export type CanaryFailure = { account_id: number; error: string };

/**
 * A token balance in its native decimals, restated at the 18dp the ledgers use. Both tokens
 * here are 6dp while every ledger figure is 18dp, so comparing raw numbers would make a
 * fully-backed wrapper look 1e12 short. The scaling is the check.
 */
export function to18(amount: bigint, decimals: number): bigint {
  if (decimals > 18) throw new Error(`token has ${decimals} decimals; refusing to round down to 18`);
  return amount * 10n ** BigInt(18 - decimals);
}

function fmt(v: bigint): string {
  const neg = v < 0n;
  const a = neg ? -v : v;
  return `${neg ? '-' : ''}${a / 10n ** 18n}.${(a % 10n ** 18n).toString().padStart(18, '0').slice(0, 6)}`;
}

export type CanarySnapshot = {
  enabled: boolean;
  /** null until the first check completes, so "not yet known" is never reported as healthy. */
  ok: boolean | null;
  checked_at: string | null;
  manager: string | null;
  account_ids: number[];
  failures: CanaryFailure[];
  /**
   * Solvency, kept separate from `failures` on purpose. A margin failure means the venue cannot
   * settle and is loud on its own. A backing failure means it still can -- against collateral
   * that is not there, which is worse and reads completely differently to whoever is woken up.
   */
  invariant_failures: string[];
  /**
   * The canary's own configuration, checked against the chain: an account that does not exist,
   * sits under another manager, or holds nothing makes getMargin pass while proving nothing.
   */
  config_failures: string[];
  /**
   * What the fee subaccount holds of the module's quote asset, in 18dp, or null when the fee
   * recipient is not configured or could not be read.
   *
   * Deliberately NOT a failure. Zero accrual is the correct reading on a quiet book, and one that
   * paged would be ignored inside a day. It is here so that "fees are live" is answerable from
   * the health endpoint instead of an RPC call somebody has to remember to make -- the ownership
   * and allowance checks above say the fee path CAN work; only this says it IS working.
   */
  fee_accrued: string | null;
  consecutive_failures: number;
};

export type CanaryOptions = {
  rpcUrl: string;
  /**
   * Where the whitelist scan goes. Unset: rpcUrl, which is what production uses (SolidRPC, archive reads in 30k-block
   * chunks). It was SEND_RPC_URL (publicnode) until 2026-12-19: publicnode began refusing archive ranges, and every
   * execution task started from 2026-12-16 09:17 UTC failed its scan, so the backing and issuer checks never ran.
   */
  logsRpcUrl?: string;
  /** The first block the whitelist scan reads: the manager's deploy block. Default: the live SRM's, 51,998,433. */
  logsFromBlock?: bigint;
  /**
   * The whitelist already scanned up to `block`: the scan resumes after it, so a restart reads days of logs, not the
   * manager's whole history. Default: SRM_WHITELIST_CHECKPOINT when `manager` is the live SRM and `logsFromBlock` is
   * unset; none otherwise.
   */
  whitelistCheckpoint?: WhitelistCheckpoint;
  /** Tests: the scan's client, as `client` is for the reads. */
  logsClient?: Pick<PublicClient, 'getLogs' | 'getBlockNumber'>;
  chainId: number;
  manager: `0x${string}`;
  /**
   * Managers besides `manager` that hold accounts and wrapper positions: the MarginEngine since the 2026-10-13
   * cutover. totalPosition is per manager and the manager set is not enumerable on chain, so the set is configured:
   * wrapper backing is summed across all of them, and an account is probed through whichever of them it sits under.
   * A manager outside the set still goes RED, so a new one cannot pass silently.
   */
  otherManagers?: readonly `0x${string}`[];
  accountIds: number[];
  intervalMs: number;
  /** Slack/Discord-compatible webhook. Without it the canary logs and reaches nobody. */
  alertWebhookUrl?: string;
  /**
   * Re-alert after this many consecutive failing checks, so a single dropped webhook does not
   * mean silence for the whole outage. 0 disables repeats.
   */
  alertRepeatAfterChecks?: number;
  /**
   * Send one notice on the first check after start-up, whatever the result.
   *
   * Found by drill, not by reasoning: an outage fixed by a redeploy produces NO recovery message,
   * because recovery is a within-process transition and the fixed process starts with ok = null.
   * The operator sees HALTED and then silence, which is the ambiguity the recovery message exists
   * to remove. Since the usual repair for a halted venue IS a redeploy, that gap swallowed the
   * common case. One line per deploy is the price of never having to wonder.
   */
  announceOnStart?: boolean;
  /** Injected in tests. */
  postAlert?: (url: string, text: string) => Promise<void>;
  /**
   * healthchecks.io check URL. Pinged after every completed check -- `<url>` when ok, `<url>/fail`
   * when not -- so a canary that stops checking (a dead loop, a stopped task) pages when the
   * check's grace period runs out, and one that fails pages at once.
   */
  heartbeatUrl?: string;
  /** Injected in tests. */
  ping?: (url: string) => Promise<void>;
  /**
   * Each configured account's floor in USD (18dp), by the manager's own mark-to-market. Default
   * $10. A floor rather than zero: the emptied account 15 still held 0.0008 of cash.
   */
  minAccountValue?: bigint;
  /**
   * The value netSettledCash is expected to hold. Alerting on movement rather than on
   * non-zero: the current balance is legitimate settled cash that no available call can
   * retire, so requiring zero would page forever about something nobody can fix.
   * Undefined disables the pin.
   */
  expectedNetSettledCash?: bigint;
  /**
   * The fee path. All four required together, or the check is skipped: before the cutover the
   * fee subaccount does not exist, and inventing an id would be worse than no check.
   */
  /**
   * Wrappers permitted a standing, pinned delta between held tokens and credited position,
   * as {lowercased address: expected delta at 18dp}. A listed wrapper is healthy at exactly
   * that number and alerts if it MOVES, in either direction; anything unlisted must be 1:1.
   *
   * Pinned rather than tolerated on purpose. Widening this to "over-backed is fine" would
   * discard the property that caught tx 0xfcf33112… — 5 USDC transferred straight to the
   * wrapped-USDC contract during the 2026-09-10 cutover — within minutes of it happening.
   * That amount is unrecoverable: WrappedERC20Asset exposes only deposit and withdraw, both
   * strictly 1:1, has no rescue path, and is not behind a proxy.
   */
  wrapperDeltaExceptions?: Record<string, bigint>;
  /**
   * The DepositModule, when deposits are on: a freeze on it stops every deposit, so its issuer state is checked with
   * the wrappers'. See token-controls.ts.
   */
  depositModule?: `0x${string}`;
  feeRecipient?: {
    accountId: bigint;
    expectedOwner: `0x${string}`;
    module: `0x${string}`;
    quoteAsset: `0x${string}`;
  };
  /** Injected in tests; defaults to a viem client over rpcUrl. */
  client?: Pick<PublicClient, 'readContract' | 'getLogs' | 'getBlockNumber'>;
  log?: (level: 'info' | 'error', message: string, fields: Record<string, unknown>) => void;
};

export class SettlementCanary {
  private readonly client: Pick<PublicClient, 'readContract' | 'getLogs' | 'getBlockNumber'>;
  /** The whitelist scan's client: options.logsRpcUrl, else the read client. */
  private readonly logsClient: Pick<PublicClient, 'getLogs' | 'getBlockNumber'>;
  /** The scan's progress: a pass that fails mid-scan resumes here on the next, rather than from the deploy block. */
  private scannedTo: bigint | undefined;
  private scanned: { asset: `0x${string}`; assetType?: number }[] = [];
  /** Discovered once: the whitelist does not change between checks, and a log scan every 60s would. */
  private wrappers: `0x${string}`[] | undefined;
  private perps: `0x${string}`[] | undefined;
  private readonly log: NonNullable<CanaryOptions['log']>;
  private readonly postAlert: NonNullable<CanaryOptions['postAlert']>;
  private readonly ping: NonNullable<CanaryOptions['ping']>;
  private timer: NodeJS.Timeout | undefined;
  /** Set by checkFeeRecipient on each pass; null whenever the read did not happen or failed. */
  private feeAccrued: string | null = null;
  private snapshotValue: CanarySnapshot;

  constructor(private readonly options: CanaryOptions) {
    this.client =
      options.client ??
      createPublicClient({
        chain: defineChain({
          id: options.chainId,
          name: `chain-${options.chainId}`,
          nativeCurrency: { name: 'Native', symbol: 'ETH', decimals: 18 },
          rpcUrls: { default: { http: [options.rpcUrl] } },
        }),
        transport: http(options.rpcUrl),
      });
    this.logsClient =
      options.logsClient ??
      (options.logsRpcUrl && options.logsRpcUrl !== options.rpcUrl
        ? createPublicClient({
            chain: defineChain({
              id: options.chainId,
              name: `chain-${options.chainId}`,
              nativeCurrency: { name: 'Native', symbol: 'ETH', decimals: 18 },
              rpcUrls: { default: { http: [options.logsRpcUrl] } },
            }),
            transport: http(options.logsRpcUrl),
          })
        : this.client);
    const checkpoint =
      options.whitelistCheckpoint ??
      (options.logsFromBlock === undefined && options.manager.toLowerCase() === SRM_WHITELIST_CHECKPOINT.manager.toLowerCase()
        ? SRM_WHITELIST_CHECKPOINT
        : undefined);
    if (checkpoint) {
      this.scannedTo = checkpoint.block;
      this.scanned = checkpoint.entries.map((e) => ({ asset: e.asset, assetType: e.assetType }));
    }
    this.log = options.log ?? (() => {});
    this.postAlert = options.postAlert ?? defaultPostAlert;
    this.ping = options.ping ?? defaultPing;
    this.snapshotValue = {
      enabled: true,
      ok: null,
      checked_at: null,
      manager: options.manager,
      account_ids: options.accountIds,
      failures: [],
      invariant_failures: [],
      config_failures: [],
      fee_accrued: null,
      consecutive_failures: 0,
    };
  }

  snapshot(): CanarySnapshot {
    return this.snapshotValue;
  }

  /** Runs one check immediately, then every intervalMs. Unref'd so it never holds the process open. */
  start(): void {
    void this.check();
    this.timer = setInterval(() => void this.check(), this.options.intervalMs);
    this.timer.unref?.();
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
    this.timer = undefined;
  }

  async check(): Promise<CanarySnapshot> {
    const failures: CanaryFailure[] = [];

    const owners = await this.accountManagers();
    for (const accountId of this.options.accountIds) {
      try {
        await this.client.readContract({
          address: owners.get(accountId) ?? this.options.manager,
          abi: GET_MARGIN_ABI,
          functionName: 'getMargin',
          args: [BigInt(accountId), true],
        });
      } catch (error) {
        failures.push({ account_id: accountId, error: describe(error) });
      }
    }

    const config_failures = await this.checkAccounts(owners);
    const invariant_failures = await this.checkInvariants();
    const ok = failures.length === 0 && invariant_failures.length === 0 && config_failures.length === 0;
    const wasOk = this.snapshotValue.ok;
    this.snapshotValue = {
      enabled: true,
      ok,
      checked_at: new Date().toISOString(),
      manager: this.options.manager,
      account_ids: this.options.accountIds,
      failures,
      invariant_failures,
      config_failures,
      fee_accrued: this.feeAccrued,
      // Counts checks, not accounts: one bad account for ten checks reads as ten, which is
      // what an alert threshold should be counting.
      consecutive_failures: ok ? 0 : this.snapshotValue.consecutive_failures + 1,
    };

    // One line per check, at a level a log filter can alarm on without parsing prose.
    this.log(ok ? 'info' : 'error', 'settlement_canary', {
      ok,
      manager: this.options.manager,
      failures,
      invariant_failures,
      config_failures,
      fee_accrued: this.feeAccrued,
      consecutive_failures: this.snapshotValue.consecutive_failures,
    });

    await this.maybeAlert(ok, wasOk);
    await this.heartbeat(ok);
    return this.snapshotValue;
  }

  /** Never throws: a heartbeat service that is down must not stop the canary checking. */
  private async heartbeat(ok: boolean): Promise<void> {
    const url = this.options.heartbeatUrl;
    if (!url) return;
    try {
      await this.ping(ok ? url : `${url.replace(/\/$/, '')}/fail`);
    } catch (error) {
      this.log('error', 'settlement_canary_heartbeat_failed', { error: describe(error) });
    }
  }

  /**
   * getMargin succeeds on an account that was never opened and on one that holds nothing -- the
   * manager reads no feed for either -- so a green margin check proves nothing about them. That
   * is how the canaries watched an emptied account 15 for five days after the 2026-10-04 cutover.
   * Every configured account must exist, sit under the configured manager, and be worth at least
   * minAccountValue by the manager's own mark-to-market -- a floor, not zero, because the emptied
   * account 15 still held 0.0008 of cash and would have passed a non-zero test.
   */
  /** The configured managers: `manager` first, then `otherManagers`. */
  private managers(): `0x${string}`[] {
    return [this.options.manager, ...(this.options.otherManagers ?? [])];
  }

  /**
   * Each configured account's manager on chain, or null when the read failed (checkAccounts reports that). Read
   * once per check: the probe goes to the account's own manager, since getMargin on any other prices nothing.
   */
  private async accountManagers(): Promise<Map<number, `0x${string}` | null>> {
    const out = new Map<number, `0x${string}` | null>();
    const read = <T>(address: `0x${string}`, functionName: string, args: readonly unknown[] = []) =>
      (this.client.readContract as (a: unknown) => Promise<unknown>)({ address, abi: INVARIANT_ABI, functionName, args }) as Promise<T>;
    let subAccounts: `0x${string}` | null = null;
    try {
      subAccounts = await read<`0x${string}`>(this.options.manager, 'subAccounts');
    } catch {
      // checkAccounts reports the failure to read; the probe falls back to the configured manager
    }
    for (const accountId of this.options.accountIds) {
      try {
        out.set(accountId, subAccounts ? await read<`0x${string}`>(subAccounts, 'manager', [BigInt(accountId)]) : null);
      } catch {
        out.set(accountId, null);
      }
    }
    return out;
  }

  private async checkAccounts(owners: Map<number, `0x${string}` | null>): Promise<string[]> {
    const out: string[] = [];
    const read = <T>(address: `0x${string}`, functionName: string, args: readonly unknown[] = []) =>
      (this.client.readContract as (a: unknown) => Promise<unknown>)({ address, abi: INVARIANT_ABI, functionName, args }) as Promise<T>;
    try {
      for (const accountId of this.options.accountIds) {
        const manager = owners.get(accountId);
        if (manager == null) {
          out.push(`subaccount ${accountId}'s manager could not be read`);
          continue;
        }
        if (BigInt(manager) === 0n) {
          out.push(`subaccount ${accountId} does not exist -- getMargin on it passes while proving nothing`);
          continue;
        }
        const watched = this.managers().find((m) => m.toLowerCase() === manager.toLowerCase());
        if (!watched) {
          out.push(`subaccount ${accountId} is under manager ${manager}, not ${this.managers().join(' or ')} -- the canary is not watching it`);
          continue;
        }
        const floor = this.options.minAccountValue ?? 10n * 10n ** 18n;
        const [, value] = await read<readonly [bigint, bigint]>(watched, 'getMarginAndMarkToMarket', [BigInt(accountId), true, 0n]);
        if (value < floor) {
          out.push(
            `subaccount ${accountId} is worth $${fmt(value)}, under the $${fmt(floor)} floor -- too little held for getMargin on it to prove anything`,
          );
        }
      }
    } catch (error) {
      out.push(`account configuration check failed to run: ${describe(error)}`);
    }
    return out;
  }

  /**
   * Solvency invariants. Read-only, and independent of whether anything can be priced:
   *
   *   1. Every unit of cash is backed by a real token in the CashAsset, every borrower of cash is
   *      above maintenance margin (see checkBorrowers), and nothing is manager-printed. netSettledCash is CashAsset's own name for the credited-not-
   *      deposited component of totalSupply, so a non-zero value is exactly that.
   *   2. A WrappedERC20Asset mints on deposit and burns on withdraw, so its real token balance
   *      must equal the position it has credited. Any divergence means tokens entered or left
   *      without going through deposit()/withdraw().
   *
   * Wrappers are discovered from AssetWhitelisted rather than configured, so a new market is
   * covered without a redeploy. totalPosition is per-manager and the manager set is not
   * enumerable on chain, so this sums the configured managers (`manager` and `otherManagers`):
   * a manager outside them holding a position makes the check go RED rather than silently pass.
   */
  /** Wrappers and perps under the manager, from its AssetWhitelisted logs. Once: the whitelist does not churn. */
  private async discoverWhitelist(): Promise<void> {
    if (this.wrappers && this.perps) return;
    const head = await this.logsClient.getBlockNumber();
    let start = this.scannedTo === undefined ? (this.options.logsFromBlock ?? DEFAULT_LOGS_FROM_BLOCK) : this.scannedTo + 1n;
    while (start <= head) {
      const end = start + LOGS_CHUNK - 1n < head ? start + LOGS_CHUNK - 1n : head;
      const logs = await this.logsClient.getLogs({
        address: this.options.manager,
        event: ASSET_WHITELISTED_EVENT,
        fromBlock: start,
        toBlock: end,
      });
      this.scanned.push(...logs.map((l) => (l as { args: { asset: `0x${string}`; assetType?: number } }).args));
      this.scannedTo = end;
      start = end + 1n;
    }
    const entries = this.scanned;
    this.wrappers = [...new Set(entries.map((a) => a.asset))];
    this.perps = [...new Set(entries.filter((a) => Number(a.assetType) === ASSET_TYPE_PERPETUAL).map((a) => a.asset))];
  }

  private async checkInvariants(): Promise<string[]> {
    const out: string[] = [];
    // viem infers functionName/args from the ABI literal; this call site is deliberately generic
    // over eight zero- and one-argument view functions, so the cast is at the boundary only.
    const read = <T>(address: `0x${string}`, functionName: string, args: readonly unknown[] = []) =>
      (this.client.readContract as (a: unknown) => Promise<unknown>)({
        address,
        abi: INVARIANT_ABI,
        functionName,
        args,
      }) as Promise<T>;

    try {
      const cash = await read<`0x${string}`>(this.options.manager, 'cashAsset');
      const token = await read<`0x${string}`>(cash, 'wrappedAsset');
      const decimals = await read<number>(token, 'decimals');
      const held = to18(await read<bigint>(token, 'balanceOf', [cash]), decimals);
      const supply = await read<bigint>(cash, 'totalSupply');
      const borrow = await read<bigint>(cash, 'totalBorrow');
      const settled = await read<bigint>(cash, 'netSettledCash');
      const smFees = await read<bigint>(cash, 'accruedSmFees');

      // Backing as CashAsset itself defines it. netSettledCash is SUBTRACTED here, the same way
      // _getTotalCash does it: manager-settled cash is recorded there so the contract does not
      // treat it as cash requiring backing. Comparing `held` against raw totalSupply instead
      // would be permanently red on a venue that has ever settled asymmetrically, and would be
      // red for a reason no operator can act on.
      const totalCash = supply + smFees - borrow - settled;
      if (held < totalCash) {
        out.push(
          `cash ${cash} UNDER-BACKED: holds ${fmt(held)} against ${fmt(totalCash)} of backed cash ` +
            `(short ${fmt(totalCash - held)})`,
        );
      }
      if (borrow !== 0n) out.push(...(await checkBorrowers(read, this.options.manager, cash, borrow)));

      // netSettledCash is pinned rather than required to be zero. It is non-zero today and
      // cannot be retired by donateBalance -- that burns against totalCash, which already
      // excludes it, so a max donate burns exactly 0 (verified on a Base fork). What matters
      // operationally is that it does not MOVE without someone knowing: a change means a manager
      // printed or burned settled cash.
      // The pin is now the baseline of a zero-sum check rather than a value that must not move: perp trading
      // moves netSettledCash by design. See checkSettledCash.
      const expected = this.options.expectedNetSettledCash;
      if (expected !== undefined) {
        const blockNumber = await this.client.getBlockNumber();
        const readAt = <T>(address: `0x${string}`, functionName: string, args: readonly unknown[] = []) =>
          (this.client.readContract as (a: unknown) => Promise<unknown>)({ address, abi: INVARIANT_ABI, functionName, args, blockNumber }) as Promise<T>;
        await this.discoverWhitelist();
        out.push(...(await checkSettledCash(readAt, this.options.manager, cash, this.perps!, expected)));
      }
    } catch (error) {
      out.push(`cash backing check failed to run: ${describe(error)}`);
    }

    try {
      await this.discoverWhitelist();
      for (const asset of this.wrappers!) {
        let token: `0x${string}`;
        let decimals: number;
        try {
          token = await read<`0x${string}`>(asset, 'wrappedAsset');
          decimals = await read<number>(token, 'decimals');
        } catch {
          continue; // not a wrapper; nothing to compare
        }
        const held = to18(await read<bigint>(token, 'balanceOf', [asset]), decimals);
        let credited = 0n;
        for (const manager of this.managers()) credited += await read<bigint>(asset, 'totalPosition', [manager]);
        const delta = held - credited;
        const expected = this.options.wrapperDeltaExceptions?.[asset.toLowerCase()] ?? 0n;

        if (delta !== expected) {
          const note =
            expected === 0n
              ? ' — tokens moved without deposit()/withdraw()'
              : ` — this wrapper is pinned at ${fmt(expected)}; the delta MOVED by ${fmt(delta - expected)}`;
          out.push(
            `wrapper ${asset} BACKING MISMATCH: holds ${fmt(held)} of ${token} but has credited ` +
              `${fmt(credited)} across ${this.managers().length} manager(s) (delta ${fmt(delta)})${note}`,
          );
        }
      }
    } catch (error) {
      out.push(`wrapper backing check failed to run: ${describe(error)}`);
    }

    // Issuer controls on every custody contract: the cash (USDC) and each wrapper. Separate from the backing loop so
    // the cash, which the whitelist logs need not list as a wrapper, is never missed. See token-controls.ts.
    try {
      await this.discoverWhitelist();
      const cash = await read<`0x${string}`>(this.options.manager, 'cashAsset');
      const custody = [...new Map([cash, ...this.wrappers!].map((a) => [a.toLowerCase(), a] as const)).values()];
      for (const asset of custody) {
        let token: `0x${string}`;
        try {
          token = await read<`0x${string}`>(asset, 'wrappedAsset');
        } catch {
          continue; // holds no token of its own
        }
        const parties = [{ address: asset, role: 'custody contract' }];
        if (this.options.depositModule) parties.push({ address: this.options.depositModule, role: 'deposit module' });
        out.push(...(await tokenControlFailures(read, token, parties)));
      }
    } catch (error) {
      out.push(`issuer controls check failed to run: ${describe(error)}`);
    }

    out.push(...(await this.checkFeeRecipient(read)));
    return out;
  }

  /**
   * The fee path fails silently and only under load, in two ways a balance cannot show:
   *
   *   - The fee subaccount changes owner. setAssetAllowances keys the grant by ownerOf(accountId),
   *     so a transfer voids it and every fee-bearing fill starts reverting.
   *   - The allowance is spent down or revoked. _spendAbsAllowance decrements on every fill with no
   *     max-value exemption, so a grant that is not type(uint).max is a scheduled outage.
   *
   * Note the fee account must NOT be in Matching custody: ownerOf would be the Matching contract,
   * the grant would be keyed to it, and the vault could not grant one at all.
   */
  private async checkFeeRecipient(read: <T>(a: `0x${string}`, f: string, args?: readonly unknown[]) => Promise<T>): Promise<string[]> {
    const fee = this.options.feeRecipient;
    this.feeAccrued = null;
    if (!fee) return [];
    const out: string[] = [];

    try {
      const subAccounts = await read<`0x${string}`>(this.options.manager, 'subAccounts');
      const owner = await read<`0x${string}`>(subAccounts, 'ownerOf', [fee.accountId]);

      if (owner.toLowerCase() !== fee.expectedOwner.toLowerCase()) {
        out.push(
          `fee subaccount ${fee.accountId} OWNER CHANGED: ${owner}, expected ${fee.expectedOwner} — ` +
            'the allowance is keyed by owner, so the grant is void and every fee-bearing fill reverts',
        );
        return out;
      }

      // A CashAsset credit needs no allowance -- handleAdjustment returns needAllowance only for a
      // negative amount (risk-core CashAsset.sol) -- so on a cash-quoted module a zero grant is the
      // correct state and fees land without one. WrappedERC20Asset needs it on every credit, which
      // is what the checks below exist for.
      const cash = await read<`0x${string}`>(this.options.manager, 'cashAsset');
      const allowance =
        cash.toLowerCase() === fee.quoteAsset.toLowerCase()
          ? null
          : await read<bigint>(subAccounts, 'positiveAssetAllowance', [fee.accountId, owner, fee.quoteAsset, fee.module]);
      if (allowance === 0n) {
        out.push(
          `fee subaccount ${fee.accountId} has NO positive ${fee.quoteAsset} allowance for module ` +
            `${fee.module} — every fee-bearing fill reverts NotEnoughSubIdOrAssetAllowances`,
        );
      } else if (allowance !== null && allowance < 1n << 255n) {
        out.push(
          `fee subaccount ${fee.accountId} allowance is finite (${allowance}) and decrements on every ` +
            'fill — it will run out; re-grant type(uint).max',
        );
      }

      // Reported, never alerted on: see fee_accrued on CanarySnapshot. subId 0 is the only sub-id
      // either quote asset uses, and the same one the module credits the fee to.
      const accrued = await read<bigint>(subAccounts, 'getBalance', [fee.accountId, fee.quoteAsset, 0n]);
      this.feeAccrued = accrued.toString();
    } catch (error) {
      out.push(`fee recipient check failed to run: ${describe(error)}`);
    }
    return out;
  }

  /**
   * Edge-triggered, not level-triggered: one message when it breaks, one when it recovers, and a
   * repeat every alertRepeatAfterChecks while it stays broken. A message every interval would be
   * ignored within the hour, which is the same as not sending one.
   *
   * Never throws. A webhook that is down must not stop the canary checking; the log line is still
   * emitted either way.
   */
  private async maybeAlert(ok: boolean, wasOk: boolean | null): Promise<void> {
    const url = this.options.alertWebhookUrl;
    if (!url) return;

    const repeatAfter = this.options.alertRepeatAfterChecks ?? 30;
    const failures = this.snapshotValue.consecutive_failures;

    // wasOk === null is the first check of the process. A failure there is still worth sending:
    // starting up broken is exactly the case where nobody is watching yet.
    const brokeNow = !ok && (wasOk === true || wasOk === null);
    const stillBroken = !ok && repeatAfter > 0 && failures > 1 && failures % repeatAfter === 0;
    const recovered = ok && wasOk === false;
    // A healthy first check. Only worth sending because the alternative is silence after a
    // redeploy-shaped recovery -- see announceOnStart.
    const announced = ok && wasOk === null && (this.options.announceOnStart ?? true);
    if (!brokeNow && !stillBroken && !recovered && !announced) return;

    const detail = this.snapshotValue.failures
      .map((f) => `  - subaccount ${f.account_id}: ${f.error}`)
      .join('\n');
    const invariantDetail = this.snapshotValue.invariant_failures.map((f) => `  - ${f}`).join('\n');
    const configDetail = this.snapshotValue.config_failures.map((f) => `  - ${f}`).join('\n');
    // Two different emergencies. A halt stops trading and is loud on its own; a backing failure
    // lets trading continue against collateral that is not there.
    const halted = this.snapshotValue.failures.length > 0;
    const misconfigured = !halted && this.snapshotValue.invariant_failures.length === 0;

    const text = announced
      ? `NUMO SETTLEMENT CANARY STARTED\ngetMargin succeeds on ${this.options.manager}. Watching subaccount(s) ${this.options.accountIds.join(', ')}.`
      : recovered
      ? `NUMO SETTLEMENT CANARY RECOVERED\ngetMargin succeeds again on ${this.options.manager}.`
      : [
          halted ? 'NUMO SETTLEMENT HALTED' : misconfigured ? 'NUMO SETTLEMENT CANARY MISCONFIGURED' : 'NUMO COLLATERAL BACKING FAILURE',
          halted
            ? 'The risk manager cannot price a live subaccount, so on-chain settlement is failing.\nOrders will keep matching off-chain and every fill will revert, silently.'
            : misconfigured
            ? 'The canary is not watching what it should, so its green would mean nothing.'
            : 'The venue can still price and settle — and that is the problem. Ledger balances are\nnot matched by the tokens behind them, so fills continue against collateral that is\nnot there.',
          '',
          `manager: ${this.options.manager}`,
          `consecutive failing checks: ${failures}`,
          [detail, invariantDetail, configDetail].filter(Boolean).join('\n'),
        ].join('\n');

    try {
      await this.postAlert(url, text);
      this.log('info', 'settlement_canary_alert_sent', { recovered, announced, consecutive_failures: failures });
    } catch (error) {
      this.log('error', 'settlement_canary_alert_failed', { error: describe(error) });
    }
  }
}

async function defaultPostAlert(url: string, text: string): Promise<void> {
  const response = await fetch(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    // Both keys on purpose: Slack reads `text`, Discord reads `content`. The ops-box alert
    // scripts post the same shape, so one webhook serves both senders.
    body: JSON.stringify({ text, content: text }),
    signal: AbortSignal.timeout(10_000),
  });
  if (!response.ok) throw new Error(`webhook returned ${response.status}`);
}

async function defaultPing(url: string): Promise<void> {
  const response = await fetch(url, { signal: AbortSignal.timeout(10_000) });
  if (!response.ok) throw new Error(`heartbeat returned ${response.status}`);
}

export const DISABLED_CANARY: CanarySnapshot = {
  enabled: false,
  ok: null,
  checked_at: null,
  manager: null,
  account_ids: [],
  failures: [],
  invariant_failures: [],
  config_failures: [],
  fee_accrued: null,
  consecutive_failures: 0,
};

/**
 * viem wraps a revert in several layers of prose. Keep the useful parts and drop the rest:
 * a health payload that embeds a multi-line stack is one nobody reads.
 */
function describe(error: unknown): string {
  if (!(error instanceof Error)) return String(error);
  const selector = /0x[0-9a-fA-F]{8}\b/.exec(error.message)?.[0];
  const named = /reverted with (?:the following reason|custom error):\s*\n?(.+)/.exec(error.message)?.[1];
  const first = error.message.split('\n')[0]!.trim();
  return [named?.trim() ?? first, selector && !(named ?? first).includes(selector) ? `(${selector})` : '']
    .filter(Boolean)
    .join(' ')
    .slice(0, 300);
}

/**
 * The canary's options from the loaded config, or undefined when no canary is configured. index.ts builds the canary
 * with this, so a setting that config.ts parses but nothing passes on is caught by a test rather than in production.
 */
export function settlementCanaryOptions(config: AppConfig, log?: CanaryOptions['log']): CanaryOptions | undefined {
  const canary = config.settlementCanary;
  if (!canary) return undefined;
  return {
    rpcUrl: config.rpcUrl,
    chainId: config.chainId,
    manager: canary.manager,
    otherManagers: canary.otherManagers,
    accountIds: canary.accountIds,
    intervalMs: canary.intervalMs,
    alertWebhookUrl: canary.alertWebhookUrl,
    alertRepeatAfterChecks: canary.alertRepeatAfterChecks,
    heartbeatUrl: canary.heartbeatUrl,
    minAccountValue: canary.minAccountValue,
    expectedNetSettledCash: canary.expectedNetSettledCash,
    wrapperDeltaExceptions: canary.wrapperDeltaExceptions,
    feeRecipient: canary.feeRecipient,
    depositModule: config.deposit?.moduleAddress,
    log,
  };
}
