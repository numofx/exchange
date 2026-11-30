# On-chain FIFO book: scope (draft, 2026-11-19)

Resting limit orders on the OnchainBook, merged with makers' splines in one `take`: the B13 constraint in
`eurc-usdc-futures-spec.md` and roadmap item 6, scoped against two references. Perpl
(docs.perpl.xyz/exchange/order-book) for the EVM data structures; Phoenix
(docs.phoenix.trade/phoenix/matching-engine/fifo-order-book, spline-liquidity) for the semantics. Target: a series
after 30NOV26; the deployed books are immutable, so this ships as a new book with a new series.

**Status (2026-11-30): phase 2 built in the source, not deployed, not audited**, with app users' resting orders going
through the deployed BookCustodian's action modules (the book is its own module, `onAct`). See "Built" at the end.
Phases 3 (services and app) and 4 (audit, rehearsal, deploy) are not started. The deployed v1
and v2 books and their makers are untouched: this changes `src/periphery/OnchainBook.sol`, which only a new deployment
uses.

## What exists today

- `OnchainBook` (risk-core/src/periphery): splines only. Allowlisted makers post curves (`setCurve`,
  `registerMaker`, `updateSplines`); anyone takes (`take`, `quote`). No function places or cancels a resting order.
- App users trade through `BookTakeModule` (2026-11-19): a signed take for an account `Matching` holds, submitted by
  the executor. Take-only: a limit order is fill-or-kill.
- The matcher (markets-service) is an off-chain FIFO book. It still accepts futures orders, but no maker quotes
  there, and its orders never meet the on-chain curves.

## Three constraints that decide the design

### 1. Custody: a resting order from a `Matching` account cannot be filled

A fill moves the maker's position and cash, so the book needs the maker account owner's permission at fill time.
`Matching` holds every app user's account and has no approve function (`Matching.sol`, `SubAccountsManager.sol`):
it lends an account to a module only inside a `verifyAndMatch` call that the account's owner signed. A taker's
`take` runs long after the maker posted, with no maker signature in it, so the book cannot settle against a
`Matching` account. This is not a bug to patch: `Matching` is immutable, and the gap is structural.

Options:

| | How | Cost |
|---|---|---|
| **A. A book custodian** (recommended) | A new contract holds app users' accounts instead of `Matching`. It approves the allowlisted books on `SubAccounts` once, and executes user-signed (EIP-712) post, cancel, change, take and withdraw, relayed by the executor. The user keeps an exit: withdraw the account to their wallet at any time. | One new custody contract (the most sensitive code in the system) and a migration of each user's account out of `Matching` (`requestWithdrawAccount` → deposit to the custodian). Futures then stop depending on `Matching`. |
| B. Self-custody | Accounts owned by the user's wallet, `setAssetAllowances` to the book, the user sends their own transactions. | No longer gasless. Privy email wallets hold no ETH; fixing that is ERC-4337 smart wallets with a paymaster, a vendor integration. |
| C. Pre-signed resting orders | Makers sign `Action`s; the executor bundles them into a take so `Matching` lends their accounts. | The executor chooses which resting orders fill: off-chain matching again. Rejected: it is the matcher we are replacing. |

Self-custodied accounts (market makers, integrators, routers) can rest orders directly under any option.

### 2. Gas: settlement, not the book, is the cost

Measured (B10): a take settles each counterparty account through `SubAccounts` and the engine's margin hook at
~610k gas; the book's own logic is small. Perpl's ~100k post-and-cancel keeps balances inside the book; ours stay
in the shared margin accounts on purpose (positions usable by lenders, C0 items 4 and 5). A FIFO book of many small
makers multiplies counterparties, so:

