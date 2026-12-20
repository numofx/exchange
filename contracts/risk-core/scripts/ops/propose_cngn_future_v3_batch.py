#!/usr/bin/env python3
"""Propose the v3 cNGN future's vault batches: a new MarginEngine v2 market (4, NGN-V3) and its OnchainBook v3 markets.

Run-sheet: docs/cngn-future-v3-runsheet.md. The deploy script (deploy-cngn-future-v3.s.sol) writes CNGN_FUTURE_V3.json and
the first three batches' files:

  cngn3-setup        accept the future; createMarket("NGN-V3") (market 4); its oracles; whitelistAsset(future, 4, Future);
                     setFutureMarginRequirements(4, 15%, 25%). Opens nothing.
  cngn3-enable       the future on the TradeModule, then its cap (30 contracts, both sides and both series together).
  cngn3-book         each deployed series on the v3 book: createMarket, params (disabled), self-priced TTL cap, order params.
Built here, one series at a time (--series 31mar27; 31dec26 is deployed but not booked, see BOOKED):
  cngn3-maker        setMakerAllowed(--maker-owner, true): the series' own new maker wallet.
  cngn3-book-enable  setMarketParams(N, ..., true). Opens the series.

Every file action is rebuilt here and must match the file exactly (to, calldata, value, digest). An action whose
postcondition already holds is skipped; createMarket is not idempotent, so it is skipped only when the market it makes
is already this future's. Gates are re-read before every action after the first. Each gate names what it read.

It NEVER signs, executes or broadcasts. Without --propose it prints the gates and the sheet. With --propose each action
goes to the MPCVault app for a human to approve, one at a time, from the vault, through perp_cap_guard.

Env (or ~/.numo-mark-keeper.env): MPCVAULT_TOKEN, MPCVAULT_VAULT, VAULT_ADDRESS, RPC_URL.

  python3 scripts/ops/propose_cngn_future_v3_batch.py cngn3-setup             # check + sheet, proposes nothing
  python3 scripts/ops/propose_cngn_future_v3_batch.py cngn3-setup --propose
  python3 scripts/ops/propose_cngn_future_v3_batch.py --self-test
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import propose_margin_engine_v2_batch as v2p  # noqa: E402
import propose_mxnb_future_batch as mx  # noqa: E402  the same venue's encoders, book reads and verdicts
from propose_cngn_spot_batch import EXPECTED_VAULT, gates_after_mining, load_env_file, rpc  # noqa: E402

Gate, Chain, report = mx.Gate, mx.Chain, mx.report
word_address, word_uint, digest, selector = mx.word_address, mx.word_uint, mx.digest, mx.selector

ROOT = mx.ROOT
NAME = "CNGN_FUTURE_V3"
SETUP, ENABLE, BOOK, MAKER, BOOK_ENABLE = "cngn3-setup", "cngn3-enable", "cngn3-book", "cngn3-maker", "cngn3-book-enable"
FILES = {SETUP: f"{NAME}_VAULT_ACTIONS.json", ENABLE: f"{NAME}_ENABLE_VAULT_ACTIONS.json",
         BOOK: f"{NAME}_BOOK_VAULT_ACTIONS.json"}
PER_SERIES = (MAKER, BOOK_ENABLE)
# deploy-cngn-future-v3.s.sol's constants. The artifact records addresses, series and carry; these are checked by
# rebuilding every action from them.
MARKET_ID, MARKET_NAME, FUTURE_TYPE = 4, "NGN-V3", mx.FUTURE_TYPE
MM_REQ, IM_REQ, OI_CAP, ONE = 15 * 10**16, 25 * 10**16, 30 * 10**18, 10**18
CONTRACT_SIZE = 1_000_000 * ONE
BOOK_PARAMS = {"bookTick": 10**10, "bookLot": 10**15, "bookTakerFee": 15 * 10**14, "bookTakeMaxAge": 1,
               "bookMaxTtl": 3600, "bookMaxMakers": 10, "bookSelfPricedTtlCap": 60, "bookMinLots": 20,
               "bookMaxOrders": 1000}
EXPIRY = {"31mar27": 1806501600, "31dec26": 1798736400}
# The series that go on the book. Owner's decision 2026-12-20: December v3 is deployed and its keeper runs (marks, the
# fixing, the settlement), but it is never booked, made or listed: v2's cNGN-31DEC26 already trades that day. Its keeper
# is not optional: unsettled past its last trade it would hold activateIndexFeed to rescue-only for the whole future.
# The book file keeps both series' actions (as deployed, checked whole); only these are proposed.
BOOKED = ("31mar27",)


def booked_indices(d: dict) -> list[int]:
  """Positions in the book batch (four actions a series, in deployment order) of the booked series."""
  return [4 * i + j for i, k in enumerate(d["series"]) if k in BOOKED for j in range(4)]
INDEX_MIN, INDEX_MAX = 3 * 10**14, 15 * 10**14  # USD per NGN
OTHER_MAKERS = {"0x7b96cFc1C909318Ed55F50ABD7D2EFC52f1eBE4d": "#60's, the v2 cNGN maker",
                "0x3448ac0A3283951A2AFD5B3A582329ECA43CB47B": "the MM wallet (EURC maker)",
                **{s["makerOwner"]: f"{s['symbol']}'s maker" for s in mx.SERIES.values()}}


def load(directory: Path) -> dict:
  """The artifact, with the v2 engine's addresses and this script's constants beside it."""
  art, engine, book = (json.loads((directory / f"{n}.json").read_text())
                       for n in (NAME, "MARGIN_ENGINE_V2", "ONCHAIN_BOOK_V3"))
  for mine, theirs in ((art["manager"], engine["manager"]), (art["indexFeed"], engine["indexFeed"]),
                       (art["forwardFeed"], engine["forwardFeed"]), (art["book"], book["book"])):
    if mine.lower() != theirs.lower():
      raise SystemExit(f"{NAME}.json names {mine}, the live deployment has {theirs}")
  if int(art["marketId"]) != MARKET_ID:
    raise SystemExit(f"{NAME}.json: engine market {art['marketId']}, not {MARKET_ID}")
  series = {}
  for s in art["series"]:
    key = next((k for k, e in EXPIRY.items() if e == int(s["subId"])), None)
    if key is None or not s["symbol"].lower().endswith(key):
      raise SystemExit(f"{NAME}.json: series {s['symbol']} at {s['subId']} is neither 31mar27 nor 31dec26")
    series[key] = {"symbol": s["symbol"], "subId": int(s["subId"]), "initialMark": int(s["initialMark"]),
                   "bookMarketId": int(s["bookMarketId"])}
  return {**BOOK_PARAMS, **{k: art[k] for k in ("future", "indexFeed", "forwardFeed", "manager", "book")},
          "tradeModule": engine["tradeModule"], "cash": engine["cash"], "forwardSigner": engine["forwardSigner"],
          "v2Future": engine["future"], "series": series}


# ---------------------------------------------------------------------------------------------
# the batches
# ---------------------------------------------------------------------------------------------

def book_actions(d: dict, s: dict) -> list[tuple[str, str]]:
  n = word_uint(s["bookMarketId"])
  return [(d["book"], selector("bookCreateMarket") + word_address(d["future"]) + word_uint(s["subId"])
           + word_address(d["manager"]) + "0" * 64 + word_uint(d["bookTick"]) + word_uint(d["bookLot"])),
          (d["book"], mx.market_params(d, False, s["bookMarketId"])),
          (d["book"], selector("setSelfPricedTtlCap") + n + word_uint(d["bookSelfPricedTtlCap"])),
          (d["book"], selector("setOrderParams") + n + word_uint(d["bookMinLots"]) + word_uint(d["bookMaxOrders"]))]


def expected_actions(batch: str, d: dict, s: dict | None = None, maker: str = "") -> list[tuple[str, str]]:
  m, f, four = d["manager"], d["future"], word_uint(MARKET_ID)
  if batch == SETUP:
    return [(f, selector("acceptOwnership")),
            (m, selector("createMarket") + mx.abi_string(MARKET_NAME)),
            (m, selector("setOraclesForMarket") + four + word_address(d["indexFeed"]) + "0" * 128),
            (m, selector("whitelistAsset") + word_address(f) + four + word_uint(FUTURE_TYPE)),
            (m, selector("setFutureMarginRequirements") + four + word_uint(MM_REQ) + word_uint(IM_REQ))]
  if batch == ENABLE:
    return [(d["tradeModule"], selector("setDatedFutureAsset") + word_address(f) + word_uint(1)),
            (f, selector("setTotalPositionCap") + word_address(m) + word_uint(OI_CAP))]
  if batch == BOOK:
    return [a for one in d["series"].values() for a in book_actions(d, one)]
  if batch == MAKER:
    return [(d["book"], selector("setMakerAllowed") + word_address(maker) + word_uint(1))]
  return [(d["book"], mx.market_params(d, True, s["bookMarketId"]))]


def verify_actions(batch: str, d: dict, actions: list[dict]) -> None:
  want = expected_actions(batch, d)
  if len(actions) != len(want):
    raise SystemExit(f"{batch}: {len(actions)} actions in the file, {len(want)} expected")
  for i, (a, (to, data)) in enumerate(zip(actions, want)):
    if a["to"].lower() != to.lower() or a["data"].lower() != data.lower():
      raise SystemExit(f"{batch} action {i} ({a.get('description')}) is not what the deployment implies")
    if str(a.get("value", "0")) != "0":
      raise SystemExit(f"{batch} action {i} carries value")
    if a["digest"].lower() != digest(to, data).lower():
      raise SystemExit(f"{batch} action {i}: digest {a['digest']} does not match its own to and data")


def owner_of(chain: Chain, c: str, name: str = "owner") -> str:
  return "0x" + chain.call(c, selector(name))[24:64]


def is_series(fields: list[int], d: dict, s: dict) -> bool:
  return len(fields) >= 13 and fields[0] == int(d["future"], 16) and fields[2] == s["subId"]


def book_posts(chain: Chain, d: dict, s: dict) -> list:
  n = s["bookMarketId"]
  made = lambda: chain.word(d["book"], selector("nextMarketId")) > n and is_series(mx.book_market(chain, d, n), d, s)  # noqa: E731
  order = lambda i: chain.word(d["book"], selector("orderParams") + word_uint(n), i)  # noqa: E731
  return [made,
          lambda: made() and mx.book_market(chain, d, n)[8:12] == [d["bookTakerFee"], d["bookTakeMaxAge"], d["bookMaxTtl"],
                                                                   d["bookMaxMakers"]],
          lambda: made() and chain.word(d["book"], selector("maxSelfPricedTtl") + word_uint(n)) == d["bookSelfPricedTtlCap"],
          lambda: made() and (order(0), order(1)) == (d["bookMinLots"], d["bookMaxOrders"])]


def postconditions(chain: Chain, batch: str, d: dict, vault: str, s: dict | None = None, maker: str = "") -> list:
  m, f, four = d["manager"], d["future"], word_uint(MARKET_ID)
  exists = lambda: chain.word(m, selector("lastMarketId")) >= MARKET_ID  # noqa: E731
  if batch == SETUP:
    margin = lambda i: chain.word(m, selector("futureMarginRequirements") + four, i)  # noqa: E731
    return [lambda: owner_of(chain, f).lower() == vault.lower(), exists,
            lambda: exists() and chain.word(m, selector("getMarketFeeds") + four) == int(d["indexFeed"], 16),
            lambda: chain.word(m, selector("assetMap") + four + word_uint(FUTURE_TYPE)) == int(f, 16),
            lambda: (margin(0), margin(1)) == (MM_REQ, IM_REQ)]
  if batch == ENABLE:
    return [lambda: chain.word(d["tradeModule"], selector("isDatedFutureAsset") + word_address(f)) == 1,
            lambda: chain.word(f, selector("totalPositionCap") + word_address(m)) == OI_CAP]
  if batch == BOOK:
    return [h for one in d["series"].values() for h in book_posts(chain, d, one)]
  if batch == MAKER:
    return [lambda: chain.word(d["book"], selector("makerAllowed") + word_address(maker)) == 1]
  return [lambda: is_series(mx.book_market(chain, d, s["bookMarketId"]), d, s)
          and mx.book_market(chain, d, s["bookMarketId"])[12] == 1]


# ---------------------------------------------------------------------------------------------
# gates
# ---------------------------------------------------------------------------------------------

def engine_verdict(owner_ok: bool, last: int, future4: int, spot4: int, d: dict) -> Gate:
  problems = ([] if owner_ok else ["the vault does not own the engine"]) + \
             ([] if last in (MARKET_ID - 1, MARKET_ID) else [f"the engine lists {last} markets: 4 is not this future's. Stop"]) + \
             ([] if future4 in (0, int(d["future"], 16)) else [f"market 4 lists another future {future4:#042x}. Stop"]) + \
             ([] if spot4 in (0, int(d["indexFeed"], 16)) else [f"market 4 has another spot feed {spot4:#042x}. Stop"])
  return Gate("engine", not problems, "; ".join(problems) or
              ("the vault's; createMarket makes 4" if last < MARKET_ID else "the vault's; market 4 holds nothing else"))


def gate_engine(chain: Chain, d: dict, vault: str) -> Gate:
  m, four = d["manager"], word_uint(MARKET_ID)
  last = chain.word(m, selector("lastMarketId"))
  return engine_verdict(owner_of(chain, m).lower() == vault.lower(), last,
                        chain.word(m, selector("assetMap") + four + word_uint(FUTURE_TYPE)),
                        chain.word(m, selector("getMarketFeeds") + four) if last >= MARKET_ID else 0, d)


def gate_index(chain: Chain, d: dict) -> Gate:
  try:
    spot = chain.word(d["indexFeed"], selector("getSpot"))
  except Exception as exc:  # noqa: BLE001
    return Gate("index", False, f"the cNGN index does not answer (stale?): {str(exc)[:80]}")
  ok = INDEX_MIN <= spot <= INDEX_MAX
  return Gate("index", ok, f"{spot / 1e18:.9f} USD per NGN" + ("" if ok else ": not a USD per NGN price"))


def gate_series(chain: Chain, d: dict) -> Gate:
  """No other engine market may list one of these expiries: close-out waits for every market listing it."""
  m, clash = d["manager"], []
  for mid in range(1, chain.word(m, selector("lastMarketId")) + 1):
    other = chain.word(m, selector("assetMap") + word_uint(mid) + word_uint(FUTURE_TYPE))
    if other in (0, int(d["future"], 16)):
      continue
    clash += [f"{s['symbol']} on market {mid}" for s in d["series"].values()
              if chain.word(f"0x{other:040x}", selector("futureContracts") + word_uint(s["subId"])) == 1]
  return Gate("series", not clash, f"also listed: {clash}" if clash else "no other engine market lists these expiries")


def gate_parity(chain: Chain, d: dict, opened: bool) -> Gate:
  f, m = d["future"], word_address(d["manager"])
  checks = {"index feed": owner_of(chain, f, "indexFeed") == d["indexFeed"].lower(),
            "forward feed": owner_of(chain, f, "forwardFeed") == d["forwardFeed"].lower(),
            "contract size": chain.word(f, selector("contractSize")) == CONTRACT_SIZE,
            "engine whitelisted": chain.word(f, selector("whitelistedManager") + m) == 1,
            "fixing": [chain.word(f, selector(n)) for n in ("fixingWindow", "maxSampleGap", "recoveryDelay")] == [1800, 120, 3600]}
  for s in d["series"].values():
    c = selector("futureContracts") + word_uint(s["subId"])
    checks[f"{s['symbol']} listed"] = (chain.word(f, c, 0), chain.word(f, c, 1)) == (1, 0)
  if not opened:
    checks["cap 0"] = chain.word(f, selector("totalPositionCap") + m) == 0
  bad = [k for k, ok in checks.items() if not ok]
  return Gate("parity", not bad, f"differs from the deployment: {bad}" if bad else f"{len(checks)} settings as deployed")


def marks_verdict(s: dict, age: int, mark: int, index: int, band: int) -> Gate:
  g = mx.marks_verdict(age, mark, index, band, keeper_marked=mark != s["initialMark"])
  return Gate("marks", g.ok, f"{s['symbol']}: {g.detail}")


def gate_marks(chain: Chain, d: dict, s: dict) -> Gate:
  try:
    c = selector("futureContracts") + word_uint(s["subId"])
    return marks_verdict(s, chain.head() - chain.word(d["future"], c, 4), chain.word(d["future"], c, 5),
                         chain.word(d["indexFeed"], selector("getSpot")),
                         chain.word(d["future"], selector("markIndexBand") + word_uint(s["subId"])))
  except Exception as exc:  # noqa: BLE001
    return Gate("marks", False, f"{s['symbol']}: mark or index unreadable: {str(exc)[:80]}")


def gate_sm(chain: Chain, d: dict, stack: dict) -> Gate:
  """The v2 future's own rule (propose_margin_engine_v2_batch sm_gate): the SecurityModule covers a one-side step at the
  cap, after what it already covers for v2's cNGN future at its live cap, which moves with the same index."""
  try:
    sm = chain.balance(int(stack["securityModuleAccount"]), d["cash"]) / 1e18
    index = chain.word(d["indexFeed"], selector("getSpot")) / 1e18
    v2_cap = chain.word(d["v2Future"], selector("totalPositionCap") + word_address(d["manager"])) / 1e18
    size = CONTRACT_SIZE / 1e18
    reserved = v2p.sm_required_usd_linear(v2p.one_side_usd(v2_cap, size, index))
    return v2p.sm_gate(sm, v2p.one_side_usd(OI_CAP / 1e18, size, index), reserved, "v2's cNGN future at its cap")
  except Exception as exc:  # noqa: BLE001
    return Gate("sm", False, f"SecurityModule cover unreadable: {str(exc)[:80]}")


