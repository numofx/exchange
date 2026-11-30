#!/usr/bin/env bash
# OnchainBookTaker and OnchainBookOrders run by DELEGATECALL in OnchainBook's storage, so each must lay out storage as
# the book does: the book's bases' three slots (OnchainBookEngineLayout declares them for the engines), then
# `OnchainBook.State s`, and nothing else. A variable added to any of them moves every slot the others write. This
# compares the compiled layouts (label, slot, offset, type) and fails on any difference.
#
# Run from contracts/risk-core. CI and scripts/verify.sh both run it, after a `forge build`.
set -euo pipefail

layout() {
  # --force: after a plain `forge build` the cached artifact has no layout and inspect reads nothing (seen 2026-11-30)
  forge inspect "src/periphery/$1.sol:$1" storageLayout --json --force \
    | python3 -c 'import json,sys; [print(e["label"], e["slot"], e["offset"], e["type"]) for e in json.load(sys.stdin)["storage"]]'
}

book=$(layout OnchainBook)
for engine in OnchainBookTaker OnchainBookOrders; do
  theirs=$(layout "$engine")
  if [[ "$book" != "$theirs" ]]; then
    echo "OnchainBook and $engine storage layouts differ:" >&2
    diff <(echo "$book") <(echo "$theirs") >&2 || true
    exit 1
  fi
done
echo "OnchainBook, OnchainBookTaker and OnchainBookOrders share one storage layout:"
echo "$book"
