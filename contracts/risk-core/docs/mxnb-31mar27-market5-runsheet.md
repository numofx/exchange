# MXNB-31MAR27: book market 4 -> 5 (10 MXNB lots)

**Why.** Market 4 trades MXNB-31MAR27 in 100 MXNB lots (about $5), so a $10 lock fills MX$100: half of it. A
market's `lotSize` and `tickSize` are fixed by `createMarket` and OnchainBook v3 is not upgradeable, so the smaller lot
is a new market on the same series. Owner's decision 2026-12-18; MXNB-31DEC26 (market 3) stays at 100 MXNB lots until
it expires on 31 Dec.

**Market 5:** the same series (subId 1806508800), fee 5 bps, take max age 1 s, max TTL 3,600 s, 10 makers, TTL cap
60 s, 1,000 orders. Lot 1e16 (10 MXNB) and tick 1e11, both a tenth of market 4's. The tick is smaller as well because
the maker's skew is whole ticks per lot: 2 ticks a lot at a tenth of each is the same skew per MXNB. Minimum resting
order 20 lots (200 MXNB, as on 4).

**What follows the switch by itself.** Positions are in the future, not the book: nobody's moves. `/book-depth`
serves the one enabled market on a series and refuses two (services/markets `bookFor`); command.numofx.com routes
takes by depth's `market_id` and reads the lot from chain (rfq-app `lib/venue/book-lot.ts`, which must be deployed
first). The keeper marks the series, not a market: unchanged. Market 4 has no resting orders (read 2026-12-18).

**The gap.** MPCVault proposes one call at a time, so the switch cannot open 5 and close 4 in one transaction.
`mxnb-book-switch` closes 4 first, then opens 5: between the two approvals the series has no enabled market and no
depth (locks show no rate), never two. Approve the second right after the first. March's maker also leaves market 4
when it moves to 5 (one bot per key), so March has no liquidity from S3 until S4's second approval: do S3 and S4
together.

## Steps

| | Step | Who | Check |
|---|---|---|---|
| S0 | Deploy rfq-app `e8c1471` (lot read from chain) | push, go-ahead | `/api/venue/market?symbol=MXNB-31MAR27` on command.numofx.com: `lotUnits` 100, market 4 |
| S1 | `propose_mxnb_future_batch.py mxnb-book --series 31mar27 --propose` (createMarket 5, params disabled, TTL cap, order params) | vault, 4 approvals | `markets(5)`: subId 1806508800, tick 1e11, lot 1e16, disabled; `orderParams(5)` 20 / 1,000; `maxSelfPricedTtl(5)` 60 |
| S2 | `mxnb-maker --series 31mar27` | none | reports landed: `makerAllowed` is per wallet, set for #78's owner 2026-12-17 |
| S3 | `terraform apply` the March maker on market 5 (market-maker-book-mxnb-31mar27.tf: market 5, every lot and tick ×10), saved plan, `wait-for-rollout.sh` | terraform, go-ahead | the old task STOPPED; preflight logs market 5, tick 1e11, lot 1e16; registered on 5 (`makers(5)` holds #78); a spline posted |
| S4 | `mxnb-book-switch --series 31mar27 --propose`: close 4, then open 5 | vault, 2 approvals | `markets(4).enabled` false, `markets(5).enabled` true; `/book-depth?symbol=MXNB-31MAR27` `market_id` 5 with levels |
| S5 | Re-read deployed state; a $10 MXN Mar lock in the dialog | | `lotUnits` 10; You lock MX$190.00 |
| S6 | Docs (api-docs: market 5, its lot and tick); runsheet and OPS notes | push, go-ahead | docs live |

Rollback before S4: nothing is open on 5; point the maker back at 4 (revert the terraform) and stop. After S4: close 5
and reopen 4 by `setMarketParams` with the artifact's params, and revert the maker; the app follows depth both ways.

## Checked 2026-12-18 (before any of it)

- `--self-test` ok; six mutants caught (switch order, the unique exception, min lots, the tick/lot override, a refused
  book-enable, the replaced-params check).
- Dry run: `mxnb-book` gates all pass (next market 5, unique: replaces 4); `mxnb-book-switch` blocked until 5 exists
  with a maker; `mxnb-maker` already landed.
- Base fork, as the vault: all six calls succeed; market 5 as above and enabled; market 4 disabled with its other
  params unchanged.
- The maker's own `ParseCurve`, `Validate` and `CheckCadence` accept the ×10 settings (10 regions, 1,100 lots under the
  2,000 cap); the contract's limits are 10 regions and an uncrossed spline.
