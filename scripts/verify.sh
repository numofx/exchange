#!/usr/bin/env bash
# Run exactly what CI runs, in the same order, so a green run here means a green run there.
#
# This exists because it did not. Local checking was an ad-hoc sequence of `forge test`,
# `npm test` and `go test` — every one of which passed while CI was red on `forge fmt --check`
# for three commits. "Green" meant two different things depending on who you asked.
#
# The rule for this file: it mirrors .github/workflows/*.yml and nothing else. If you add a
# step to CI, add it here. If you add one here, add it to CI. A check that runs in only one
# place recreates the problem this script was written to remove.
#
#   ./scripts/verify.sh              # everything
#   ./scripts/verify.sh risk-core    # one section: risk-core | execution | markets | node | perp-feeds | abis | infra
#
# BASE_RPC_URL is required. CI supplies it from secrets, and the fork suites fail in setUp
# without it — which is the same divergence in the other direction.
#
# The markets section also needs MARKETS_SERVICE_TEST_DATABASE_URL, a Postgres it may migrate and
# write to (CI uses a postgres:18 service). Without it that step fails rather than letting the
# database-backed tests skip, which is what CI did before it had a database.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="$(pwd)"
ONLY="${1:-all}"
FAILED=()

if [ -z "${BASE_RPC_URL:-}" ]; then
  echo "BASE_RPC_URL is not set." >&2
  echo "  The fork suites fail in setUp without it, so a run without it is not the run CI does." >&2
  echo "  export BASE_RPC_URL=<base mainnet rpc>" >&2
  exit 2
fi

step() {                       # step <section> <dir> <description> <command...>
  local section="$1" dir="$2" desc="$3"; shift 3
  [ "$ONLY" = "all" ] || [ "$ONLY" = "$section" ] || return 0
  printf '\n\033[1m==> [%s] %s\033[0m\n' "$section" "$desc"
  if ( cd "$ROOT/$dir" && "$@" ); then
    printf '    \033[32mok\033[0m\n'
  else
    printf '    \033[31mFAILED\033[0m\n'
    FAILED+=("[$section] $desc")
  fi
}

# ---- contracts-risk-core.yml -----------------------------------------------------------
step risk-core contracts/risk-core "forge fmt --check" forge fmt --check
step risk-core contracts/risk-core "forge build scripts/*.s.sol" bash -c 'forge build scripts/*.s.sol'
# Every ops script that has a self-test, found rather than listed: a list is how five went unrun
# (check_perp_pager among them). `if`, not `grep && run`, so a script without one is not a failure.
# Every ABI, in both trees: each self-test checks the selectors it pins name a compiled function
# (abi_selectors.py), not only that they match `cast sig` of the same, possibly wrong, name.
step risk-core contracts/risk-core "forge build (every ABI, for the selector check)" forge build
step risk-core contracts/execution "forge build (TradeModule ABIs, for the selector check)" forge build
step risk-core contracts/risk-core "ops self-tests" bash -c 'for f in scripts/ops/*.py scripts/ops/*/*.py; do if grep -q -- "--self-test" "$f"; then echo "$f"; python3 "$f" --self-test || exit 1; fi; done'
# Every ops script, one at a time: `bash -n a.sh b.sh` parses only a.sh (b.sh is its argument), which
# is how this step checked one file of the two it listed.
step risk-core contracts/risk-core "ops shell scripts parse" bash -c 'for f in scripts/ops/*.sh; do bash -n "$f" || exit 1; done'
step risk-core contracts/risk-core "OnchainBook and its taker engine share one storage layout" bash scripts/check-book-layout.sh
step risk-core contracts/risk-core "forge test" forge test

# ---- contracts-execution.yml -----------------------------------------------------------
step execution contracts/execution "forge fmt --check" forge fmt --check
step execution contracts/execution "forge build scripts/*.s.sol" bash -c 'forge build scripts/*.s.sol'
step execution contracts/execution "forge test" forge test

# ---- services-markets.yml --------------------------------------------------------------
step markets services/markets "go build ./..." go build ./...
step markets services/markets "go vet ./..." go vet ./...
# Every selector the service pins, against the contracts' compiled ABIs (the revert classifier by error name).
step markets contracts/risk-core "forge build (ABIs, for the selector check)" forge build
step markets contracts/execution "forge build (ABIs, for the selector check)" forge build
step markets services/markets "selectors name compiled functions and errors" go test -tags abicheck -count=1 ./internal/selectorcheck/
step markets services/markets "go test ./... against Postgres (none may skip)" ./scripts/test-with-db.sh

# ---- services-execution.yml ------------------------------------------------------------
step node . "pnpm install --frozen-lockfile" pnpm install --frozen-lockfile
step node . "build @numo/abis" pnpm --filter @numo/abis build
step node . "build @numo/kms-signer" pnpm --filter @numo/kms-signer build
step node . "@numo/kms-signer check" pnpm --filter @numo/kms-signer run check
step node . "@numo/kms-signer test" pnpm --filter @numo/kms-signer test
step node . "matching-executor check" pnpm --filter matching-executor run check
step node . "matching-executor build" pnpm --filter matching-executor run build
step node . "matching-executor test" pnpm --filter matching-executor test

