# markets-service

Offchain backend for the `matching` contracts.

Initial scope:

- one order type: limit order
- one module path: `TradeModule`
- one executor
- one matching loop

This repo is intentionally narrow. It is not a generic exchange backend.

## Responsibilities

- expose a REST API for order entry, book inspection, and an owner's signed order and fill history
- expose a WebSocket API for real-time `book`, `trades`, and (authenticated) `orders` streams
- run a price-time matching loop
- submit executor payloads for `Matching.verifyAndMatch(...)`

## Out of Scope

- RFQ
- liquidation
- a full frontend
- direct onchain execution from Go

## Layout

```text
cmd/
  api/        HTTP + WebSocket API for orders, book inspection, and health checks
  matcher/    background matching worker
  migrate/    database migration runner
internal/
  api/        HTTP/WebSocket server wiring and handlers
  config/     environment configuration
  db/         Postgres connection helpers
  events/     LISTEN/NOTIFY event hub fanning market_events out to WS subscribers
  instruments/ instrument metadata and registry
  matching/   matching loop and orchestration
  orders/     order model, repository contracts, and stream snapshots
  pricing/    price helpers
  wsauth/     EIP-191 signature verification for the authenticated WS channel and signed REST history
migrations/   database schema (incl. market_events table + triggers)
```

## Matching, retries and retention

- **Same-subaccount pairs are never matched.** SubAccounts reverts a transfer from an account to
  itself (`AC_CannotTransferAssetToOneself`), so such a pair can never settle. `selectMatchPair`
  skips it and keeps looking for another counterparty; two subaccounts of one owner still match.
- **Failed settlements back off.** A failing pair is retried on a doubling schedule from 2s to a
  5-minute cap, and from the 12th consecutive failure only every 30 minutes, until an order changes
  or expires.
- **Permanent reverts park the pair.** The executor error's revert is decoded
  (`internal/matching/revert.go`). One that follows from what was signed — `TM_FeeTooHigh`,
  `TM_PriceTooLow`, `BM_NonceAlreadyUsed`, `M_OnlyAllowedModule` and the like — parks the pair,
  logged as `match_parked`, until either order's fill changes. Balance-dependent reverts
  (`SRM_NoNegativeCash`, `WERC_CannotBeNegative`, …) and anything unrecognised keep backing off.
  Nothing is cancelled: both orders stay on the book. Backoff and parks live in memory, so a restart
  gives a parked pair one more attempt.
- **Each fill records how it settled.** `trade_fills.taker_fee` is the fee the matcher submitted, as a
  quote-asset decimal (makers pay none), and `tx_hash` the settling transaction. NULL means unknown;
  migration 000014 backfilled the fee wherever it was exactly known.
- **Every fill is checked on chain afterwards.** execution-service answers on the broadcast (`WAIT_FOR_RECEIPT=false`),
  so a fill is recorded before it is mined and marked `trade_fills.settlement = 'pending'`. The matcher's settlement
  verifier (`internal/matching/settlement_verifier.go`, every 15 s) marks it `confirmed` on a successful receipt, and
  voids it only on proof it did not settle: a reverted receipt, its nonce used by another transaction, or no node
  (primary or fallback RPC) aware of it 10 minutes after the broadcast. A void puts both orders' filled amounts back (an
  order the fill had completed is cancelled, `settlement_voided`, not reopened), moves a future's reduce-only ledger
  back, moves the row to `trade_fills_voided` and posts `NUMO FILL VOIDED`. Anything unproven waits and is posted once
  at 10 minutes; a perp fill or one on an unlisted series is posted for a person and never voided automatically.
- **Pruning keeps orders that traded.** The API prunes `cancelled` and `expired` orders older than
  `ORDERS_PRUNE_HORIZON` (default 30 days) unless they have fills: the order row is the only link from
  a fill to its owner, which `GET /fills` and `filled_quote` depend on. `filled` orders are never
  pruned.

## Signed withdrawals