def next_verdict(nxt: int, created: dict[int, bool]) -> Gate:
  """`created`: book market id -> already this series'. The first not created must be the book's next id."""
  wrong = [n for n, ok in created.items() if n < nxt and not ok]
  todo = [n for n in sorted(created) if n >= nxt]
  if wrong:
    return Gate("next", False, f"book market(s) {wrong} exist and are not this future's: the deploy's ids are taken. Stop")
  if todo and todo[0] != nxt:
    return Gate("next", False, f"nextMarketId {nxt}, not {todo[0]}: createMarket would make another id. Stop")
  return Gate("next", True, f"nextMarketId {nxt}: " + (f"createMarket makes {todo}" if todo else "every market is created"))


def landed(chain: Chain, batch: str, d: dict, vault: str) -> bool:
  return all(h() for h in postconditions(chain, batch, d, vault))


def gate_list(chain: Chain, batch: str, d: dict, vault: str, stack: dict, s: dict | None = None, maker: str = "") -> list[Gate]:
  b = d["book"]
  if batch == SETUP:
    holders = (owner_of(chain, d["future"]).lower(), owner_of(chain, d["future"], "pendingOwner").lower())
    return [Gate("nominated", vault.lower() in holders, "the future is nominated to, or owned by, the vault"
                 if vault.lower() in holders else f"the future is neither: owner, pending {holders}"),
            gate_engine(chain, d, vault), gate_series(chain, d), gate_index(chain, d), gate_parity(chain, d, opened=False)]
  if batch == ENABLE:
    done = landed(chain, SETUP, d, vault)
    return [Gate("custody", done, "setup landed" if done else f"{SETUP} has not landed"), gate_engine(chain, d, vault),
            gate_index(chain, d), *[gate_marks(chain, d, one) for one in d["series"].values()], gate_sm(chain, d, stack),
            gate_parity(chain, d, opened=True)]
  book_owned = owner_of(chain, b).lower() == vault.lower()
  if batch == BOOK:
    opened, nxt = landed(chain, ENABLE, d, vault), chain.word(b, selector("nextMarketId"))
    ours = {one["bookMarketId"]: one for k, one in d["series"].items() if k in BOOKED}
    created = {n: n < nxt and is_series(mx.book_market(chain, d, n), d, one) for n, one in ours.items()}
    elsewhere = [n for n in range(1, nxt) if n not in ours and mx.book_market(chain, d, n)[0] == int(d["future"], 16)]
    return [Gate("custody", book_owned and opened, ("the vault owns the book" if book_owned else "the vault does not own the book")
                 + ("; enable landed" if opened else f"; {ENABLE} has not landed")),
            next_verdict(nxt, created), mx.unique_verdict(elsewhere, None), gate_index(chain, d),
            gate_parity(chain, d, opened=True)]
  if batch == MAKER:
    others = {a: who for a, who in OTHER_MAKERS.items()}
    return [Gate("custody", book_owned, "the vault owns the book" if book_owned else "the vault does not own the book"),
            mx.maker_owner_verdict(maker, vault, d["forwardSigner"], others)]
  n, ready = s["bookMarketId"], all(h() for h in book_posts(chain, d, s)) and landed(chain, ENABLE, d, vault)
  raw = chain.call(b, selector("makers") + word_uint(n))
  count = int(raw[64:128], 16) if len(raw) >= 128 else 0
  return [Gate("custody", ready, f"enable landed; book market {n} set up" if ready else f"{ENABLE} or {BOOK} has not landed"),
          Gate("makers", count > 0, f"{count} maker(s) registered on market {n}"), gate_index(chain, d), gate_marks(chain, d, s)]


