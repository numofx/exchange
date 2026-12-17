#!/usr/bin/env bash
# MXNB-31MAR27's maker account, funded by splitting the December maker's 1,000 USDC (owner's decision 2026-12-16).
# Run by the OWNER from the laptop (it moves funds); each step reads the chain first and is skipped once done.
#
#   1. withdraw  #77 (0xbd8D…2D1A) cash.withdraw(77, 500 USDC, 0xF8a1…b0f6). Refused unless the December maker's
#                running task already quotes the halved curve (MM_BOOK_CURVE 4@0,...), and unless #77 holds >= 1,000.
#   2. account   from 0xF8a1…b0f6: SubAccounts.createAccount(itself, MarginEngine v2), unless it already owns one
#   3. deposit   USDC approve(cash, 500), cash.deposit(id, 500)
#   4. allow     setAssetAllowances(id, book v3, [(future, max, max), (cash, max, max)])
#
# Keys are read from SSM inside the script and never printed; each is checked to derive its wallet first.
#
#   AWS_PROFILE=numo RPC_URL=... scripts/ops/mxnb_31mar27_maker_setup.sh          # reads only, sends nothing
#   AWS_PROFILE=numo RPC_URL=... scripts/ops/mxnb_31mar27_maker_setup.sh --send
set -euo pipefail

: "${RPC_URL:?RPC_URL is required}"
SEND=${1:-}
[ "$(cast chain-id --rpc-url "$RPC_URL")" = 8453 ] || { echo "not Base mainnet"; exit 1; }

DEC_OWNER=0xbd8D4Ed4a4D1ee35c0aCCE9F5F8b45ee0dc82D1A
MAR_OWNER=0xF8a13997a32111b9004Ba9Ed3e34AB8dc32Bb0f6
DEC_ACCOUNT=77
CASH=0xA74E49b4Ed7cb176bc02ef4D8a1A3240C9aD4272
SUBACCOUNTS=0x7019244E25FA416e6Ca2ed2F3cA25277aef72843
USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
ENGINE=0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950
BOOK=0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1
FUTURE=0x48C99AE6Cb20AF12ea676C4eB32147AC2429926e
AMOUNT=500000000            # 500 USDC, 6 dp
AMOUNT18=500000000000000000000
MAX=115792089237316195423570985008687907853269984665640564039457584007913129639935
MIN_GAS_WEI=5000000000000000 # 0.005 ETH

c() { cast call "$@" --rpc-url "$RPC_URL" | awk '{print $1}'; }
# a >= b on unbounded integers: bash's -ge wraps past 2^63, and 18-dp amounts (1,000 = 1e21) are past it
ge() { python3 -c "import sys; sys.exit(0 if int(sys.argv[1]) >= int(sys.argv[2]) else 1)" "$1" "$2"; }
key() {
  local k; k=$(aws ssm get-parameter --region us-east-1 --name "$1" --with-decryption --query Parameter.Value --output text)
  [ "$(cast wallet address --private-key "$k")" = "$2" ] || { echo "the key in $1 does not derive $2"; exit 1; }
  printf '%s' "$k"
}
send() { [ "$SEND" = --send ] || { echo "    (dry run) would send: ${*:3}"; return 0; }
  cast send --rpc-url "$RPC_URL" --private-key "$1" "${@:2}" --json | python3 -c "import json,sys;r=json.load(sys.stdin);print('    tx',r['transactionHash'],'status',int(r['status'],16));sys.exit(int(r['status'],16)!=1)"; }

dec_cash=$(c $SUBACCOUNTS 'getBalance(uint256,address,uint256)(int256)' $DEC_ACCOUNT $CASH 0)
mar_eth=$(cast balance $MAR_OWNER --rpc-url "$RPC_URL")
mar_usdc=$(c $USDC 'balanceOf(address)(uint256)' $MAR_OWNER)
mar_accounts=$(c $SUBACCOUNTS 'balanceOf(address)(uint256)' $MAR_OWNER)
echo "#77 cash $dec_cash; March wallet ETH $mar_eth wei, USDC $mar_usdc, accounts $mar_accounts"
ge "$mar_eth" "$MIN_GAS_WEI" || { echo "fund $MAR_OWNER with ETH first (>= 0.005)"; exit 1; }

