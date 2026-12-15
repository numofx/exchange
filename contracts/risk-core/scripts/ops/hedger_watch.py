#!/usr/bin/env python3
"""Watch the hedge experiment's hedger on cNGN-31DEC26 (OnchainBook v3, market 2): reconcile its fills three ways
and stop on any abort condition of the plan. Read-only: it sends nothing.

Each check reads three independent counts of what the hedger's resting ask has sold, and they must agree:
  1. events:   the sum of OrderFilled.amount for the hedger's account since --from-block;
  2. order:    (--lots - the order's lots left) x lot size, from book.order(market, id);
  3. position: minus the hedger's future balance in SubAccounts.

The totals count every fill of the hedger's order, the lock's and any other user's; the report splits them.

Cancel (exit 1, "CANCEL"): #60's mid has risen to within --cancel-gap ticks of the hedger's price, so the hedger
is selling at about fair or below it. Cancel the order (book.cancelOrder) before anything else.

Abort (exit 1) when:
  - the three counts disagree;
  - #60's spline is down, or narrower than --min-half-spread (the widening was undone);
  - #60's best ask behind the hedger's order is within --abort-gap ticks of the hedger's price (a tie goes to #60:
    OnchainBookTaker.sol:558);
  - the order is gone (filled in full, cancelled, expired or purged) while --lots were expected to rest;
  - --lock-tx is given and that transaction reverted, filled nothing from the hedger, or filled any lots from #60
    (checked on that transaction's own Fill events only).
It warns, without aborting, when the gap is under --warn-gap ticks.

  python3 hedger_watch.py --account 76 --order 7 --price 662290000000000 --from-block 70870000 [--lock-tx 0x..] [--once]
  python3 hedger_watch.py --self-test
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from resolve_cngn_action6 import keccak  # noqa: E402

BOOK = "0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1"
SUBACCOUNTS = "0x7019244E25FA416e6Ca2ed2F3cA25277aef72843"
FUTURE = "0xcACEe66ad41fD1472a47D7D5Fe372FFbFac9AA75"
MARKET = 2
SUB_ID = 1798725600  # cNGN-31DEC26
MAKER = 60
TICK = 10**10
LOT = 10**15

SPLINES = "splines(uint256,uint256)"
ORDER = "order(uint256,uint256)"
GET_BALANCE = "getBalance(uint256,address,uint256)"
QUOTE = "quote((uint256,uint256,bool,uint256,uint256,uint256,uint256,uint64,uint16,uint8,bytes))"
ORDER_FILLED = "OrderFilled(uint256,uint256,uint256,uint256,uint256)"
FILL = "Fill(uint256,uint256,uint256,bool,uint256,uint256,uint256)"


def selector(sig: str) -> str:
  return "0x" + keccak(sig.encode())[:4].hex()


def topic(sig: str) -> str:
  return "0x" + keccak(sig.encode()).hex()


def word(n: int) -> str:
  return format(n % (1 << 256), "064x")


def signed(h: str) -> int:
  v = int(h, 16)
  return v - (1 << 256) if v >= 1 << 255 else v


class Rpc:
  def __init__(self, url: str):
    self.url = url

  def call(self, method: str, params: list):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(self.url, body, {"Content-Type": "application/json", "User-Agent": "hedger-watch"})
    for attempt in range(4):
      try:
        out = json.load(urllib.request.urlopen(req, timeout=30))
        if "error" in out:
          raise RuntimeError(out["error"])
        return out["result"]
      except (OSError, RuntimeError):
        if attempt == 3:
          raise
        time.sleep(2 * (attempt + 1))
    raise AssertionError("unreachable")

  def eth_call(self, to: str, data: str) -> str:
    return self.call("eth_call", [{"to": to, "data": data}, "latest"])[2:]


def read_spline(rpc: Rpc) -> tuple[int, int, bool]:
  """#60's mid (ticks: self-priced, its offset is the mid), half spread (ticks), and whether it is active."""
  out = rpc.eth_call(BOOK, selector(SPLINES) + word(MARKET) + word(MAKER))
  mid = signed(out[0:64])
  half = int(out[64:128], 16)
  active = int(out[640:704], 16) == 1
  return mid, half, active


