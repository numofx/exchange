#!/usr/bin/env python3
"""Propose OnchainBook v3's vault batches: ONE book, EURC market 1 and cNGN market 2 (deploy-onchain-book-v3.s.sol).

  book-setup   ONCHAIN_BOOK_V3_VAULT_ACTIONS.json: accept the book, allow both makers. Opens nothing.
  book-enable  ONCHAIN_BOOK_V3_ENABLE_VAULT_ACTIONS.json: each market's deployed parameters with enabled.

Every action is rebuilt here from ONCHAIN_BOOK_V3.json and must match the file exactly (to, calldata, value), digest
recomputed (keccak(to || keccak(data))). An action whose postcondition already holds is skipped; gates are re-read
before every action.

The gates are propose_onchain_book_batch.py's, run once per market with that module pointed at the market (its BOOK,
EURC or cNGN, and BOOK_MARKET):
  setup   nominated; series on each market; parity: the book-wide settings (SubAccounts, cash, fee account and the
          TradeModule's, gas floor, tax 0, router, B4, the deployer silent), each market's (series, adapter or none
          and the index it is tied to, tick, lot, fee, ages, caps, self-priced cap, disabled), and v3's own: exactly
          two markets, each market's resting-order minimum and cap, the taker and orders engines the book was built
          with (each on the book's SubAccounts and cash, the orders engine on the book's taker).
  enable  custody (the vault owns the book, both makers allowed, both markets still disabled); per market: series
          open, index answers, fee is the instruments registry's (markets-service /markets), makers (informational);
          parity, owned.

It NEVER signs, executes or broadcasts. Without --propose it prints the gates and the sheet. With --propose each action
goes to the MPCVault app for a human to approve, one at a time, from the vault.

Env (or ~/.numo-mark-keeper.env): MPCVAULT_TOKEN, MPCVAULT_VAULT, VAULT_ADDRESS, RPC_URL, MARKETS_URL.

  python3 scripts/ops/propose_onchain_book_v3_batch.py book-setup             # check + sheet, proposes nothing
  python3 scripts/ops/propose_onchain_book_v3_batch.py book-setup --propose
  python3 scripts/ops/propose_onchain_book_v3_batch.py book-enable
  python3 scripts/ops/propose_onchain_book_v3_batch.py --self-test
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from dataclasses import asdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import propose_onchain_book_batch as pb  # noqa: E402

Gate, Chain, report, v1p, v2p = pb.Gate, pb.Chain, pb.report, pb.v1p, pb.v2p
word_address, word_uint, digest = pb.word_address, pb.word_uint, pb.digest

NAME = "ONCHAIN_BOOK_V3"
SETUP, ENABLE = pb.SETUP, pb.ENABLE
FILES = {SETUP: f"{NAME}_VAULT_ACTIONS.json", ENABLE: f"{NAME}_ENABLE_VAULT_ACTIONS.json"}
# the book's markets: id -> (the artifact's key, propose_onchain_book_batch's BOOKS entry, the series' artifact)
MARKETS = {1: ("eurc", "eurc", "EURC_FUTURE_V3.json"), 2: ("cngn", "cngn", "MARGIN_ENGINE_V2.json")}

SIGNATURES = {
  "taker": "taker()",
  "orders": "orders()",
  "orderParams": "orderParams(uint256)",
  "subAccounts": "subAccounts()",
  "cash": "cash()",
}
PINNED = {"taker": "0x782b3602", "orders": "0x4fb764c9", "orderParams": "0xea1b7361", "subAccounts": "0x779e5012",
          "cash": "0x961be391"}


def selector(name: str) -> str:
  return "0x" + pb.keccak(SIGNATURES[name].encode()).hex()[:8]


def market_view(d: dict, market: int) -> dict:
  """Market `market` as propose_onchain_book_batch's one-market artifact: the book-wide fields and the market's own."""
  key = MARKETS[market][0]
  return {**{k: v for k, v in d.items() if k not in ("eurc", "cngn")}, **d[key], "bookMarketId": market}


def on_market(market: int) -> None:
  """Point propose_onchain_book_batch's per-market gates at `market`."""
  pb.BOOK = pb.BOOKS[MARKETS[market][1]]
  pb.BOOK_MARKET = market


