# Deployed Addresses

## Base (8453) — current deployment

Deployed: 2026-07-15
Owner (all contracts): MPC vault **Numo-Manager-Admin** `0x1dcA42ab54Bd3862853A821F84B29BF65245F435`
Feed signer (cNGN spot + stable feed, 1-of-1): `0xdA1976E83D54B76D0c794B35262228960a1a918f`

Core + future contracts verified on Basescan and Base Blockscout (2026-07-22).
Dune decoding submitted for the same set (project `numo` → `numo_base.*` tables).

### Core

Artifact: [deployments/8453/core.json](deployments/8453/core.json)

- `subAccounts`: `0x7019244E25FA416e6Ca2ed2F3cA25277aef72843`
- `cash`: `0x6B232A2155Bd0C9bf741dB4cf8E7e8A0176A6fc6`
- `securityModule`: `0x7d646B55Ae73fFdF44A4D37b77925f0e69550e7c`
- `auction`: `0x0EfAe56b2b583b1E84c6E4269236163C1E8050E1`
- `srm`: `0x3195Bd7e02d93982bCF8b34DF5B941fFCaE1E49b`
- `srmViewer`: `0x1c08f30c204EE18EbBDc161c0f0864AFb826934b`
- `stableFeed`: `0x507D645682737C6640dc73b5aC858654BcB9854f`

<!-- BEGIN GENERATED: live SRM state -->

### Live SRM state

Generated from chain at block 51101002 by `scripts/ops/refresh_deployment_artifacts.py --write`.
Do not edit by hand — rerun the script. Narrative and transaction hashes live outside this block.

- `srm`: `0x3195Bd7e02d93982bCF8b34DF5B941fFCaE1E49b`
- `lastMarketId`: **2**
- `borrowingEnabled`: **false**  — negative cash is rejected outright
- `stableFeed`: `0x507D645682737C6640dc73b5aC858654BcB9854f` — **static**, reads `1`

| market | spot feed | kind | getSpot | marginFactor | IMScale | oracle contingency |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | `0x507D645682737C6640dc73b5aC858654BcB9854f` | static | 1 | 0 | 0 | all zero |
| 2 | `0xec4ad7B2679f54eB3e971B10120cB56cF1c061A4` | static | 0.000743376686 | 0 | 0 | all zero |

Whitelisted assets:

- `0x364058aFF6f36E01505fB2Cc870f8B6BD4835e84` — market 1, `AssetType.Base`, wraps `USDC` `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913`
- `0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493` — market 2, `AssetType.Base`, wraps `cNGN` `0x46C85152bFe9f96829aA94755D9f915F9B10EF5F`

**The SRM reads no live feed**, so no publisher outage can halt settlement.

<!-- END GENERATED -->

### USDC/cNGN SEP-16-2026 deliverable FX future

Artifact: [deployments/8453/CNGN_SEP16_2026_FUTURE.json](deployments/8453/CNGN_SEP16_2026_FUTURE.json)

Redeployed 2026-07-17 with the VM-denomination fix and mark-price bounds
(5% max deviation per update, 600s staleness cap). Initial mark 1379.64.

- `manager` (DeliverableFXManager): `0xcE01f3D74400caE39bd7608cd2d286C2e3874d49`
- `viewer`: `0xB0B4A877Ee72E00f677411AB828149431E659a56`
- `future` (DeliverableFXFutureAsset): `0xDd9c2Ddf97a2Dc9B9d348DcD0ef776aF5291A1F9`
- `baseAsset` (wrapped USDC): `0x364058aFF6f36E01505fB2Cc870f8B6BD4835e84` (wraps native USDC `0x8335…2913`, 6 dec)
- `quoteAsset` (wrapped cNGN): `0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493` (wraps cNGN `0x46C8…EF5F`, 6 dec)
- `spotFeed` (cNGN): `0x41512C6a2af5AcD219EbCcfaF34f7088A2999ABC`
- Series subId: `1789567201` — last trade 2026-09-16 14:00:00 UTC, delivery 14:00:01 UTC
- Margin: 20% IM / 15% MM (5x max leverage); 3-day lifecycle ramp to full collateral

### USDC/cNGN SPOT on the SRM

**EXECUTED.** All 11 actions landed; verified against chain 2026-09-09 by
`scripts/ops/refresh_deployment_artifacts.py` and the assertions in
`test/fork/SRMMarket1InertFork.t.sol`. See
[docs/cngn-spot-srm-migration.md](docs/cngn-spot-srm-migration.md).

Spot moved off `DeliverableFXManager` (which credits cNGN at 100% of oracle value) onto the SRM as
a base-only market at `marginFactor = 0`, where the margin check reduces to `cash >= 0`.

