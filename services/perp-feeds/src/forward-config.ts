import 'dotenv/config';

import { z } from 'zod';
import { getAddress } from 'viem';

const address = z.string().regex(/^0x[0-9a-fA-F]{40}$/).transform((value) => getAddress(value));
const privateKey = z.string().regex(/^0x[0-9a-fA-F]{64}$/);
const uint = z.string().regex(/^[0-9]+$/).transform((value) => BigInt(value));
const int = z.string().regex(/^-?[0-9]+$/).transform((value) => BigInt(value));
const bool = z.union([z.literal('true'), z.literal('false')]).transform((value) => value === 'true');

const BASE_MAINNET = 8453;

/**
 * The forward publisher for a dated future (forward-main.ts), one process per series. FUTURE_VERSION
 * says which contract: v1 (FutureAssetV1, USDC-cNGN-30NOV26, inverse) or v2 (FutureAsset, linear, any
 * base quoted in USDC: cNGN-30NOV26, and EURC-30NOV26 once deployed). A v2 series is config only:
 * its feed, future, index, carry and BASE_SYMBOL; its contract size is read from the chain. Its own process, signer and
 * relayer: the forward key must not be the index key (the index band is what bounds a bad forward),
 * and a relayer shared with perp-feeds would race it for nonces across processes.
 *
 * Secrets: RPC_URL and RELAYER_KEY (SSM /numo/feeds/rpc_url and /numo/feeds/forward_relayer_key,
 * via run-with-ssm-forward.sh). The signer is a KMS key (FORWARD_SIGNER_KMS_KEY_ID, not a secret);
 * a raw FORWARD_SIGNER_KEY is accepted only off mainnet, for anvil and Sepolia rehearsals.
 */