def check_artifact(d: dict, root: Path) -> None:
  if int(d.get("version", 0)) != 3:
    raise SystemExit(f"{NAME}.json records version {d.get('version')}, not 3")
  for key in ("book", "taker", "orders", "router", "manager", "cash", "tradeModule"):
    if int(d[key], 16) == 0:
      raise SystemExit(f"{NAME}.json records no {key}")
  if int(d["priorityTaxRate"]) != 0:
    raise SystemExit(f"{NAME}.json: the priority tax is on (B12: off at rollout)")
  if not 0 < int(d["selfPricedTtlCap"]) <= min(pb.MAX_SELF_PRICED_TTL_CAP, int(d["maxTtl"])):
    raise SystemExit(f"{NAME}.json: self-priced ttl cap {d['selfPricedTtlCap']} outside 1..60 s (C6)")
  owners = set()
  for market, (key, book, series_file) in MARKETS.items():
    m, series = d[key], json.loads((root / series_file).read_text())
    if int(m["bookMarketId"]) != market:
      raise SystemExit(f"{NAME}.json {key} is market {m['bookMarketId']}, not {market}")
    for field in ("future", "indexFeed"):
      if m[field].lower() != series[field].lower():
        raise SystemExit(f"{NAME}.json {key}.{field} {m[field]} is not {series_file}'s {series[field]}")
    for field in ("manager", "cash", "tradeModule"):
      if d[field].lower() != series[field].lower():
        raise SystemExit(f"{NAME}.json {field} {d[field]} is not {series_file}'s {series[field]}")
    want_adapter = series.get("adapter", "0x" + "0" * 40) if book == "eurc" else "0x" + "0" * 40
    if m["adapter"].lower() != want_adapter.lower():
      raise SystemExit(f"{NAME}.json {key}.adapter {m['adapter']} is not {want_adapter}")
    if int(m["subId"]) != int(m["expiry"]):
      raise SystemExit(f"{NAME}.json {key}: subId {m['subId']} is not its expiry")
    if int(m["takerFeeRate"]) > 10**16:
      raise SystemExit(f"{NAME}.json {key}: taker fee over 1%")
    if not 0 < int(m["minLots"]) <= 1000 or not 0 < int(m["maxOrders"]) <= 65535:
      raise SystemExit(f"{NAME}.json {key}: order params {m['minLots']}, {m['maxOrders']} out of bounds")
    owners.add(m["makerOwner"].lower())
  if len(owners) != 2:
    raise SystemExit(f"{NAME}.json: the two markets' makers are one owner")


# ---------------------------------------------------------------------------------------------
# actions
# ---------------------------------------------------------------------------------------------

def calldata(name: str, *args: str) -> str:
  return pb.selector(name) + "".join(args)


def expected_actions(batch: str, d: dict) -> list[tuple[str, str]]:
  book = d["book"]
  if batch == SETUP:
    return [(book, calldata("acceptOwnership"))] + [
      (book, calldata("setMakerAllowed", word_address(d[MARKETS[m][0]]["makerOwner"]), word_uint(1))) for m in MARKETS]
  return [(book, enable_calldata(d, m)) for m in MARKETS]


def enable_calldata(d: dict, market: int) -> str:
  m = d[MARKETS[market][0]]
  return calldata("setMarketParams", word_uint(market), word_uint(int(m["takerFeeRate"])), word_uint(int(d["takeMaxAge"])),
                  word_uint(int(d["maxTtl"])), word_uint(int(d["maxMakers"])), word_uint(1))


def verify_actions(batch: str, d: dict, actions: list[dict]) -> None:
  want = expected_actions(batch, d)
  if len(actions) != len(want):
    raise SystemExit(f"{batch}: {len(actions)} actions in the file, {len(want)} expected")
  for i, (action, (to, data)) in enumerate(zip(actions, want)):
    if action["to"].lower() != to.lower() or action["data"].lower() != data.lower():
      raise SystemExit(f"{batch} action {i} ({action.get('description')}) is not what the deployment implies")
    if str(action.get("value", "0")) != "0":
      raise SystemExit(f"{batch} action {i} carries value")
    if action["digest"].lower() != digest(to, data).lower():
      raise SystemExit(f"{batch} action {i}: digest {action['digest']} does not match its own to and data")


