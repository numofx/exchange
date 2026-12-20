#!/usr/bin/env bash
# A v3 cNGN maker's account (docs/cngn-future-v3-runsheet.md, step 8). Run by the OWNER from the laptop: it moves the
# maker wallet's own USDC. The wallet is funded first, by hand, with the USDC below and >= 0.005 ETH. Each step reads the
# chain first and is skipped once done.
#
#   1. account   from the maker wallet: SubAccounts.createAccount(itself, MarginEngine v2), unless it already owns one
#   2. deposit   USDC approve(cash), cash.deposit(id): tops the account up to USDC_AMOUNT, never past it
#   3. allow     setAssetAllowances(id, book v3, [(future, max, max), (cash, max, max)])
#
# The key is read from SSM inside the script and never printed; it is checked to derive MAKER_OWNER first. The future's
# address comes from CNGN_FUTURE_V3.json, so this refuses before the deploy.
#
#   SERIES=31mar27 MAKER_OWNER=0x... USDC_AMOUNT=1350 AWS_PROFILE=numo RPC_URL=... scripts/ops/cngn_v3_maker_setup.sh
#   ... scripts/ops/cngn_v3_maker_setup.sh --send      # the same, sending
#   MAKER_ACCOUNT_ID=<id> on a rerun after createAccount (SubAccounts cannot list an owner's accounts)
set -euo pipefail

: "${RPC_URL:?RPC_URL is required}" "${SERIES:?SERIES is required}" "${MAKER_OWNER:?MAKER_OWNER is required}"
: "${USDC_AMOUNT:?USDC_AMOUNT (whole USDC) is required}"
SEND=${1:-}
case "$SERIES" in 31mar27) ;; *) echo "SERIES is 31mar27: 31dec26 is deployed but never booked or made (propose_cngn_future_v3_batch.py BOOKED)"; exit 1;; esac
[[ "$USDC_AMOUNT" =~ ^[1-9][0-9]{0,4}$ ]] || { echo "USDC_AMOUNT is whole USDC, under 100,000"; exit 1; }
[[ -z "$SEND" || "$SEND" == --send ]] || { echo "unknown argument $SEND"; exit 1; }

DEPLOYMENTS="${DEPLOYMENTS_DIR:-$(cd "$(dirname "$0")/../.." && pwd)/deployments/8453}"
FUTURE=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['future'])" "$DEPLOYMENTS/CNGN_FUTURE_V3.json")
CASH=0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272
SUBACCOUNTS=0x7019244E25FA416e6Ca2ed2F3cA25277aef72843
USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
ENGINE=0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950
BOOK=0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1
MAX=115792089237316195423570985008687907853269984665640564039457584007913129639935
MIN_GAS_WEI=5000000000000000

c() { cast call "$@" --rpc-url "$RPC_URL" | awk '{print $1}'; }
# 18-dp amounts are past bash's 2^63: compare and subtract in python
ge() { python3 -c "import sys; sys.exit(0 if int(sys.argv[1]) >= int(sys.argv[2]) else 1)" "$1" "$2"; }
key() {
  local k; k=$(aws ssm get-parameter --region us-east-1 --name "$1" --with-decryption --query Parameter.Value --output text)
  python3 -c "import sys; sys.exit(sys.argv[1].lower() != sys.argv[2].lower())" "$(cast wallet address --private-key "$k")" "$2" ||
    { echo "the key in $1 does not derive $2" >&2; exit 1; }
  printf '%s' "$k"
}
send() { cast send --rpc-url "$RPC_URL" --private-key "$K" "$@" --json | python3 -c "
import json,sys
r=json.load(sys.stdin); print('    tx',r['transactionHash'],'status',int(r['status'],16)); sys.exit(int(r['status'],16)!=1)"; }

eth=$(cast balance "$MAKER_OWNER" --rpc-url "$RPC_URL")
usdc=$(c $USDC 'balanceOf(address)(uint256)' "$MAKER_OWNER")
accounts=$(c $SUBACCOUNTS 'balanceOf(address)(uint256)' "$MAKER_OWNER")
ID=${MAKER_ACCOUNT_ID:-}
echo "$SERIES maker $MAKER_OWNER: ETH $eth wei, USDC $usdc (6 dp), accounts $accounts; future $FUTURE"
ge "$eth" "$MIN_GAS_WEI" || { echo "fund it with ETH first (>= 0.005)"; exit 1; }
[ "$accounts" = 0 ] || [ -n "$ID" ] || { echo "it already owns an account: rerun with MAKER_ACCOUNT_ID=<its id>"; exit 1; }

held=0
if [ -n "$ID" ]; then
  [ "$(c $SUBACCOUNTS 'ownerOf(uint256)(address)' "$ID" | tr A-F a-f)" = "$(echo "$MAKER_OWNER" | tr A-F a-f)" ] || { echo "#$ID is not $MAKER_OWNER's"; exit 1; }
  [ "$(c $SUBACCOUNTS 'manager(uint256)(address)' "$ID")" = "$ENGINE" ] || { echo "#$ID is not under MarginEngine v2"; exit 1; }
  held=$(c $SUBACCOUNTS 'getBalance(uint256,address,uint256)(int256)' "$ID" $CASH 0)
fi
DEPOSIT=$(python3 -c "import sys; print(max(0, int(sys.argv[1]) * 10**6 - int(sys.argv[2]) // 10**12))" "$USDC_AMOUNT" "$held")
ge "$usdc" "$DEPOSIT" || { echo "it holds $usdc (6 dp) USDC, under the $DEPOSIT to deposit: fund it first"; exit 1; }

if [ "$SEND" != --send ]; then
  echo "(dry run) would send: ${ID:+(account #$ID exists) }${ID:-createAccount}, deposit $DEPOSIT (6 dp), the book's allowances on the future and cash"
  exit 0
fi

K=$(key "/numo/exchange/mm_book_cngn_v3_${SERIES}_private_key" "$MAKER_OWNER")
if [ -z "$ID" ]; then
  echo "1. createAccount"
  ID=$(cast send --rpc-url "$RPC_URL" --private-key "$K" $SUBACCOUNTS 'createAccount(address,address)' "$MAKER_OWNER" $ENGINE --json |
    python3 -c "
import json,sys
r=json.load(sys.stdin); assert int(r['status'],16)==1, 'createAccount reverted'
t='0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef'
ids=[int(l['topics'][3],16) for l in r['logs'] if l['topics'][0]==t and int(l['topics'][1],16)==0]
assert len(ids)==1, ids; print(ids[0]); print('    tx', r['transactionHash'], file=sys.stderr)")
  echo "   account #$ID (a rerun passes MAKER_ACCOUNT_ID=$ID)"
fi
if [ "$DEPOSIT" != 0 ]; then
  echo "2. approve and deposit $DEPOSIT (6 dp) USDC into #$ID"
  send $USDC 'approve(address,uint256)' $CASH "$DEPOSIT"
  send $CASH 'deposit(uint256,uint256)' "$ID" "$DEPOSIT"
fi
echo "3. setAssetAllowances(#$ID, book v3: future and cash)"
send $SUBACCOUNTS 'setAssetAllowances(uint256,address,(address,uint256,uint256)[])' "$ID" $BOOK "[($FUTURE,$MAX,$MAX),($CASH,$MAX,$MAX)]"
unset K
echo "read back: #$ID cash $(c $SUBACCOUNTS 'getBalance(uint256,address,uint256)(int256)' "$ID" $CASH 0)"
echo "next: cngn_v3_series[\"$SERIES\"].maker_account_id = \"$ID\" (infra/aws/cngn-future-v3.tf)"
