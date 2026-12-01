#!/usr/bin/env python3
"""Move the app's venue from the v2 books to OnchainBook v3 (ONCHAIN_BOOK_V3.json): the vault's actions on
BookTakeModule and BookCustodian around the cutover (docs/onchain-book-v3-runsheet.md).

  allow    BookTakeModule.setBookAllowed(v3, true)           immediate: gasless signed takes may use v3
           BookCustodian.queue(Book, v3)                       starts the custodian's 48 h delay (custody takes)
           BookCustodian.queue(Module, v3)                     and for `act` -> onAct (resting orders)
  enable   BookCustodian.enable(Book, v3), enable(Module, v3)  after the delay, inside its 7-day grace
  retire   after the cutover: the v2 31DEC26 markets disabled (their parameters as read, enabled = false),
           BookTakeModule.setBookAllowed(old, false) and BookCustodian.disallow(Book, old) for both old books

Gates (read live, all required):
  allow    v3's setup has landed (the vault owns it) and its parity holds (propose_onchain_book_v3_batch's); the vault
           owns BookTakeModule and BookCustodian
  enable   each queue's eta has passed and its grace has not
  retire   v3 is the venue: both v3 markets enabled, each with a maker's spline live; markets-service /book-depth
           serves v3 (its book and market) for both symbols, so the app already routes there; the custodian and
           the take module allow v3

Every action is built here; its digest is keccak(to || keccak(data)). An action whose postcondition already holds is
skipped. It NEVER signs, executes or broadcasts; with --propose each action goes to the MPCVault app, one at a time.

Env (or ~/.numo-mark-keeper.env): MPCVAULT_TOKEN, MPCVAULT_VAULT, VAULT_ADDRESS, RPC_URL, MARKETS_URL.

  python3 scripts/ops/propose_book_venue_v3.py allow             # gates + sheet, proposes nothing
  python3 scripts/ops/propose_book_venue_v3.py allow --propose
  python3 scripts/ops/propose_book_venue_v3.py --self-test
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.request
from dataclasses import asdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import propose_onchain_book_v3_batch as v3  # noqa: E402

pb = v3.pb
Gate, Chain, report, v2p = pb.Gate, pb.Chain, pb.report, pb.v2p
word_address, word_uint, digest = pb.word_address, pb.word_uint, pb.digest

ALLOW, ENABLE, RETIRE = "allow", "enable", "retire"
BOOK_TAKE = "0x1D1FcAa8C1677dF51dda4F26bc391B91b98dEBE3"  # contracts/execution/deployments/8453/BOOK_TAKE_MODULE.json
CUSTODIAN = "0xD8EBF2216Fd4ECA79272E76ad22131592EA0dfd6"  # BOOK_CUSTODIAN.json: the first; allow/enable queued v3 here
# BookCustodian v3 (BOOK_CUSTODIAN_V3.json, 2026-12-01): v3 allowed from its constructor, the app's custodian since. The
# retire gate reads it; the first custodian's queue for v3 is moot, and retire disallows the old books there.
APP_CUSTODIAN_FILE = "BOOK_CUSTODIAN_V3.json"
KIND_BOOK, KIND_MODULE = 2, 3  # BookCustodian.Kind
GRACE_SEC = 7 * 24 * 3600
# the v2 books and their 31DEC26 markets, which v3 replaces
OLD = {"eurc": ("ONCHAIN_BOOK_V2.json", 2), "cngn": ("ONCHAIN_BOOK_CNGN.json", 2)}

SIGNATURES = {
  "setBookAllowed": "setBookAllowed(address,bool)",
  "allowedBooks": "allowedBooks(address)",
  "queue": "queue(uint8,address)",
  "enable": "enable(uint8,address)",
  "disallow": "disallow(uint8,address)",
  "eta": "eta(uint8,address)",
  "allowed": "allowed(uint8,address)",
  "owner": "owner()",
  "setMarketParams": "setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)",
  "markets": "markets(uint256)",
  "makers": "makers(uint256)",
  "splines": "splines(uint256,uint256)",
}
PINNED = {
  "setBookAllowed": "0x07b52754", "allowedBooks": "0x5e341ac4", "queue": "0xe83afee3", "enable": "0xdd908373",
  "disallow": "0xeb70663f", "eta": "0x554da639", "allowed": "0xe4413667", "owner": "0x8da5cb5b",
  "setMarketParams": "0x9910da7d", "markets": "0xb1283e77", "makers": "0x33f02fa2", "splines": "0xe5dd8989",
}
MARKET_WORDS = pb.MARKET_WORDS


def selector(name: str) -> str:
  return "0x" + pb.keccak(SIGNATURES[name].encode()).hex()[:8]


def action(description: str, to: str, data: str) -> dict:
  return {"description": description, "to": to, "value": "0", "data": data, "digest": digest(to, data)}


# ---------------------------------------------------------------------------------------------
# actions and their postconditions
# ---------------------------------------------------------------------------------------------

def old_books(root: Path) -> dict[str, str]:
  return {key: json.loads((root / f).read_text())["book"] for key, (f, _) in OLD.items()}


def old_market_params(chain: Chain, book: str, market: int) -> list[int]:
  """The old market's parameters as setMarketParams takes them: fee, takeMaxAge, maxTtl, maxMakers."""
  w = lambda f: chain.word(book, selector("markets") + word_uint(market), MARKET_WORDS[f])  # noqa: E731
  return [w("takerFeeRate"), w("takeMaxAge"), w("maxTtl"), w("maxMakers")]