def postconditions(chain: Chain, batch: str, d: dict, vault: str) -> list:
  book = d["book"]
  allowed = lambda owner: chain.word(book, pb.selector("makerAllowed") + word_address(owner)) == 1  # noqa: E731
  enabled = lambda m: chain.word(book, pb.selector("markets") + word_uint(m), pb.MARKET_WORDS["enabled"]) == 1  # noqa: E731
  if batch == SETUP:
    return [lambda: chain.address(book, "owner").lower() == vault.lower()] + [
      (lambda o=d[MARKETS[m][0]]["makerOwner"]: allowed(o)) for m in MARKETS]
  return [(lambda m=m: enabled(m)) for m in MARKETS]


# ---------------------------------------------------------------------------------------------
# gates
# ---------------------------------------------------------------------------------------------

def v3_pairs(chain: Chain, d: dict) -> list[tuple[str, object, object]]:
  """v3's own: two markets, each one's order params, the engines the book was built with."""
  book = d["book"]
  a = lambda to, name: "0x" + chain.call(to, selector(name))[24:64]  # noqa: E731
  pairs: list[tuple[str, object, object]] = [
    ("book markets", chain.word(book, pb.selector("nextMarketId")), 3),
    ("book taker engine", a(book, "taker"), d["taker"]),
    ("book orders engine", a(book, "orders"), d["orders"]),
    ("taker's SubAccounts", a(d["taker"], "subAccounts"), d["subAccounts"]),
    ("taker's cash", a(d["taker"], "cash"), d["cash"]),
    ("orders' SubAccounts", a(d["orders"], "subAccounts"), d["subAccounts"]),
    ("orders' cash", a(d["orders"], "cash"), d["cash"]),
    ("orders' taker", a(d["orders"], "taker"), d["taker"]),
  ]
  for market in MARKETS:
    m = d[MARKETS[market][0]]
    pairs += [(f"market {market} min lots", chain.word(book, selector("orderParams") + word_uint(market), 0), int(m["minLots"])),
              (f"market {market} max orders", chain.word(book, selector("orderParams") + word_uint(market), 1), int(m["maxOrders"]))]
  return pairs


def gate_parity(chain: Chain, d: dict, vault: str, attached: bool) -> Gate:
  try:
    pairs = pb.book_pairs(chain, market_view(d, 1)) + v3_pairs(chain, d)
    for market in MARKETS:
      on_market(market)
      view = market_view(d, market)
      w = lambda to, name, *args: chain.word(to, pb.selector(name) + "".join(args))  # noqa: E731
      mk = lambda field, view=view: pb.market_word(chain, view, field)  # noqa: E731
      addr = lambda field, mk=mk: "0x" + format(mk(field), "040x")  # noqa: E731
      # the one-market check of the book's market count is replaced by v3_pairs' (two markets)
      pairs += [(f"market {market}: {name}", got, want) for name, got, want in pb.market_pairs(chain, view, w, mk, addr)
                if name != "book markets"]
    pairs.append(pb.owner_pair(chain, d, vault, attached))
  except Exception as exc:  # noqa: BLE001 -- unreadable holds
    return Gate("parity", False, f"the book unreadable: {str(exc)[:120]}")
  bad = v1p.parity_mismatches(pairs)
  if bad:
    return Gate("parity", False, f"{len(bad)} setting(s) differ from the deploy: " + "; ".join(bad[:4]))
  return Gate("parity", True, f"all {len(pairs)} settings as deployed; deployer {d['deployer']} has sent nothing unaudited since")


def per_market(market: int, gate: Gate) -> Gate:
  return Gate(f"{gate.name} {MARKETS[market][0]}", gate.ok, gate.detail)


def gate_setup(chain: Chain, d: dict, vault: str) -> list[Gate]:
  holders = (chain.address(d["book"], "owner").lower(), chain.address(d["book"], "pendingOwner").lower())
  gates = [Gate("nominated", vault.lower() in holders, "the book nominated to or owned by the vault"
                if vault.lower() in holders else f"the book is not nominated to the vault (owner, pending: {holders})")]
  for market in MARKETS:
    on_market(market)
    gates.append(per_market(market, pb.gate_series(chain, market_view(d, market), need_open=False)))
  return gates + [gate_parity(chain, d, vault, attached=False)]