# ---------------------------------------------------------------------------------------------
# self-test
# ---------------------------------------------------------------------------------------------

def sample(dec: bool = True) -> dict:
  series = {"31mar27": {"symbol": "cNGN-31MAR27", "subId": EXPIRY["31mar27"], "initialMark": 6439 * 10**11, "bookMarketId": 6}}
  if dec:
    series["31dec26"] = {"symbol": "cNGN-31DEC26", "subId": EXPIRY["31dec26"], "initialMark": 6635 * 10**11, "bookMarketId": 7}
  return {**BOOK_PARAMS, "future": "0x" + "11" * 20, "indexFeed": "0x" + "22" * 20, "forwardFeed": "0x" + "33" * 20,
          "manager": "0x" + "44" * 20, "book": "0x" + "55" * 20, "tradeModule": "0x" + "66" * 20, "series": series}


def self_test() -> int:
  from abi_selectors import assert_script
  assert_script(__file__)
  mx.self_test()
  d = sample()
  mar = d["series"]["31mar27"]
  setup = expected_actions(SETUP, d)
  assert [a[1][:10] for a in setup] == ["0x79ba5097", "0x54888f55", "0x675b0ebb", "0xbd798569", "0xe3124388"], setup
  assert setup[2][1][10:74] == word_uint(4) and setup[3][1][74:138] == word_uint(4) and setup[3][1][138:] == word_uint(4)
  assert setup[4][1][10:] == word_uint(4) + word_uint(15 * 10**16) + word_uint(25 * 10**16), "MM first, then IM"
  assert len(expected_actions(BOOK, d)) == 8 and len(expected_actions(BOOK, sample(dec=False))) == 4
  assert expected_actions(BOOK, d)[4][1][74:138] == word_uint(EXPIRY["31dec26"]), "the second market is December's"
  assert expected_actions(BOOK, d)[1][1][-64:] == word_uint(0), "the book batch leaves it disabled"
  on = expected_actions(BOOK_ENABLE, d, mar)[0][1]
  assert on[10:74] == word_uint(6) and on[-64:] == word_uint(1) and on[74:-64] == expected_actions(BOOK, d)[1][1][74:-64]
  acts = [{"to": t, "data": x, "value": "0", "digest": digest(t, x)} for t, x in setup]
  verify_actions(SETUP, d, acts)
  for i, change in ((1, {"data": acts[1]["data"][:-1] + "1"}), (4, {"value": "1"}), (0, {"digest": "0x00"}), (2, {"to": d["book"]})):
    try:
      verify_actions(SETUP, d, [{**a, **(change if j == i else {})} for j, a in enumerate(acts)])
    except SystemExit:
      continue
    raise AssertionError(f"a changed action {i} passed: {change}")
  f, spot = int(d["future"], 16), int(d["indexFeed"], 16)
  assert engine_verdict(True, 3, 0, 0, d).ok and engine_verdict(True, 4, f, spot, d).ok and engine_verdict(True, 4, 0, 0, d).ok
  for bad in ((False, 3, 0, 0), (True, 5, 0, 0), (True, 2, 0, 0), (True, 4, 9, 0), (True, 4, f, 9)):
    assert not engine_verdict(*bad, d).ok, bad
  assert next_verdict(6, {6: False, 7: False}).ok and next_verdict(7, {6: True, 7: False}).ok and next_verdict(8, {6: True, 7: True}).ok
  assert not next_verdict(7, {6: False, 7: False}).ok, "someone else took 6"
  assert not next_verdict(5, {6: False, 7: False}).ok
  index, band = 666 * 10**12, 10**17
  assert marks_verdict(mar, 600, 644 * 10**12, index, band).ok
  assert not marks_verdict(mar, 600, mar["initialMark"], index, band).ok, "the listing's own mark is not the keeper's"
  assert not marks_verdict(mar, 3 * 3600, 644 * 10**12, index, band).ok
  assert not marks_verdict(mar, 600, 590 * 10**12, index, band).ok
  vault, signer = EXPECTED_VAULT, "0xd65FBC1D6ee445DF9A1393a93356C1c4CaC43650"
  assert mx.maker_owner_verdict("0x" + "77" * 20, vault, signer, OTHER_MAKERS).ok
  for taken in OTHER_MAKERS:
    assert not mx.maker_owner_verdict(taken, vault, signer, OTHER_MAKERS).ok, taken
  fields = [f, 0, mar["subId"], *[0] * 10]
  assert is_series(fields, d, mar) and not is_series(fields, d, d["series"]["31dec26"]) and not is_series([], d, mar)
  for bad in ((MAKER, None, "0x" + "77" * 20), (MAKER, "31mar27", None), (MAKER, "31mar27", "0x12"), (BOOK_ENABLE, None, None),
              (SETUP, "31mar27", None), (BOOK_ENABLE, "31mar27", "0x" + "77" * 20)):
    try:
      check_args(*bad)
    except SystemExit:
      continue
    raise AssertionError(f"{bad} was accepted")
  check_args(MAKER, "31mar27", "0x" + "77" * 20)
  check_args(BOOK_ENABLE, "31mar27", None)
  directory = ROOT / "deployments" / "8453"
  if (directory / f"{NAME}.json").exists():
    live = load(directory)
    for batch, file in FILES.items():
      verify_actions(batch, live, json.loads((directory / file).read_text()))
  assert booked_indices(d) == [0, 1, 2, 3] and booked_indices(sample(dec=False)) == [0, 1, 2, 3]
  assert expected_actions(BOOK, d)[booked_indices(d)[0]][1][74:138] == word_uint(EXPIRY["31mar27"]), "only March is booked"
  for batch in PER_SERIES:
    try:
      check_args(batch, "31dec26", "0x" + "77" * 20 if batch == MAKER else None)
      raise AssertionError(f"{batch} --series 31dec26 must be refused")
    except SystemExit as exc:
      assert "not booked" in str(exc), exc
  check_args(MAKER, "31mar27", "0x" + "77" * 20)
  print("cngn3 self-test ok")
  return 0