def mid_too_close(price: int, mid_ticks: int, cancel_gap: int) -> bool:
  """The hedger's price is within cancel_gap ticks above #60's mid (or under it): it sells at about fair or worse."""
  return price // TICK - mid_ticks <= cancel_gap


def lock_fills(receipt: dict) -> dict[int, int]:
  """Lots the lock transaction took from each maker account, from the book's Fill events in its own receipt."""
  out: dict[int, int] = {}
  fill = topic(FILL)
  for x in receipt.get("logs", []):
    if x["address"].lower() != BOOK.lower() or x["topics"][0] != fill or int(x["topics"][1], 16) != MARKET:
      continue
    maker = int(x["topics"][3], 16)
    out[maker] = out.get(maker, 0) + int(x["data"][66:130], 16) // LOT
  return out


def decode_order(out: str) -> dict:
  f = [int(out[i * 64:(i + 1) * 64], 16) for i in range(8)]
  return {"account": f[0], "lots": f[1], "tick": f[2], "expiry": f[3]}


def read_order(rpc: Rpc, order_id: int) -> dict:
  return decode_order(rpc.eth_call(BOOK, selector(ORDER) + word(MARKET) + word(order_id)))


def read_position(rpc: Rpc, account: int) -> int:
  out = rpc.eth_call(SUBACCOUNTS, selector(GET_BALANCE) + word(account) + word(int(FUTURE, 16)) + word(SUB_ID))
  return signed(out[:64])


def quote_avg(rpc_url: str, lots: int) -> int:
  """The book's average price for a buy of `lots`: what an Earn card would quote. Through cast, for the tuple."""
  arg = f"({MARKET},0,true,{lots * LOT},{(1 << 255) - 1},0,{(1 << 256) - 1},{int(time.time()) + 300},20,0,0x)"
  out = subprocess.run(
    ["cast", "call", BOOK, QUOTE + "(uint256,uint256,uint256,uint256)", arg, "--rpc-url", rpc_url],
    capture_output=True, text=True, check=True,
  ).stdout.splitlines()
  # one value a line, each maybe followed by cast's "[9.26e17]" annotation
  return int(out[1].split()[0])


def maker_ask_behind(avg_all: int, lots_left: int, price: int) -> int:
  """#60's price for the one lot past the hedger's order, from the average of (lots_left + 1) lots."""
  return avg_all * (lots_left + 1) - price * lots_left


def logs(rpc: Rpc, sig: str, topics: list, start: int, end: int) -> list[dict]:
  out, b, step = [], start, 20_000
  while b <= end:
    e = min(b + step - 1, end)
    try:
      out += rpc.call("eth_getLogs", [{"address": BOOK, "topics": [topic(sig), *topics], "fromBlock": hex(b), "toBlock": hex(e)}])
      b = e + 1
    except RuntimeError:
      if step == 500:
        raise
      step //= 2
  return out


def filled_from_events(entries: list[dict]) -> int:
  return sum(int(x["data"][2:66], 16) for x in entries)


def reconcile(from_events: int, lots_expected: int, lots_left: int, position: int) -> list[str]:
  """The three counts; a list of disagreements, empty when they agree."""
  from_order = (lots_expected - lots_left) * LOT
  problems = []
  if from_events != from_order:
    problems.append(f"OrderFilled says {from_events / LOT:g} lots, the order {from_order / LOT:g}")
  if -position != from_events:
    problems.append(f"OrderFilled says {from_events / LOT:g} lots, the position {-position / LOT:g}")
  return problems


