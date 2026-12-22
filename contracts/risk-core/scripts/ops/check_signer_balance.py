#!/usr/bin/env python3
"""Gas-balance monitor for every hot wallet that posts on a timer (feed signer, forward and report relayers).

The feed publisher signs each cNGN/stable acceptData tx from a hot EOA. If that
wallet runs out of gas the feed stops publishing and getSpot() goes stale, which
FREEZES all trading. This has now happened three times: 2026-07-21, 2026-09-01
(dead for 6.8 days, found by accident while debugging something else) and
2026-09-09. The staleness alert only fires AFTER the feed has already died; this
checks the balance and warns while there's still days of runway, so it's a
proactive top-up reminder.

It watched one address until 2026-11-16, when the EURC v3 keeper's relayer emptied unwatched and the live
EURC-30NOV26 index went stale (its burn is 20x the feed signer's: 0.002 ETH lasted ~17 hours). Every wallet in
WALLETS is checked against its own measured burn; a new keeper's relayer goes in that list the day it is funded.

Env (or ~/.numo-feeds.env):
  RPC_URL             Base mainnet RPC
  ALERT_WEBHOOK_URL   Slack/Discord-compatible webhook (optional; logs only if unset)
  WATCH_WALLETS       optional override of WALLETS: "name=0xaddr@burn_eth_per_day,..."
  WARN_RUNWAY_DAYS    alert when any wallet's runway drops below this many days (default 7)

  python3 scripts/ops/check_signer_balance.py --self-test

Run every few hours via systemd timer (see numo-signer-balance-alert.timer).
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

# (name, address, ETH burned per day). Measured, not estimated: balance and nonce at Base blocks 57,817,850 and
# 58,249,850 (2026-11-15 14:45 to 2026-11-16 14:45 UTC); the v3 relayer over 05:41-09:01 UTC on 2026-11-16, while it
# still posted. Each is rounded UP: the burn is the runway's denominator, so an understated one silently shortens
# every warning (the feed signer's first 0.0004 was 3x optimistic and the wallet emptied twice). Re-measure when a
# cadence changes.
WALLETS: list[tuple[str, str, float]] = [
  ("feed signer", "0xC9F1FfdEd29f7051538ad3a72729C3d07F920FDc", 0.0012),  # 0.00063/day measured; 2026-09-09's 0.0012 kept
  # vol relayer 0xE5b8…ae6de (v1 forward's key): off since 2026-11-19, numo-vol-feeds disabled with options retired;
  # 0.0019 ETH swept to the executor.
  # forward relayer v2 EURC 0xEEa4…5321: off since 2026-11-17, its keeper stopped (the v2 series retired, OI 0).
  ("forward relayer v2 cNGN", "0x3ACeFDe146161D1b9ca2fdB8a3B38122818d763f", 0.00005),  # 0.000020/day, 46 tx
  # EURC-30NOV26's keeper relayer 0x0AbA…12e5: off since 2026-12-01 12:36 UTC (series settled, keeper disabled), swept
  # to the cNGN book maker the same day.
  # EURC-31DEC26's keeper (live 2026-11-19), the same work as 30NOV26's: 0.0029/day re-measured 2026-11-19 over 24 h
  # (2,757 tx), so the same rate. Both post the shared adapter's reports until 30NOV26's keeper stops.
  # Since 2026-12-01 12:36 it is the only poster of the shared adapter's reports (STREAMS_REFRESH_S 30): 0.0035/day,
  # as measured on 30NOV26's relayer doing the same work (0.00257 -> 0.00133 ETH, 04:10-12:35 UTC that day).
  ("EURC-31DEC26 keeper relayer", "0x35eeBd8E94F9c4a6b13EBa9fD676f7d0fDa8bDD5", 0.0035),
  # The MM wallet, as owner of both OnchainBook makers. v1 (#56, pegged): up to ~100 updateSplines a day, 0.000042.
  # v2 (#58, self-priced, from 2026-11-17), at the 50-tick reprice and the full ladder: nonce and balance at Base blocks
  # 58,761,126 and 58,825,377 (19:10 to 22:44 UTC), 551 sends (~3,700 a day, nearly all ~25 s refreshes), 0.000243 ETH,
  # L1 fee included: 0.00163/day. Rounded up to 0.002: warns under 0.014 ETH, pages under 0.004. mm-bot signs off chain.
  ("OnchainBook makers (MM wallet)", "0x3448ac0A3283951A2AFD5B3A582329ECA43CB47B", 0.002),
  # The cNGN book maker's own wallet (2026-11-18), at 60 s / 50 s. Measured 2026-12-01: 0.01 ETH funded 2026-11-18 to
  # 0.000211 on 2026-12-01 12:35 UTC, ~0.00073/day; 0.001 kept, rounded up.
  ("cNGN OnchainBook maker", "0x7b96cFc1C909318Ed55F50ABD7D2EFC52f1eBE4d", 0.001),
  # cNGN v3 keepers' relayers (funded 2026-12-21 from jason: 0.006 and 0.003 ETH). Same work as v2 cNGN's relayer
  # (marks, then a fixing and close-out), so its 0.00005 until measured; December's adds a day of 30 s samples at
  # its fixing, then stops once the series settles. Re-measure after a day live.
  ("cNGN-31MAR27 v3 keeper relayer", "0x0ec9E81ddD578dd8F7b9eEFaea854B6b5be35dBF", 0.00005),
  ("cNGN-31DEC26 v3 keeper relayer", "0x54598B04aE83Cd65c99C74470dfe4C2a1D55876E", 0.00005),
  # cNGN-31MAR27 v3 book maker (funded 2026-12-22: 0.1 ETH, 1,350 USDC). #60's measured rate until its own is measured.
  ("cNGN-31MAR27 v3 book maker", "0xB3EDFaa2E841D120E268433EcBcA0FfA94D4fb3c", 0.001),
  # The vault no longer marks (6 tx/day, 0.0000014 ETH/day), but a dry vault cannot approve a batch at all.
  ("vault", "0x1dcA42ab54Bd3862853A821F84B29BF65245F435", 0.00001),
]

# A week, so an alert that lands on a Friday evening is still actionable on Monday.
# At the measured burn this warns at ~0.0084 ETH.
DEFAULT_WARN_DAYS = 7.0
# Under this a wallet PAGES (exit 3): with the perp pager removed (2026-11-17) this is the only high-priority alert on a
# keeper's gas, and under self-priced quoting (spec C3) a dry keeper stops the venue. Two days leaves a night and a day.
DEFAULT_PAGE_DAYS = 2.0


def load_env_file(path: Path) -> None:
  if not path.exists():
    return
  for raw in path.read_text().splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
      continue
    key, value = line.split("=", 1)
    os.environ.setdefault(key.strip().removeprefix("export ").strip(), value.strip())


RPC_429_RETRIES = 3


def rpc(url: str, method: str, params: list, _open=urllib.request.urlopen, _sleep=time.sleep) -> str:
  """One JSON-RPC call. A 429 is retried with backoff: hourly runs on the public RPC were refused often enough to page
  (2026-11-17 03:23, the vault's read). Anything else raises at once."""
  body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
  req = urllib.request.Request(
    url, data=body, headers={"Content-Type": "application/json", "User-Agent": "numo-balance-monitor/1"}
  )
  for attempt in range(RPC_429_RETRIES + 1):
    try:
      with _open(req, timeout=15) as resp:
        out = json.loads(resp.read())
      break
    except urllib.error.HTTPError as exc:
      if exc.code != 429 or attempt == RPC_429_RETRIES:
        raise
      _sleep(2 ** attempt)
  if "error" in out:
    raise RuntimeError(out["error"])
  return out["result"]


def resolve_rpc() -> str:
  """RPC_SSM names a keyed endpoint in SSM (read with the box's role, never printed); else RPC_URL."""
  name = os.environ.get("RPC_SSM", "").strip()
  if name:
    try:
      return subprocess.run(
        ["aws", "ssm", "get-parameter", "--name", name, "--with-decryption", "--query", "Parameter.Value", "--output",
         "text", "--region", os.environ.get("AWS_REGION", "us-east-1")],
        capture_output=True, text=True, timeout=20, check=True).stdout.strip()
    except Exception as exc:  # noqa: BLE001
      print(f"RPC_SSM {name} unreadable ({type(exc).__name__}); using RPC_URL")
  return os.environ.get("RPC_URL", "https://mainnet.base.org")


def alert(webhook: str | None, msg: str) -> None:
  print(msg, file=sys.stderr)
  if not webhook:
    return
  body = json.dumps({"text": msg, "content": msg}).encode()
  req = urllib.request.Request(webhook, data=body, headers={"Content-Type": "application/json"})
  try:
    urllib.request.urlopen(req, timeout=15).read()
  except Exception as exc:
    print(f"webhook delivery failed: {exc}", file=sys.stderr)


def parse_wallets(spec: str) -> list[tuple[str, str, float]]:
  """WATCH_WALLETS: "name=0xaddr@burn,..." -> [(name, address, burn)]. A malformed entry raises: never a silent drop."""
  out = []
  for item in filter(None, (x.strip() for x in spec.split(","))):
    name, rest = item.split("=", 1)
    address, burn = rest.split("@", 1)
    if not (address.startswith("0x") and len(address) == 42) or float(burn) <= 0:
      raise ValueError(f"WATCH_WALLETS entry {item!r}: need name=0x<40 hex>@<burn > 0>")
    out.append((name.strip(), address, float(burn)))
  if not out:
    raise ValueError("WATCH_WALLETS is set but names no wallet")
  return out


def verdict(name: str, address: str, balance_eth: float, burn: float, warn_days: float) -> str | None:
  """The alert line for a wallet under its runway threshold, or None."""
  runway = balance_eth / burn
  if runway >= warn_days:
    return None
  return f"{name} {address}: {balance_eth:.6f} ETH, ~{runway:.1f} days at {burn} ETH/day"


def main() -> int:
  load_env_file(Path.home() / ".numo-feeds.env")
  url = resolve_rpc()
  webhook = os.environ.get("ALERT_WEBHOOK_URL")
  wallets = parse_wallets(os.environ["WATCH_WALLETS"]) if os.environ.get("WATCH_WALLETS") else WALLETS
  warn_days = float(os.environ.get("WARN_RUNWAY_DAYS", DEFAULT_WARN_DAYS))
  page_days = float(os.environ.get("PAGE_RUNWAY_DAYS", DEFAULT_PAGE_DAYS))

  low, critical, failed = [], [], []
  for name, address, burn in wallets:
    try:
      balance_eth = int(rpc(url, "eth_getBalance", [address, "latest"]), 16) / 1e18
    except Exception as exc:  # noqa: BLE001 -- one unreadable wallet is reported, the rest still checked
      failed.append(f"{name} {address}: {exc}")
      continue
    line = verdict(name, address, balance_eth, burn, warn_days)
    page = verdict(name, address, balance_eth, burn, page_days)
    if page:
      critical.append(page)
    if line:
      low.append(line)
    else:
      print(f"ok: {name} {address} {balance_eth:.6f} ETH (~{balance_eth / burn:.1f} days)")

  if low:
    alert(webhook, "NUMO HOT WALLET LOW GAS\n" + "\n".join(low)
          + f"\nBelow the {warn_days:.0f}-day threshold: top up, or the feed or keeper stops and its market freezes.")
  if critical:
    alert(webhook, "NUMO HOT WALLET OUT OF GAS SOON\n" + "\n".join(critical)
          + f"\nUnder {page_days:g} days: paging. A dry keeper stops the index, the marks, the fixing and self-priced quoting.")
  if failed:
    alert(webhook, "NUMO HOT WALLET BALANCE CHECK FAILED\n" + "\n".join(failed))
    return 2
  return exit_code(bool(low), bool(critical))


def exit_code(low: bool, critical: bool) -> int:
  """3 pages (the check goes down at HIGH priority), 1 is the LOW-priority finding, 0 healthy."""
  if critical:
    return 3
  return 1 if low else 0


def self_test() -> int:
  assert all(addr.startswith("0x") and len(addr) == 42 and burn > 0 for _, addr, burn in WALLETS)
  assert len({addr.lower() for _, addr, _ in WALLETS}) == len(WALLETS), "a wallet listed twice"
  # each live keeper's relayer is watched (the EURC reports' poster and the cNGN forward), and no retired one
  watched = [a for _, a, _ in WALLETS]
  assert "0x35eeBd8E94F9c4a6b13EBa9fD676f7d0fDa8bDD5" in watched, "the EURC-31DEC26 relayer (reports) is watched"
  assert "0x3ACeFDe146161D1b9ca2fdB8a3B38122818d763f" in watched, "the cNGN-31DEC26 relayer is watched"
  assert "0x0ec9E81ddD578dd8F7b9eEFaea854B6b5be35dBF" in watched, "the cNGN-31MAR27 v3 relayer is watched"
  assert "0x54598B04aE83Cd65c99C74470dfe4C2a1D55876E" in watched, "the cNGN-31DEC26 v3 relayer is watched"
  assert "0xB3EDFaa2E841D120E268433EcBcA0FfA94D4fb3c" in watched, "the cNGN-31MAR27 v3 maker is watched"
  assert "0x0AbAac33E5ab7E62dED100Be465032A3636b12e5" not in watched, "EURC-30NOV26's relayer is retired"
  # 2026-11-16: the v3 relayer at 0.002 ETH had under a day; the threshold must have fired at funding
  assert verdict("v3", "0x" + "0" * 40, 0.002, 0.0035, 7.0) is not None
  assert verdict("x", "0x" + "0" * 40, 0.0084, 0.0012, 7.0) is None, "exactly 7 days is not low"
  assert verdict("x", "0x" + "0" * 40, 0.0083, 0.0012, 7.0) is not None
  # paging: under 2 days pages (3), under 7 is the low finding (1), a failed read is 2 regardless
  import io
  def opener(script):
    def _open(req, timeout):
      code = script.pop(0)
      if code != 200:
        raise urllib.error.HTTPError(req.full_url, code, "x", {}, io.BytesIO(b""))
      return io.BytesIO(b'{"jsonrpc":"2.0","id":1,"result":"0x2a"}')
    return _open
  assert rpc("http://x", "m", [], _open=opener([429, 429, 200]), _sleep=lambda s: None) == "0x2a", "429s are retried"
  try:
    rpc("http://x", "m", [], _open=opener([503, 200]), _sleep=lambda s: None)
    raise AssertionError("a 503 is not retried")
  except urllib.error.HTTPError:
    pass
  assert exit_code(low=False, critical=False) == 0
  assert exit_code(low=True, critical=False) == 1
  assert exit_code(low=True, critical=True) == 3
  assert verdict("v3", "0x" + "0" * 40, 0.0069, 0.0035, DEFAULT_PAGE_DAYS) is not None, "1.97 days pages"
  assert verdict("v3", "0x" + "0" * 40, 0.0071, 0.0035, DEFAULT_PAGE_DAYS) is None, "2.03 days does not"
  assert parse_wallets("a=0x" + "1" * 40 + "@0.001, b=0x" + "2" * 40 + "@0.5") == [
    ("a", "0x" + "1" * 40, 0.001), ("b", "0x" + "2" * 40, 0.5)]
  for bad in ("a=0x12@0.1", "a=0x" + "1" * 40 + "@0", "a=0x" + "1" * 40, ",", "noequals"):
    try:
      parse_wallets(bad)
    except ValueError:
      continue
    raise AssertionError(f"WATCH_WALLETS {bad!r} accepted")
  print(f"self-test ok: {len(WALLETS)} wallets, each with a measured burn; a malformed override is refused")
  return 0


# Exit codes, read by run-with-heartbeat.sh (HEARTBEAT_FINDING_EXIT=1): 0 healthy, 1 a finding
# (posted to Slack; paged at LOW priority), 3 a wallet under PAGE_RUNWAY_DAYS (paged at HIGH priority),
# 2 the check could not run (paged at HIGH priority, like a missed run -- a monitor that cannot see is
# not a quiet one).
if __name__ == "__main__":
  try:
    sys.exit(self_test() if "--self-test" in sys.argv[1:] else main())
  except Exception as exc:  # noqa: BLE001
    print(f"signer balance check FAILED to run: {exc}", file=sys.stderr)
    sys.exit(2)