const envSchema = z
  .object({
    RPC_URL: z.string().url(),
    CHAIN_ID: z.coerce.number().int().positive().default(BASE_MAINNET),
    RELAYER_KEY: privateKey,
    FORWARD_SIGNER_KMS_KEY_ID: z.string().min(1).optional(),
    FORWARD_SIGNER_KEY: privateKey.optional(),
    ALERT_WEBHOOK_URL: z.string().url().optional().or(z.literal('')),
    DRY_RUN: bool.default('false'),

    /**
     * v1: FutureAssetV1 (src/legacy/v1). v2: FutureAssetV2 (src/legacy/v2), linear, VM in USDC cash. v3: FutureAsset
     * (src/assets), linear, its index a Data Streams adapter kept fresh by this process (streams-poster.ts) and its
     * fixing settled through recovery windows (fixing-v3.ts).
     */
    FUTURE_VERSION: z.enum(['v1', 'v2', 'v3']).default('v1'),
    /**
     * v3 only. Where the series' index comes from. streams: a StreamsIndexAdapter this process keeps fresh by posting
     * Data Streams reports (EURC). chainlink: a ChainlinkSpotFeed over a push aggregator that updates itself (MXN / USD
     * for MXNB), so nothing is posted and no Data Streams credentials are needed. signed: a NumoSpotFeed that the
     * perp-feeds index publisher signs and posts (cNGN); this process only reads it. A stale index still alerts, as
     * forward-no-index and fixing-sample-failed. Checked against the chain at startup (checkIndexSource).
     */
    INDEX_SOURCE: z.enum(['streams', 'chainlink', 'signed']).default('streams'),
    /**
     * v3 only. Data Streams credentials (SSM /numo/data-streams/username and /hmac_secret, via the unit's wrapper),
     * the API host, and how old either stored report may get before this process posts newer ones.
     */
    DATA_STREAMS_USERNAME: z.string().min(1).optional(),
    DATA_STREAMS_SECRET: z.string().min(1).optional(),
    DATA_STREAMS_HOST: z.string().url().default('https://api.dataengine.chain.link'),
    STREAMS_REFRESH_S: z.coerce.number().int().positive().default(20),
    /**
     * TESTNET ONLY, in place of the credentials: sign reports ourselves for the Sepolia rehearsal's
     * StandInStreamsVerifier (streams-poster.ts standInReportSource), at fixed prices (18dp). Refused on Base mainnet.
     */
    DATA_STREAMS_STANDIN_KEY: privateKey.optional(),
    STANDIN_BASE_USD: uint.optional(),
    STANDIN_QUOTE_USD: uint.optional(),
    /** The base the future is on, for log lines and alerts only: two series can share an expiry, so a sub id alone does not name one. */
    BASE_SYMBOL: z.string().min(1).default('cNGN'),

    // From risk-core/deployments/8453/MARGIN_ENGINE.json (v1) or MARGIN_ENGINE_V2.json (v2), and core.json.
    DATA_SUBMITTER: address,
    INDEX_FEED: address,
    FORWARD_FEED: address,
    FUTURE_ASSET: address,
    FUTURE_SUB_ID: uint,
    /**
     * The future's MarginEngine. The pool's deficit is read through it (its pool account, cash, the
     * market's cNGN escrow and spot feed), so nothing else about the pool is configured.
     */
    FUTURE_MANAGER: address,
    /**
     * Annual carry of the base's rate over USD's, 18dp. The forward without a book is index * (1 + CARRY * tau)
     * on v1, index / (1 + CARRY * tau) on v2. Signed: EUR's is negative (a forward premium); v1 refuses that.
     */
    CARRY: int,
    MARKETS_SERVICE_URL: z.string().url().default('https://api.numofx.com'),

    /** How often to check. A mark is only pushed once FutureAsset.minMarkInterval has passed. */
    FORWARD_TICK_MS: z.coerce.number().int().positive().default(60_000),
    /**
     * Notional (USDC) each side of the futures book must fill before the book sets the mark: each
     * side's price is its depth-weighted average over this. Below it, the mark is the carry forward.
     * A v1 contract's notional is its USDC size; a v2 contract's is contractSize of the base at the price.
     */
    FORWARD_MIN_BOOK_DEPTH_USDC: z.coerce.number().positive().default(2_000),
    /** Farthest the mark may sit from the carry forward, however the book reads. */
    FORWARD_MAX_BASIS_BPS: z.coerce.number().int().positive().max(2_000).default(300),
    /** Share of the contract's band and move limit left unused, so a mark is never at the edge. */
    FORWARD_SAFETY_BPS: z.coerce.number().int().nonnegative().max(5_000).default(50),
    /**
     * Alert when the contract's last mark is older than this, and trading is still open. Must exceed
     * the contract's minMarkInterval plus a tick, or every on-time mark alerts (checked at startup).
     */
    FORWARD_MARK_LATE_MS: z.coerce.number().int().positive().default(2 * 60 * 60_000),

    /**
     * Expiry (expiry-keeper.ts): an index sample this often in the fixing window. Must sit well
     * inside the contract's maxSampleGap (15 min), so one failed sample does not break the fixing.
     */
    FIXING_SAMPLE_INTERVAL_MS: z.coerce.number().int().positive().default(300_000),
    /** Close-outs per tick after settlement. */
    CLOSE_OUT_BATCH: z.coerce.number().int().positive().default(20),
    /**
     * Losers settled per tick while the VM pool's net is below zero (expiry-keeper.ts
     * coverPoolDeficit). Bounds how long one tick runs, and the relayer's gas if the net is misread.
     */
    SETTLE_PER_TICK: z.coerce.number().int().positive().default(10),

    TIMESTAMP_SAFETY_SEC: z.coerce.number().int().nonnegative().default(15),
    DEADLINE_SEC: z.coerce.number().int().positive().default(60),
  })
  .superRefine((env, ctx) => {
    const kms = env.FORWARD_SIGNER_KMS_KEY_ID !== undefined;
    const raw = env.FORWARD_SIGNER_KEY !== undefined;
    if (kms === raw) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'set exactly one of FORWARD_SIGNER_KMS_KEY_ID and FORWARD_SIGNER_KEY' });
    }
    if (env.FUTURE_VERSION === 'v1' && env.CARRY < 0n) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'CARRY must not be negative on v1' });
    }
    const standIn = env.DATA_STREAMS_STANDIN_KEY !== undefined;
    if (standIn && env.CHAIN_ID === BASE_MAINNET) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'DATA_STREAMS_STANDIN_KEY is for testnet rehearsals only, never Base mainnet' });
    }
    if (standIn && (env.STANDIN_BASE_USD === undefined || env.STANDIN_QUOTE_USD === undefined)) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'DATA_STREAMS_STANDIN_KEY needs STANDIN_BASE_USD and STANDIN_QUOTE_USD' });
    }
    if (env.INDEX_SOURCE !== 'streams' && env.FUTURE_VERSION !== 'v3') {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: `INDEX_SOURCE=${env.INDEX_SOURCE} is for a v3 future only` });
    }
    if (env.INDEX_SOURCE !== 'streams' && standIn) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: `DATA_STREAMS_STANDIN_KEY posts reports: not with INDEX_SOURCE=${env.INDEX_SOURCE}` });
    }
    if (
      env.FUTURE_VERSION === 'v3' && env.INDEX_SOURCE === 'streams' && !standIn
      && (!env.DATA_STREAMS_USERNAME || !env.DATA_STREAMS_SECRET)
    ) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'v3 needs DATA_STREAMS_USERNAME and DATA_STREAMS_SECRET' });
    }
    if (raw && env.CHAIN_ID === BASE_MAINNET) {
      ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'on Base mainnet the forward signer must be a KMS key, not FORWARD_SIGNER_KEY' });
    }
  });

export type ForwardConfig = z.infer<typeof envSchema>;

export function loadForwardConfig(env: NodeJS.ProcessEnv = process.env): ForwardConfig {
  return envSchema.parse(env);
}