def disable_calldata(market: int, params: list[int]) -> str:
  fee, age, ttl, makers = params
  return selector("setMarketParams") + "".join(word_uint(x) for x in (market, fee, age, ttl, makers, 0))


def actions_for(batch: str, v3book: str, old: dict[str, str], old_params: dict[str, list[int]]) -> list[dict]:
  if batch == ALLOW:
    return [action(f"bookTake.setBookAllowed({v3book}, true) [OnchainBook v3: signed takes]", BOOK_TAKE,
                   selector("setBookAllowed") + word_address(v3book) + word_uint(1)),
            action(f"custodian.queue(Book, {v3book}) [48 h: custody takes on v3]", CUSTODIAN,
                   selector("queue") + word_uint(KIND_BOOK) + word_address(v3book)),
            action(f"custodian.queue(Module, {v3book}) [48 h: resting orders through act]", CUSTODIAN,
                   selector("queue") + word_uint(KIND_MODULE) + word_address(v3book))]
  if batch == ENABLE:
    return [action(f"custodian.enable(Book, {v3book})", CUSTODIAN, selector("enable") + word_uint(KIND_BOOK) + word_address(v3book)),
            action(f"custodian.enable(Module, {v3book})", CUSTODIAN, selector("enable") + word_uint(KIND_MODULE) + word_address(v3book))]
  out = []
  for key, (_, market) in OLD.items():
    out.append(action(f"{key} v2 book.setMarketParams({market}, ..., enabled = false) [31DEC26 off the old book]",
                      old[key], disable_calldata(market, old_params[key])))
  for key in OLD:
    out.append(action(f"bookTake.setBookAllowed({old[key]}, false) [the old {key} book]", BOOK_TAKE,
                      selector("setBookAllowed") + word_address(old[key]) + word_uint(0)))
    out.append(action(f"custodian.disallow(Book, {old[key]}) [the old {key} book]", CUSTODIAN,
                      selector("disallow") + word_uint(KIND_BOOK) + word_address(old[key])))
  return out