# ---------------------------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------------------------

def check_args(batch: str, series: str | None, maker: str | None) -> None:
  if (batch in PER_SERIES) != (series is not None):
    raise SystemExit(f"{batch} " + ("needs --series" if batch in PER_SERIES else "covers the whole deployment: no --series"))
  if series is not None and series not in BOOKED:
    raise SystemExit(f"{series} is deployed but not booked (BOOKED): its keeper settles it; nothing to make or open")
  if (batch == MAKER) != (maker is not None):
    raise SystemExit("--maker-owner goes with cngn3-maker, and only with it")
  if maker is not None and not re.fullmatch(r"0x[0-9a-fA-F]{40}", maker):
    raise SystemExit(f"--maker-owner {maker} is not an address")


def run_batch(args, d: dict, stack: dict, chain: Chain, rpc_url: str, vault: str) -> int:
  s = d["series"][args.series] if args.series else None
  maker = args.maker_owner or ""
  if args.batch in FILES:
    actions = json.loads((args.dir / FILES[args.batch]).read_text())
    verify_actions(args.batch, d, actions)
  else:
    what = (f"book.setMakerAllowed({maker}, true) [{s['symbol']} v3's maker wallet]" if args.batch == MAKER else
            f"book.setMarketParams({s['bookMarketId']}, ..., true) [opens {s['symbol']} v3 on the book]")
    actions = [{"description": what, "to": to, "value": "0", "data": data, "digest": digest(to, data)}
               for to, data in expected_actions(args.batch, d, s, maker)]
  gates = lambda: gate_list(chain, args.batch, d, vault, stack, s, maker)  # noqa: E731
  passed = report(gates())
  holds = postconditions(chain, args.batch, d, vault, s, maker)
  if args.batch == BOOK:
    keep = booked_indices(d)
    actions, holds = [actions[i] for i in keep], [holds[i] for i in keep]
  done = [h() for h in holds]
  print()
  for i, a in enumerate(actions):
    print(f"  {i}  {'landed ' if done[i] else 'pending'}  {a['to']}  {a['digest']}  {a['description']}")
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
      # mid-batch custody and parity move by design (the owner accepted, the cap raised): re-read the rest
      if not report(gates_after_mining(lambda: [g for g in gates() if g.name not in ("custody", "parity")])):
        raise SystemExit(f"a gate failed before action {i}: stop and investigate")
    v2p.await_approval(token, vault_uuid, vault, a, rpc_url, holds[i])
  print(f"\n{args.batch}: done.")
  return 0