`POST /withdrawals` lets a trader withdraw from a subaccount held by Matching, which is every account the app
creates. The trader signs one `WithdrawalModule` action (`data = abi.encode(address asset, uint256 amount)`, amount
in the token's native decimals); this service checks it and forwards it to execution-service's `POST /withdraw`,
which simulates it and submits it through `Matching.verifyAndMatch`. The account stays in Matching throughout.

Every check fails closed: a signature or owner that cannot be read is refused, not waved through.

| Status | Meaning |
| --- | --- |
| 200 | `{ accepted, tx_hash, receipt_status, block_number }`; `receipt_status: "timeout"` means not yet known |
| 400 | malformed, off-policy (module, subaccount 0, signer ≠ owner, expiry past or > 1h ahead, asset, amount 0), or the subaccount is not in Matching |
| 401 | the signature does not authorize the action |
| 403 | Matching records another owner for the subaccount |
| 422 | execution-service refused it; `revert` names the revert its simulation hit |
| 429 | a withdrawal for this owner is in flight, or more than 5 in a minute (per API task) |
| 502 | outcome unknown: check the balance before signing another |
| 503 | not configured, or the chain or signature could not be read |

Env: `WITHDRAWAL_MODULE_ADDRESS` and `EXECUTOR_WITHDRAW_URL` (both required to enable),
`WITHDRAWAL_ASSET_ADDRESSES` (default: the quote asset, `CNGN_SPOT_ASSET_ADDRESS`, `EURC_SPOT_ASSET_ADDRESS` when set,
and the perp's cash and cNGN collateral when configured),
`EXECUTOR_WITHDRAW_TIMEOUT` (default 45s; must exceed execution-service's `WITHDRAWAL_RECEIPT_TIMEOUT_MS`).
Also needs `CHAIN_ID`, `MATCHING_ADDRESS` and `CHAIN_RPC_URL`, whatever `ENFORCE_MATCHING_CUSTODY` says.

## cNGN-PERP

A USDC-settled perpetual on its own stack: a CashAsset over real USDC, its own SRM, security module
and auction (risk-core `CNGN_PERP_STACK.json`), traded through its own TradeModule quoted in that cash
(execution `CNGN_PERP_TRADE_MODULE.json`). Configured by four variables. The TradeModule, CashAsset
and SRM are the venue's shared stack: spot and the future trade through that module and settle in
that cash, and USDC deposits default to it. The asset is the perp's listing alone. Three sets boot:
all four (the perp listed), the shared three without the asset (the perp delisted), or none; any
other set refuses to boot.

**Delisted since 2026-10-21** (production leaves `CNGN_PERP_ASSET_ADDRESS` empty): `/markets` does
not list it, `cNGN-PERP` and `USDCcNGN-PERP` are a `400 unknown_market`, and perp state, funding,
the perp margin check and the position indexer are off. The shared stack runs as before, including
the USDC withdrawal ledger check on its cash and the quote-asset guard on its module.
`CNGN_PERP_CLOSE_ONLY` and `CNGN_PERP_CLOSE_ONLY_MANAGER` describe a listed perp and refuse to boot
without one.

| Env | Source |
| --- | --- |
| `CNGN_PERP_ASSET_ADDRESS` | `CNGN_PERP_STACK.json` `perp` |
| `CNGN_PERP_TRADE_MODULE_ADDRESS` | `CNGN_PERP_TRADE_MODULE.json` `tradePerp` |
| `CNGN_PERP_CASH_ADDRESS` | `CNGN_PERP_STACK.json` `cash` |
| `CNGN_PERP_SRM_ADDRESS` | `CNGN_PERP_STACK.json` `srm` |

Set them on the API **and** the matcher, and set `PERP_TRADE_MODULE_ADDRESS` on execution-service.

- **Orientation.** The UI contract is the engine's own: prices in USDC per cNGN, sizes in cNGN,
  and a UI long is the on-chain long of the cNGN perp (`display_name: "cNGN-PERP"`, base
  `cNGN`, quote `USDC`). Orders carry `order_entry_spec: "cngn_usdc_perp_v1"` and a `ui_intent`
  (`side`, `price`, `size`) that the venue checks against the engine fields as the identity
  (`engine_side_policy: same_as_ui`, `engine_price = ui_price`, `engine_amount = ui_size`); an
  intent signed for one market's spec is refused on the other's. Spot is the same contract under
  `cngn_usdc_spot_v1` (`display_name: "cNGN-USDC"`). The `spot_contract` echo on orders, fills and
  trades gives the engine order at the UI's scales (price at ten places, size at six) with a
  `balance_delta`: a buy of S at P is cNGN +S and USDC −S×P, a sell the reverse (for the perp, the
  exposure a fill opens).
- **Module.** A perp order must name the perp module; a spot order the spot module. The matcher
  verifies at boot that the perp module's `quoteAsset()` is `CNGN_PERP_CASH_ADDRESS`.
- **Closed until enabled.** The stack deploys with position cap 0 and the module not allowlisted,
  and the matcher skips the perp until `Matching.allowedModules(module)` is true and
  `perp.totalPositionCap(srm)` is above zero. It re-reads both every 30s and treats an unreadable
  gate as closed. Orders are accepted and rest while the market is closed. `/markets` reports
  the gate as `perp.trading_enabled` and the cap as `perp.position_cap`. The enable is a separate,
  final vault action (`risk-core/scripts/ops/propose_perp_enable_batch.py`), gated on live feeds, a
  live keeper, a seeded SecurityModule and a two-sided quote.
- **Perp close-only (`CNGN_PERP_CLOSE_ONLY=true`).** The whole perp, whatever the manager: every perp order
  is taken as reduce-only (refused at intake unless it reduces the account's position, as `reduce_only`
  is), and the matcher holds every perp leg to its position at each fill, so an order resting from before
  the switch cannot open one either. `/markets` shows `perp.close_only`. For a perp with no market maker
  to exit against. Exits stay open. **Leaving close-only is blocked** until numofx/trading-app#131 is
  fixed: with a perp configured and `CNGN_PERP_CLOSE_ONLY` not `true`, the api, matcher and migrate
  binaries refuse to boot and log why, unless `CNGN_PERP_REOPEN_ACK=trading-app-131` is also set. The
  guard is in the service, so it holds on every deploy path. The local venue sets the ack, because its
  anvil perp opens positions.
- **Close-only manager (MarginEngine cutover).** `CNGN_PERP_CLOSE_ONLY_MANAGER` names a manager being
  wound down, the old perp SRM once MarginEngine takes over. A perp fill is crossed for an account under
  it only if it reduces that account's position (no opening, no flipping); its IM is the chain's to check.
  The account's manager is read once from `SubAccounts.manager` and cached (it cannot change). Unset,
  nothing is close-only and no manager is read. It must not be `CNGN_PERP_SRM_ADDRESS`, which on the
  cutover day names the engine, as do `margin_manager_address` and the deposit manager.
- **Pre-trade check.** Not the spot funding check (full notional, buyer only) but a margin check on
  both sides: IM surplus now, minus the price-vs-mark leg, the taker fee and the initial margin the
  fill adds. Reducing a position is always allowed. Fails open on RPC errors, like the funding check;
  the SRM is the enforcement.
- **`/markets`** adds a `perp` object for the perp: mark and index in USDC per cNGN
  (`mark_price`/`index_price` at 18 places, `mark_price_ui`/`index_price_ui` at ten), the hourly
  funding rate (`funding_rate_1h`; `ui_long_funding_rate_1h` is the same number — positive means
  the long, long cNGN, pays), open interest, margin rates, max leverage, and the module/cash/SRM to
  sign and deposit for.
- **`GET /positions?subaccount_id=N`** returns the account's perp position from chain:
  `engine_position` (signed, cNGN), `ui_side` (`long` when positive), `ui_size` (|position| in
  cNGN), `ui_notional_usdc` (that size at the index), `mark_price_ui`/`index_price_ui`, unrealized
  PnL, IM/MM surplus and an estimated `liquidation_price_ui` in USDC per cNGN.

  Dated-futures positions are listed separately under `futures`, one entry per listed series the
  account holds (a flat account gets an empty array): `market`, `sub_id`, `status` (`trading`,
  `closing` once past last trade time, `settled`), signed `contracts`, `side` (`long` is long USDC
  and gains when the naira weakens), `notional_usdc` (contracts x contract size), the series'
  `mark_price` in cNGN per USDC and its `mark_updated_at`, and `pending_vm_cngn`. Variation margin
  accrues at each mark and is realised into cash at each settlement (when the manager next touches
  the account); `pending_vm_cngn` is the chain's `getPendingVM`, what has accrued since, positive
  owed to the account. The account's margin under the MarginEngine covers every series and the cNGN
  it holds, so it is reported once, as `futures_account.im_surplus_usd`/`mm_surplus_usd`, and only
  for an account under the engine. A futures read that fails leaves that field out (absent is
  unknown, not zero) and the response is still served. The perp and the futures are read
  independently: a perp read that fails leaves `positions` and `accounts` out (absent, not empty,
  which would read as flat) and names the failure in `perp_error`, and the futures are still
  served. With no future listed there is nothing else to serve, and a perp failure is a 502 as
  before. Only an account under the perp's SRM (or `CNGN_PERP_CLOSE_ONLY_MANAGER`) can hold the
  perp, so the account's manager is read first and any other account, such as every MarginEngine
  account and so every futures holder, gets `positions: []` and `accounts: []`: no perp account,
  not a failure. `perp_error` therefore means a perp read that genuinely failed.

## cNGN future

A cash-settled cNGN future: a `FutureAsset` series under the MarginEngine (risk-core
`MARGIN_ENGINE.json`), quoted in cNGN per USDC, one contract 1,000 USDC, traded on the perp's
TradeModule and settled in the perp's cash. Listed as `USDC-cNGN-<DDMONYY>` (for example
`USDC-cNGN-31DEC26`) under `(asset_address, sub_id)`, where the sub id is the expiry. Enabled by three
variables, all or none, and only beside the shared stack (the perp's TradeModule, CashAsset and SRM;
the perp itself may be delisted) and `CHAIN_RPC_URL` — anything else refuses to boot:

| Env | Source |
| --- | --- |
| `CNGN_FUTURE_ASSET_ADDRESS` | `MARGIN_ENGINE.json` `future` |
| `CNGN_FUTURE_EXPIRY` | `MARGIN_ENGINE.json` `expiry` (unix seconds; also the sub id) |
| `CNGN_FUTURE_MANAGER_ADDRESS` | `MARGIN_ENGINE.json` `manager` (the engine) |

Set them on the API **and** the matcher.

- **The fill band.** `FutureAsset` refuses a fill priced more than `markIndexBand(expiry)` from the
  index (`1e36 / indexFeed.getSpot()`), and so does the venue, with the same integer test
  (`internal/futures`): the API refuses an order whose signed limit is outside the band now (422
  `fill_band: …`), and the matcher re-checks every fill's on-chain price against a read at most 2s old,
  holding back a resting order the index has moved away from (backoff, as `FA_FillOutsideIndexBand`).
  A stale index (`BLF_DataTooOld`) or an unreadable band refuses both: the chain cannot settle a fill
  then either. `/markets` reports `fill_band_enforced: true` and, while the band can be read,
  `fill_band_low` / `fill_band_high` (cNGN per USDC); the enable batch's `fills` gate checks them
  against the chain.
- **Accounts.** Only accounts under the MarginEngine can hold the future (`MW_UnknownManager`
  otherwise); the API refuses an order from any other account.
- **Fees.** 25 bps taker, 0 maker, of the notional: contracts × 1,000 USDC, so 2.5 USDC a contract
  whatever the price. A taker's signed `worstFee` must be at least `2.5e18`. The matcher reads
  `contractSize()` from the chain for every fee and refuses to start if the registry's differs.
- **Closed until enabled.** The matcher skips the series until the TradeModule treats it as a dated
  future (`isDatedFutureAsset`, the enable batch's last action), the engine has a position cap on it,
  the engine is not paused, and it is before the series' last trade time. Orders rest while it is
  closed; after the last trade time none are accepted. `/markets` reports the gate as
  `future.trading_open` and why as `future.trading_closed_reason`.
- **Margin pre-check, per order.** Before submitting, the matcher checks each account against the
  engine's IM: `getMargin(account, true)` less the IM the fill adds (contracts beyond the old
  |position| × 1,000 USDC × the futures IM rate) and the taker's fee, plus any VM gain at the fill.
  It is optimistic (no depeg penalty, a gain at par, a loss ignored), so a refusal is one the engine
  would make, and only fills the engine treats as adding risk are checked: an account can always
  reduce. The short account's order, not the pair, is held back for 30s from every counterparty, so
  the walk passes over it and nothing behind it waits. Refused 3 times in a row, at least a minute
  after the first, it is cancelled with `cancel_reason: insufficient_margin`. A fill or a pass resets
  the count. A revert the pre-check did not foresee cannot say which side was short, so it backs the
  pair off and cancels nothing.
- Not on `/integrations/*`, which serve spot-style pairs.

### More series: `FUTURE_SERIES` (MarginEngine v2)

`FUTURE_SERIES` is a JSON array of further series, listed after the `CNGN_FUTURE_*` one; unset, the
venue lists exactly what it did. Each series is keyed by `(asset_address, sub_id)`, never by expiry
alone, and read through its own reader everywhere: `/markets` (band, mark, contract state,
`trading_open`), order admission (band, last trade time, settled, the engine), reduce-only, the
matcher's gate, band, fee, margin pre-check and fill mark, and `/positions`. v1's
`USDC-cNGN-30NOV26` and v2's `cNGN-30NOV26` share an expiry on different assets and engines.

```json
[{"asset_address": "0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75", "expiry": 1796047200,
  "manager_address": "0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950", "kind": "linear",
  "base_asset": "cNGN", "contract_size": "1000000"}]
```

| Field | |
| --- | --- |
| `asset_address`, `expiry`, `manager_address` | the FutureAsset, its series' expiry (the sub id), the engine whose accounts hold it |
| `kind` | `inverse` (v1: cNGN per USDC, the index `1e36 / getSpot()`, a USDC contract, VM in cNGN) or `linear` (v2: USDC per base, the index `getSpot()`, a base contract, VM in USDC) |
| `base_asset` | `cNGN`, `EURC`: a linear series is `<base_asset>-<DDMONYY>`; an inverse one is always cNGN, `USDC-cNGN-<DDMONYY>` |
| `contract_size` | whole units a contract (`1000000` cNGN for `cNGN-30NOV26`); the matcher refuses to start if the chain's differs |
| `amount_scale` | optional: the signed amount of one `desired_amount` unit. Default one whole unit of the contract's denomination, `1e18 / contract_size` (1e12, 1 cNGN, for `cNGN-30NOV26`; v1's 1e15 is 1 USDC by the same rule) |
| `symbol` | optional override of the derived symbol |
| `close_only` | optional: every order is taken as reduce-only, and resting orders are held to their position at match time |

`CNGN_FUTURE_CLOSE_ONLY=true` makes the `CNGN_FUTURE_*` series close-only the same way. Two series may
not share an `(asset, expiry)` or a symbol. On a linear series `/markets` reports
`future.contract_size` and `future.contract_size_asset` in place of `future.contract_size_usdc`,
`/positions` reports `pending_vm_usdc` in place of `pending_vm_cngn` and `notional_usdc` at the
mark, and `/fills` reports `vm_usdc` in place of `vm_cngn`; a close-only series shows
`future.close_only: true`. The taker fee is the series' `taker_fee_bps` (15 on cNGN-30NOV26, 5 on
EURC-30NOV26 since 2026-10-31), of contracts × contract size × the fill price; v1's series, from
`CNGN_FUTURE_*`, is 25. There is no default. Terraform refuses to plan a series without one. One that
reaches markets-service anyway does not stop it, since that would stop every market: at startup the api
and the matcher read `totalPosition(engine)` on its FutureAsset, drop the series if it is flat
(`future_series_unpriced_skipped`), and otherwise, or if the read fails, list it close-only at a fee of 0
(`future_series_unpriced_close_only`). Both are logged at ERROR. An account
is under one manager, so `futures_account` is its margin under whichever listed engine it is under.
Terraform: `future_series` and `cngn_future_close_only` (`infra/aws/variables.tf`), both absent from
the task definitions until set.