def check(args, rpc: Rpc) -> int:
  head = int(rpc.call("eth_blockNumber", []), 16)
  mid, half, active = read_spline(rpc)
  order = read_order(rpc, args.order)
  position = read_position(rpc, args.account)
  mine = logs(rpc, ORDER_FILLED, ["0x" + word(MARKET), None, "0x" + word(args.account)], args.from_block, head)
  from_events = filled_from_events(mine)
  aborts, warns, cancels = [], [], []

  aborts += reconcile(from_events, args.lots, order["lots"], position)
  if not active:
    aborts.append("#60's spline is down")
  elif half < args.min_half_spread:
    aborts.append(f"#60's half spread is {half}, under {args.min_half_spread}: the widening was undone")
  if order["lots"] == 0:
    aborts.append("the order is gone (filled in full, cancelled, expired or purged)")
  elif order["account"] != args.account:
    aborts.append(f"order {args.order} belongs to account {order['account']}, not {args.account}")
  elif order["expiry"] and order["expiry"] < time.time() + 60:
    warns.append("the order expires within a minute")

  gap = None
  if order["lots"] > 0 and active:
    best = quote_avg(args.rpc_url, 1)
    # #60 ahead of the hedger is the book's best ask itself; behind it, the lot past the order
    ask = best if best < args.price else maker_ask_behind(quote_avg(args.rpc_url, order["lots"] + 1), order["lots"], args.price)
    gap = (ask - args.price) // TICK
    if gap < args.abort_gap:
      aborts.append(f"#60's ask is {gap} ticks above the hedger's: under {args.abort_gap}")
    elif gap < args.warn_gap:
      warns.append(f"#60's ask is {gap} ticks above the hedger's: under {args.warn_gap}")

  if order["lots"] > 0 and mid_too_close(args.price, mid, args.cancel_gap):
    cancels.append(f"#60's mid {mid} is {args.price // TICK - mid} ticks under the hedger's price: under {args.cancel_gap}")

  lock_from_hedger = 0
  if args.lock_tx:
    receipt = rpc.call("eth_getTransactionReceipt", [args.lock_tx])
    if receipt is None:
      warns.append(f"lock {args.lock_tx} is not mined yet")
    elif int(receipt["status"], 16) != 1:
      aborts.append(f"lock {args.lock_tx} reverted")
    else:
      by_maker = lock_fills(receipt)
      lock_from_hedger = by_maker.get(args.account, 0)
      print(f"  lock {args.lock_tx}: {lock_from_hedger} lots from the hedger, {by_maker.get(MAKER, 0)} from #60, "
            f"{sum(v for k, v in by_maker.items() if k not in (args.account, MAKER))} from others")
      if by_maker.get(MAKER, 0):
        aborts.append(f"#60 filled {by_maker[MAKER]} lots of the lock")
      if lock_from_hedger == 0:
        aborts.append("the lock filled nothing from the hedger")

  for x in mine:
    print(f"  fill block {int(x['blockNumber'], 16)} tx {x['transactionHash']} {int(x['data'][2:66], 16) / LOT:g} lots")
  print(
    f"block {head}: sold {from_events / LOT:g} lots ({lock_from_hedger} to the lock, "
    f"{from_events // LOT - lock_from_hedger} to others; order left {order['lots']}, position {position / LOT:g}); "
    f"#60 mid {mid}, half spread {half}{'' if active else ' DOWN'}; ask gap {gap if gap is not None else '-'} ticks"
  )
  for c in cancels:
    print("CANCEL " + c)
  for w in warns:
    print("WARN  " + w)
  for a in aborts:
    print("ABORT " + a)
  return 1 if aborts or cancels else 0