- Settle once per counterparty account per take, whatever the number of its orders filled (as splines are now).
- Cap distinct counterparties per take (Phoenix's `match_limit`, counted per account here): 8 gives a worst take of
  ~5.5M gas on Base.
- **Measure first** (B13 already asks): one `submitTransfers` carrying every fill of a take, against one batch per
  counterparty. If the engine's per-account check dominates either way, the cap is the lever; reserving margin for
  resting orders in the engine (Phoenix's model, out of scope here) is the larger one.

Post, cancel and change touch only the book (no settlement): ~60–120k gas, in Perpl's range.

**Measured 2026-11-19 (phase 0)**, `test/fork/SettlementBatchGasFork.t.sol`: N makers each sell the taker one
cNGN-30NOV26 contract on the live MarginEngine v2 (block 59,357,000), every account cold, the taker's 15 bps fee to
account 22 with each fill. Settlement gas only (the book's walk is extra):

| Counterparties | One batch each (`_settle` today) | One batch for the take | Saved |
|---|---|---|---|
| 1 | 846k | 836k | — |
| 2 | 1.41M | 1.21M | 14% |
| 4 | 2.54M | 2.00M | 21% |
| 8 | 4.80M | 3.71M | 23% |

- Each further counterparty: ~564k today, ~411k batched. Batching drops the taker's repeated margin check (~150k); the
  remaining ~410k is the counterparty account's own check, removable only by reserving margin in the engine.
- At Base's 0.006 gwei: 8 counterparties ~0.000022 ETH, 16 ~0.000042 ETH (~$0.13 at $3k). Gas does not rule FIFO
  out on the current engine. **No engine change for v1.**
- **Decision:** settle a take in one batch; cap distinct counterparties at 16 (~7M gas settled). One failing
  counterparty reverts a whole batch, so on a revert the take falls back to per-counterparty batches with today's
  skip-and-re-plan (B5a), paying the ~150k each only when something fails.

### 3. Size: the book is at the contract size limit

`OnchainBook` is 23,563 bytes of runtime code; EIP-170 allows 24,576. The FIFO code cannot be added inline. Put it
in an external library (`FifoBookLib`, called by `DELEGATECALL`, storage stays in the book), so one `take` can walk
splines and resting orders together without a cross-contract call per level.

## Design (B13, with the references' choices)

**Structures** (Perpl):
- Per side, a three-level bitmap tree of 256-bit words over price ticks (16.7M levels; cNGN at a 1e-8 tick is
  ~68,700, EURC at 1e-6 ~1.1M): next better or worse price in O(1) words.
- Order slots from a two-level bitmap (65,536 per market), reused on cancel or fill.
- One storage slot per order: account id, remaining lots, price tick, expiry, flags, and prev/next slot ids (a
  doubly linked FIFO list per level, head and tail per level).
- Per account, its order slots per side (cap below), for cancel-all and to drop an account's orders when it fails.

**Semantics** (Phoenix):
- Price, then time. At an equal price, splines fill before resting orders, up to the next resting price; a worse
  spline never jumps a better resting order.
- Order types: `Limit` (rests after crossing), `PostOnly` (rejected if it would take; no sliding in v1),
  `ImmediateOrCancel` (today's `take`), `FillOrKill` (`minFill` = amount), reduce-only (clamped to the position at
  fill time, cancelled when flat), expiry by timestamp. Change (amend) as Perpl: a smaller size keeps priority, a
  larger size or new expiry moves to the back.
- Self-trade: today's `Abort` and `DecrementTake`, plus `CancelResting`.
- Limits: 64 resting orders per side per account per market (Phoenix); a minimum order size; a market-wide order cap
  below 65,536.

**Failure at fill time.** The engine does not reserve margin for resting orders, so a counterparty can fail its
check when hit: the take skips it, cancels that account's orders on the levels it touched, and re-plans, as it
already does for a failing maker (try/catch per counterparty, B5a). Post checks the account is under the series'
engine, has granted the book its allowances and holds initial margin for the order, but cannot guarantee it later.

**Stale orders** (Perpl): an order with an expiry pays a recycling fee, refunded on cancel or full fill; a taker who
walks into an expired order clears it and keeps the fee. No keeper, no off-chain hand on the book. Every order dies
at the series' last trade time; a new series is a new market.

**Fees.** Taker fee as now. Resting makers pay 0 (as splines), no rebate in v1.

## Off chain

- **Custodian relay** (option A): post, cancel, change and take as signed actions through markets-service and the
  executor, as `BookTakeModule` takes are today. The venue pays ~100k gas a post, so the budget, a per-owner rate
  limit and the minimum order size matter more than for takes.
- **Indexer**: `OrderPosted`, `OrderCancelled`, `OrderChanged` and fills into the venue's order history and tape.
- **Depth**: an L2 view read from the book's levels, merged with the spline ladder `/book-depth` serves now.
- **App**: limit orders rest; Open Orders lists them; cancel and amend; the migration of each user's account to
  the custodian.

## Phases and effort

| | Work | Estimate |
|---|---|---|
| 0 | Measure: one batch vs per-counterparty settlement on a fork; set the counterparty cap and gas floor | 1–2 days |
| 1 | Custody (option A): the custodian, its signed actions and exit, fork tests, review | ~1 week |
| 2 | `FifoBookLib` and OnchainBook v3: structures, post, cancel, change, merged `take`/`quote`, failure handling, recycling; unit, invariant and fork tests, every guard broken and restored, gas snapshots | 2–3 weeks |
| 3 | Services and app: relay, indexer, depth, Open Orders, migration flow | 1–1.5 weeks |
| 4 | External audit of the custodian and the book; fork rehearsal; deploy for the next series | audit lead time |

About 5–7 weeks of build before an audit. The current series expire on 30 Nov; this is for a later one.

## Decisions for the owner

1. Custody: A (book custodian, recommended), B (self-custody, user pays gas) or both.
2. Who pays for posts: the venue (gasless, rate-limited) or the user.
3. Equal-price priority: splines first (Phoenix, proposed) or resting orders first.
4. Maker incentive: zero fee (proposed) or a rebate.

## Built (phase 2, 2026-11-30)

Owner decisions 3 and 4 taken as proposed: **at an equal price splines fill first**; **resting makers pay no fee**.
Decision 1: option A, and **no new custodian is needed.** The deployed BookCustodian has `act`: a wallet (or its
trading key) signs an action for an allowed module with SubAccounts grants, and `persist` keeps the grants "(a resting
order)" until spent, `clearGrants` or `exit`. The grant goes to the module and the book settles the fills, so the book
is the module: `OnchainBook.onAct` (below). An earlier draft of this section said a new custodian was needed; that was
wrong (corrected 2026-11-30). Self-custodied accounts (makers, routers) rest orders directly. Decision 2 (who pays for
posts) is the relay's, phase 3.

**Through the custodian** (`onAct`, test: `test/periphery/OnchainBookCustodian.t.sol` against the real BookCustodian):

- To enable: queue the new book as `Kind.Book` (takes) and `Kind.Module` (orders), and `Kind.KeyModule` if trading
  keys may post; enable each after the 48 hours.
- `data` = `abi.encode(CustodianAction, args)`: Place `(PlaceOrder)`, Cancel `(marketId, orderId)`, Change
  `(marketId, orderId, amount, expiry)`, CancelAll `(marketId)`. The caller must own the account (the custodian), and
  every action is held to the account the wallet signed for: the custodian owns every app account, so without that a
  wallet could cancel or place for another user's. CancelAll relies on the owner check alone (tested).
- **Grants are the app's job.** A persisted grant is the total on its key (module, asset, subId), so each new resting
  order's act must grant the sum of the account's resting size on that side of the series, not its own size.
- **`BookCustodian.take` wipes a resting order's grant**: it sets the book's grant on the series to the take and then
  zeroes it (it does not check for persisted keys, `act` does). An account with resting orders must take through
  `onAct` (Place, `ImmediateOrCancel`, persisting its whole grant), or re-grant after; otherwise its orders can no
  longer settle and the next take that reaches them purges them (tested).
- `exit` hands the account back to the wallet: its orders, posted under the custodian, are purged when next reached.
- **Self-trade on resting orders is by account**, not owner (two app users share the custodian as owner, and the
  custodian's takes use `Abort`). Splines keep v2's owner rule: maker accounts are never custodian-held.

**Contracts** (`src/periphery/`):

| | |
|---|---|
| `FifoBookLib.sol` | Linked library (DELEGATECALL), storage in the book. Per side a three-level bitmap over 2^24 ticks; per level a doubly linked FIFO list; one 240-bit slot per order (account, lots, tick, expiry, links, account-list index, flags); per account its order ids per side, at most 64 a side, removal O(1) by swap-and-pop. Order ids are a monotonic uint32 per market, not reused slots |
| `OnchainBook.sol` | The deployed address and the only type callers use. Declares every type, event and error, all storage as one `State` struct, the admin and maker code (`setLimits` included) and the views. `take`, `quote` and `placeOrder` run the taker engine, and `placeOrder`'s post, `cancelOrder`, `cancelAllOrders`, `changeOrder`, `onAct` and `pokeOrders` the order engine, by DELEGATECALL, behind forwarders with v2's signatures. Constructor `(subAccounts, cash, feeRecipient, taker, orders)`: it checks both engines were built for the same SubAccounts and cash, and the order engine on that taker |
| `OnchainBookTaker.sol` | The walk (pro-rata spline levels, limits, resting levels), settlement, take, quote and order placing. Refuses a direct call |
| `OnchainBookOrders.sol` | Resting-order management: post, cancel, change, `onAct`, `pokeOrders`. Refuses a direct call; reaches the taker for `onAct`'s Place |
| `OnchainBookEngineLayout.sol` | The book's bases' three slots without their code: the engines lay out `OnchainBook.State` where the book does and carry no owner functions. `scripts/check-book-layout.sh` compares all three contracts' compiled layouts, in CI and `verify.sh` |
| `OnchainBookDeployer.sol` | Internal: taker, then orders on it, then the book on both. The deploy scripts and tests use it, so every book is wired the same way |
| `OnchainBookLib.sol` | Internal helpers the contracts compile in (margin coverage, purge, peg, allowance, authorize, reducible) |

Why not the library alone (constraint 3): with the FIFO book in `FifoBookLib` the book was still 39,299 bytes; the
merged walk and one-batch settlement are the bulk. The first split created the taker in the book's constructor,
which put its code in the book's initcode (EIP-3860: 49,152) and left 343 bytes there. With V3-3 and V3-4 the engines
are deployed first and passed in (the trust model of the linked `FifoBookLib`: verify each deployed engine against
the source), and order management is its own engine. Sizes (EIP-170: 24,576): the book 17,783, the order engine
11,388, the taker 24,025, **the taker with ~550 bytes to spare**: the walk is the next thing to cut if it grows. One
trap found on the way: a forwarder that returns by assembly from inside `nonReentrant` never releases the guard
(every take after the first refused); `_forward` says where it may be used.

**Semantics as built:**

- One `take` walks splines and resting levels together, best price first; at an equal price splines (registration
  order), then resting orders by time. A resting level counts once against `maxLevels`. Every fill stays inside the
  index band; a resting level short of the near edge is passed over, as a spline level is.
- `placeOrder(PlaceOrder, reports)`: `Limit` (take, rest the rest), `PostOnly` (revert `OB_WouldTake` if any of it would
  fill now, judged by the take's own walk; posts no reports; no sliding), `ImmediateOrCancel`, `FillOrKill`;
  reduce-only (clamped to the position when placed, again at each fill, and dropped when there is nothing to reduce);
  expiry (an expired order is passed over and removed by the take that meets it; no recycling fee, not built).
- `changeOrder`: a smaller size with the same expiry is cut in place and keeps priority; a larger size or a new expiry
  is a new id at the back, with every check a post makes. Price changes are cancel and post.
- Self-trade: against a resting order when it is the taker's own account; against a spline when the maker has the
  taker's owner (v2). `Abort`; `DecrementTake` (cancels the crossing size from the take and leaves that account out
  for the rest of the take, so a re-planned round cannot cancel it twice); `CancelResting` (new: cancels the taker's
  own crossing resting order and goes on; against a spline it acts as DecrementTake).
- Who may rest: an account under the market's engine (checked, as for makers), not in an auction, with the book's
  allowance, that is not a registered spline maker in the market (Phoenix's rule); an account with orders cannot
  register as a maker. `setOrderParams(market, minLots, maxOrders)`; `maxOrders` 0, the default, is off.
- **Margin for resting orders.** The engine reserves none, so a post must leave initial margin of at least the
  engine's futures IM on the notional of all the account's resting orders plus twice the index band (reduce-only
  orders: the band part only). Gross, never netted: conservative. Afterwards anyone may `pokeOrders` an account whose
  margin no longer covers its orders, or that changed hands, is in an auction or withdrew the allowance.
- **Failures at fill time.** On chain facts (allowance gone, account transferred, auction live) purge the account's
  orders, whoever takes. A settlement revert is not attributable (the taker is in every batch), so that account is
  only left out of the take; `pokeOrders` is the way to remove it.
- **Settlement.** One `submitTransfers` for the whole round: every counterparty's position leg and one fee leg. If it
  reverts, one batch per counterparty with skip-and-re-plan, as before; out of gas still reverts the take. Spline
  takes change too: two makers now settle in one batch.
- **Splines at one price share pro-rata** (V3-4, `docs/onchain-book-v3-spec.md`): floor of each maker's lots x fill
  / the level's lots, the remainder one lot each in registration order; one shared level counts once against
  `maxLevels`. A maker of the taker's owner at the price: `Abort` reverts, otherwise its lots there leave the take
  and the others share the rest.
- **Makers' long and short limits** (V3-3, Phoenix's `max_position_size`): `setLimits(market, account, maxLong,
  maxShort, set)` by the account's owner; from the position at the start of the take; 0/0 only reduces; unset, none.
  Splines only.
- Caps per take: 8 resting counterparties (with at most 8 makers, 16 in all), 64 orders filled, 64 dropped and 256
  read (filled or passed over) per round, 16 resting failures. Reaching any cap ends the walk there (a later order
  never fills before an earlier one).
- Known: a `Limit` order's remainder rests even if it still crosses a level the take could not fill (out of band, a
  failed counterparty, `maxLevels`, a cap), and splines can move across resting orders. Nothing matches resting
  against splines, so the book can show crossed; depth readers must not assume best bid < best ask.

**Tests:** `test/periphery/FifoBookLib.t.sol` (the structure against a brute-force model, fuzzed across every bitmap
boundary) and `test/periphery/OnchainBookFifo.t.sol` (35: priority, order types, cancel and change, expiry,
self-trade incl. DecrementTake across a re-plan, reduce-only, margin, purges incl. a re-allowed new owner, batch
fallback, the read cap, quote equals take, reentry, the engine's direct-call guard). The 104 existing book tests pass
unchanged, and `OnchainBookCustodian.t.sol` (6). The full suite, fork suites included (public RPC), passes: 1,865.
**Broken and restored, each red:** 23 mutations: the custodian path's six (each action held to the signed account
for cancel, change and place; the owner check, which only CancelAll depends on; self-trade by account; CancelAll's
account), and 17 (equal-price priority, margin at post, expiry, new-owner
binding, engine guard, bitmap off-by-one, no batch fallback, no purge, reduce-only at fill, allowance at fill,
PostOnly, partial fill keeps place, account index, maker may rest, DecrementTake recount, read cap, poke on margin).
`scripts/check-book-layout.sh` (CI and `verify.sh`) went red on a variable added to the taker. The fork suites, including the three that deploy this code through the deploy scripts, pass in CI (`0547f61f`,
`be069735`) and locally. Gas, unit stack: a take across 8 resting accounts and 2 splines,
4,255,964.

**Not done (each its own work):** the indexer (`OrderPosted`, `OrderChanged`, `OrderRemoved`, `OrderFilled`), depth from `level`/`nextLevel`
merged into `/book-depth`, the relay and the app (phase 3); fork tests on the live engine, an external audit, and a
deployment for a new series (phase 4). `IOnchainBook` (the take kit) gains `CancelResting` only; the order functions
are on `OnchainBook`.