def gate_enable(chain: Chain, d: dict, vault: str, markets_url: str) -> list[Gate]:
  problems = []
  if chain.address(d["book"], "owner").lower() != vault.lower():
    problems.append("the vault does not own the book")
  gates = []
  for market in MARKETS:
    on_market(market)
    view = market_view(d, market)
    if chain.word(d["book"], pb.selector("makerAllowed") + word_address(view["makerOwner"])) != 1:
      problems.append(f"the {MARKETS[market][0]} maker {view['makerOwner']} is not allowed: {SETUP} has not landed")
    if pb.market_word(chain, view, "enabled"):
      problems.append(f"market {market} is already enabled")
    gates += [per_market(market, g) for g in (pb.gate_series(chain, view, need_open=True), pb.gate_index(chain, view),
                                             pb.gate_fee(chain, view, markets_url), pb.gate_makers(chain, view))]
  custody = Gate("custody", not problems, "; ".join(problems) or "the vault owns the book; both makers allowed; both disabled")
  return [custody] + gates + [gate_parity(chain, d, vault, attached=True)]


# ---------------------------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------------------------

def run_batch(args, d: dict, chain: Chain, rpc_url: str, vault: str, markets_url: str) -> int:
  actions = json.loads((args.dir / FILES[args.batch]).read_text())
  verify_actions(args.batch, d, actions)

  def gates() -> list[Gate]:
    return gate_setup(chain, d, vault) if args.batch == SETUP else gate_enable(chain, d, vault, markets_url)

  current = gates()
  passed = report(current)
  holds = postconditions(chain, args.batch, d, vault)
  done = [h() for h in holds]
  print()
  for i, a in enumerate(actions):
    print(f"  {i}  {'landed ' if done[i] else 'pending'}  {a['to']}  {a['digest']}  {a['description']}")
  if args.json:
    print(json.dumps({"gates": [asdict(g) for g in current], "landed": done}))
  if all(done):
    print(f"\n{args.batch}: every action has landed; nothing to propose.")
    return 0
  if not passed:
    print("\nGATES FAILED: nothing proposed.")
    return 1
  if not args.propose:
    print("\ndry run: nothing proposed. Re-run with --propose; compare each digest with MPCVault before approving.")
    return 0
  token, vault_uuid = v2p.credentials()
  first = done.index(False)
  for i, a in enumerate(actions):
    if holds[i]():
      print(f"  [{i}] already landed, skipped: {a['description']}")
      continue
    if i > first:
      again = pb.gates_after_mining(gates)
      if not report(again):
        raise SystemExit(f"a gate failed before action {i}: stop and investigate")
    v2p.await_approval(token, vault_uuid, vault, a, rpc_url, holds[i])
  print(f"\n{args.batch}: done." + (" EURC and cNGN are open on OnchainBook v3." if args.batch == ENABLE else ""))
  return 0


# ---------------------------------------------------------------------------------------------
# self-test
# ---------------------------------------------------------------------------------------------

def _artifact() -> dict:
  a = lambda n: "0x" + format(n, "040x")  # noqa: E731
  market = lambda mid, owner, fee, adapter: {  # noqa: E731
    "bookMarketId": mid, "symbol": "X", "future": a(0xF0 + mid), "adapter": adapter, "indexFeed": a(0xE0 + mid),
    "subId": 1798729200, "expiry": 1798729200, "lastTradeTime": 1798727400, "tickSize": 10**12,
    "takerFeeRate": fee, "minLots": 10, "maxOrders": 1000, "makerOwner": owner}
  return {"book": a(0xB00C), "version": 3, "taker": a(0x7A), "orders": a(0x0D), "router": a(0x40), "deployBlock": 1,
          "deployer": a(0xDE), "deployerNonce": 5, "subAccounts": a(0x5A), "manager": a(0xE6), "cash": a(0xCA),
          "tradeModule": a(0x7D), "feeRecipient": 22, "lotSize": 10**15, "takeMaxAge": 1, "maxTtl": 3600,
          "maxMakers": 10, "gasFloor": 700000, "priorityTaxRate": 0, "selfPricedTtlCap": 60,
          "eurc": market(1, a(0x3448), 5 * 10**14, a(0x9E)), "cngn": market(2, a(0x7B96), 15 * 10**14, a(0))}


def _cast_calldata(sig: str, *args: str) -> str:
  return subprocess.run(["cast", "calldata", sig, *args], capture_output=True, text=True, check=True).stdout.strip()