def self_test() -> int:
  from abi_selectors import assert_script

  assert_script(__file__)
  # the selectors and topics are cast's
  for sig in (SPLINES, ORDER, GET_BALANCE):
    want = subprocess.run(["cast", "sig", sig], capture_output=True, text=True, check=True).stdout.strip()
    assert selector(sig) == want, (sig, selector(sig), want)
  for sig in (ORDER_FILLED, FILL):
    want = subprocess.run(["cast", "sig-event", sig], capture_output=True, text=True, check=True).stdout.strip()
    assert topic(sig) == want, (sig, topic(sig), want)
  assert topic(ORDER_FILLED).startswith("0x565ce1b7"), "OrderFilled's topic as recorded"
  # the reconciliation fires: agreeing counts pass, each kind of disagreement is named
  assert reconcile(75 * LOT, 1000, 925, -75 * LOT) == []
  assert len(reconcile(75 * LOT, 1000, 930, -75 * LOT)) == 1, "the order disagrees"
  assert len(reconcile(75 * LOT, 1000, 925, -70 * LOT)) == 1, "the position disagrees"
  assert len(reconcile(0, 1000, 925, -75 * LOT)) == 2, "missed events disagree with both"
  # the ask behind the order, from an average: 1,000 lots at 66,244 ticks and one at 66,444
  avg = (1000 * 66_244 + 66_444) * TICK // 1001
  assert abs(maker_ask_behind(avg, 1000, 66_244 * TICK) - 66_444 * TICK) <= 1001
  # an order as the getter returns it
  out = "".join(word(v) for v in (76, 925, 66_244, 1_797_369_880, 0, 0, 0, 0))
  assert decode_order(out) == {"account": 76, "lots": 925, "tick": 66_244, "expiry": 1_797_369_880}
  # the cancel alarm: H 66,229 ticks against #60's mid
  assert not mid_too_close(66_229 * TICK, 66_034, 50), "195 ticks under H: fine"
  assert mid_too_close(66_229 * TICK, 66_179, 50), "50 ticks under H: cancel"
  assert mid_too_close(66_229 * TICK, 66_300, 50), "over H: cancel"
  # a lock's own fills, by maker, from its receipt: 75 lots from 76, 10 from #60, another market ignored
  def fill_log(market: int, taker: int, maker: int, lots: int) -> dict:
    data = "0x" + word(1) + word(lots * LOT) + word(66_229 * TICK) + word(0)
    return {"address": BOOK, "topics": [topic(FILL), "0x" + word(market), "0x" + word(taker), "0x" + word(maker)], "data": data}
  receipt = {"logs": [fill_log(2, 77, 76, 75), fill_log(2, 77, 60, 10), fill_log(1, 77, 60, 5)]}
  assert lock_fills(receipt) == {76: 75, 60: 10}, lock_fills(receipt)
  print("self-test ok")
  return 0


def main() -> int:
  if "--self-test" in sys.argv:
    return self_test()
  p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  p.add_argument("--account", type=int, required=True, help="the hedger's SubAccount")
  p.add_argument("--order", type=int, required=True, help="its resting order's id")
  p.add_argument("--price", type=int, required=True, help="its price, 18 dp")
  p.add_argument("--lots", type=int, default=150, help="the order's size when posted")
  p.add_argument("--from-block", type=int, required=True, help="the block the order was posted in")
  p.add_argument("--lock-tx", help="the Earn lock's transaction: its own Fill events are checked")
  p.add_argument("--cancel-gap", type=int, default=50, help="say CANCEL when #60's mid is this close under the price")
  p.add_argument("--min-half-spread", type=int, default=303)
  p.add_argument("--abort-gap", type=int, default=50)
  p.add_argument("--warn-gap", type=int, default=150)
  p.add_argument("--interval", type=int, default=15)
  p.add_argument("--once", action="store_true")
  p.add_argument("--rpc-url", default=os.environ.get("BASE_RPC_URL", "https://base-rpc.publicnode.com"))
  args = p.parse_args()
  rpc = Rpc(args.rpc_url)
  while True:
    code = check(args, rpc)
    if args.once or code:
      return code
    time.sleep(args.interval)


if __name__ == "__main__":
  raise SystemExit(main())
