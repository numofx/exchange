# MXNB-31MAR27 listing run-sheet

Drafted 2026-12-16. **Nothing here has been sent.** Each sending step is its own go-ahead.

## Decided (owner, 2026-12-16)

- **Series:** MXNB-31MAR27 on the MXNB future `0x48C9…926e` (MarginEngine v2 market 3), as December's.
  - Expiry Wed 2027-03-31 16:00 UTC, `1806508800` (also the subId); last trade 15:30 (`1806507000`).
  - Fixing (1800, 120, 3600), as listed for December; `setContract` keeps them for good.
- **Book:** OnchainBook v3 market 4 (`nextMarketId` 4 on 2026-12-16), the same params as market 3: tick 1e12,
  lot 1e17 (100 MXNB), min 2 lots, 5 bps taker, self-priced TTL cap 60.
- **Liquidity:** split December's $1,000: $500 stays on #77, $500 to a new wallet `0xF8a1…b0f6` (SSM
  `/numo/exchange/mm_book_mxnb_mar_private_key`, created 2026-12-16, never printed) and its own account. Both curves
  are halved: 110 lots (~$550) a side.
- **Carry 2.0%,** re-derived. 3.5% (December's) assumed Banxico ~7.25% over US bills ~3.75%. On 2026-12-16:
  - Banxico 6.25% (cut 5 Nov; a hold expected 17 Dec);
  - the Fed 4.00–4.25% after the 9 Dec hike (EFFR ~4.14%);
  - so ~2.1 pts, the smallest gap since 2008. USD/MXN 3M points (~+0.106 on 19.83) imply ~2.1%.
  - The Fed's dots (two hikes in 2027) narrow it over the series, so 2.0%. The listing mark is the keeper's carry
    forward at 2.0%: ~58 bps under the index at 105 days.

## Steps

| # | Step | Sends | Done when |
|---|---|---|---|
| M1 | **Tooling.** `propose_mxnb_future_batch.py --series 31mar27`: `mxnb-list` (`setContract`, with the EURC v3 listing gates), and `mxnb-book`, `mxnb-maker` and `mxnb-book-enable` built for market 4 and March's wallet. Self-test, plus 4 mutants caught. Dry run 2026-12-16: list passes every gate; book fails only `series listed` (M3 first) | nothing | committed |
| M2 | **Fund:** ~0.12 ETH to the March maker `0xF8a1…b0f6` (~0.001 ETH/day measured on #77, 105 days); ~0.005 ETH to the March relayer `0x0f79…2F39` (`forward_relayer_key_v3_eurc_backup`, 0.0015 now) | owner | read back |
| M3 | **List** (**done 2026-12-16 10:42**, tx `0xd0e928d4…`, mark 0.049867): `mxnb-list --series 31mar27 --propose` with the same day's dry-run `--initial-mark` | vault | `futureContracts(1806508800)` listed, unsettled, last trade `1806507000` |
| M4 | **Keeper** (**dry run from 10:45**): install `future-feeds-v3-mxnb-31mar27.env` (`DRY_RUN=true`), `systemctl enable --now numo-future-feeds-v3@mxnb-31mar27`; read its first carry mark; then `DRY_RUN=false` and restart | box | `lastMarkTime` moves; mark ≈ carry forward |
| M5 | **Book:** `mxnb-book --series 31mar27 --propose` (4 actions), `mxnb-maker --series 31mar27 --propose` | vault | market 4 on subId `1806508800`, disabled; `makerAllowed(0xF8a1…)` |
| M6 | **Halve December:** `market-maker-book-mxnb.tf` curve `4@0,5@25,6@50,7@75,9@100,11@125,13@150,15@175,18@200,22@225`, max position 200, skew 2 ticks/lot; apply; `wait-for-rollout.sh` | ECS | the running task quotes 110 lots a side |
| M7 | **Split** (owner runs, it moves funds): `scripts/ops/mxnb_31mar27_maker_setup.sh --send`. It refuses until M6's task runs. Withdraw 500 from #77 to the March wallet, `createAccount`, deposit 500, the book's allowances | owner | #77 cash 500; the new account cash 500 |
| M8 | **Maker:** `onchain_book_mxnb_31mar27_maker_account_id` = the new id; `desired_count_market_maker_book_mxnb_31mar27 = 1`; apply (dry run). This also redeploys the execution service: the canary gains the account. Read `preflight ok` and the mid; then `market_maker_book_mxnb_31mar27_dry_run = false`, apply | ECS | the spline on market 4 refreshes |
| M9 | **Enable:** `mxnb-book-enable --series 31mar27 --propose` | vault | `markets(4).enabled` |
| M10 | **List off chain:** a `future_series` entry (`variables.tf`), as December's, expiry `1806508800`; apply through `with-matcher-mute.sh`. The Earn card shows a Mar pill beside Dec with no app change | ECS | `/markets` lists MXNB-31MAR27; `/book-depth` shows market 4 |
| M11 | **Write back** the same day; add both wallets to gas watch | — | — |

## Undo

- **Before M3:** nothing is on chain.
- **After M3:** a listed series can't be unlisted. With no trades it settles on 31 Mar with nothing to close out.
- **After M7:** the March account can withdraw back to #77's wallet.
- **After M10:** remove the entry and redeploy.
