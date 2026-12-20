# cNGN futures on v3: deploy and services run-sheet (March and December)

Prepared 2026-12-20. **Step 1 done 2026-12-20:** FutureAsset `0xF3C43E126A007a735Bf4EA190bDaAD8709D8867b` (nonces
96 to 104 from the deployer, block 73059727 onward, carry 12.65%), accepted by the vault. **Step 2 done 2026-12-20 21:50 UTC:** engine market 4
(`OPS_BOX_CHANGES.md`). Nothing else sent, installed or applied. Each step that sends, installs or applies
needs its own go-ahead, and what it changed goes in `scripts/ops/OPS_BOX_CHANGES.md` the same day.

| | March | December |
|---|---|---|
| Series key (`--series`, env file, terraform) | `31mar27` | `31dec26` |
| Symbol on `/markets` | `cNGN-31MAR27` | `cNGN-31DEC26-V3` (v2 has `cNGN-31DEC26`; markets-service refuses two) |
| Expiry (= subId) | `1806501600`, Wed 2027-03-31 14:00 UTC | `1798736400`, Thu 2026-12-31 17:00 UTC |
| Last trade / fixing window | 13:30 to 14:00 | 16:30 to 17:00 |
| Book v3 market (if none is created first) | 6 | 7 |
| Maker size a side, position cap, funding | 1,505 lots (~$1,000), 5 contracts, ~$1,350 | 753 lots (~$500), 2.5 contracts, ~$700 |

Both are one FutureAsset on a new MarginEngine v2 market, 4 (`NGN-V3`), on the index and forward feed v2 uses.

## Decide first

- **December too?** It has 11 days from 2026-12-20. March only: `INCLUDE_DEC=false` at deploy, and skip every
  `31dec26` line. The expiries are fixed at deploy. Under 3 days from December's expiry the script refuses it.
- **Maker money.** ~$2,050 for both, either new USDC or from #60 ($2,701, long 0.905 contracts of v2). Taking it from #60
  means cutting #60's curve and position cap first, as MXNB's split did: its cap of 10 contracts needs ~$1,660.

## Steps

| # | Step | Who | Done when |
|---|---|---|---|
| 1 | **Deploy.** `CARRY=<today's, 18 dp> USED_DEPLOYER=<deployer> forge script scripts/deploy-cngn-future-v3.s.sol --rpc-url $BASE_RPC_URL --sender <deployer>` to rehearse; add `--account <keystore> --broadcast --slow` to send. From `jason`, add its new transactions to `DEPLOYER_AUDITED_TXS.json` | owner | `CNGN_FUTURE_V3*.json` committed; `propose_cngn_future_v3_batch.py --self-test` passes on them |
| 2 | `cngn3-setup --propose` (5 actions) | vault | engine market 4 lists the future |
| 3 | **Env files.** Set `FUTURE_ASSET` in both `future-feeds-v3-cngn-*.env`; commit | — | the placeholder is gone |
| 4 | **Keys.** Two relayers (`/numo/feeds/forward_relayer_key_v3_cngn_<key>`) and two maker wallets (`/numo/exchange/mm_book_cngn_v3_<key>_private_key`): new, SecureString, never printed. Fund each relayer ~0.005 ETH and each maker with its USDC and ~0.1 ETH (March) or ~0.02 ETH (December). Add all four to `check_signer_balance.py` `WALLETS` | owner | balances read back |
| 5 | **Keepers**, one a series (below), dry run, then live. The first mark lands at least an hour after the deploy (`minMarkInterval`) | box | `cngn3-enable` passes `marks` for both |
| 6 | `cngn3-enable --propose` (2 actions). The `sm` gate counts v2's cap too: on 2026-12-20 both need ~$2,999 of the SecurityModule's $3,250 | vault | cap 30 contracts |
| 7 | `cngn3-book --propose` (4 actions a series), then `cngn3-maker --series <key> --maker-owner <wallet> --propose` each | vault | markets set up, disabled |
| 8 | **Maker accounts:** `SERIES=<key> MAKER_OWNER=<wallet> USDC_AMOUNT=<usdc> scripts/ops/cngn_v3_maker_setup.sh`, then `--send` | owner | prints the account id |
| 9 | **Makers:** in `infra/aws/cngn-future-v3.tf` set `cngn_v3_future_address`, each `book_market_id` and `maker_account_id`; in `counts.auto.tfvars` `desired_count_market_maker_book_cngn_v3`. Apply as a dry run, read `preflight ok` and the mid, then `maker_dry_run = false` and apply. Redeploys execution-service (the canary gains the accounts) | ECS | each spline refreshes about every 50 s |
| 10 | `cngn3-book-enable --series <key> --propose` each | vault | `markets(N).enabled` |
| 11 | **App first, then list.** Merge swap-app's local branch `cngn-v3-series`: without it its book-depth route refuses `cNGN-31DEC26-V3`, and both December tabs read "Dec". Then `listed = true`, applied through `with-matcher-mute.sh`. Listing is what shows a series on swap.numofx.com | Vercel, ECS | `/markets` lists it; `/book-depth?symbol=` gives its market |
| 12 | **command.numofx.com:** add the series to rfq-app `lib/venue/futures.ts`. Its NGN entry holds one `futureAsset`, used to name transactions (`transactions.ts`): it must become one a series | Vercel | the Mar month shows |
| 13 | Roll the hedge (account 79) to March, in its own go-ahead: `test/fork/CngnFutureV3Fork.t.sol` covers it in one go with ~$3 of margin to spare | owner | — |
| 14 | api-docs: the new markets, and engine market 4 | — | — |

v2's series keeps its keeper, maker (#60) and listing until its 31 December close-out. The v2 keeper and the v3 ones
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
- After step 6: set the cap to the open interest to stop growth. After step 10: `setMarketParams(N, ..., false)`.
- After step 11: `listed = false`, applied the same way.