Feeds deployed 2026-08-24 (block 50405256); wrapped cNGN whitelisted to market 2 at block 51064276.
The state this produced is in the generated **Live SRM state** section above.

`DeliverableFXManager` is **deprecated** — do not send it new actions.

- `manager`: the shared `srm` above, `0x3195Bd7e02d93982bCF8b34DF5B941fFCaE1E49b`
- `baseAsset` (wrapped cNGN): `0x9D806fD040a719D27a8E5E77dc5aE0ED1e089493` — **unchanged**, shared with the deliverable stack
- `spotFeed` (NumoStaticSpotFeed): `0xec4ad7B2679f54eB3e971B10120cB56cF1c061A4` — `0.000743376685636834` USDC per cNGN, confidence `1e18`
- `stableFeed` (NumoStaticSpotFeed): `0x507D645682737C6640dc73b5aC858654BcB9854f` — `1e18`, confidence `1e18`
- Market id: **2** (`createMarket` is action 4; `lastMarketId` was 1)
- Cap: `204853778399937200000000000` — 10% of live cNGN supply at generation. Gates deposits, not trading. **Alert at 80%**: `163883022719949760000000000`
- Batch hash: `0x911288c57e4ea05fe01f257f928bd80b5e00fa4cd3bd9ff4129b96a43bb1b67f` — the value
  pinned in `scripts/ops/propose_cngn_spot_batch.py`, which re-derived the batch from live chain
  state before each proposal. An earlier hash recorded here predated that regeneration.

Both feeds were deployed by `0xdA1976E83D54B76D0c794B35262228960a1a918f` — the **feed signer key**, which
is a live operational hot key rather than a throwaway deployer. It is `pendingOwner` → vault on both
feeds. Actions 0 and 1 landed, so `owner()` on both feeds is now the vault and the signer key no
longer holds `setSpot` rights. Re-read both `getSpot()` values before relying on them rather than
trusting the deployment log.

#### COUPLED SETTINGS — do not change one alone

The static feed prices are inert **only because** margin is zero. Make margin non-zero and the venue
credits cNGN against a rate frozen at deploy time. These five move together:

1. `srm.baseMarginParams(cngnMarketId).marginFactor == 0`
2. `srm.borrowingEnabled == false`
3. market spot feed is the **static, inverted** feed (USDC-per-cNGN — the SRM's Base convention is
   USD-per-base; the DFXM feed at `0x41512C…` is cNGN-per-USDC and is **the wrong orientation here**)
4. `srm.stableFeed` is the **static** feed
5. `srm.oracleContingencyParams(cngnMarketId)` all zero

Raising `marginFactor` requires replacing **both** feeds with live, correctly-oriented ones first.
Settings 2 and 4 are **global to the SRM**, not per-market.

### Market 1 (wrapped USDC) — EXECUTED 2026-09-09

Artifact: [deployments/8453/MARKET1_INERT_VAULT_ACTIONS.json](deployments/8453/MARKET1_INERT_VAULT_ACTIONS.json)

Market 1 was moved off the live `NumoSpotFeed` `0xDAe566adc61086535986AfBd80093B1DD8686797`
(3600s heartbeat) at `marginFactor 0.98e18` onto the shared static `1e18` feed at `marginFactor 0`.
Current values are in the generated **Live SRM state** section above, not repeated here.

Two actions, sent from the vault strictly in this order by
`scripts/ops/propose_market1_inert_batch.py`:

1. `srm.setOraclesForMarket(1, 0x507D6456…, 0, 0)` — block 51097293, tx
   `0x21a7c7453de94bc6e928ee8cf6c13a31fad2608115dd2b074506b99b5c6c48e6`. There is no
   `setSpotFeed`; this setter writes all three feeds, and market 1's forward/vol were already zero.
2. `srm.setBaseAssetMarginFactor(1, 0, 0)` — block 51097344, tx
   `0x1a6a52f66366ee9bd6f27afe2c550bcd907ab1640d59f03202758dea2775454e`.

Order was a correctness requirement. After action 1 alone the market sits on a static feed at the
old `0.98` factor — strictly safer than the starting state. Reversed, the factor would be zeroed
while the market was still coupled to a feed that can go stale.

Why the repoint was needed at all: `_getMarketMargin` reads the spot price **unconditionally**,
before any margin branch, and passes it *into* `_getBaseMarginAndMtM`. Zeroing `marginFactor` alone
changes the margin number, not the feed access. Proven on a fork in
`test/fork/SRMMarket1InertFork.t.sol`, whose pre-batch assertions are pinned to block 51097292.

