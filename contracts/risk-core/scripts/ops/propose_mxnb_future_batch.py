#!/usr/bin/env python3
"""Propose MXNB-31DEC26's vault batches: a future on a NEW MarginEngine v2 market (3, MXN) and on the v3 OnchainBook.

  mxnb-setup        MXNB_FUTURE_VAULT_ACTIONS.json, from deploy-mxnb-future.s.sol: accept the future, its forward feed
                    and its index feed; createMarket("MXN") (market 3); setOraclesForMarket(3, index, 0, 0);
                    whitelistAsset(future, 3, Future); setFutureMarginRequirements(3, MM, IM). Opens nothing.
  mxnb-enable       MXNB_FUTURE_ENABLE_VAULT_ACTIONS.json: the future on the TradeModule, then its cap.
  mxnb-book         MXNB_FUTURE_BOOK_VAULT_ACTIONS.json: createMarket on the v3 book, its params (disabled), the
                    self-priced TTL cap, the order params.
  mxnb-book-enable  setMarketParams(N, ..., enabled), built here from the book batch's own params action.
  mxnb-maker        setMakerAllowed(owner, true) on the book, built here: the v3 book quotes a spline only for an
                    allowed owner, and the book maker's preflight refuses to start without it. The owner is the series'
                    maker wallet (SERIES[...]["makerOwner"]; keys in SSM, never printed).
  mxnb-book-switch  --series 31mar27: setMarketParams(R, ..., false) then setMarketParams(N, ..., true), for a series
                    whose market N replaces its market R (SERIES[...]["replaces"]). MPCVault proposes one call at a
                    time, so R is disabled first: between the two the series has no enabled market (the markets
                    service then serves no depth for it) rather than two (which it refuses). mxnb-book-enable is
                    refused for such a series.
  mxnb-list         --series 31mar27 (or later): setContract(expiry, expiry - fixingWindow, initial mark) on the same
                    future, built here. The initial mark is the keeper's carry forward at the series' carry
                    (discountForward), unless --initial-mark pins the dry run's.

Series (--series, default 31dec26). 31dec26 is the deployed artifact's own: its setup, enable and book batches come
from the deploy script's files. A later series shares the future, the engine market (3) and the book; only mxnb-list,
mxnb-book (built here from the same encoding), mxnb-maker and mxnb-book-enable apply to it.

Every file action is rebuilt here from MXNB_FUTURE.json and must match the file exactly (to, calldata, value), digest
recomputed (keccak(to || keccak(data))). An action whose postcondition already holds is skipped; createMarket is
not idempotent, so its postcondition is "market 3 exists" and a market 4 stops everything. Gates are re-read before
every action after the first.

Setup gates (all read live, all required):
  nominated  the three are nominated to (or owned by) the vault
  engine     the vault owns v2; v2 lists NGN and EUR and no more (or, resuming, market 3 is empty or this future's)
  series     no other market lists this expiry: one subId on two futures couples their close-outs
  index      the MXN index answers fresh, inside 0.03-0.08 USD per MXN, and equals Chainlink MXN / USD
  parity     the future as deployed: index, forward feed, contract size, engine whitelisted, cap 0, the series listed

Enable gates:
  custody    the vault owns all three; setup landed (market 3: this future, this spot feed, this margin)
  index      as at setup
  marks      the keeper marked the series within 2 h and inside the index band: the forward publisher runs
  oi-cap     the artifact's cap; uncapped only as the owner's recorded decision (OI_UNCAPPED_DECIDED)

Book gates:
  custody    the vault owns the book; enable landed (cap above 0, on the TradeModule)
  next       createMarket will number the market N (nextMarketId N, or market N already on this series: resuming)
  unique     no other book market trades this future's series, except the market it replaces
Maker gates: custody (the vault owns the book), owner (MAKER_OWNER is not the vault, the forward signer, or any
other maker's wallet already allowed: one bot per key).
Book-enable gates: custody (market N on this series, disabled or already enabled), index, makers (at least one
registered on N).
Switch gates: custody (market N set up), replaced (market R trades this series with the artifact's params, so the
disable changes only `enabled`), makers (at least one registered on N), index.

It NEVER signs, executes or broadcasts. Without --propose it prints the gates and the sheet. With --propose each action
goes to the MPCVault app for a human to approve, one at a time, from the vault, through perp_cap_guard.

Env (or ~/.numo-mark-keeper.env): MPCVAULT_TOKEN, MPCVAULT_VAULT, VAULT_ADDRESS, RPC_URL.

  python3 scripts/ops/propose_mxnb_future_batch.py mxnb-setup             # check + sheet, proposes nothing
  python3 scripts/ops/propose_mxnb_future_batch.py mxnb-setup --propose
  python3 scripts/ops/propose_mxnb_future_batch.py --self-test
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import propose_eurc_future_v3_batch as ev3  # noqa: E402  the listing gates and the keeper's carry forward
import propose_margin_engine_v2_batch as v2p  # noqa: E402
from propose_cngn_spot_batch import EXPECTED_VAULT, gates_after_mining, load_env_file, rpc  # noqa: E402
from resolve_cngn_action6 import keccak  # noqa: E402

v1p = v2p.v1p
Gate, Chain, report = v1p.Gate, v1p.Chain, v1p.report
word_address, word_uint, digest = v1p.word_address, v1p.word_uint, v1p.digest

ROOT = v1p.ROOT
NAME = "MXNB_FUTURE"
SETUP, ENABLE, BOOK, BOOK_ENABLE, MAKER = "mxnb-setup", "mxnb-enable", "mxnb-book", "mxnb-book-enable", "mxnb-maker"
LIST, SWITCH = "mxnb-list", "mxnb-book-switch"
BUILT = (BOOK_ENABLE, MAKER, LIST, SWITCH)
# The MXNB book maker's owner (its key only in SSM). Two bots on one key collide on nonces: not #60's or the MM wallet's.
MAKER_OWNER = "0xbd8D4Ed4a4D1ee35c0aCCE9F5F8b45ee0dc82D1A"
DEPLOYED_SERIES = "31dec26"
# A further series on the same future: its own expiry (= subId), book market and maker wallet (one bot per key).
# carry: the keeper's CARRY for it, and the listing mark's; decided per series.
SERIES = {
  DEPLOYED_SERIES: {"symbol": "MXNB-31DEC26", "makerOwner": MAKER_OWNER},
  # Book market 5 replaces 4 (opened 2026-12-17, 100 MXNB lots): a lot is fixed by createMarket, so a 10 MXNB lot
  # (owner, 2026-12-18: a $10 lock filled MX$100, half of it) is a new market. The tick is a tenth too, so the maker's
  # whole-tick skew per lot is the same per MXNB; the minimum resting order stays 200 MXNB (20 lots).
  "31mar27": {"symbol": "MXNB-31MAR27", "expiry": 1806508800, "bookMarketId": 5, "replaces": 4,
              "bookTick": 10**11, "bookLot": 10**16, "bookMinLots": 20,
              # SSM /numo/exchange/mm_book_mxnb_mar_private_key, created 2026-12-16, never printed
              "makerOwner": "0xF8a13997a32111b9004Ba9Ed3e34AB8dc32Bb0f6",
              "carry": 20 * 10**15},
}
OTHER_MAKERS = {"0x7b96": "#60 cNGN book maker", "0x3448": "MM wallet (EURC book maker)"}
FILES = {SETUP: f"{NAME}_VAULT_ACTIONS.json", ENABLE: f"{NAME}_ENABLE_VAULT_ACTIONS.json",
         BOOK: f"{NAME}_BOOK_VAULT_ACTIONS.json"}
MARKETS_BEFORE, MARKET_ID = 2, 3
FUTURE_TYPE = v2p.FUTURE  # IMarginEngine.AssetType.Future (4)
MXN_USD_AGGREGATOR = "0x9e8Ee77c76d4fa41306056D1C3196AF5da1600bd"
INDEX_MIN, INDEX_MAX = 3 * 10**16, 8 * 10**16
MARK_MAX_AGE_SEC = 2 * 3600
UNCAPPED = 2**256 - 1
OI_UNCAPPED_DECIDED = "2026-12-15: the owner chose no OI cap for MXNB-31DEC26"
ONE = 10**18

SIGNATURES = {
  "acceptOwnership": "acceptOwnership()", "owner": "owner()", "pendingOwner": "pendingOwner()",
  "createMarket": "createMarket(string)", "lastMarketId": "lastMarketId()",
  "setOraclesForMarket": "setOraclesForMarket(uint256,address,address,address)",
  "getMarketFeeds": "getMarketFeeds(uint256)",
  "whitelistAsset": "whitelistAsset(address,uint256,uint8)", "assetMap": "assetMap(uint256,uint8)",
  "setFutureMarginRequirements": "setFutureMarginRequirements(uint256,uint256,uint256)",
  "futureMarginRequirements": "futureMarginRequirements(uint256)",
  "setDatedFutureAsset": "setDatedFutureAsset(address,bool)", "isDatedFutureAsset": "isDatedFutureAsset(address)",
  "setTotalPositionCap": "setTotalPositionCap(address,uint256)", "totalPositionCap": "totalPositionCap(address)",
  "whitelistedManager": "whitelistedManager(address)", "futureContracts": "futureContracts(uint256)",
  "indexFeed": "indexFeed()", "forwardFeed": "forwardFeed()", "contractSize": "contractSize()",
  "markIndexBand": "markIndexBand(uint64)", "getSpot": "getSpot()", "aggregator": "aggregator()",
  "latestRoundData": "latestRoundData()", "bookCreateMarket": "createMarket(address,uint96,address,address,uint256,uint256)",
  "setMarketParams": "setMarketParams(uint256,uint256,uint32,uint32,uint16,bool)",
  "setSelfPricedTtlCap": "setSelfPricedTtlCap(uint256,uint32)", "maxSelfPricedTtl": "maxSelfPricedTtl(uint256)",
  "setOrderParams": "setOrderParams(uint256,uint32,uint32)", "orderParams": "orderParams(uint256)",
  "nextMarketId": "nextMarketId()", "markets": "markets(uint256)", "makers": "makers(uint256)",
  "setMakerAllowed": "setMakerAllowed(address,bool)", "makerAllowed": "makerAllowed(address)",
  "setContract": "setContract(uint64,uint64,uint256)", "fixingWindow": "fixingWindow()",
  "maxSampleGap": "maxSampleGap()", "recoveryDelay": "recoveryDelay()", "maxExpiry": "maxExpiry()",
}
# cast sig, pinned: a renamed or retyped signature changes these and the self-test says so
PINNED = {"createMarket": "0x54888f55", "setOraclesForMarket": "0x675b0ebb", "whitelistAsset": "0xbd798569",
          "setFutureMarginRequirements": "0xe3124388", "bookCreateMarket": "0x021d75bd",
          "setMakerAllowed": "0x4db8b77b", "makerAllowed": "0x4b3df9c5", "setContract": "0x5e3dba2b",
          "fixingWindow": "0xf4360442", "maxSampleGap": "0xcef28777", "recoveryDelay": "0x3758ca7a",
          "maxExpiry": "0x94be834d"}


def for_series(d: dict, key: str) -> dict:
  """The artifact as the named series sees it: a later series overrides expiry, subId, last trade, book market,
  carry and maker; everything else (future, feeds, engine market, book, margin) is shared."""
  if key not in SERIES:
    raise SystemExit(f"unknown series {key}: one of {', '.join(SERIES)}")
  s = SERIES[key]
  if key == DEPLOYED_SERIES:
    return {**d, "series": key, "symbol": s["symbol"], "makerOwner": s["makerOwner"]}
  expiry = int(s["expiry"])
  book = {k: s[k] for k in ("bookTick", "bookLot", "bookMinLots", "replaces") if k in s}
  return {**d, "series": key, "symbol": s["symbol"], "makerOwner": s["makerOwner"], "expiry": expiry,
          "subId": expiry, "lastTradeTime": expiry - int(d["fixingWindow"]), "bookMarketId": s["bookMarketId"],
          "carry": s["carry"], **book}


def other_makers(d: dict) -> dict:
  """Wallets another bot already quotes from: the other venues' and every other MXNB series' maker."""
  return {**OTHER_MAKERS, **{v["makerOwner"][:6]: f"{v['symbol']}'s maker" for k, v in SERIES.items()
                             if v["makerOwner"].lower() != d["makerOwner"].lower()}}


def selector(name: str) -> str:
  return "0x" + keccak(SIGNATURES[name].encode()).hex()[:8]


def owned(d: dict) -> list[str]:
  return [d["future"], d["forwardFeed"], d["indexFeed"]]


def abi_string(s: str) -> str:
  raw = s.encode().hex()
  return word_uint(32) + word_uint(len(s)) + raw.ljust((len(raw) + 63) // 64 * 64, "0")


# ---------------------------------------------------------------------------------------------
# the batches
# ---------------------------------------------------------------------------------------------

def market_params(d: dict, enabled: bool, market: int | None = None) -> str:
  n = int(d["bookMarketId"]) if market is None else market
  return (selector("setMarketParams") + word_uint(n) + word_uint(int(d["bookTakerFee"]))
          + word_uint(int(d["bookTakeMaxAge"])) + word_uint(int(d["bookMaxTtl"])) + word_uint(int(d["bookMaxMakers"]))
          + word_uint(1 if enabled else 0))


def expected_actions(batch: str, d: dict) -> list[tuple[str, str]]:
  """(to, calldata) for each action, in order, as deploy-mxnb-future.s.sol writes them."""
  m, n = d["manager"], word_uint(int(d["bookMarketId"]))
  if batch == SETUP:
    return [*[(c, selector("acceptOwnership")) for c in owned(d)],
            (m, selector("createMarket") + abi_string("MXN")),
            (m, selector("setOraclesForMarket") + word_uint(MARKET_ID) + word_address(d["indexFeed"]) + "0" * 128),
            (m, selector("whitelistAsset") + word_address(d["future"]) + word_uint(MARKET_ID) + word_uint(FUTURE_TYPE)),
            (m, selector("setFutureMarginRequirements") + word_uint(MARKET_ID) + word_uint(int(d["futureMMReq"]))
             + word_uint(int(d["futureIMReq"])))]
  if batch == ENABLE:
    return [(d["tradeModule"], selector("setDatedFutureAsset") + word_address(d["future"]) + word_uint(1)),
            (d["future"], selector("setTotalPositionCap") + word_address(m) + word_uint(int(d["futureOICap"])))]
  if batch == BOOK:
    return [(d["book"], selector("bookCreateMarket") + word_address(d["future"]) + word_uint(int(d["subId"]))
             + word_address(m) + "0" * 64 + word_uint(int(d["bookTick"])) + word_uint(int(d["bookLot"]))),
            (d["book"], market_params(d, False)),
            (d["book"], selector("setSelfPricedTtlCap") + n + word_uint(int(d["bookSelfPricedTtlCap"]))),
            (d["book"], selector("setOrderParams") + n + word_uint(int(d["bookMinLots"]))
             + word_uint(int(d["bookMaxOrders"])))]
  if batch == MAKER:
    return [(d["book"], selector("setMakerAllowed") + word_address(d["makerOwner"]) + word_uint(1))]
  if batch == SWITCH:
    return [(d["book"], market_params(d, False, int(d["replaces"]))), (d["book"], market_params(d, True))]
  if batch == LIST:
    return [(d["future"], selector("setContract") + word_uint(int(d["expiry"])) + word_uint(int(d["lastTradeTime"]))
             + word_uint(int(d["listMark"])))]
  return [(d["book"], market_params(d, True))]


def book_market(chain: Chain, d: dict, n: int) -> list[int]:
  raw = chain.call(d["book"], selector("markets") + word_uint(n))
  return [int(raw[i * 64:(i + 1) * 64], 16) for i in range(len(raw) // 64)]


def postconditions(chain: Chain, batch: str, d: dict, vault: str) -> list:
  w = lambda to, name, *args, index=0: chain.word(to, selector(name) + "".join(args), index)  # noqa: E731
  m, n = d["manager"], int(d["bookMarketId"])
  owner = lambda c: "0x" + chain.call(c, selector("owner"))[24:64]  # noqa: E731
  if batch == SETUP:
    return [*[(lambda c=c: owner(c).lower() == vault.lower()) for c in owned(d)],
            lambda: w(m, "lastMarketId") >= MARKET_ID,
            lambda: w(m, "getMarketFeeds", word_uint(MARKET_ID)) == int(d["indexFeed"], 16),
            lambda: w(m, "assetMap", word_uint(MARKET_ID), word_uint(FUTURE_TYPE)) == int(d["future"], 16),
            lambda: (w(m, "futureMarginRequirements", word_uint(MARKET_ID), index=0),
                     w(m, "futureMarginRequirements", word_uint(MARKET_ID), index=1))
            == (int(d["futureMMReq"]), int(d["futureIMReq"]))]
  if batch == ENABLE:
    return [lambda: w(d["tradeModule"], "isDatedFutureAsset", word_address(d["future"])) == 1,
            lambda: w(d["future"], "totalPositionCap", word_address(m)) == int(d["futureOICap"])]
  if batch == BOOK:
    on_series = lambda: w(d["book"], "nextMarketId") > n and book_market(chain, d, n)[2] == int(d["subId"])  # noqa: E731
    return [on_series,
            lambda: on_series() and book_market(chain, d, n)[8] == int(d["bookTakerFee"]),
            lambda: on_series() and w(d["book"], "maxSelfPricedTtl", word_uint(n)) == int(d["bookSelfPricedTtlCap"]),
            lambda: on_series() and (w(d["book"], "orderParams", word_uint(n), index=0),
                                     w(d["book"], "orderParams", word_uint(n), index=1))
            == (int(d["bookMinLots"]), int(d["bookMaxOrders"]))]
  if batch == MAKER:
    return [lambda: w(d["book"], "makerAllowed", word_address(d["makerOwner"])) == 1]
  if batch == SWITCH:
    r = int(d["replaces"])
    return [lambda: book_market(chain, d, r)[12] == 0, lambda: book_market(chain, d, n)[12] == 1]
  if batch == LIST:
    s = word_uint(int(d["subId"]))
    return [lambda: (w(d["future"], "futureContracts", s, index=0), w(d["future"], "futureContracts", s, index=2),
                     w(d["future"], "futureContracts", s, index=3)) == (1, int(d["expiry"]), int(d["lastTradeTime"]))]
  return [lambda: book_market(chain, d, n)[12] == 1]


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


def check_artifact(d: dict, engine: dict, book: dict) -> None:
  if d["manager"].lower() != engine["manager"].lower():
    raise SystemExit(f"{NAME}.json names engine {d['manager']}, not MARGIN_ENGINE_V2.json's {engine['manager']}")
  if d["book"].lower() != book["book"].lower():
    raise SystemExit(f"{NAME}.json names book {d['book']}, not ONCHAIN_BOOK_V3.json's {book['book']}")
  if int(d["marketId"]) != MARKET_ID or int(d["subId"]) != int(d["expiry"]):
    raise SystemExit(f"{NAME}.json: market {d['marketId']} / subId {d['subId']} is not market 3 on its expiry")
  if d["indexAggregator"].lower() != MXN_USD_AGGREGATOR.lower():
    raise SystemExit(f"{NAME}.json: index aggregator {d['indexAggregator']} is not Chainlink MXN / USD")
  if int(d["futureMMReq"]) <= 0 or int(d["futureMMReq"]) > int(d["futureIMReq"]) or int(d["futureIMReq"]) >= ONE:
    raise SystemExit(f"{NAME}.json: futures margin MM {d['futureMMReq']} / IM {d['futureIMReq']} is not 0 < MM <= IM < 1")


# ---------------------------------------------------------------------------------------------
# gates
# ---------------------------------------------------------------------------------------------

def engine_verdict(owner_ok: bool, last: int, future3: int, spot3: int, d: dict) -> Gate:
  problems = ([] if owner_ok else ["the vault does not own v2"]) + \
             ([f"v2 lists {last} markets: market 3 would not be MXN. Stop"] if last not in (MARKETS_BEFORE, MARKET_ID)
              else []) + \
             ([f"market 3 lists another future {future3:#042x}. Stop"] if future3 not in (0, int(d["future"], 16)) else []) + \
             ([f"market 3's spot feed is another {spot3:#042x}. Stop"] if spot3 not in (0, int(d["indexFeed"], 16)) else [])
  return Gate("engine", not problems, "; ".join(problems) or
              ("v2 is the vault's, lists NGN and EUR: createMarket makes MXN 3" if last == MARKETS_BEFORE
               else "v2 is the vault's; market 3 exists and holds nothing else (resuming)"))


def gate_engine(chain: Chain, d: dict, vault: str) -> Gate:
  m = d["manager"]
  return engine_verdict("0x" + chain.call(m, selector("owner"))[24:64] == vault.lower(),
                        chain.word(m, selector("lastMarketId")),
                        chain.word(m, selector("assetMap") + word_uint(MARKET_ID) + word_uint(FUTURE_TYPE)),
                        chain.word(m, selector("getMarketFeeds") + word_uint(MARKET_ID)) if
                        chain.word(m, selector("lastMarketId")) >= MARKET_ID else 0, d)


def index_verdict(spot: int, chainlink: int) -> Gate:
  problems = ([f"{spot / 1e18:.6f} is not a USD per MXN price"] if not INDEX_MIN <= spot <= INDEX_MAX else []) + \
             ([f"differs from Chainlink's {chainlink / 1e18:.6f}"] if spot != chainlink else [])
  return Gate("index", not problems, "; ".join(problems) or f"MXN / USD {spot / 1e18:.6f}, as Chainlink answers")


def gate_index(chain: Chain, d: dict) -> Gate:
  try:
    spot = chain.word(d["indexFeed"], selector("getSpot"))
    answer = chain.word(MXN_USD_AGGREGATOR, selector("latestRoundData"), 1)
    return index_verdict(spot, answer * 10**10)
  except Exception as exc:  # noqa: BLE001
    return Gate("index", False, f"the index does not answer (stale over its heartbeat?): {str(exc)[:80]}")


def gate_nominated(chain: Chain, d: dict, vault: str) -> Gate:
  bad = [c for c in owned(d) if vault.lower() not in ("0x" + chain.call(c, selector("owner"))[24:64],
                                                      "0x" + chain.call(c, selector("pendingOwner"))[24:64])]
  return Gate("nominated", not bad, f"not nominated to the vault: {bad}" if bad else "all three nominated or owned")


def gate_series(chain: Chain, d: dict) -> Gate:
  m, clash = d["manager"], []
  for mid in range(1, chain.word(m, selector("lastMarketId")) + 1):
    other = "0x" + chain.call(m, selector("assetMap") + word_uint(mid) + word_uint(FUTURE_TYPE))[24:64]
    if int(other, 16) in (0, int(d["future"], 16)):
      continue
    if chain.word(other, selector("futureContracts") + word_uint(int(d["subId"]))) == 1:
      clash.append(f"market {mid} ({other})")
  return Gate("series", not clash, f"{d['subId']} is also listed on {clash}" if clash else f"{d['subId']} is this future's alone")


def gate_parity(chain: Chain, d: dict, opened: bool) -> Gate:
  f, m, s = d["future"], d["manager"], word_uint(int(d["subId"]))
  checks = {
    "index feed": "0x" + chain.call(f, selector("indexFeed"))[24:64] == d["indexFeed"].lower(),
    "aggregator": "0x" + chain.call(d["indexFeed"], selector("aggregator"))[24:64] == MXN_USD_AGGREGATOR.lower(),
    "forward feed": "0x" + chain.call(f, selector("forwardFeed"))[24:64] == d["forwardFeed"].lower(),
    "contract size": chain.word(f, selector("contractSize")) == int(d["contractSize"]),
    "engine whitelisted": chain.word(f, selector("whitelistedManager") + word_address(m)) == 1,
    "series listed": chain.word(f, selector("futureContracts") + s, 0) == 1
    and chain.word(f, selector("futureContracts") + s, 1) == 0,
  }
  if not opened:
    checks["cap 0"] = chain.word(f, selector("totalPositionCap") + word_address(m)) == 0
  bad = [k for k, ok in checks.items() if not ok]
  return Gate("parity", not bad, f"differs from the deployment: {bad}" if bad else f"{len(checks)} settings as deployed")


def marks_verdict(age: int, mark: int, index: int, band: int, keeper_marked: bool = True) -> Gate:
  problems = ([] if keeper_marked else ["only the listing's own mark: the keeper has not marked the series yet"]) + \
             ([f"last mark {age / 3600:.1f} h ago (over {MARK_MAX_AGE_SEC // 3600} h): is the keeper running?"]
              if age > MARK_MAX_AGE_SEC else []) + \
             ([f"mark {mark / 1e18:.6f} outside {band / 1e16:g}% of the index {index / 1e18:.6f}"]
              if abs(mark - index) * ONE > index * band else [])
  return Gate("marks", not problems, "; ".join(problems) or
              f"marked {age // 60} min ago at {mark / 1e18:.6f}, inside {band / 1e16:g}% of {index / 1e18:.6f}")


def gate_marks(chain: Chain, d: dict) -> Gate:
  try:
    s = word_uint(int(d["subId"]))
    marked = chain.word(d["future"], selector("futureContracts") + s, 4)
    return marks_verdict(chain.head() - marked, chain.word(d["future"], selector("futureContracts") + s, 5),
                         chain.word(d["indexFeed"], selector("getSpot")),
                         chain.word(d["future"], selector("markIndexBand") + word_uint(int(d["expiry"]))),
                         keeper_marked=marked > int(d["listedAt"]))
  except Exception as exc:  # noqa: BLE001
    return Gate("marks", False, f"mark or index unreadable: {str(exc)[:80]}")


def oi_cap_gate(cap: int) -> Gate:
  if cap == UNCAPPED:
    return Gate("oi-cap", True, f"uncapped: {OI_UNCAPPED_DECIDED}")
  return Gate("oi-cap", 0 < cap and cap % (2 * ONE) == 0, f"cap {cap / 1e18:g} contracts (both sides)")


def gate_setup(chain: Chain, d: dict, vault: str) -> list[Gate]:
  return [gate_nominated(chain, d, vault), gate_engine(chain, d, vault), gate_series(chain, d), gate_index(chain, d),
          gate_parity(chain, d, opened=False)]


def gate_enable(chain: Chain, d: dict, vault: str) -> list[Gate]:
  landed = all(h() for h in postconditions(chain, SETUP, d, vault))
  return [Gate("custody", landed, "setup landed: the vault owns all three; market 3 holds this future, index and margin"
               if landed else f"{SETUP} has not landed"),
          gate_engine(chain, d, vault), gate_index(chain, d), gate_marks(chain, d),
          oi_cap_gate(int(d["futureOICap"])), gate_parity(chain, d, opened=True)]


def gate_book(chain: Chain, d: dict, vault: str) -> list[Gate]:
  b, n = d["book"], int(d["bookMarketId"])
  opened = all(h() for h in postconditions(chain, ENABLE, d, vault))
  owner_ok = "0x" + chain.call(b, selector("owner"))[24:64] == vault.lower()
  nxt = chain.word(b, selector("nextMarketId"))
  resuming = nxt > n and book_market(chain, d, n)[2] == int(d["subId"])
  others = [i for i in range(1, nxt) if i != n and book_market(chain, d, i)[0] == int(d["future"], 16)
            and book_market(chain, d, i)[2] == int(d["subId"])]
  return [Gate("custody", owner_ok and opened, ("the vault owns the book" if owner_ok else "the vault does not own the book")
               + ("; enable landed" if opened else f"; {ENABLE} has not landed")),
          Gate("next", nxt == n or resuming, f"nextMarketId {nxt}" + (f": createMarket makes {n}" if nxt == n else
               " (market already on this series: resuming)" if resuming else f", not {n}: redeploy the artifact")),
          unique_verdict(others, d.get("replaces")), gate_index(chain, d), gate_parity(chain, d, opened=True)]


def unique_verdict(others: list[int], replaces: int | None) -> Gate:
  """The series trades on no other book market, except the one this market replaces (switched off by SWITCH)."""
  extra = [i for i in others if i != replaces]
  if extra:
    return Gate("unique", False, f"also on book markets {extra}")
  return Gate("unique", True, f"replaces book market {replaces} ({SWITCH} disables it)" if others
              else "no other book market trades it")


def replaced_verdict(fields: list[int], d: dict) -> Gate:
  """Market R as the switch's disable rewrites it: this series, the artifact's params. Anything else would change."""
  want = [int(d["future"], 16), int(d["subId"]), int(d["bookTakerFee"]), int(d["bookTakeMaxAge"]), int(d["bookMaxTtl"]),
          int(d["bookMaxMakers"])]
  have = [fields[0], fields[2], fields[8], fields[9], fields[10], fields[11]] if len(fields) >= 13 else []
  r = d["replaces"]
  if have != want:
    return Gate("replaced", False, f"market {r} is not this series with the artifact's params: the disable would change it")
  return Gate("replaced", True, f"market {r}: this series, the artifact's params, " + ("enabled" if fields[12] else "disabled"))


def gate_switch(chain: Chain, d: dict, vault: str) -> list[Gate]:
  n = int(d["bookMarketId"])
  ready = all(h() for h in postconditions(chain, BOOK, d, vault))
  raw = chain.call(d["book"], selector("makers") + word_uint(n))
  count = int(raw[64:128], 16) if len(raw) >= 128 else 0
  return [Gate("custody", ready, f"book market {n} set up" if ready else f"{BOOK} has not landed"),
          replaced_verdict(book_market(chain, d, int(d["replaces"])), d),
          Gate("makers", count > 0, f"{count} maker(s) registered on market {n}"),
          gate_index(chain, d)]


def gate_book_enable(chain: Chain, d: dict, vault: str) -> list[Gate]:
  n = int(d["bookMarketId"])
  ready = all(h() for h in postconditions(chain, BOOK, d, vault))
  raw = chain.call(d["book"], selector("makers") + word_uint(n))
  count = int(raw[64:128], 16) if len(raw) >= 128 else 0
  return [Gate("custody", ready, f"book market {n} set up" if ready else f"{BOOK} has not landed"),
          gate_index(chain, d),
          Gate("makers", count > 0, f"{count} maker(s) registered on market {n}")]


def maker_owner_verdict(owner: str, vault: str, forward_signer: str, others: dict | None = None) -> Gate:
  o = owner.lower()
  problems = (["is the vault"] if o == vault.lower() else []) + \
             (["is the forward signer"] if o == forward_signer.lower() else []) + \
             [f"is {who}'s wallet" for prefix, who in (OTHER_MAKERS if others is None else others).items()
              if o.startswith(prefix.lower())]
  return Gate("owner", not problems, f"maker owner {owner} " + ("; ".join(problems) if problems else
              "is its own wallet: not the vault, the forward signer, or another maker's"))


def gate_maker(chain: Chain, d: dict, vault: str) -> list[Gate]:
  owner_ok = "0x" + chain.call(d["book"], selector("owner"))[24:64] == vault.lower()
  return [Gate("custody", owner_ok, "the vault owns the book" if owner_ok else "the vault does not own the book"),
          maker_owner_verdict(d["makerOwner"], vault, d["forwardSigner"], other_makers(d))]


def gate_list(chain: Chain, d: dict, vault: str) -> list[Gate]:
  """A further series on the deployed future: the EURC v3 listing gates (eurc-31dec26-listing-runsheet.md L1)."""
  f, s, now, expiry = d["future"], word_uint(int(d["subId"])), chain.head(), int(d["expiry"])
  w = lambda name, *args, index=0: chain.word(f, selector(name) + "".join(args), index)  # noqa: E731
  owned_ = "0x" + chain.call(f, selector("owner"))[24:64] == vault.lower()
  on_engine = chain.word(d["manager"], selector("assetMap") + word_uint(MARKET_ID) + word_uint(FUTURE_TYPE)) == int(f, 16)
  gates = [Gate("custody", owned_ and on_engine, ("the vault owns the future" if owned_ else "the vault does not own the future")
                + ("; it is market 3's future" if on_engine else "; it is not market 3's future")),
           ev3.schedule_verdict(w("futureContracts", s), expiry, now, w("fixingWindow"),
                                (w("fixingWindow"), w("maxSampleGap"), w("recoveryDelay")),
                                (int(d["fixingWindow"]), int(d["maxSampleGap"]), int(d["recoveryDelay"]))),
           gate_series(chain, d),
           ev3.forward_verdict(expiry, now, chain.word(d["forwardFeed"], selector("maxExpiry"))),
           gate_index(chain, d)]
  try:
    index = chain.word(d["indexFeed"], selector("getSpot"))
    gates.append(ev3.mark_verdict(int(d["listMark"]), index, w("markIndexBand", word_uint(expiry)),
                                  ev3.discount_forward(index, int(d["carry"]), expiry - now)))
  except Exception as exc:  # noqa: BLE001
    gates.append(Gate("mark", False, f"index or band unreadable: {str(exc)[:80]}"))
  return gates


GATES = {SWITCH: gate_switch, LIST: gate_list, MAKER: gate_maker, SETUP: gate_setup, ENABLE: gate_enable, BOOK: gate_book, BOOK_ENABLE: gate_book_enable}


# ---------------------------------------------------------------------------------------------
# self-test
# ---------------------------------------------------------------------------------------------

def self_test() -> int:
  from abi_selectors import assert_script
  assert_script(__file__)
  for name, sel in PINNED.items():
    assert selector(name) == sel, (name, selector(name), sel)
  assert FUTURE_TYPE == 4, "IMarginEngine.AssetType.Future; 2 is Perpetual"
  assert abi_string("MXN") == word_uint(32) + word_uint(3) + "4d584e".ljust(64, "0")
  d = {"future": "0x" + "11" * 20, "indexFeed": "0x" + "22" * 20, "forwardFeed": "0x" + "33" * 20}
  assert engine_verdict(True, 2, 0, 0, d).ok
  assert engine_verdict(True, 3, 0, 0, d).ok and engine_verdict(True, 3, int(d["future"], 16), int(d["indexFeed"], 16), d).ok
  assert not engine_verdict(True, 4, 0, 0, d).ok, "a market 4 means createMarket ran twice"
  assert not engine_verdict(True, 1, 0, 0, d).ok
  assert not engine_verdict(False, 2, 0, 0, d).ok
  assert not engine_verdict(True, 3, 0x44, 0, d).ok and not engine_verdict(True, 3, 0, 0x44, d).ok
  assert index_verdict(5 * 10**16, 5 * 10**16).ok
  assert not index_verdict(5 * 10**16, 5 * 10**16 + 1).ok
  assert not index_verdict(19 * ONE, 19 * ONE).ok, "MXN per USD is the wrong way up"
  assert marks_verdict(600, 5 * 10**16, 5 * 10**16, 3 * 10**16).ok
  assert not marks_verdict(3 * 3600, 5 * 10**16, 5 * 10**16, 3 * 10**16).ok
  assert not marks_verdict(600, 6 * 10**16, 5 * 10**16, 3 * 10**16).ok
  assert not marks_verdict(60, 5 * 10**16, 5 * 10**16, 3 * 10**16, keeper_marked=False).ok, "the listing mark is not the keeper"
  assert oi_cap_gate(UNCAPPED).ok and oi_cap_gate(4 * ONE).ok
  v, fs = "0x1dcA42ab54Bd3862853A821F84B29BF65245F435", "0xd65FBC1D6ee445DF9A1393a93356C1c4CaC43650"
  assert maker_owner_verdict(MAKER_OWNER, v, fs).ok
  assert not maker_owner_verdict(v, v, fs).ok and not maker_owner_verdict(fs, v, fs).ok
  assert not maker_owner_verdict("0x7b96" + "0" * 36, v, fs).ok, "#60's key quotes cNGN: one bot per key"
  assert expected_actions(MAKER, {"book": "0x" + "22" * 20, "manager": "0x" + "33" * 20, "bookMarketId": 3,
                                  "makerOwner": MAKER_OWNER})[0][1] == "0x4db8b77b" + word_address(MAKER_OWNER) + word_uint(1)
  # a further series: its own expiry, book market and maker; the deployed one unchanged
  base = {"fixingWindow": 1800, "expiry": 1798732800, "subId": 1798732800, "lastTradeTime": 1798731000,
          "bookMarketId": 3, "carry": 35 * 10**15, "future": "0x" + "11" * 20, "book": "0x" + "22" * 20,
          "manager": "0x" + "33" * 20, "bookTick": 10**12, "bookLot": 10**17, "bookTakerFee": 5 * 10**14,
          "bookTakeMaxAge": 1, "bookMaxTtl": 3600, "bookMaxMakers": 10, "bookSelfPricedTtlCap": 60, "bookMinLots": 2,
          "bookMaxOrders": 1000}
  dec, mar = for_series(base, DEPLOYED_SERIES), for_series(base, "31mar27")
  assert (dec["subId"], dec["bookMarketId"], dec["carry"], dec["makerOwner"]) == (1798732800, 3, 35 * 10**15, MAKER_OWNER)
  assert (mar["subId"], mar["expiry"], mar["lastTradeTime"], mar["bookMarketId"]) == (1806508800, 1806508800, 1806507000, 5)
  assert (mar["bookTick"], mar["bookLot"], mar["bookMinLots"], mar["replaces"]) == (10**11, 10**16, 20, 4)
  assert (dec["bookTick"], dec["bookLot"], dec["bookMinLots"], "replaces" in dec) == (10**12, 10**17, 2, False)
  assert mar["bookMinLots"] * mar["bookLot"] == dec["bookMinLots"] * dec["bookLot"], "the minimum order stays 200 MXNB"
  create = expected_actions(BOOK, mar)[0][1]
  assert create[10 + 64 * 4:10 + 64 * 6] == word_uint(10**11) + word_uint(10**16), "market 5's tick and lot"
  assert expected_actions(BOOK, mar)[3][1] == "0x" + keccak(b"setOrderParams(uint256,uint32,uint32)").hex()[:8] \
    + word_uint(5) + word_uint(20) + word_uint(1000)
  off, on = expected_actions(SWITCH, mar)
  assert off[1][10:74] == word_uint(4) and off[1][-64:] == word_uint(0), "the switch closes 4 first"
  assert on[1][10:74] == word_uint(5) and on[1][-64:] == word_uint(1), "then opens 5"
  assert off[1][74:-64] == on[1][74:-64], "with the same params: only enabled changes"
  assert unique_verdict([], 4).ok and unique_verdict([4], 4).ok
  assert not unique_verdict([3], 4).ok and not unique_verdict([4, 3], 4).ok and not unique_verdict([4], None).ok
  m4 = [int(mar["future"], 16), 0, 1806508800, 0, 0, 0, 10**12, 10**17, 5 * 10**14, 1, 3600, 10, 1]
  assert replaced_verdict(m4, mar).ok
  for i in (0, 2, 8, 9, 10, 11):
    assert not replaced_verdict([*m4[:i], m4[i] + 1, *m4[i + 1:]], mar).ok, f"field {i} differs from the artifact"
  assert not replaced_verdict([], mar).ok
  assert mar["makerOwner"].lower() != MAKER_OWNER.lower()
  assert not maker_owner_verdict(MAKER_OWNER, v, fs, other_makers(mar)).ok, "#77's wallet quotes December"
  assert not maker_owner_verdict(mar["makerOwner"], v, fs, other_makers(dec)).ok, "and March's quotes March"
  assert maker_owner_verdict(mar["makerOwner"], v, fs, other_makers(mar)).ok
  assert expected_actions(LIST, {**mar, "listMark": 495 * 10**14})[0] == (mar["future"], "0x5e3dba2b000000000000000000000000000000000000000000000000000000006bad2300000000000000000000000000000000000000000000000000000000006bad1bf800000000000000000000000000000000000000000000000000afdbfcdc61c000")
  assert expected_actions(BOOK, mar)[0][1][10:74] == word_uint(0)[:24] + mar["future"][2:]
  assert expected_actions(BOOK, mar)[0][1][74:138] == word_uint(1806508800), "March's book market is on March's subId"
  assert expected_actions(BOOK_ENABLE, mar)[0][1][10:74] == word_uint(5)
  for bad in ((LIST, DEPLOYED_SERIES, None), (SETUP, "31mar27", None), (ENABLE, "31mar27", None), (BOOK, "31mar27", 1),
              (BOOK_ENABLE, "31mar27", None), (SWITCH, DEPLOYED_SERIES, None)):
    try:
      check_series_args(*bad)
      raise AssertionError(f"{bad} was accepted")
    except SystemExit:
      pass
  check_series_args(LIST, "31mar27", 1)
  check_series_args(BOOK, "31mar27", None)
  check_series_args(SWITCH, "31mar27", None)
  assert not oi_cap_gate(0).ok and not oi_cap_gate(3 * ONE).ok
  # the batches match the deploy script's own encoding, when an artifact exists to compare
  for batch, file in FILES.items():
    art, acts = ROOT / "deployments" / "8453" / f"{NAME}.json", ROOT / "deployments" / "8453" / file
    if art.exists() and acts.exists():
      verify_actions(batch, json.loads(art.read_text()), json.loads(acts.read_text()))
  print("self-test ok")
  return 0


# ---------------------------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------------------------

def run_batch(args, d: dict, chain: Chain, rpc_url: str, vault: str) -> int:
  if args.batch in BUILT or (args.batch == BOOK and d["series"] != DEPLOYED_SERIES):
    n = d["bookMarketId"]
    what = {BOOK_ENABLE: lambda: [f"book.setMarketParams({n}, ..., true) [opens {d['symbol']} on the book]"],
            MAKER: lambda: [f"book.setMakerAllowed({d['makerOwner']}, true) [{d['symbol']}'s maker wallet]"],
            LIST: lambda: [f"future.setContract({d['expiry']}, {d['lastTradeTime']}, {int(d['listMark']) / 1e18:.9f}) "
                   f"[lists {d['symbol']}]"],
            SWITCH: lambda: [f"book.setMarketParams({d.get('replaces')}, ..., false) [closes {d['symbol']}'s old market]",
                             f"book.setMarketParams({n}, ..., true) [opens {d['symbol']} on market {n}]"],
            BOOK: lambda: [f"book.createMarket(future, {d['subId']}, engine, 0, {d['bookTick']}, {d['bookLot']}) "
                           f"[market {n}: {d['symbol']}]",
                   f"book.setMarketParams({n}, ..., false)", f"book.setSelfPricedTtlCap({n}, ...)",
                   f"book.setOrderParams({n}, ...)"]}[args.batch]()
    built = expected_actions(args.batch, d)
    if len(built) != len(what):  # the box's python has no zip(strict=)
      raise SystemExit(f"{args.batch}: {len(built)} actions, {len(what)} descriptions")
    actions = [{"description": w_, "to": to, "value": "0", "data": data, "digest": digest(to, data)}
               for w_, (to, data) in zip(what, built)]
  else:
    actions = json.loads((args.dir / FILES[args.batch]).read_text())
    verify_actions(args.batch, d, actions)

  gates = lambda: GATES[args.batch](chain, d, vault)  # noqa: E731
  passed = report(gates())
  holds = postconditions(chain, args.batch, d, vault)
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
      # mid-batch the custody and parity reads move (owners accepted, the cap raised): re-read the rest
      again = gates_after_mining(lambda: [g for g in gates() if g.name not in ("custody", "nominated", "parity")])
      if not report(again):
        raise SystemExit(f"a gate failed before action {i}: stop and investigate")
    v2p.await_approval(token, vault_uuid, vault, a, rpc_url, holds[i])
  print(f"\n{args.batch}: done.")
  return 0


def main() -> int:
  ap = argparse.ArgumentParser(description="Propose the MXNB series' vault batches")
  ap.add_argument("batch", nargs="?", choices=(*FILES, *BUILT))
  ap.add_argument("--propose", action="store_true", help="create MPCVault signing requests, one at a time")
  ap.add_argument("--self-test", action="store_true")
  ap.add_argument("--dir", type=Path, default=ROOT / "deployments" / "8453")
  ap.add_argument("--series", default=DEPLOYED_SERIES, choices=tuple(SERIES), help="which MXNB series (default the deployed one)")
  ap.add_argument("--initial-mark", type=int, help="mxnb-list: the listing mark, 18 dp (default: the carry forward now)")
  args = ap.parse_args()
  if args.self_test:
    return self_test()
  if not args.batch:
    ap.error("name a batch: " + ", ".join((*FILES, *BUILT)))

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
  artifact = args.dir / f"{NAME}.json"
  if not artifact.exists():
    raise SystemExit(f"{artifact} does not exist: MXNB-31DEC26 is not deployed (deploy-mxnb-future.s.sol writes it)")
  d = json.loads(artifact.read_text())
  check_artifact(d, json.loads((args.dir / "MARGIN_ENGINE_V2.json").read_text()),
                 json.loads((args.dir / "ONCHAIN_BOOK_V3.json").read_text()))
  check_series_args(args.batch, args.series, args.initial_mark)
  d = for_series(d, args.series)
  chain = Chain(rpc_url)
  if args.batch == LIST:
    d["listMark"] = args.initial_mark if args.initial_mark is not None else ev3.discount_forward(
      chain.word(d["indexFeed"], selector("getSpot")), int(d["carry"]), int(d["expiry"]) - chain.head())
  return run_batch(args, d, chain, rpc_url, vault)


def check_series_args(batch: str, series: str, initial_mark: int | None) -> None:
  if series == DEPLOYED_SERIES and batch == LIST:
    raise SystemExit(f"{LIST} lists a further series: {DEPLOYED_SERIES} was listed at deploy. Pass --series")
  if series != DEPLOYED_SERIES and batch in (SETUP, ENABLE):
    raise SystemExit(f"{batch} sets up the future and engine market 3, once: done with {DEPLOYED_SERIES}")
  if initial_mark is not None and batch != LIST:
    raise SystemExit(f"--initial-mark is for {LIST}")
  replaces = SERIES[series].get("replaces")
  if replaces is not None and batch == BOOK_ENABLE:
    raise SystemExit(f"{series}'s market replaces market {replaces}: open it with {SWITCH}, which closes {replaces} first")
  if replaces is None and batch == SWITCH:
    raise SystemExit(f"{SWITCH} is for a series whose market replaces another: {series}'s does not")


if __name__ == "__main__":
  raise SystemExit(main())