def postconditions(chain: Chain, batch: str, v3book: str, old: dict[str, str]) -> list:
  allowed_take = lambda b: chain.word(BOOK_TAKE, selector("allowedBooks") + word_address(b)) == 1  # noqa: E731
  allowed = lambda k, b: chain.word(CUSTODIAN, selector("allowed") + word_uint(k) + word_address(b)) == 1  # noqa: E731
  eta = lambda k, b: chain.word(CUSTODIAN, selector("eta") + word_uint(k) + word_address(b))  # noqa: E731
  if batch == ALLOW:
    return [lambda: allowed_take(v3book),
            lambda: allowed(KIND_BOOK, v3book) or eta(KIND_BOOK, v3book) > 0,
            lambda: allowed(KIND_MODULE, v3book) or eta(KIND_MODULE, v3book) > 0]
  if batch == ENABLE:
    return [lambda: allowed(KIND_BOOK, v3book), lambda: allowed(KIND_MODULE, v3book)]
  enabled = lambda b, m: chain.word(b, selector("markets") + word_uint(m), MARKET_WORDS["enabled"]) == 1  # noqa: E731
  out = [(lambda k=k: not enabled(old[k], OLD[k][1])) for k in OLD]
  for k in OLD:
    out += [(lambda k=k: not allowed_take(old[k])), (lambda k=k: not allowed(KIND_BOOK, old[k]))]
  return out


# ---------------------------------------------------------------------------------------------
# gates
# ---------------------------------------------------------------------------------------------

def gate_custody(chain: Chain, vault: str) -> Gate:
  bad = [name for name, to in (("BookTakeModule", BOOK_TAKE), ("BookCustodian", CUSTODIAN))
         if chain.address(to, "owner").lower() != vault.lower()]
  return Gate("custody", not bad, f"the vault does not own {', '.join(bad)}" if bad
              else "the vault owns BookTakeModule and BookCustodian")


def eta_verdict(etas: dict[str, int], now: int, enabled: dict[str, bool] | None = None) -> Gate:
  """Each kind's queue: past its 48 h and inside its grace. A kind already enabled has landed (`enable` deletes its
  eta), so it is not a problem: a resumed batch would otherwise stop before its second action."""
  problems = []
  for name, when in etas.items():
    if (enabled or {}).get(name):
      continue
    if when == 0:
      problems.append(f"{name} is not queued ({ALLOW} first)")
    elif now < when:
      problems.append(f"{name} unlocks in {(when - now) / 3600:.1f} h")
    elif now > when + GRACE_SEC:
      problems.append(f"{name}'s queue expired: queue it again")
  return Gate("delay", not problems, "; ".join(problems) or "both queues past their 48 h, inside the grace")


def live_makers(chain: Chain, book: str, market: int, now: int) -> int:
  raw = chain.call(book, selector("makers") + word_uint(market))
  n = int(raw[64:128], 16)
  live = 0
  for i in range(n):
    acc = int(raw[128 + 64 * i:192 + 64 * i], 16)
    s = lambda w: chain.word(book, selector("splines") + word_uint(market) + word_uint(acc), w)  # noqa: E731
    live += 1 if s(10) and now <= s(7) + s(8) else 0
  return live


def depth_verdict(served: dict[str, tuple[str, int]], v3book: str, want: dict[str, int]) -> Gate:
  bad = [f"{sym} served by {b} market {m}" for sym, (b, m) in served.items()
         if b.lower() != v3book.lower() or m != want[sym]]
  return Gate("depth", not bad, "; ".join(bad) or "/book-depth serves v3 for both symbols: the app routes there")


def gate_retire(chain: Chain, d: dict, v3book: str, markets_url: str, app_custodian: str = CUSTODIAN) -> list[Gate]:
  now = chain.head()
  problems = []
  for market, (key, _, _) in v3.MARKETS.items():
    if not chain.word(v3book, selector("markets") + word_uint(market), MARKET_WORDS["enabled"]):
      problems.append(f"v3 market {market} is disabled")
    elif live_makers(chain, v3book, market, now) == 0:
      problems.append(f"v3 market {market} ({key}) has no live maker spline")
  gates = [Gate("v3 live", not problems, "; ".join(problems) or "both v3 markets enabled and quoted")]
  served, want = {}, {d[k]["symbol"]: int(d[k]["bookMarketId"]) for k in ("eurc", "cngn")}
  try:
    for sym in want:
      with urllib.request.urlopen(f"{markets_url.rstrip('/')}/book-depth?symbol={sym}", timeout=20) as r:
        body = json.loads(r.read())
      served[sym] = (body.get("book", ""), int(body.get("market_id", 0)))
    gates.append(depth_verdict(served, v3book, want))
  except Exception as exc:  # noqa: BLE001
    gates.append(Gate("depth", False, f"/book-depth unreadable: {str(exc)[:100]}"))
  allowed = all(chain.word(app_custodian, selector("allowed") + word_uint(k) + word_address(v3book)) for k in (KIND_BOOK, KIND_MODULE)) \
    and chain.word(BOOK_TAKE, selector("allowedBooks") + word_address(v3book))
  gates.append(Gate("allowed", bool(allowed), "the custodian and the take module allow v3" if allowed
                    else "v3 is not allowed on the custodian or the take module: allow and enable first"))
  return gates