Nothing needed market 1 at 0.98. Only two assets have ever been whitelisted on this SRM — wrapped
USDC (market 1) and wrapped cNGN (market 2), both `AssetType.Base`. With `borrowingEnabled == false`
blocking negative cash and `WrappedERC20Asset` unable to go negative, every term of
`netMargin = cash + baseMargin(1) + baseMargin(2)` is non-negative, so base collateral value has no
load to carry at any reachable account state.

**A deposit bypasses the risk check entirely.** `handleAdjustment` leaves `riskAdding` false when no
delta is negative, so `_assessRisk` — and every feed read — is skipped. Funds go *in* fine while the
book is halted; only balance-reducing paths (trades, withdrawals) surface a stale feed. That is why
the six-day feed outage was invisible.

### OnchainBook v3 (both pairs) — LIVE 2026-12-01 14:49 UTC (both makers, the app's book)

`deployments/8453/ONCHAIN_BOOK_V3.json`; run-sheet `docs/onchain-book-v3-runsheet.md`. Resting FIFO orders and
self-priced splines in one take; replaces the v2 EURC book (`0x83C5…89d5`) and the cNGN book (`0x5a35…8Bd4`) once the
makers move (after BookCustodian's 48 h queue).

| Contract | Address |
|---|---|
| OnchainBook | `0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1` |
| OnchainBookTaker (engine) | `0xA0db8e90BA94C1dC9f2a8118d99564638f64BE86` |
| OnchainBookOrders (engine) | `0x0da0eA18408BDB4c7680E1eE33741Ef886C722CB` |
| OnchainBookRouter | `0xd1AE597a70F15Ee906a7c6c1F4F1e4e94a519d9A` |

- **Markets**: 1 EURC-31DEC26 (EURC v3 future, adapter `0x9E9a…FfEB`, tick 1e12, 5 bps, min 10 lots), 2 cNGN-31DEC26
  (cNGN future, no adapter, tick 1e10, 15 bps, min 20 lots); lot 1e15, at most 1,000 resting orders each; both
  disabled until the enable batch.
- **Deployed** at block 64,710,358 by `0x971C…2e9c` (keystore `jason`, `USED_DEPLOYER`), nonces 65–79, all listed in
  `DEPLOYER_AUDITED_TXS.json`. Nominated to the vault; setup (accept, allow both makers) pending.

### BookCustodian v3 — DEPLOYED 2026-12-01 (the app's custodian for OnchainBook v3)

`0x082e3Ad31D198fE4e04bD7ade5320B380DFA062C` (`deployments/8453/BOOK_CUSTODIAN_V3.json`), block 64,734,731, by `0x971C…`
(nonce 80, audited). The same contract as the first custodian `0xD8EB…dfd6`; its constructor allowlist (no 48 h queue):
engine v2, OnchainBook v3 as Book, Module and KeyModule, cash and the EURC escrow. Owner's decision: not to wait out the
first custodian's queue for v3. The first custodian stays deployed: its 7 accounts held 31.85 USDC (#64, the owner's), no
positions; each wallet can `exit` it at any time.

### MarginEngine v2 — DEPLOYED 2026-10-27, set up 2026-10-27, closed (enable pending)

`deploy-margin-engine-v2.s.sol` at e163099, broadcast 2026-10-27 16:13 UTC, blocks 53164124–53164160 (37 transactions).
Artifacts: `deployments/8453/MARGIN_ENGINE_V2.json`, `MARGIN_ENGINE_V2_VAULT_ACTIONS.json` (setup),
`MARGIN_ENGINE_V2_ENABLE_VAULT_ACTIONS.json` (enable). Runbook: `docs/margin-engine-v2.md`, Migration.

| Contract | Address |
| --- | --- |
| MarginEngine v2 | `0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950` |
| MarginEnginePortfolioViewer | `0xD4CF97DE5E488322542c3CB202f3b23e67412d03` |
| FutureAsset (cNGN-30NOV26) | `0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75` |
| NumoForwardFeed | `0x24474D8A95EB8Be9070ede58E09405B410c277Df` |
| Pool account | #37 (owned and managed by v2) |

- **Markets**: 1 NGN (cNGN escrow `0x37c9…7c98`, the future), 2 EUR (EURC escrow `0xfD2A…6cD9`); no perp. Same cash,
  escrows, index, auction and TradeModule as v1.
- **The future**: cNGN-30NOV26, expiry 1796047200 (2026-11-30 14:00 UTC, v1's 30NOV26 expiry), last trade 13:00,
  1,000,000 cNGN a contract, VM in USDC, IM 25% / MM 15%, carry 11.8%, initial mark 0.000713260 USDC per cNGN. Cap 0
  until `enable` (30 contracts). Forward signer: v1's forward KMS key `0xd65F…3650` (each feed's EIP-712 domain binds
  its signatures to that feed).