def main() -> int:
  ap = argparse.ArgumentParser(description="Propose the v3 cNGN future's vault batches")
  ap.add_argument("batch", nargs="?", choices=(*FILES, *PER_SERIES))
  ap.add_argument("--propose", action="store_true", help="create MPCVault signing requests, one at a time")
  ap.add_argument("--self-test", action="store_true")
  ap.add_argument("--dir", type=Path, default=ROOT / "deployments" / "8453", help=f"where {NAME}*.json are")
  ap.add_argument("--series", choices=tuple(EXPIRY))
  ap.add_argument("--maker-owner", help="cngn3-maker: the series' maker wallet (its key only in SSM)")
  args = ap.parse_args()
  if args.self_test:
    return self_test()
  if not args.batch:
    ap.error("name a batch: " + ", ".join((*FILES, *PER_SERIES)))
  check_args(args.batch, args.series, args.maker_owner)
  load_env_file(Path.home() / ".numo-mark-keeper.env")
  load_env_file(Path("/etc/numo/perp-pager.env"))
  rpc_url = os.environ.get("RPC_URL") or os.environ.get("BASE_RPC_URL", "")
  if not rpc_url:
    raise SystemExit("RPC_URL (or BASE_RPC_URL) is required")
  if int(rpc(rpc_url, "eth_chainId", []), 16) != 8453:
    raise SystemExit("expected Base mainnet (8453)")
  vault = os.environ.get("VAULT_ADDRESS", EXPECTED_VAULT)
  if vault.lower() != EXPECTED_VAULT.lower():
    raise SystemExit(f"VAULT_ADDRESS {vault} is not the recorded vault {EXPECTED_VAULT}")
  if not (args.dir / f"{NAME}.json").exists():
    raise SystemExit(f"{NAME}.json is not in {args.dir}: the v3 cNGN future is not deployed (deploy-cngn-future-v3.s.sol)")
  # the live deployment's own files stay in deployments/8453 when --dir points at a rehearsal's
  d = load(args.dir)
  if args.series and args.series not in d["series"]:
    raise SystemExit(f"{args.series} was not deployed")
  stack = json.loads((ROOT / "deployments" / "8453" / "CNGN_PERP_STACK.json").read_text())
  return run_batch(args, d, stack, Chain(rpc_url), rpc_url, vault)


if __name__ == "__main__":
  raise SystemExit(main())