## OnchainBook fills

risk-core's `OnchainBook` (Stage 2 of EURC-30NOV26, spec Part B) fills takers against makers' oracle-pegged splines on
chain, with no order and no matcher. Its fills trade the same series, so the matcher indexes them onto the same tape:
`/trades`, candles, the 24h stats and the public `trades` stream count both.

- **What is written.** Each `Fill` event is one `trade_fills` row with `source = 'book'`, at its block's time: price in
  USDC per base, size in the series' order units (`amount / amount_scale`), `taker_fee` in USDC, `tx_hash`, and the
  taker's and maker's subaccounts. It has no order ids (`taker_order_id` and `maker_order_id` are empty, and omitted from
  `/trades`), so it is in nobody's signed-order history (`/fills`). Each `TakeExecuted` is a `book_takes` row (filled,
  average price, fee including any priority tax, and its number of fills). Trades carry `source` (`matching` or `book`)
  on `/trades` and on the stream.
- **How.** `internal/matching/book_indexer.go`, one instance per configured book inside the matcher, each with its own
  cursor and market cache (a book's market ids are its own). Every 5 s it reads the book's logs up to
  20 blocks behind the head, in ranges of 2,000 blocks, and writes each range in one transaction with its cursor
  (`book_index_cursor`). A row is keyed by its transaction and log index, so re-reading a range writes nothing twice.
  The first run starts at the book's `<NAME>_START_BLOCK`.
- **Fails closed.** A range is not written, and the cursor does not move, when a take's fills do not add up to its
  `filled`, charge more than its fee, or have no `TakeExecuted` after them, or when a book market trades a series that
  `FUTURE_SERIES` does not list. The error is logged (`book_indexer_tick_failed`) and shown on the matcher's `/healthz`
  as `book_indexer.last_error`, with the lag in `book_indexer.lag_blocks`. `book_indexer` is the first configured
  book; `book_indexers` lists every book's, with its address.
- **Resting orders (OnchainBook v3).** The same indexer reads `OrderPosted`, `OrderFilled`, `OrderChanged` and
  `OrderRemoved` (earlier books emit none) into `book_orders`, each order's state (`open` rows are a market's resting
  depth and an account's Open Orders: `Repository.OpenBookOrders`), and `book_order_events`, every event. They are
  written in the range's transaction with its fills and cursor. A resting fill is on the tape as any book fill (its
  `Fill`); `book_order_events` ties it to the order. Also fails closed: an event the stored orders cannot explain (a
  fill or change of an order not open, more than it has left, at another price or for another account; a cut in place
  that grows it; a replacement never posted; an order id posted twice), or an account's `OrderFilled` amounts that do
  not sum to the take's `Fill` for it. Order ids are per book market, so the key is (book, market, order).