# ---------------------------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------------------------

def main() -> int:
  ap = argparse.ArgumentParser(description="Move the app's venue to OnchainBook v3")
  ap.add_argument("batch", nargs="?", choices=(ALLOW, ENABLE, RETIRE))
  ap.add_argument("--propose", action="store_true")
  ap.add_argument("--self-test", action="store_true")
  ap.add_argument("--dir", type=Path, default=pb.ROOT / "deployments" / "8453")
  ap.add_argument("--json", action="store_true")
  args = ap.parse_args()
  if args.self_test:
    return self_test()
  if not args.batch:
    ap.error(f"name a batch: {ALLOW}, {ENABLE}, {RETIRE}")

  pb.load_env_file(Path.home() / ".numo-mark-keeper.env")
  rpc_url = os.environ.get("RPC_URL") or os.environ.get("BASE_RPC_URL", "")
  if not rpc_url:
    raise SystemExit("RPC_URL (or BASE_RPC_URL) is required")
  if int(pb.rpc(rpc_url, "eth_chainId", []), 16) != 8453:
    raise SystemExit("expected Base mainnet (8453)")
  vault = os.environ.get("VAULT_ADDRESS", pb.EXPECTED_VAULT)
  if vault.lower() != pb.EXPECTED_VAULT.lower():
    raise SystemExit(f"VAULT_ADDRESS {vault} is not the recorded vault {pb.EXPECTED_VAULT}")
  markets_url = os.environ.get("MARKETS_URL", "https://api.numofx.com")
  d = json.loads((args.dir / f"{v3.NAME}.json").read_text())
  v3.check_artifact(d, args.dir)
  chain = Chain(rpc_url)
  v3book, old = d["book"], old_books(args.dir)
  old_params = {k: old_market_params(chain, old[k], OLD[k][1]) for k in OLD} if args.batch == RETIRE else {}
  actions = actions_for(args.batch, v3book, old, old_params)

  def gates() -> list[Gate]:
    if args.batch == ALLOW:
      owned = chain.address(v3book, "owner").lower() == vault.lower()
      return [Gate("v3 setup", owned, "the vault owns v3" if owned else "v3's book-setup has not landed"),
              v3.gate_parity(chain, d, vault, attached=True), gate_custody(chain, vault)]
    if args.batch == ENABLE:
      kinds = (("Book", KIND_BOOK), ("Module", KIND_MODULE))
      etas = {name: chain.word(CUSTODIAN, selector("eta") + word_uint(k) + word_address(v3book)) for name, k in kinds}
      on = {name: chain.word(CUSTODIAN, selector("allowed") + word_uint(k) + word_address(v3book)) == 1 for name, k in kinds}
      return [gate_custody(chain, vault), eta_verdict(etas, chain.head(), on)]
    app = args.dir / APP_CUSTODIAN_FILE
    app_custodian = json.loads(app.read_text())["custodian"] if app.exists() else CUSTODIAN
    return [gate_custody(chain, vault)] + gate_retire(chain, d, v3book, markets_url, app_custodian)

  current = gates()
  passed = report(current)
  holds = postconditions(chain, args.batch, v3book, old)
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
  for i, a in enumerate(actions):
    if holds[i]():
      print(f"  [{i}] already landed, skipped: {a['description']}")
      continue
    if not report(pb.gates_after_mining(gates)):
      raise SystemExit(f"a gate failed before action {i}: stop and investigate")
    v2p.await_approval(token, vault_uuid, vault, a, rpc_url, holds[i])
  print(f"\n{args.batch}: done.")
  return 0