def self_test() -> int:
  for name, sig in SIGNATURES.items():
    assert selector(name) == PINNED[name], f"{sig}: {selector(name)} != pinned {PINNED[name]}"
  d = _artifact()

  # the actions are what cast encodes
  setup = expected_actions(SETUP, d)
  assert [data for _, data in setup] == [
    _cast_calldata("acceptOwnership()"),
    _cast_calldata("setMakerAllowed(address,bool)", d["eurc"]["makerOwner"], "true"),
    _cast_calldata("setMakerAllowed(address,bool)", d["cngn"]["makerOwner"], "true")]
  enable = expected_actions(ENABLE, d)
  assert [data for _, data in enable] == [
    _cast_calldata("setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)", "1", str(5 * 10**14), "1", "3600", "10", "true"),
    _cast_calldata("setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)", "2", str(15 * 10**14), "1", "3600", "10", "true")]
  assert all(to == d["book"] for to, _ in setup + enable), "every action is on the book"

  # a file that differs from the artifact in any way is refused
  good = [{"to": to, "data": data, "value": "0", "digest": digest(to, data), "description": ""} for to, data in enable]
  verify_actions(ENABLE, d, good)
  for bad in ({"to": "0x" + "11" * 20}, {"data": enable[1][1][:-1] + "0"}, {"value": "1"}, {"digest": "0x" + "00" * 32}):
    try:
      verify_actions(ENABLE, d, [good[0], {**good[1], **bad}])
    except SystemExit:
      continue
    raise AssertionError(f"enable with {bad} accepted")
  try:
    verify_actions(ENABLE, d, good[:1])
    raise AssertionError("a short file accepted")
  except SystemExit:
    pass

  # each market's view carries its own series and the book-wide fields; the gates are pointed at it
  v = market_view(d, 2)
  assert v["future"] == d["cngn"]["future"] and v["book"] == d["book"] and v["bookMarketId"] == 2 and "eurc" not in v
  on_market(2)
  assert pb.BOOK is pb.BOOKS["cngn"] and pb.BOOK_MARKET == 2
  on_market(1)
  assert pb.BOOK is pb.BOOKS["eurc"] and pb.BOOK_MARKET == 1

  from abi_selectors import assert_script
  assert_script(__file__)
  print("self-test ok: selectors pinned; setup and enable are what cast encodes, on the book; a file differing in target, "
        "calldata, value, digest or count is refused; each market's gates run on its own series")
  return 0


def main() -> int:
  ap = argparse.ArgumentParser(description="Propose OnchainBook v3's vault batches")
  ap.add_argument("batch", nargs="?", choices=(SETUP, ENABLE))
  ap.add_argument("--propose", action="store_true", help="create MPCVault signing requests, one at a time")
  ap.add_argument("--self-test", action="store_true")
  ap.add_argument("--dir", type=Path, default=pb.ROOT / "deployments" / "8453", help="where the deploy wrote its artifacts")
  ap.add_argument("--json", action="store_true", help="print the gates as JSON on the last line")
  args = ap.parse_args()
  if args.self_test:
    return self_test()
  if not args.batch:
    ap.error(f"name a batch: {SETUP}, {ENABLE}")

  pb.load_env_file(Path.home() / ".numo-mark-keeper.env")
  rpc_url = os.environ.get("RPC_URL") or os.environ.get("BASE_RPC_URL", "")
  if not rpc_url:
    raise SystemExit("RPC_URL (or BASE_RPC_URL) is required")
  chain_id = int(pb.rpc(rpc_url, "eth_chainId", []), 16)
  if chain_id != 8453:
    raise SystemExit(f"expected Base mainnet (8453), got chain {chain_id}")
  vault = os.environ.get("VAULT_ADDRESS", pb.EXPECTED_VAULT)
  if vault.lower() != pb.EXPECTED_VAULT.lower():
    raise SystemExit(f"VAULT_ADDRESS {vault} is not the recorded vault {pb.EXPECTED_VAULT}")
  artifact = args.dir / f"{NAME}.json"
  if not artifact.exists():
    raise SystemExit(f"{artifact} does not exist: v3 is not deployed (deploy-onchain-book-v3.s.sol writes it)")
  d = json.loads(artifact.read_text())
  check_artifact(d, args.dir)
  return run_batch(args, d, Chain(rpc_url), rpc_url, vault, os.environ.get("MARKETS_URL", "https://api.numofx.com"))


if __name__ == "__main__":
  sys.exit(main())