- **Owner**: the vault `0x1dcA…F435`, on all four, since `setup`. Deployed by `0x971Cd37fa58e4D5f6cd5FB3B7fE7DAAF735F2e9c`
  (a used key, accepted as `USED_DEPLOYER`, #276), which holds nothing.
- **Setup, landed 2026-10-27 20:26–20:28 UTC** from `exchange-ops` at `fc6ef0a` (`OPS_BOX_CHANGES.md`): ownership
  accepted on all four; the cash, the cNGN escrow (cap 100,000,000 cNGN), the EURC escrow (cap 0 until `eurc-cap`) and
  the auction whitelist v2; guardian `0xDb7137Fc6e3437Bd6D8923A94b0af746Ea463C31`. v1 is whitelisted on all of them
  still. Parity gate passed (63 settings).
- **Next: `enable`** (`MARGIN_ENGINE_V2_ENABLE_VAULT_ACTIONS.json`), behind its gates: the v2 forward keeper (#258),
  the liquidation keeper, the pager and SM coverage, and markets-service listing a second series (#228) under a
  `cNGN-<expiry>` symbol, not `USDC-cNGN-30NOV26`, which v1's series holds.

### EURC-30NOV26 on MarginEngine v2 — RETIRED 2026-11-15 (cap 0, off Matching; opened 2026-10-31)

**Correction 2026-11-14.** `c09a69b` recorded this series as intentionally unopened at cap 0. It is not: it was
enabled 2026-10-31 16:26 UTC (step 4, `scripts/ops/OPS_BOX_CHANGES.md`), and this heading still said "closed".
Read on chain 2026-11-14: `totalPositionCap(v2)` 18e18, `totalPosition(v2)` 0.022e18, `TradeModule.isDatedFutureAsset`
true, and it holds market 2's future slot (`assetMap(2, Future)`). What replaces it, and when, is open
(`docs/eurc-usdc-futures-spec.md`, A1.1). Key any second EURC series by asset address and subId, never by name.

A second v2 series, on v2's market 2 (EUR): USDC per EURC, 1,000 EURC a contract, VM in USDC through pool #37, expiry
1796054400 (2026-11-30 16:00 UTC; last trade 15:00), IM 6% / MM 4%, carry -1.5% (an assumption), cap 0 until enable
(18 contracts). Runbook and sizing: `docs/margin-engine-v2.md`, EURC-30NOV26. Needs no engine change: attaching it is
two owner-only engine setters in the vault's setup batch.

| Contract | Address |
| --- | --- |
| FutureAsset (EURC-30NOV26) | `0x6Ff7084D6F1760a57b9475a41F54b12279cD7744` |
| NumoForwardFeed (index: EURC feed `0xaaE6…C435`) | `0xB67fCd9A66efc3C12Be3Ea2bBB97385004394d14` |
| Pool account | #37, v2's, shared with cNGN-30NOV26 |

1. **Deployed 2026-10-30 05:11 UTC**, Base blocks 53273869–53273881, at exchange 2a40c7b by the used deployer
   `0x971C…2e9c` (`USED_DEPLOYER`) at nonce 38 (now 51). Initial mark 1.120367 against index 1.118919. Both contracts
   are nominated to the vault (`pendingOwner`); the cap is 0. Artifacts: `EURC_FUTURE_V2.json`,
   `EURC_FUTURE_V2_VAULT_ACTIONS.json`, `EURC_FUTURE_V2_ENABLE_VAULT_ACTIONS.json`. The deployer sends nothing else
   until setup lands.
2. **Setup landed 2026-10-30 05:35 UTC** (`eurc-future-setup`, proposed from the box's exchange-ops at 23e5037 and
   approved by hand in MPCVault): the vault owns both; `engineV2.whitelistAsset(future, 2, Future)`;
   `engineV2.setFutureMarginRequirements(2, 0.04e18, 0.06e18)`. The deployer is free again.
3. Off chain: forward publisher for this feed, pager and v2 keeper reading the future, markets-service listing
   `EURC-30NOV26`.
4. **Enabled 2026-10-31 16:26 UTC** (`eurc-future-enable`, approved by hand in MPCVault):
   `future.setTotalPositionCap(v2, 18e18)`, `tradeModule.setDatedFutureAsset(future, true)`.
5. **Retired 2026-11-15 03:53–03:59 UTC** at zero open interest (`eurc-future-retire`): cap 0 (tx `0x2b9f57b3…fb5f`,
   block 57622309), then off the TradeModule (tx `0xd662e005…efe3`, block 57623890). Still market 2's future until the new series' deploy replaces it
   (`scripts/ops/OPS_BOX_CHANGES.md`).

### cNGN options on MarginEngine v2 — OPEN 2026-11-02 (cap 2M cNGN)

European calls and puts on cNGN at the cNGN-30NOV26 expiry (1796047200, 2026-11-30 14:00 UTC; trading ends an hour
before), on v2's market 1. Strikes and premiums in USDC per cNGN, one option unit one cNGN; they settle at
cNGN-30NOV26's own settlement price. Launch values decided 2026-11-01: cap 2,000,000 cNGN over both sides, IM 25–30% /
MM 15% of spot on a naked short, option confidence threshold 0.8, vol surface 40% ATM (skew -0.5). Built by
`scripts/deploy-cngn-options-v2.s.sol`; batches proposed by `scripts/ops/propose_cngn_options_v2_batch.py`.

| Contract | Address |
| --- | --- |
| OptionAsset (cNGN options, 30NOV26) | `0xA6a05dC25127CecbC048C7e6CBE35e1c8e503821` |
| NumoVolFeed (signer: KMS `alias/numo-exchange-vol-signer`) | `0xf2dB01CF76e11A83d8510dACDD69aB62b3BAC5E0` |
| FutureFixingSettlementFeed (reads cNGN-30NOV26 `0xcACE…AA75`) | `0x5D899c7e521EA787693384A1D61a689e988A1692` |
| Vol signer (KMS) | `0x30b9c910777a0B08fCfD645bca4121bDDC12fbf5` |

1. **Deployed 2026-11-02 00:33 UTC**, Base block 53395141 (nonces 52–61), at exchange 2da7dc0, by the used deployer
   `0x971C…2e9c` (`USED_DEPLOYER`; **its keystore is `jason`** on Robert's laptop) at nonce 52 (now 62). The ten
   transactions are in `DEPLOYER_AUDITED_TXS.json`, described from the chain: forge's `run-latest.json` for this run
   pairs several hashes with the wrong function, so do not audit from it. Read back at block 53395143: the option and
   the vol feed nominated to the vault (`pendingOwner`), the option settling on the adapter, the adapter on
   cNGN-30NOV26, the option whitelisting the engine at cap 0, the vol feed's signer the KMS key at heartbeat 1800 s and
   quorum 1, and the engine listing no option. Artifacts: `CNGN_OPTIONS_V2.json`, `CNGN_OPTIONS_V2_VAULT_ACTIONS.json`,
   `CNGN_OPTIONS_V2_ENABLE_VAULT_ACTIONS.json`. The deployer sends nothing else until setup lands.
2. **Setup landed 2026-11-02 00:43–00:45 UTC** (`cngn-options-setup`, proposed from the box's exchange-ops at 0586889
   and approved by hand in MPCVault; `scripts/ops/OPS_BOX_CHANGES.md`): the vault owns both; market 1 lists the option
   with its margin and contingency params; market 1's oracles are the live index (unchanged), the cNGN future's
   forward and the vol feed. The cap is still 0. The deployer is free again.
3. **Vol surface live 2026-11-02 01:22 UTC**: numo-vol-feeds on the box (relayer v1's forward relayer `0xE5b8…ae6de`),
   first publish `0xe29593f8…a44f`; 40% ATM at confidence 1.0, read back on chain.
4. **Keeper and pager watching 2026-11-02 01:25 UTC**: numo-engine-keeper-v2 settles expired options (`OPTION`, its
   `/health` reports `options`); the pager reads the options and the vol feed (`volFeeds`).
5. **Listed 2026-11-02 ~01:35 UTC, closed**: markets-service `682cb2e0f9e2` (markets-service:52, matcher:51, migrate:45),
   applied from main through `with-matcher-mute.sh` (plan: the three task definitions and two services only; the old
   matcher task STOPPED, a fresh heartbeat after). `/v1/markets` lists ten markets, `cNGN-30NOV26-{0.00062,0.00067,
   0.00072,0.00077,0.00082}-{C,P}`, 15 bps of premium, each `trading_open: false` (no position cap yet).
6. **OPEN 2026-11-02 01:49 UTC**: `cngn-options-enable` landed, cap 2,000,000 cNGN over both sides; all twelve gates
   passed on the box first. The ten strikes are `trading_open: true` on `/v1/markets`.
7. Still to come: a maker quoting the strikes (mm-bot), and the trading-app's option chain. At expiry the keeper settles
   every account once cNGN-30NOV26's settlement price is fixed.

### EURC-USDC spot on the MarginEngine — LIVE 2026-10-25, maker quoting since 2026-10-26

Market 2 on the MarginEngine `0xA19E296021c9DF25b90D96C2A0793CC3D0800758`, its own market rather than a slot in market 1,
whose Base slot is the cNGN escrow every live market margins through.

- **Step 1, deployed 2026-10-25** at Base block 53068641 by `numo-deployer` at nonce 334 (now 338): escrow
  `0xfD2AFbF4eF6E7a7f34A04D16Ff6da249Ca086cD9`, feed `0xaaE62Ae5df3747B8f43F895561043FB77D97C435`, batch hash
  `0xd62326327d3f13f1e15f8417237a17e98a35694291e79b0bc008b2b172561ea9`, the deploy-day rehearsal's (fork of block
  53050959). Artifacts in #268.
- **Step 2, configured 2026-10-25 11:51–11:52 UTC** from `exchange-ops` at `539ae00` (`OPS_BOX_CHANGES.md`): all 7
  actions approved in MPCVault against the rehearsal sheet's digests and landed, txs `0x16e40e20…3a7d`,
  `0x914f32ca…fae2`, `0x8496bff2…2997`, `0x62fd4c0a…c5b1`, `0xe1405631…eb40`, `0x20a6f051…a6c`, `0xab2ebf98…a925`.
  Read back: the vault owns the escrow and the feed; `lastMarketId` 2; market 2's spot feed is the EURC feed, factor
  0.9 / IM scale 0.8, Base asset the escrow; the escrow's cap under the engine 40,000 EURC; the escrow does **not**
  whitelist the engine (that is step 4). Market 1 unchanged (the cNGN escrow, 0.5 / 1.0).
- **Step 3, services, 2026-10-25:** markets-service lists EURC-USDC (terraform `eurc_spot_asset_address`, markets td
  :45, matcher :44, execution :35; default written back in #270); the trading app's `NEXT_PUBLIC_EURC_ASSET_ADDRESS`
  set on Vercel production and redeployed (its build check matched the served escrow); the engine keeper moved to its
  own checkout at `76a3ec0` with `EURC_ESCROW`, `EURC_SPOT_FEED`, 2% haircut, `MAX_EURC_INVENTORY` 40,000
  (`OPS_BOX_CHANGES.md`). `test/fork/EurcSpotFork.t.sol` passed 14/14 against Base the same morning (`--rehearsed`).
- **Step 4, enabled 2026-10-25 12:32:07 UTC** (block 53071090, tx `0x1dcedbad…e0f7`): `setWhitelistManager(engine,
  true)`, digest `0x9a282c38…e1ab`, proposed with every gate passing: depth stress 59,274 EURC (50% of the 2% sell depth
  without the main pool's largest LP, which held 49.7% of in-range liquidity) against the 40,000 cap, block 53070799.
  The escrow now whitelists the engine: EURC deposits and trading are open.
- **Maker, quoting since 2026-10-26 14:58 UTC:** ECS `market-maker-eurc`, image `market-maker:54d7ae630278` (chainlink
  anchor), engine account **#36** (MM wallet `0x3448…B47B`), funded with 3,291.44 EURC + 4,300 USDC from MPCVault wallet
  `0x8f4951f57Fcc4A7dcF99cF066FD35b1AB63D1B7a`. First book: 4 bids and 4 asks, ~10 bps inside. Defaults in #272;
  `OPS_BOX_CHANGES.md` has the transactions.

- `baseAsset`: a new `WrappedERC20Asset` over Circle EURC `0x60a3E35Cc302bFA44Cb288Bc5a4F316Fdb1adb42` (6 dec, 18dp in the ledger)
- `spotFeed`: a new `ChainlinkSpotFeed` over Chainlink EURC/USD **1h feed** `0x9867186e52d2F1C2c565CDA6E747101Fa56501e0`
  (0.1% deviation, 3,600s heartbeat), **3h staleness limit** (`FEED_HEARTBEAT`: two missed rounds still price). Stale:
  every account **holding EURC** fails closed (no trade, withdrawal or liquidation) until Chainlink posts; nobody else
  reads it. Switched 2026-10-24 from the 24h feed `0xDAe398520e2B67cd3f27aeF9Cf14D93D927f8250` (0.3%, 25h limit) on a
  week of measurement (2026-10-17 → 10-24, 169 hourly samples against the main pool): the 24h feed sat 8 / 24 / 29 bps
  from the pool (median / p95 / max) and its longest gap was 24.006h, 59 minutes inside its 25h limit; the 1h feed sat
  2 / 7 / 11 bps, longest gap 1.010h, 2 hours inside 3h. The maker bands its quotes against the same feed, so the band
  is no longer an independent second oracle; it is still a check on the pool TWAP the maker quotes around.
  **The switch changes no digest:** the batch covers each action's target and calldata, and the feed's address is a
  CREATE address of the nonce, whatever it is built over (rehearsed both ways at nonce 334, block 53038900: identical
  actions, batch hash unchanged). The aggregator and limit are checked instead in `EURC_SPOT.json`
  (`aggregator`, `feedHeartbeat` 10800) and on chain by the proposer's feed gate.
- Fees: 5 bps taker / 0 maker (`services/markets/internal/instruments/registry.go`).
- Margin: factor `0.9`, IM scale `0.8` — 90% of oracle value at maintenance, 72% at initial. Borrowing is **on** under
  the engine, so this is also a loan book: an account can withdraw USDC against EURC down to IM. From the IM limit a
  ~20% EURC drop reaches maintenance and ~28% insolvency (`test/fork/EurcSpotFork.t.sol`).
- Cap: 40,000 EURC, summed across the engine (the maker's inventory included); bounds the on-chain loan book near
  $32k at the IM credit. Set 2026-10-25 to pass the enable's depth stress gate: 50% of the 2% sell depth without the
  main pool's largest LP was 43,101 EURC (86,202 at block 53037169, 2026-10-24, the first reading that computed it), a
  margin of ~7%. The 2026-10-24 cap of 50,000 (50% of the latest 2% sell depth with that LP, 112,052 EURC at 12:00 UTC,
  after depth fell 590k -> 112k over 3 days; overall, not at every reading: 205k -> 264k between the third and fourth)
  failed it. The engine keeper's `MAX_EURC_INVENTORY` is 40,000 (at most the cap; the enable gate refuses more).
  The maker is held to 20% of it (`infra/aws/market-maker-eurc.tf`: ±8,960 USDC, 4,294 USDC a side). Raise by vault action (`setTotalPositionCap`) if the readings recover. MarginEngine v2 does **not** copy it:
  the cap is per manager, so its `setup` opens the escrow to v2 at 0, and `propose_margin_engine_v2_batch.py eurc-cap`
  raises it behind the same depth stress gate at v1's cap + v2's (`docs/margin-engine-v2.md`, Migration).
- Trades through the live TradeModule `0xDea9…699f` against USDC cash `0xA74E…4272`; no per-asset registration.

Steps, in order:

0. The cNGN spot maker (ECS `market-maker-spot`) runs an image with numofx/market-maker#42. Before it, the maker took
   "the first spot market in the map" as its own: with EURC-USDC listed, a routine restart could pick EURC and refuse to
   start, leaving cNGN-USDC unquoted. Deployed and read back (the running task's image) before step 2, so it is in
   place well before step 3, where markets-service starts listing EURC-USDC.
1. `forge script scripts/deploy-eurc-spot.s.sol` (keystore) — writes `deployments/8453/EURC_SPOT.json`,
   `EURC_SPOT_VAULT_ACTIONS.json` (7 actions) and `EURC_SPOT_ENABLE_VAULT_ACTIONS.json` (1). Immediately before it,
   rerun `scripts/ops/rehearse_eurc_batch.py` on a fork with the real cap (scripts/ops/README.md); its sheet is what the
   MPCVault approvers check digests against in step 2.

   **The deployer (`0x2D724867d3AeD4A9F09c096B87F939285DD3AE2D`) sends no transactions before step 1.** At nonce 334
   (2026-10-21) the escrow is `0xfD2AFbF4eF6E7a7f34A04D16Ff6da249Ca086cD9` and the feed
   `0xaaE62Ae5df3747B8f43F895561043FB77D97C435`, both CREATE addresses of that nonce. Any transaction first moves both,
   every action digest, and the batch hash: `0xd62326327d3f13f1e15f8417237a17e98a35694291e79b0bc008b2b172561ea9` at the
   40,000 EURC cap and nonce 334 (rehearsed on a fork of Base block 53047629, 2026-10-25: all 7 actions landed, the cap
   reads back 40,000). Against the 50,000 cap's `0x0a433c9f…f0d8` only action 6 (`setTotalPositionCap`) changed,
   to `0x1f03c93a2c43b9f1a4b923774f023169252f5b0c49decbca1d0f8e9fb7b67794`; the 2026-10-21 rehearsal's
   `0x256285d8…` was at the old 5M default.
   Check `cast nonce` on deploy morning and rehearse at whatever it reads; the deploy then runs with
   `EURC_DEPLOYER_NONCE=<that nonce>` and refuses to broadcast at any other.

   **The batch is valid only while all three hold**, and `deploy-eurc-spot.s.sol` refuses before broadcasting if any
   does not:
   - **The deployer is at the rehearsed nonce** (334 as of 2026-10-24; last transaction 2026-10-03, the cNGN perp
     collateral deploy). Nothing automated signs with this key. What would move it, and so must not run before step 1:
     any `forge script ... --account numo-deployer` (`deploy-margin-engine.s.sol`, `deploy-cngn-perp-stack.s.sol`,
     `deploy-cngn-perp-collateral.s.sol`, `contracts/execution/scripts/deploy-cngn-perp-trade-module.s.sol`, the
     commands in `docs/cngn-perp-go-live.md`), a `cast send` from it, or the address used as a wallet (a deposit,
     approval or order signed with it in the trading app). `deploy-margin-engine-v2.s.sol` cannot: it refuses any key
     that has sent a transaction (nonce > 1), and runs from a fresh one.
   - **The engine has exactly one market** (`lastMarketId() == 1`), so `createMarket` returns 2. Any market created
     first (MarginEngine v2's setup does not create one on v1) changes every action after it; the proposer re-checks
     before each engine action.
   - **Chainlink EURC/USD (1h feed) has posted within 3h** (`FEED_HEARTBEAT`): the adapter's `getSpot`, which the
     batch's preconditions and the proposer's feed gate both read, reverts past it. Hourly rounds keep it well inside;
     a refusal here means Chainlink has missed two rounds, which is a reason to stop, not to retry.

   **Nothing hard-codes the escrow address.** It is known only once step 1 lands. markets-service takes it from
   `EURC_SPOT_ASSET_ADDRESS`, the keeper from `EURC_ESCROW`, the maker and the trading app from `/v1/markets`
   (`asset_address` of `EURC-USDC`) or their own config, never from a constant copied out of this file.
2. `scripts/ops/propose_eurc_spot_batch.py --propose` from the ops box — configure. Refuses unless the engine has
   exactly one market before `createMarket` and exactly two after it.
3. Services live with the escrow: markets-service (`EURC_SPOT_ASSET_ADDRESS`), the engine keeper (`EURC_ESCROW`,
   `EURC_SPOT_FEED` in `scripts/ops/engine-keeper-v2.env`), the maker (`infra/aws/market-maker-eurc.tf`).
4. `--batch enable --rehearsed --propose` — `setWhitelistManager(engine, true)`, the switch that opens deposits.
   **Depth stress gate:** the proposer takes a fresh `eurc_depth` reading and refuses unless 50% of the 2% sell depth
   *without the main pool's largest LP* is at least the on-chain cap. That depth is the main pool re-swapped locally
   with that LP's staked positions withdrawn, after the same simulation with nothing withdrawn has reproduced the
   pool's quoter; if it cannot, the check is `unknown` and holds. The LP's share is printed as context, not a
   condition. At the cap of 40,000 the bar is 80,000 EURC of 2% sell depth without that LP (86,202 on 2026-10-24). If it holds, the
   decision at enable time is to wait or lower the cap (`setTotalPositionCap`, and `MAX_EURC_INVENTORY` with it).
   The timer alerts the webhook when the check changes state, until its 7 days end (2026-10-28 12:00 UTC).

**Ordering against MarginEngine v2** (`docs/margin-engine-v2.md`): steps 1–2 must land on v1 (`0xA19E…0758`) **before**
`deploy-margin-engine-v2.s.sol` runs. v2 copies only the base markets v1 already lists, each escrow at v1's cap
(EURC's at 0), and refuses an escrow that is closed under v1. If v2 deploys first it has no EUR market, and this batch
(written for v1) would list EURC on an engine about to go close-only. After v2's `v1-close-only`, EURC's v1 cap is set
at its open interest like every other escrow, and new EURC deposits go to v2 accounts once `eurc-cap` opens v2's cap.

## Base — ABANDONED deployment (pre-2026-07)

The original deployment (owner `0xc7Be60b228B997C23094dDFdD71e22e2De6c9310`) is
**abandoned**: the owner key is lost, the contracts cannot be administered, and the
listed series have expired. Do not integrate against these addresses. This includes
the NGN/BTC perps and the APR-30-2026 future previously listed here (manager
`0x0777C37C3925666474C77f5907E3805177705543`, future `0x7528…E679`, and related feeds).

Also abandoned (2026-07-17, VM denomination bug — accrued VM in cNGN but credited
it 1:1 as USDC): the first SEP-16-2026 stack — manager `0x66E3D42cE93DEb0675F56216f15c6592298B2E28`,
viewer `0x6bdD52484cd2d26eDA0bf1357B74Acda8C37AA81`, future `0x9725e4b6ae24d8Bd76F3AcfDa6E90fC9284e82ef`.
Vault-owned but disused; never held positions.