def _cast(sig: str, *args: str) -> str:
  import subprocess
  return subprocess.run(["cast", "calldata", sig, *args], capture_output=True, text=True, check=True).stdout.strip()


def self_test() -> int:
  for name, sig in SIGNATURES.items():
    assert selector(name) == PINNED[name], f"{sig}: {selector(name)} != pinned {PINNED[name]}"
  v3book = "0x" + "b3" * 20
  old = {"eurc": "0x" + "e2" * 20, "cngn": "0x" + "c2" * 20}
  allow = actions_for(ALLOW, v3book, old, {})
  assert [a["data"] for a in allow] == [_cast("setBookAllowed(address,bool)", v3book, "true"),
                                        _cast("queue(uint8,address)", "2", v3book), _cast("queue(uint8,address)", "3", v3book)]
  assert [a["to"] for a in allow] == [BOOK_TAKE, CUSTODIAN, CUSTODIAN]
  enable = actions_for(ENABLE, v3book, old, {})
  assert [a["data"] for a in enable] == [_cast("enable(uint8,address)", "2", v3book), _cast("enable(uint8,address)", "3", v3book)]
  retire = actions_for(RETIRE, v3book, old, {"eurc": [5 * 10**14, 1, 3600, 10], "cngn": [15 * 10**14, 1, 3600, 10]})
  assert retire[0]["to"] == old["eurc"] and retire[0]["data"] == _cast(
    "setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)", "2", str(5 * 10**14), "1", "3600", "10", "false")
  assert retire[1]["to"] == old["cngn"] and retire[1]["data"].endswith("0" * 64), "disabled, the old parameters kept"
  assert [a["to"] for a in retire[2:]] == [BOOK_TAKE, CUSTODIAN, BOOK_TAKE, CUSTODIAN]
  assert retire[2]["data"] == _cast("setBookAllowed(address,bool)", old["eurc"], "false")
  assert retire[3]["data"] == _cast("disallow(uint8,address)", "2", old["eurc"])
  assert all(a["digest"] == digest(a["to"], a["data"]) for a in allow + enable + retire)

  # the delay: unqueued, early, ready, expired
  assert not eta_verdict({"Book": 0}, 100).ok
  assert not eta_verdict({"Book": 200}, 100).ok
  assert eta_verdict({"Book": 200, "Module": 200}, 200).ok
  assert not eta_verdict({"Book": 200}, 200 + GRACE_SEC + 1).ok
  # resumed after enable(Book) landed: its eta is deleted (0) but it is allowed; Module still gated on its own eta
  assert eta_verdict({"Book": 0, "Module": 200}, 200, {"Book": True, "Module": False}).ok
  assert not eta_verdict({"Book": 0, "Module": 300}, 200, {"Book": True, "Module": False}).ok
  # retirement waits for the app to be on v3
  assert depth_verdict({"EURC-31DEC26": (v3book, 1), "cNGN-31DEC26": (v3book, 2)}, v3book,
                       {"EURC-31DEC26": 1, "cNGN-31DEC26": 2}).ok
  assert not depth_verdict({"EURC-31DEC26": (old["eurc"], 2), "cNGN-31DEC26": (v3book, 2)}, v3book,
                           {"EURC-31DEC26": 1, "cNGN-31DEC26": 2}).ok

  from abi_selectors import assert_script
  assert_script(__file__)
  print("self-test ok: selectors pinned; allow, enable and retire are what cast encodes, on the take module, the "
        "custodian and the old books; the delay is refused unqueued, early and expired; retirement waits for depth on v3")
  return 0


if __name__ == "__main__":
  sys.exit(main())
