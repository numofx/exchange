# cNGN futures on v3: deploy and services run-sheet (March traded; December keeper-only)

Prepared 2026-12-20. **Step 1 done 2026-12-20:** FutureAsset `0xF3C43E126A007a735Bf4EA190bDaAD8709D8867b` (nonces
96 to 104 from the deployer, block 73059727 onward, carry 12.65%), accepted by the vault. **Step 2 done 2026-12-20 21:50 UTC:** engine market 4
(`OPS_BOX_CHANGES.md`). Nothing else sent, installed or applied. Each step that sends, installs or applies
needs its own go-ahead, and what it changed goes in `scripts/ops/OPS_BOX_CHANGES.md` the same day.

| | March | December |
|---|---|---|
| Series key (`--series`, env file, terraform) | `31mar27` | `31dec26`: env file only |
| Traded | yes: book, maker, listing | **no** (owner's decision 2026-12-20): v2's `cNGN-31DEC26` trades that day |
| Expiry (= subId) | `1806501600`, Wed 2027-03-31 14:00 UTC | `1798736400`, Thu 2026-12-31 17:00 UTC |
| Last trade / fixing window | 13:30 to 14:00 | 16:30 to 17:00 |
| Book v3 market | 6 (if none is created first) | none |
| Maker size a side, position cap, funding | 1,505 lots (~$1,000), 5 contracts, ~$1,350 | none |
| Keeper relayer | `0x0ec9…5dBF`, 0.006 ETH (funded 2026-12-21) | `0x5459…876E`, 0.003 ETH (funded 2026-12-21) |

Both are one FutureAsset on MarginEngine v2 market 4 (`NGN-V3`), on the index and forward feed v2 uses.

**Why December still has a keeper.** Both expiries were fixed at deploy. An unsettled series past its last trade holds
`activateIndexFeed` to rescue-only for the whole future, March included (`_checkFeedChangeIsARescue`; shown on a fork
2026-12-20: allowed an hour before December's last trade, `FA_FeedChangeAfterLastTrade` ten minutes after). Its keeper
marks it (which `cngn3-enable`'s gate needs), samples its fixing and settles it empty on 31 December. It needs no book
market, maker or listing: `propose_cngn_future_v3_batch.py` (`BOOKED`), `cngn_v3_maker_setup.sh` and
`cngn-future-v3.tf` each refuse December.

## Steps

| # | Step | Who | Done when |
|---|---|---|---|
| 1 | **Deploy.** `CARRY=<today's, 18 dp> USED_DEPLOYER=<deployer> forge script scripts/deploy-cngn-future-v3.s.sol --rpc-url $BASE_RPC_URL --sender <deployer>` to rehearse; add `--account <keystore> --broadcast --slow` to send. From `jason`, add its new transactions to `DEPLOYER_AUDITED_TXS.json` | owner | `CNGN_FUTURE_V3*.json` committed; `propose_cngn_future_v3_batch.py --self-test` passes on them |
| 2 | `cngn3-setup --propose` (5 actions) | vault | engine market 4 lists the future |
| 3 | **Env files.** Set `FUTURE_ASSET` in both `future-feeds-v3-cngn-*.env`; commit | — | the placeholder is gone |
| 4 | **Keys** (created 2026-12-20, `OPS_BOX_CHANGES.md`): two relayers (`/numo/feeds/forward_relayer_key_v3_cngn_<key>`) and March's maker (`/numo/exchange/mm_book_cngn_v3_31mar27_private_key`). Relayers funded 2026-12-21 from `jason` (0.006 / 0.003 ETH) and watched; maker funded 2026-12-22 (0.1 ETH, 1,350 USDC) and watched. Each goes into `check_signer_balance.py` `WALLETS` the day it is funded | owner | balances read back |
| 5 | **Keepers**, one a series (below), dry run, then live. The first mark lands at least an hour after the deploy (`minMarkInterval`) | box | `cngn3-enable` passes `marks` for both |
| 6 | `cngn3-enable --propose` (2 actions). The `sm` gate counts v2's cap too: on 2026-12-20 both need ~$2,999 of the SecurityModule's $3,250 | vault | cap 30 contracts |
| 7 | `cngn3-book --propose` (March's 4 actions; the file's December 4 are checked, not proposed), then `cngn3-maker --series 31mar27 --maker-owner 0xB3ED…fb3c --propose` | vault | market 6 set up, disabled |
| 8 | **Maker account:** `SERIES=31mar27 MAKER_OWNER=0xB3EDFaa2E841D120E268433EcBcA0FfA94D4fb3c USDC_AMOUNT=1350 scripts/ops/cngn_v3_maker_setup.sh`, then `--send` | owner | prints the account id |
| 9 | **Maker:** in `infra/aws/cngn-future-v3.tf` set `cngn_v3_future_address`, `book_market_id` and `maker_account_id`; in `counts.auto.tfvars` `desired_count_market_maker_book_cngn_v3`. Apply as a dry run, read `preflight ok` and the mid, then `maker_dry_run = false` and apply. Redeploys execution-service (the canary gains the account) | ECS | the spline refreshes about every 50 s |
| 10 | `cngn3-book-enable --series 31mar27 --propose` | vault | `markets(6).enabled` |
| 11 | **List:** `listed = true`, applied through `with-matcher-mute.sh`. swap.numofx.com's book-depth route already accepts `cNGN-31MAR27` (swap-app's local branch `cngn-v3-series` was for December's `-V3` symbol: not needed) | ECS | `/markets` lists it; `/book-depth?symbol=` gives its market |
| 12 | **command.numofx.com:** add the series to rfq-app `lib/venue/futures.ts`. Its NGN entry holds one `futureAsset`, used to name transactions (`transactions.ts`): it must become one a series | Vercel | the Mar month shows |
| 13 | Roll the hedge (account 79) to March, in its own go-ahead. **Done 2026-12-29**, from `hedger`, rehearsed on a fork at head first: by 2026-12-29 both full shorts no longer fit (1.0 March reverts `OB_BelowMinFill`), so allowances (`0x5b897285…`), sell 0.9 March (`0xf3c8f30c…`), buy back v2 December (`0x2ff910be…`), sell 0.1 March (`0x0ea153bb…`, block 76,860,162). Short 1 March, 1M cNGN, IM $157.02, cash −$16.83 (−$13.82 before) | owner | v2 position 0, v3 March −1 |
| 14 | api-docs: the new markets, and engine market 4 | — | — |

v2's series keeps its keeper, maker (#60) and listing until its 31 December close-out; December v3's keeper settles its
empty series the same day, three hours later. The v2 keeper and the v3 ones
publish to one forward feed, each its own expiry. The liquidation keeper works per engine and needs nothing to cover
market 4; add the future to `FUTURE` in `engine-keeper-v2.env` so `/health` shows its cap.

## Step 5: a keeper (as root on the ops box; `K` is `31mar27` or `31dec26`)

`INDEX_SOURCE=signed` needs this commit or later, so the two run from their own checkout, not the EURC or MXNB ones.

```bash
sudo -iu ec2-user bash -euo pipefail <<'EOS'
git clone https://github.com/numofx/exchange /home/ec2-user/exchange-future-v3-cngn
cd /home/ec2-user/exchange-future-v3-cngn && git checkout --detach <sha of step 3>
pnpm install --frozen-lockfile --filter perp-feeds...
pnpm --filter @numo/kms-signer build && pnpm --filter perp-feeds build
grep -c requiredSigners services/perp-feeds/dist/forward-main.js   # 1 or more
EOS
K=31mar27
R=/home/ec2-user/exchange-future-v3-cngn
install -m 0644 -o root -g root $R/contracts/risk-core/scripts/ops/future-feeds-v3-cngn-$K.env /etc/numo/
mkdir -p /etc/systemd/system/numo-future-feeds-v3@cngn-$K.service.d
cat > /etc/systemd/system/numo-future-feeds-v3@cngn-$K.service.d/checkout.conf <<EOS
[Service]
WorkingDirectory=$R/services/perp-feeds
ExecStart=
ExecStart=$R/contracts/risk-core/scripts/ops/run-with-ssm-forward.sh /usr/bin/node dist/forward-main.js
EOS
systemctl daemon-reload && systemctl enable --now numo-future-feeds-v3@cngn-$K
journalctl -u numo-future-feeds-v3@cngn-$K --since -5min --no-pager | tail -30
```

Expect one start line naming signer `0xd65F…3650`, this series' relayer and subId, and DRY RUN, no `[streams]` line, and a
carry mark (2026-12-20: ~0.000644 for March, ~0.000664 for December, on an index of 0.000666). Then `DRY_RUN=false`, restart,
and commit the same change here. Undo: `systemctl disable --now` the instance, remove its drop-in.

December's keeper can stop once `futureContracts(1798736400).settled` reads true (after 17:00 UTC on 31 December).

**The index.** v3 takes a sample every 30 s and breaks on a gap over 2 minutes. The cNGN index is posted about every
minute by `numo-perp-feeds-ssm` and stays readable for 20, so a short publisher outage does not break a fixing; a longer
one does, and the keeper then opens recovery windows until the index is back.

## Rehearsed 2026-12-20, on an anvil fork of Base

The deploy script, every batch through this proposer's gates and the impersonated vault, the maker setup script, the real
keeper (both series) and the real book maker (both series, with the curves in `cngn-future-v3.tf`): marks landed, both
makers registered and quoted, December fixed and settled at the index from the keeper's own samples, March kept trading.
Gates refused enable before the marks, and book-enable before a maker.

**Not covered:** KMS, SSM and systemd on the box; the ECS tasks (checked by `terraform validate` and a mocked plan, not a
plan against the live state); markets-service and the matcher with a v3 cNGN series live; the real cngn-rate sidecar.

## Undo

- Before step 1 nothing is on chain. After it, a listed series cannot be unlisted; with the cap at 0 it settles empty.
- After step 6: set the cap to the open interest to stop growth. After step 10: `setMarketParams(6, ..., false)`.
- After step 11: `listed = false`, applied the same way.
