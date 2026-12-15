# MXNB-31DEC26 keeper install run-sheet (draft, 2026-12-16)

Nothing here has been run. Each block runs on the ops box unless it says laptop. Record what was done in
`scripts/ops/OPS_BOX_CHANGES.md` the same day.

The keeper is `numo-future-feeds-v3@mxnb-31dec26`: forward marks, the fixing in the last 30 minutes, close-out after
expiry. It needs code from `2fe014b1` (`INDEX_SOURCE=chainlink`), so it runs from **its own checkout**,
`/home/ec2-user/exchange-future-v3-mxnb`, through a systemd drop-in. Rebuilding the shared `exchange-future-v3`
checkout would move EURC-31DEC26's keeper onto new code at its next restart, as `exchange-future-v3` was split from
`exchange-future-v2` for the same reason.

## 0. Preconditions

```bash
# laptop: the relayer is funded (target 0.01 ETH; EURC's v3 keeper, which also posts reports, spent 0.0003/day)
cast balance 0xEEa45ea4f68cb62b5eDe84E1d9F82F6d253C5321 --ether --rpc-url $BASE_RPC_URL

# box: the relayer's previous user is off for good. Both must print as shown; otherwise stop: one key, one sender.
systemctl is-enabled numo-future-feeds-v2@eurc-30nov26   # disabled
systemctl is-active  numo-future-feeds-v2@eurc-30nov26   # inactive
```

## 1. Checkout and build (as ec2-user)

```bash
sudo -iu ec2-user bash -euo pipefail <<'EOF'
git clone https://github.com/numofx/exchange /home/ec2-user/exchange-future-v3-mxnb
cd /home/ec2-user/exchange-future-v3-mxnb
git checkout --detach 2fe014b1
pnpm install --frozen-lockfile --filter perp-feeds...
pnpm --filter @numo/kms-signer build
pnpm --filter perp-feeds build
grep -c INDEX_SOURCE services/perp-feeds/dist/forward-config.js   # 1 or more: the build has the change
EOF
```

## 2. Env file (as root), dry run

```bash
SRC=/home/ec2-user/exchange-future-v3-mxnb/contracts/risk-core/scripts/ops/future-feeds-v3-mxnb-31dec26.env
grep -qx 'DRY_RUN=true' "$SRC" && grep -qx 'INDEX_SOURCE=chainlink' "$SRC" && echo "env ok"
sudo install -m 0644 -o root -g root "$SRC" /etc/numo/future-feeds-v3-mxnb-31dec26.env
sha256sum "$SRC" /etc/numo/future-feeds-v3-mxnb-31dec26.env   # the two hashes match
```

## 3. Unit: the shared template, pointed at this checkout

```bash
sudo mkdir -p '/etc/systemd/system/numo-future-feeds-v3@mxnb-31dec26.service.d'
sudo tee '/etc/systemd/system/numo-future-feeds-v3@mxnb-31dec26.service.d/checkout.conf' >/dev/null <<'EOF'
# MXNB-31DEC26 runs from its own checkout (2fe014b1, INDEX_SOURCE=chainlink): the template's exchange-future-v3 is
# EURC-31DEC26's, and rebuilding it would move that keeper's code. See docs/mxnb-31dec26-keeper-runsheet.md.
[Service]
WorkingDirectory=/home/ec2-user/exchange-future-v3-mxnb/services/perp-feeds
ExecStart=
ExecStart=/home/ec2-user/exchange-future-v3-mxnb/contracts/risk-core/scripts/ops/run-with-ssm-forward.sh /usr/bin/node dist/forward-main.js
EOF
sudo systemctl daemon-reload
systemctl cat numo-future-feeds-v3@mxnb-31dec26 | grep -E '^(WorkingDirectory|ExecStart)='   # the -mxnb paths last
sudo systemctl enable --now numo-future-feeds-v3@mxnb-31dec26
```

## 4. Read back the dry run

```bash
systemctl is-active numo-future-feeds-v3@mxnb-31dec26                      # active (not activating: no restart loop)
journalctl -u numo-future-feeds-v3@mxnb-31dec26 --since -5min --no-pager | tail -30
```

Expect one start line:

```
[forward] signer 0xd65FBC1D6ee445DF9A1393a93356C1c4CaC43650 (KMS), relayer 0xEEa45ea4f68cb62b5eDe84E1d9F82F6d253C5321, MXNB future v3 0x48C99AE6Cb20AF12ea676C4eB32147AC2429926e #1798732800, DRY RUN
```

and **no** `[streams]` line. Then a dry-run forward mark, "book unavailable, marking to carry" (the series is not on
`/markets` yet), near the index (0.0502) less ~0.15% carry.

**Stop and disable** (`sudo systemctl disable --now numo-future-feeds-v3@mxnb-31dec26`) if:
- the relayer is not `0xEEa4…5321`;
- it fails with `INDEX_SOURCE=chainlink but index feed … answers`: the env file names the wrong feed;
- it restarts in a loop.

## 5. Live

```bash
sudo cp /etc/numo/future-feeds-v3-mxnb-31dec26.env /etc/numo/future-feeds-v3-mxnb-31dec26.env.bak-dryrun
sudo sed -i 's/^DRY_RUN=true$/DRY_RUN=false/' /etc/numo/future-feeds-v3-mxnb-31dec26.env
grep -x 'DRY_RUN=false' /etc/numo/future-feeds-v3-mxnb-31dec26.env
sudo systemctl restart numo-future-feeds-v3@mxnb-31dec26
journalctl -u numo-future-feeds-v3@mxnb-31dec26 --since -3min --no-pager | grep -E 'forward\]|error|alert'
```

```bash
# laptop: the first keeper mark, after the listing's (listedAt 1797376993): lastMarkTime goes past it
cast call 0x48C99AE6Cb20AF12ea676C4eB32147AC2429926e \
  'futureContracts(uint256)(bool,bool,uint64,uint64,uint64,uint256,int256)' 1798732800 --rpc-url $BASE_RPC_URL
# and the enable batch's marks gate now passes (it needs setup landed for custody)
RPC_URL=$BASE_RPC_URL python3 scripts/ops/propose_mxnb_future_batch.py mxnb-enable
```

Then set `DRY_RUN=false` in the repo's `future-feeds-v3-mxnb-31dec26.env` so it matches the box.

## Undo

```bash
sudo systemctl disable --now numo-future-feeds-v3@mxnb-31dec26
sudo rm -r '/etc/systemd/system/numo-future-feeds-v3@mxnb-31dec26.service.d' && sudo systemctl daemon-reload
```

The env file and checkout can stay. With no keeper, the series has no new marks: VM stops accruing and the enable
gate fails. After expiry the keeper is also what fixes the settlement price and closes positions out, so it runs
until the close-out is done, then is disabled as the 30NOV26 keepers were.