# The image, not just the type check. tsc resolves workspace packages through the root
# node_modules and passes whatever the Dockerfile copies; the image only has what it COPYs and
# builds. Skipped rather than failed when docker is absent -- it is not needed to work on the
# services, and a hard failure here would train people to ignore this script.
execution_image() {
  if ! docker info >/dev/null 2>&1; then
    echo "docker not available; skipping the image build (CI still runs it)" >&2
    return 0
  fi
  ( cd "$ROOT" && docker build -f services/execution/Dockerfile -t numo-exchange/execution:verify . )
}
step node . "execution image builds" execution_image

# ---- services-rebalance.yml ------------------------------------------------------------
step node . "cngn-rebalance check" pnpm --filter cngn-rebalance run check
step node . "cngn-rebalance test" pnpm --filter cngn-rebalance test

# ---- services-cngn-rate.yml ------------------------------------------------------------
step node . "cngn-rate check" pnpm --filter cngn-rate run check
step node . "cngn-rate test" pnpm --filter cngn-rate test

# ---- services-mxn-rate.yml -------------------------------------------------------------
step node . "mxn-rate check" pnpm --filter mxn-rate run check
step node . "mxn-rate test" pnpm --filter mxn-rate test

# ---- services-perp-feeds.yml -----------------------------------------------------------
# The anvil suites deploy the real feed contracts, FutureAssetV1 (the live 30NOV26 series) and FutureAssetV2 (the live v2 series), so they need forge and anvil, and
# a fresh anvil on the port the tests read: started here, stopped however the tests end.
perp_feeds_anvil_tests() {
  ( cd "$ROOT/contracts/risk-core" \
    && forge build src/feeds/NumoSpotFeed.sol src/feeds/NumoSpotDiffFeed.sol src/feeds/NumoForwardFeed.sol src/feeds/NumoVolFeed.sol \
      src/periphery/OracleDataSubmitter.sol src/legacy/v1/FutureAssetV1.sol src/legacy/v2/FutureAssetV2.sol src/SubAccounts.sol >/dev/null ) || return 1
  anvil --port 8599 --silent &
  local anvil_pid=$!
  sleep 2
  ANVIL_RPC_URL=http://127.0.0.1:8599 pnpm --filter perp-feeds test
  local rc=$?
  kill "$anvil_pid" 2>/dev/null
  wait "$anvil_pid" 2>/dev/null
  return $rc
}
step perp-feeds . "pnpm install --frozen-lockfile" pnpm install --frozen-lockfile
step perp-feeds . "build @numo/kms-signer" pnpm --filter @numo/kms-signer build
step perp-feeds . "perp-feeds check" pnpm --filter perp-feeds run check
step perp-feeds . "perp-feeds build" pnpm --filter perp-feeds run build
step perp-feeds . "perp-feeds test (with the anvil suites)" perp_feeds_anvil_tests

# ---- infra.yml -------------------------------------------------------------------------
# -backend=false matches CI: the real backend is S3 and validate does not need it. Skipped
# rather than failed when terraform is absent, because it is not required to work on the
# services and a hard failure here would train people to ignore this script.
infra_checks() {
  if ! command -v terraform >/dev/null 2>&1; then
    echo "terraform not installed; skipping (CI still runs it)" >&2
    return 0
  fi
  ( cd "$ROOT/infra/aws" \
    && terraform fmt -check -diff \
    && terraform init -backend=false -input=false >/dev/null \
    && terraform validate )
}
step infra . "terraform fmt + validate" infra_checks

# ---- abis-drift.yml --------------------------------------------------------------------
# Regenerates in place and fails if the committed files move. Restores them either way, so a
# local run never leaves the tree dirty the way the CI runner can afford to.
abis_drift() {
  ( cd "$ROOT/contracts/execution" && forge build ) >/dev/null || return 1
  node "$ROOT/packages/abis/scripts/generate.mjs" >/dev/null || return 1
  if [ -n "$(git -C "$ROOT" status --porcelain packages/abis/src/generated)" ]; then
    echo "packages/abis is stale — run 'pnpm abis:generate' and commit:" >&2
    git -C "$ROOT" --no-pager diff packages/abis/src/generated >&2
    git -C "$ROOT" checkout -- packages/abis/src/generated
    return 1
  fi
  return 0
}
step abis . "abis drift" abis_drift

# ----------------------------------------------------------------------------------------
printf '\n'
if [ ${#FAILED[@]} -eq 0 ]; then
  printf '\033[32mall checks passed\033[0m — this is what CI runs\n'
  exit 0
fi
printf '\033[31m%d check(s) failed:\033[0m\n' "${#FAILED[@]}"
printf '  %s\n' "${FAILED[@]}"
exit 1
