# perp-feeds

Price publishers for `USDCcNGN-PERP` (`dist/main.js`: one process, one feed signer, one relayer),
and, as separate processes, the forward publisher for the cNGN future (`dist/forward-main.js`,
[below](#forward-publisher-cngn-future)) and the vol publisher for cNGN options (`dist/vol-main.js`,
[below](#vol-publisher-cngn-options)). The perp publishers:

- **Index.** Every minute, three fiat USDT/NGN providers from
  [`cngn-rate-picker`](https://github.com/wrappedcbdc/cngn-rate-picker) (Quidax `usdtngn`, Textile,
  Bybit P2P) are queried. A sample is the **median**, and is
  refused if any source sits more than 150 bps from the median. With one source down, the sample is
  taken from the other two if they sit within 50 bps of each other (`INDEX_FALLBACK_MAX_SPREAD_BPS`),
  and alerts `index-sample-fallback`; with fewer, or further apart, it is refused (since 2026-11-01:
  Textile's 502s left the 3-of-3 rule refusing for up to 32 minutes, past the feed's 20-minute
  heartbeat, which halts the engine; `INDEX_FALLBACK_MIN_SOURCES=3` turns the fallback off). Every
  minute the 5-minute **time-weighted average** of accepted samples is inverted to USDC per cNGN,
  refused if it would move the on-chain index more than 150 bps, then signed and pushed (15 min /
  5 min / 300 bps until 2026-10-03; tightened by the leverage study so a step is in the index within
  5 minutes and the keeper sees several publishes between maintenance margin and zero equity).
  Every spot sample is also reported to markets-service (`INDEX_STATUS_PUSH_URL`,
  `INDEX_STATUS_TOKEN` from SSM `/numo/feeds/index_status_token`), whose index-lag gate refuses new
  perp orders while spot sits more than 100 bps from the on-chain index, or while no fresh sample
  has arrived.
- **Mark and impacts.** Every minute, the perp book from markets-service gives the mark (book mid)
  and impact prices (average fill for $1,000 each side), each clamped to the index ± 200 bps. A side
  without that depth reads as the index, so a thin book creates no funding premium. Published on a
  10 bps move or before 7 minutes have passed, whichever comes first.

**What the index measures: fiat NGN, at cNGN's redemption parity.** cNGN is held at 1 NGN by
redemption, not by trading, so each source's fiat NGN per USDT is used as cNGN per USDT unconverted
(`src/index-sources.ts`). There are exactly 3 sources and no spare; the two-source fallback above
is what covers one of them going down.

**The peg tripwire** (`src/peg.ts`) is not a source: a 15-min TWAP of Quidax `cngnngn` book mids.
Past 100 bps from parity it refuses every sample and the status file (`INDEX_STATUS_FILE`) records
`pegGuardTripped` for the pager. With no peg sample in 15 minutes it is blind: the index carries on
at parity and a `peg-blind` alert fires. USDT is taken as USDC. The full section is in
`contracts/risk-core/docs/cngn-perp-go-live.md`.

The picker's own multi-source mode is not used: with `threshold > 1` it averages the first N
successes weighted by fetch-time gaps and never compares them, which is neither a median nor a
disagreement check. `src/index-aggregation.ts` says more.

## Failing closed

A publisher that refuses leaves the feed to go stale. A stale index makes `getSpot` revert, which
halts the perp's trading **and its liquidations** until a fresh value lands (heartbeat 20 minutes).
That is the design: an index nobody is sure of liquidates solvent traders; no index stops the market.
Every refusal alerts through `ALERT_WEBHOOK_URL`.

A real devaluation will trip the 150 bps jump guard too. Reopening is the index-step procedure in
`contracts/risk-core/docs/cngn-perp-go-live.md`: `--accept-index-step --level=… --approved-by=…
--reason=…` publishes the sources' TWAP once. It refuses without a live keeper, or if the sources
disagree with the confirmed level, and it writes an audit record. There is no env override.

`--probe-sources` asks each provider once and reports which answered. It signs nothing. Run it on
the publisher's host before launch: the index needs 3.

A refresh is a recompute, never a re-sign. When a feed is republished because it is getting old,
the mark and impacts are rebuilt from the current index and book and clamped again, and the index
is a fresh TWAP through the jump guard. The index also refuses when its newest accepted sample is
older than `INDEX_MAX_SAMPLE_AGE_MS` (3 minutes): a window still "full" of older samples after the
sources stopped agreeing is not republished. `src/publishers.test.ts` pins both.

## Local only: `--local-fixed-price`

`node dist/main.js --local-fixed-price=1374` publishes a constant index (1374 cNGN per USDC) with zero
mark and impact diffs, every `MARK_INTERVAL_MS`, and nothing else. It skips every guard above, so it
asks the RPC for its chain id and refuses unless both that and `CHAIN_ID` are 31337; Base (8453) and
Base Sepolia (84532) are refused by name. It exists for `scripts/local-venue`.

## Running

Secrets come from SSM through `run-with-ssm.sh` (`RPC_URL`, `FEED_SIGNER_KEY`, `RELAYER_KEY`,
`ALERT_WEBHOOK_URL` from `/numo/feeds/*`) — the revived cNGN signer `0xdA1976…918f`, relayed by
`0xC9F1…0FDc`. The relayer ran dry on 2026-09-11; fund it before starting. `check_signer_balance.py`
already watches it.

Put the addresses from `risk-core/deployments/8453/CNGN_PERP_STACK.json` in `/etc/numo/perp-feeds.env`:

```bash
DATA_SUBMITTER=0xe0C06DD245f1e8C8bC516c66C66e64648987F912   # core.json dataSubmitter
PERP_ASSET=<perp>
INDEX_FEED=<indexFeed>
MARK_FEED=<markFeed>
IMPACT_ASK_FEED=<impactAskFeed>
IMPACT_BID_FEED=<impactBidFeed>
INDEX_STATE_FILE=/var/lib/numo/perp-index-state.json
```

Then install `contracts/risk-core/scripts/ops/numo-perp-feeds-ssm.service`. Dry run first:

```bash
DRY_RUN=true node dist/main.js --once
```

The index needs `INDEX_MIN_WINDOW_SAMPLES` (5) accepted samples before its first publish, so the
first index lands ~5 minutes after a cold start. Samples persist in `INDEX_STATE_FILE`, so a
restart does not wait again.

## Tests

```bash
pnpm test                                        # decisions: refusals, median, TWAP, clamps
anvil --port 8599 &
(cd ../../contracts/risk-core && forge build)
ANVIL_RPC_URL=http://127.0.0.1:8599 pnpm test    # + the real feed contracts accept what we sign
```

## Forward publisher (cNGN future)

`dist/forward-main.js` marks a USDC/cNGN `FutureAsset`. Each tick, once the contract's
`minMarkInterval` (an hour) has passed and until last trade, it:

1. works out the forward in cNGN per USDC (`src/forward-targets.ts`): the futures book's mid if both
   sides fill `FORWARD_MIN_BOOK_DEPTH_USDC` (2,000; each side's price is its depth-weighted average
   over that, so a dust order cannot set the mark), else the carry forward
   `index × (1 + CARRY × τ)`, then clamps it to the carry forward
   ± `FORWARD_MAX_BASIS_BPS`, inside the contract's current index band, and inside its per-mark move
   limit (both less `FORWARD_SAFETY_BPS`). If the band and the move limit cannot both be met, it
   publishes nothing and alerts `forward-unreachable`;
2. signs `forward − index` (USDC per cNGN) into the future's `NumoForwardFeed` and relays it;
3. calls `FutureAsset.pullMark`, which reads it back, checks it again, and accrues VM.

**Its own process, signer and relayer.** The forward key must not sign the index: the contract
bands every mark against the index, which only bounds a bad forward if someone else signs it (the
deploy script refuses one key for both). The signer is a **KMS key** (`FORWARD_SIGNER_KMS_KEY_ID`,
`aws_kms_key.forward_signer`), so its private key never reaches the box; a raw `FORWARD_SIGNER_KEY`
is refused on Base mainnet. The relayer is its own too (`/numo/feeds/forward_relayer_key`): one
relayer shared by two processes races for nonces.

**The VM pool** (`src/expiry-keeper.ts` `coverPoolDeficit`, every tick after the publisher). Nothing
is settled on a schedule: MarginEngine settles an account's VM before every trade, transfer,
withdrawal and liquidation, close-out settles it at expiry, and margin counts pending VM meanwhile.
What lazy settlement leaves is timing: a winner who trades or withdraws is paid from the VM pool at
once (#31 under the engine, read from `FUTURE_MANAGER`), in cNGN while it holds some and borrowed USDC
after, before its losers have paid in. So each tick reads the pool's **net** (USDC cash plus cNGN at
the engine's spot feed, as the pager does) and, while it is below zero, settles losers, those whose
settlement brings in the most USDC first (owed less the cNGN they hold, since settlement takes cNGN
first), until it is back at or above zero, at most `SETTLE_PER_TICK` (10) a tick. Winners are left to
settle themselves. If the net stays below zero with no loser left (the naira fell after everyone
paid), it alerts `future-pool-deficit-stranded` once per episode: only a top-up of the pool account
fixes that. A net within $1 of zero counts as covered (settlement's rounding, and the cash rate on a
USDC debt the pool's cNGN covers), in both the keeper and the pager. It reads only the configured series (`FUTURE_SUB_ID`); a second series needs its own
unit. The pager pages the same net: `future-pool-borrowing` past $250, `future-pool-deficit-stuck` after
75 min at any size.

**Expiry** (`src/expiry-keeper.ts`, the same process, every tick after the pool), with nothing
but permissionless calls, each reading its state back from the chain first so a restart resumes:

1. in the contract's `fixingWindow` (1 h) it records an index sample every `FIXING_SAMPLE_INTERVAL_MS`
   (5 min), at most half the contract's `maxSampleGap` so one failed sample cannot break the fixing
   (it refuses to start otherwise; a failed sample alerts `fixing-sample-failed`);
2. after expiry it calls `fixSettlementFromIndex`. If the fixing is incomplete it alerts
   `fixing-incomplete`, then `fixing-fallback-due` once the vault's bounded fallback opens;
3. once settled it calls `closeOutExpired` on every account still holding the series,
   `CLOSE_OUT_BATCH` per tick. The list is read from the chain, not configured: the ledger is the one
   the future records (`FutureAsset.subAccounts`), walked to its `lastAccountId` (Base has a few dozen),
   and each account is closed out on its own manager (`SubAccounts.manager`). Close-out reads no feed,
   so it works with the index down.

It alerts `forward-mark-late` when the contract's last mark is older than `FORWARD_MARK_LATE_MS`
(2 h) while trading is open, and on every refusal. At startup it refuses a threshold no larger than
the contract's `minMarkInterval` plus `FORWARD_TICK_MS`, which an on-time mark would trip. If KMS
cannot be reached at startup it stays up, retrying each minute and alerting
`forward-signer-unavailable`, rather than crash-looping under systemd; a signing failure later alerts
`forward-sign-failed`. Config: `src/forward-config.ts`. Unit:
`numo-future-feeds-v2@<series>.service` / `numo-future-feeds-v3@<series>.service`, secrets through
`run-with-ssm-forward.sh`, non-secret config in `/etc/numo/future-feeds-v*-<series>.env` (templates in
`contracts/risk-core/scripts/ops/`). v1's `numo-future-feeds.service` (USDC-cNGN-30NOV26, 2026-10-13) was removed
on 2026-11-19 with its series.

`src/forward.anvil.e2e.test.ts` runs it against the real `NumoSpotFeed`, `NumoForwardFeed`,
`FutureAsset` and `OracleDataSubmitter` on anvil, and `src/expiry.anvil.e2e.test.ts` runs a real fixing
on `FutureAsset`. The anvil suites share one chain clock, so `pnpm test` runs test files one at a time
(`--test-concurrency=1`): concurrently, one suite's `evm_increaseTime` expires another's signatures or
skips its fixing window.

### v2 series (`FUTURE_VERSION=v2`)

The same process marks a MarginEngine v2 future (`src/legacy/v2/FutureAssetV2.sol`: cNGN-30NOV26, and
EURC-30NOV26 once deployed), one instance per series (`numo-future-feeds-v2@<series>.service`,
`/etc/numo/future-feeds-v2-<series>.env`; `future-feeds-v2-cngn-30nov26.env` is the first). v1's
USDC-cNGN-30NOV26 keeps its unit and code path, unchanged, until it settles. What v2 changes:

- **Units.** Every price is USDC per unit of the base, the feeds' units and the contract's, so
  nothing is inverted: the diff signed is `forward − index`, and `pullMark` reads `index + diff` as is.
- **Carry.** The forward without a book is `index / (1 + CARRY × τ)`, as the v2 deploy script listed
  it. `CARRY` is signed: positive for cNGN (a forward discount, a negative diff), negative for EURC
  (a premium). v1 refuses a negative one.
  For cNGN it can come from published bills instead of a hand-set constant: `pnpm carry-rate`
  (`scripts/carry-rate.ts`, `src/carry-rate.ts`) reads the CBN's latest 91-day NTB stop rate
  (`https://www.cbn.gov.ng/api/GetAllSecuritiesNTB`) and FRED's DTB3, converts each discount rate to a
  yield, and prints the simple carry over 91 days that the formula above needs. It refuses a print
  older than 35 days (NGN) or 7 (US), a carry outside 0–40%, and a move over 200 bps from the live
  value without `--force`. `--write` puts it to `/numo/feeds/carry_cngn`, which the keeper reads
  instead of the env file's `CARRY` when that sets `CARRY_SSM_NAME=carry_cngn`, at start only. The
  OnchainBook maker quotes the keeper's forward as its mid, so this one value moves both.
- **Depth.** A v2 contract is `contractSize` of the base (1,000,000 cNGN), so its notional is
  `contracts × contractSize × price`; `FORWARD_MIN_BOOK_DEPTH_USDC` stays in USDC.
- **Startup.** It refuses to start when the contract's mark sits nearer the index read the other
  version's way (`checkUnits`), and its alerts are headed `[future-feeds <BASE_SYMBOL> v2]`: both
  30NOV26 series have the same sub id.
- **Relayer.** Its own, named by `FORWARD_RELAYER_SSM_NAME` under `/numo/feeds`. The signer is the
  same KMS key as v1's: each feed's EIP-712 domain binds a signature to that feed.

- **The VM pool** (`coverPoolDeficit`): v2's VM is USDC and moves through the engine's pool (#37) as
  cash, nothing converted, so the pool's net is its cash and a loser's settlement pays exactly what it
  owes. Losers are settled largest first while the cash is below zero (the same $1 tolerance and
  `SETTLE_PER_TICK`); no escrow leg, no spot feed, no `assetMap` read. Every series on an engine shares
  its pool, so each series' keeper sees the same cash and settles its own series' losers.
- **Expiry** is the same calls as v1's: fixing samples, `fixSettlementFromIndex`, `closeOutExpired`.

`src/forward-v2.anvil.e2e.test.ts` and `src/expiry-v2.anvil.e2e.test.ts` run it against the real v2
`FutureAsset` for a cNGN and an EURC series.

## Vol publisher (cNGN options)

`dist/vol-main.js` signs the cNGN options' vol surface into their `NumoVolFeed`
(`contracts/risk-core/scripts/deploy-cngn-options-v2.s.sol`), for the one expiry they share with
cNGN-30NOV26. **Not yet installed**: `numo-vol-feeds.service`, `run-with-ssm-vol.sh` and
`vol-feeds-cngn-30nov26.env` under `contracts/risk-core/scripts/ops/` say what it needs first.

**The surface is hand-set** (decided 2026-11-01), not measured: an ATM vol (`VOL_ATM`) and a shape
held relative to ATM variance (`src/vol-surface.ts`): `b = VOL_B_MULT × ATM variance`, skew
`VOL_RHO` (negative: low strikes, a weaker cNGN, are dearer), curvature `VOL_SIGMA`, `m = 0` so the
ATM vol at the forward is exactly `VOL_ATM`. `SVI_fwd` is the cNGN future's forward
(`FORWARD_FEED`), which the engine prices the options against too. Every 5 minutes it publishes; the
feed's heartbeat is 30 minutes, and startup refuses an interval over a third of it.

**Degrade, not halt** (decided 2026-11-01). Any of these makes the index uncertain:

- the index publisher's status file (`INDEX_STATUS_FILE`) is missing, unreadable or over 5 minutes old;
- the peg tripwire is tripped;
- the last index sample was refused (sources disagree, or the jump guard held a move);
- an index step was published in the last 24 hours (`INDEX_STEP_AUDIT_FILE`);
- the chain's index is unreadable. In practice this one cannot be published through: the forward is the index plus a
  diff, so it reverts too (`vol-no-forward`) and the surface ages out. That costs nothing extra, since the engine
  cannot margin anything without its index either (the pager's `feed-halt`); seen on a fork, 2026-11-01.

While any holds it publishes at once, and every interval after, at `VOL_DEGRADED_CONFIDENCE` (under
the engine's option threshold, checked at startup) with ATM at least `VOL_DEGRADED_ATM_FLOOR`: new
shorts cost more initial margin, maintenance is untouched, so nobody is liquidated for it. It alerts
`vol-degraded` on entering and `vol-recovered` on leaving. The feed goes stale (option accounts stop
margining, and so stop being liquidated) only when the publisher itself cannot publish: no forward
(`vol-no-forward`), a signing or relay failure (`vol-sign-failed`, `vol-publish-failed`).

Each publish is read back from the feed (the ATM vol at the forward and the expiry's confidence);
a mismatch alerts `vol-readback-mismatch`. It writes what it did to `VOL_STATUS_FILE` for the pager.
At expiry it stops: the feed refuses data stamped after it, so expired option accounts must be
settled (`settleOptions`) before the last surface ages out.

`src/vol.anvil.e2e.test.ts` runs it against the real `NumoSpotFeed`, `NumoForwardFeed`,
`NumoVolFeed` and `OracleDataSubmitter`.