# 1. withdraw: only from a #77 still holding the whole 1,000, and only once December quotes the halved curve
if [ "$mar_accounts" = 0 ] && ! ge "$mar_usdc" "$AMOUNT"; then
  ge "$dec_cash" 1000000000000000000000 || { echo "#77 holds under 1,000: already withdrawn? stop and look"; exit 1; }
  td=$(aws ecs describe-services --region us-east-1 --cluster numo-exchange --services market-maker-book-mxnb \
         --query 'services[0].taskDefinition' --output text)
  curve=$(aws ecs describe-task-definition --region us-east-1 --task-definition "$td" \
         --query "taskDefinition.containerDefinitions[0].environment[?name=='MM_BOOK_CURVE'].value" --output text)
  case "$curve" in 4@0,*) echo "December quotes the halved curve ($curve)";;
    *) echo "December's maker still quotes $curve: halve it first (market-maker-book-mxnb.tf)"; exit 1;; esac
  echo "1. withdraw 500 USDC from #77 to $MAR_OWNER"
  K=$(key /numo/exchange/mm_book_mxnb_private_key $DEC_OWNER)
  send "$K" $CASH 'withdraw(uint256,uint256,address)' $DEC_ACCOUNT $AMOUNT $MAR_OWNER; unset K
else
  echo "1. withdraw: done (the March wallet holds the USDC or an account)"
fi

K=$(key /numo/exchange/mm_book_mxnb_mar_private_key $MAR_OWNER)
# 2. account. SubAccounts is not enumerable: the id comes from createAccount's mint (Transfer from 0), and a rerun
#    after it passes MAR_ACCOUNT_ID, which is checked to be the March wallet's.
ID=${MAR_ACCOUNT_ID:-}
if [ "$(c $SUBACCOUNTS 'balanceOf(address)(uint256)' $MAR_OWNER)" = 0 ]; then
  echo "2. createAccount($MAR_OWNER, engine v2)"
  if [ "$SEND" = --send ]; then
    ID=$(cast send --rpc-url "$RPC_URL" --private-key "$K" $SUBACCOUNTS 'createAccount(address,address)' $MAR_OWNER $ENGINE --json |
      python3 -c "
import json,sys
r=json.load(sys.stdin); assert int(r['status'],16)==1, 'createAccount reverted'
t='0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef'
ids=[int(l['topics'][3],16) for l in r['logs'] if l['topics'][0]==t and int(l['topics'][1],16)==0]
assert len(ids)==1, ids; print(ids[0]); print('    tx', r['transactionHash'], file=sys.stderr)")
  else
    echo "    (dry run) would send: createAccount; the dry run ends here"; exit 0
  fi
fi
[ -n "$ID" ] || { echo "the March wallet already owns an account: rerun with MAR_ACCOUNT_ID=<its id>"; exit 1; }
[ "$(c $SUBACCOUNTS 'ownerOf(uint256)(address)' "$ID")" = "$MAR_OWNER" ] || { echo "#$ID is not the March wallet's"; exit 1; }
[ "$(c $SUBACCOUNTS 'manager(uint256)(address)' "$ID")" = "$ENGINE" ] || { echo "#$ID is not under MarginEngine v2"; exit 1; }
echo "   account #$ID"

# 3. deposit
if ! ge "$(c $SUBACCOUNTS 'getBalance(uint256,address,uint256)(int256)' "$ID" $CASH 0)" "$AMOUNT18"; then
  echo "3. approve and deposit 500 USDC into #$ID"
  ge "$(c $USDC 'allowance(address,address)(uint256)' $MAR_OWNER $CASH)" "$AMOUNT" || send "$K" $USDC 'approve(address,uint256)' $CASH $AMOUNT
  send "$K" $CASH 'deposit(uint256,uint256)' "$ID" $AMOUNT
fi

# 4. the book's allowances on both assets
echo "4. setAssetAllowances(#$ID, book v3, future and cash, max both ways)"
send "$K" $SUBACCOUNTS 'setAssetAllowances(uint256,address,(address,uint256,uint256)[])' "$ID" $BOOK \
  "[($FUTURE,$MAX,$MAX),($CASH,$MAX,$MAX)]"
unset K

echo "read back: #$ID cash $(c $SUBACCOUNTS 'getBalance(uint256,address,uint256)(int256)' "$ID" $CASH 0);" \
     "#77 cash $(c $SUBACCOUNTS 'getBalance(uint256,address,uint256)(int256)' $DEC_ACCOUNT $CASH 0)"
echo "set onchain_book_mxnb_31mar27_maker_account_id = \"$ID\" (infra/aws/market-maker-book-mxnb-31mar27.tf)"