- **Not the perp ledger's "venue fill".** The reduce-only ledger skips a `BalanceAdjusted` in a transaction the matcher
  settled; a book transaction is not one (`source = 'matching'` only).

Config, per book, each address with its deploy block (required with it):

| Book | Address | Start block |
|---|---|---|
| v1, EURC-30NOV26 | `ONCHAIN_BOOK_ADDRESS` (from `ONCHAIN_BOOK.json`) | `ONCHAIN_BOOK_START_BLOCK` |
| v2, spec C4 | `ONCHAIN_BOOK_V2_ADDRESS` (from `ONCHAIN_BOOK_V2.json`) | `ONCHAIN_BOOK_V2_START_BLOCK` (its `deployBlock`) |
| v3, resting orders (not deployed) | `ONCHAIN_BOOK_V3_ADDRESS` | `ONCHAIN_BOOK_V3_START_BLOCK` |

Either, both or neither may be set; neither indexes nothing. The same address under both names is refused.

### Reading resting orders

- **`GET /book-orders?subaccount_id=`** `[&symbol= | &asset_address=&sub_id=][&status=open|closed|all][&limit=1..500]`:
  an account's orders on the indexed books, newest first; `open` by default. Each carries its book, `market_id` and
  `order_id` (the key: ids are per book market), the series' `market` symbol, side, price, `size` and `remaining` in
  order units (as `/trades`), `remaining_contracts`, `reduce_only`, `expires_at` (null: none), `status`,
  `replaced_by`, `posted_at`, `closed_at`. Public, unlike `/orders`: the book's events are readable by anyone on chain.
  The app finds a wallet's accounts with `/custodian/accounts`. An open order past its own expiry stays listed as
  open (the book removes it only when a take reaches it); `expires_at` says so. 404 when no book is indexed.
- **`GET /book-depth`** gains `resting`: the series' open, unexpired resting orders on its book as price levels
  (`price`, `contracts`, `orders`), up to 20 each side, bids highest first, asks lowest. The ladder beside it already
  counts them (the book's `quote()` walks splines and resting orders together); `resting` shows them level by level.
  Absent for a book not indexed for orders (books before v3 have none). The book can show crossed: a resting order may
  sit across a spline's quote, which nothing matches against it.

Both read the indexer, so they trail the chain by its confirmation depth (about 20 blocks); the ladder is read live.

## Configuration

Copy `.env.example` into your own environment and set the required values.

Important values:

- `DATABASE_URL`
- `API_ADDR`
- `MATCHER_POLL_INTERVAL`
- `CHAIN_ID`
- `MATCHING_ADDRESS`
- `TRADE_MODULE_ADDRESS`
- `CNGN_SPOT_ASSET_ADDRESS`
- `EURC_SPOT_ASSET_ADDRESS` — the EURC-USDC escrow; empty (the default) leaves EURC-USDC unlisted
- `SPOT_MARGIN_MANAGER_ADDRESS` — the manager both spot markets' accounts live under (the MarginEngine)
- `CASH_ASSET_ADDRESS` — CashAsset contract, for the pre-trade funding check
- `ENFORCE_FUNDING_CHECK` — default `true`

The pre-trade funding check needs `CASH_ASSET_ADDRESS`, `MATCHING_ADDRESS` and `CHAIN_RPC_URL`.
**With `ENFORCE_FUNDING_CHECK=true` and any of them missing, the service refuses to start in
production** — an inert guard is invisible from the outside, and a missing variable must not be the
difference between it running and not. Any `APP_ENV` other than `dev`/`development`/`local`/`test`/
`ci` counts as production, so a typo fails safe. To run without the check, set
`ENFORCE_FUNDING_CHECK=false` deliberately. Outside production it logs `funding_check_inert` and
continues.
- optionally `EXPECTED_ORDER_OWNER`
- optionally `EXPECTED_ORDER_SIGNER`



The spot market is only enabled when `CNGN_SPOT_ASSET_ADDRESS` is set. The registry resolves the
instrument by exact `(asset_address, sub_id)` and exposes the canonical market symbol
(`cNGN-USDC`, base-quote: cNGN priced in USDC). Human-readable pair formatting remains in display
fields such as `display_name` and `display_label`.

Every endpoint that takes a `symbol`, `market` or `ticker_id` resolves it through one exact-match
lookup (`instruments.Registry.Resolve`): the canonical symbol, a deprecated alias, or
`asset_address:sub_id`. Anything else is a `400 unknown_market` naming the accepted identifiers;
nothing falls back to another market. Spot's identifier before the rename, `USDCcNGN-SPOT`, is
accepted as a deprecated alias: the response names the market canonically and carries
`Deprecation: true` and `X-Canonical-Market`. The perp's, `USDCcNGN-PERP`, is no longer an alias
(removed with the perp's delisting) and is an unknown market like any other.

- `contract_type=spot`
- `settlement_type=spot`
- `base_asset_symbol=cNGN`
- `quote_asset_symbol=USDC`
- `order_entry_spec=cngn_usdc_spot_v1`: prices in USDC per cNGN, sizes in cNGN, buy = buy cNGN

### EURC-USDC

A second spot market, listed only when `EURC_SPOT_ASSET_ADDRESS` is set (set it on the API **and** the
matcher). EURC (Base `0x60a3…db42`, a Circle FiatToken, 6 decimals) is held in its own
WrappedERC20Asset escrow (18dp internal balances) under the same MarginEngine
(`SPOT_MARGIN_MANAGER_ADDRESS`), traded through the same `TRADE_MODULE_ADDRESS` against the same
quote asset as cNGN-USDC, so the funding check and the pause gate apply to it unchanged.

- `contract_type=spot`, `settlement_type=spot`, `base_asset_symbol=EURC`, `quote_asset_symbol=USDC`
- Prices in USDC per EURC (~1.12), sizes in whole EURC: `amount_scale` 1e18 (`desired_amount` 1 = 1 EURC),
  tick 1e-18, `min_size` / `amount_step` 1. Direct and linear: a UI buy is an engine buy, nothing inverts.
- **No `order_entry_spec`.** Orders are taken in engine units only; a `ui_intent` is refused, and
  orders, fills and trades carry no `spot_contract` echo. `ui_price_decimals` 5 / `ui_size_decimals` 6
  are the places the integrations endpoints round to (cNGN-USDC: 10 / 6, the echo's).
- Fees from the registry like every market: 5 bps taker, 0 maker (cNGN-USDC stays at 25).
- Deposits are a `DEPOSIT_ASSETS` entry (`<escrow>:EURC:<minimum in 6-decimal units>`); withdrawals
  default to including the escrow. EURC has no permit path here: approve the DepositModule on chain.
- `EURC_SPOT_ASSET_ADDRESS` must be an address of its own; the service refuses to start if it is
  another market's asset or the quote asset.

If `EXPECTED_ORDER_OWNER` or `EXPECTED_ORDER_SIGNER` are set, the API rejects orders whose declared owner/signer do not match those configured addresses. The API also validates that `action_json.owner`, `action_json.signer`, `action_json.subaccount_id`, and `action_json.nonce` match the stored order fields.
With `ENFORCE_ACTION_DATA_INVARIANTS=true` (default), the API also rejects orders unless:

- `action_json.data.asset` matches `asset_address`
- `action_json.data.subId` matches `sub_id`
- `action_json.data.isBid` matches `side`
- `action_json.data.limitPrice` and `action_json.data.desiredAmount` are on the same canonical scale as normalized engine fields

Custody requirement for onchain execution:

- Orders submitted for `verifyAndMatch` must reference subaccounts already deposited into `Matching`.
- API pre-submit guard (enabled by default) checks both:
- `SubAccounts.ownerOf(subaccount_id) == MATCHING_ADDRESS`
- `Matching.subAccountToOwner(subaccount_id) != 0x0000000000000000000000000000000000000000`
- If these checks fail, order submit is rejected before persistence/executor.

Relevant env:

- `ENFORCE_MATCHING_CUSTODY=true`
- `ENFORCE_ACTION_DATA_INVARIANTS=true`
- `MATCHING_ADDRESS=0x...`
- `CHAIN_RPC_URL=https://...` (required when custody guard is enabled and matching is configured)

### Order Signature Verification

The API rebuilds the EIP-712 digest `ActionVerifier` checks on-chain and recovers the signer from
`signature`. A signature that does not authorize the action can never settle, so without this the
order rests on the book as depth that cannot trade until it expires, and the matcher retries it on
the backoff schedule the whole time.

Contract signers are handled: when local recovery does not match, the signer is checked for code
and, if it has any, `isValidSignature` is called per ERC-1271 — mirroring
`SignatureChecker.isValidSignatureNow` in `ActionVerifier`. Session-key authorization
(`signer != owner`) is not checked here; it stays an on-chain concern.

Relevant env:

- `ENFORCE_ORDER_SIGNATURES=false` (default) — signatures are always checked and logged; this flag
  decides whether a bad one is rejected. Keep it off until the logs show a clean run against real
  traffic, since a digest that does not match the contract would reject every order.
- `CHAIN_ID` and `MATCHING_ADDRESS` — the EIP-712 domain. Verification is skipped entirely if
  either is unset.
- `CHAIN_RPC_URL` — only needed to resolve contract signers.

Log lines to watch:

- `order_signature_invalid` — the signature did not authorize the action
- `order_signature_unverifiable` — the check could not complete (for example an RPC failure), which
  never rejects, even when enforcing

`EXECUTOR_URL` is the endpoint for a separate executor process, likely implemented in
TypeScript with `viem`, that performs simulation and submits `verifyAndMatch(...)`.

`EXECUTOR_MANAGER_DATA` lets the matcher attach the exact `manager_data` hex required by the
executor call. If the blob is too large for an env var, set `EXECUTOR_MANAGER_DATA_FILE`
instead. That file may contain either the raw hex string or a JSON object with a
`manager_data` field.



Expected request body:

```json
{
  "market": "BTCUSDC-CVXPERP",
  "asset_address": "0x...",
  "module_address": "0x...",
  "maker_order_id": "maker-order-id",
  "taker_order_id": "taker-order-id",
  "actions": [
    {
      "subaccount_id": "123",
      "nonce": "1",
      "module": "0x...",
      "data": "0x...",
      "expiry": "1710000000",
      "owner": "0x...",
      "signer": "0x..."
    }
  ],
  "signatures": ["0x..."],
  "order_data": {
    "taker_account": "123",
    "taker_fee": "0",
    "fill_details": [
      {
        "filled_account": "456",
        "amount_filled": "1000000000000000000",
        "price": "78000000000000000000",
        "fee": "0"
      }
    ],
    "manager_data": "0x..."
  }
}
```

The executor may return an empty `2xx` response or JSON like:

```json
{
  "accepted": true,
  "tx_hash": "0x..."
}
```

## Development

Expected local stack:

- Go 1.24+
- PostgreSQL 16+

Suggested flow:

1. Start Postgres.
2. Apply migrations:

```bash
go run ./cmd/migrate
```
3. Run the API:

```bash
env $(cat .env.example | xargs) go run ./cmd/api
```

4. Run the matcher:

```bash
env $(cat .env.example | xargs) go run ./cmd/matcher
```

For a cleaner local env, export the variables from `.env.example` or use your usual dotenv tooling.

## Deploy (AWS ECS)

Railway is no longer used (`railway.toml` is a leftover). The service runs on ECS in the `numo-exchange` cluster as
`markets-service` and `matcher` (one image, two binaries), with migrations in the separate `migrate` task definition.

1. `infra/aws/build-and-push.sh` builds HEAD (clean tree only) and pushes `numo-exchange/markets:<sha12>` to ECR.
2. Set `image_markets`'s default in `infra/aws/variables.tf` to it, with the rollback image in the comment above.
3. `terraform plan -out=...`: expect only the markets, matcher and migrate task definitions (the image) and the two
   services.
4. Apply through `infra/aws/with-matcher-mute.sh terraform apply <plan>`: the matcher is replaced stop-before-start
   (~70s without a heartbeat), and the script mutes matcher-dead until the old task is STOPPED and the heartbeat is
   fresh.
5. Read the change back on api.numofx.com, then record it in `contracts/risk-core/scripts/ops/OPS_BOX_CHANGES.md`
   and commit `variables.tf`: its defaults are the deployed values.

`DATABASE_URL` comes from SSM through the task definition (`infra/aws/ecs.tf`).

### EOA-Owned Order Submission

For an EOA-owned deployment, set:

```dotenv
EXPECTED_ORDER_OWNER=0xC7bE60b228b997c23094DdfdD71e22E2DE6C9310
EXPECTED_ORDER_SIGNER=0xC7bE60b228b997c23094DdfdD71e22E2DE6C9310
```

Then submit orders whose top-level fields and `action_json` agree on:

- `owner_address` / `action_json.owner`
- `signer_address` / `action_json.signer`
- `subaccount_id` / `action_json.subaccount_id`
- `nonce` / `action_json.nonce`



### Namespace Separation For Cancels

Service-tagged cancels (`/orders/cancel` requests with `service`) are blocked for protected
order namespaces so bot sweeps cannot cancel manual/smoke/validation orders.

- `CANCEL_PROTECTED_ORDER_ID_PREFIXES=validation:,smoke:,manual:`

Manual cancels without a `service` tag are still allowed.

### Production Smoke: Deposited APR Cross

Use the built-in smoke script to run the exact deposited cross flow (`ask 0.001 @ 1390`,
`buy 0.001 @ 1391`) with real signed orders and assert `/trades` increments:

```bash
PRIVATE_KEY=0x... \
./scripts/smoke_deposited_cross.sh
```

The script submits namespaced order IDs (`smoke:spot:...`) so they stay separated from bot order
namespaces and cancel sweeps, and then verifies terminal order state through `GET /orders/{order_id}`.


