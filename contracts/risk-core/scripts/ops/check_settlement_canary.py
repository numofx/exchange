#!/usr/bin/env python3
"""Settlement canary: can the venue still price and settle?

The 2026-09-01 feed outage was silent for 6.8 days. Every service was healthy, the API
answered, orders matched -- and every on-chain settlement reverted BLF_DataTooOld. It was
found by accident. Nothing was watching the one thing that had actually broken.

Four checks, deliberately overlapping:

  1. getMargin(accountId, true) on the StandardManager, for each configured subaccount.
     This walks the same path a settlement does -- _getMarketMargin reads the spot feed for
     every market the account holds a position in -- so a revert means the book cannot
     settle, whatever the cause: a stale feed, a bad repoint, a misconfigured market.

  2. getSpot() on every market's spot feed and on the global stableFeed. Account-independent,
     so it still catches a stale feed for a market nobody currently holds. Check 1 alone
     would report healthy in that case, which is exactly the blind spot that let the last
     outage run for a week.

  3. COLLATERAL BACKING of the cash ledger: every unit of cash must be backed by a real USDC
     sitting in the CashAsset, every borrower of cash above maintenance margin (borrowing against
     cNGN collateral is how cross-margin works), and nothing printed by a manager.
     Checks 1 and 2 answer "can the venue price a trade"; this answers "is what it would
     settle actually there".

  4. WRAPPER BACKING: a WrappedERC20Asset mints on deposit and burns on withdraw, so its real
     token balance must equal the position it has credited. Any divergence means tokens
     entered or left without going through deposit()/withdraw().

An empty subaccount has no market holding, so the manager reads no feed and check 1 passes
while proving nothing. Point CANARY_ACCOUNTS at accounts that actually hold positions; the
script says so loudly when a checked account turns out to have zero markets.

Env (or ~/.numo-feeds.env):
  RPC_URL            Base mainnet RPC
  ALERT_WEBHOOK_URL  Slack/Discord-compatible webhook (optional; logs only if unset)
  SRM_ADDRESS        StandardManager (default: the live Base deployment)
  OTHER_MANAGERS     comma-separated managers besides the SRM that hold accounts and wrapper positions
                     (default: the MarginEngine, live since 2026-10-13). Wrapper backing sums totalPosition
                     across the SRM and these, and each account is probed through its own manager.
  CANARY_ACCOUNTS    comma-separated subaccount ids (default: 32,34)
  EXPECTED_NET_SETTLED_CASH  the settled cash no perp position explains (0 for the perp cash
                     ledger). netSettledCash plus every account's unsettled perp PnL and funding
                     must equal it; unset = not checked. See check_settled_cash.
  WRAPPER_DELTA_EXCEPTIONS
                     comma-separated <wrapperAddress>:<expectedDelta18dp> pairs. A wrapper listed
                     here is healthy at exactly that delta and alerts if it MOVES, in either
                     direction. Unlisted wrappers must be exactly 1:1. See the exceptions block
                     below for why one exists and why it is pinned rather than tolerated.
  FEE_SUBACCOUNT, FEE_VAULT, FEE_MODULE, FEE_QUOTE_ASSET
                     the fee account, its expected owner, the trade module that must hold a
                     positive allowance on it (wrapped quote assets only -- a CashAsset credit
                     needs none), and the quote asset. All four required together, or the check
                     is skipped.
  CANARY_MIN_ACCOUNT_USD
                     each account's floor, by the manager's mark-to-market (default 10)

--test prefixes any alert with "[TEST] ", for a drill sent to the shared channel on purpose.

Run every few minutes via systemd timer (see numo-settlement-canary.timer), wrapped in
run-with-heartbeat.sh so a run that does not happen pages too.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

# The perp SRM: its markets, feeds and cash ledger are still what checks 2 and 3 read. The makers' accounts left
# it at the MarginEngine cutover (2026-10-13/14): 26 and 24 are empty now and would pass getMargin while proving
# nothing, as 15 did after the 2026-10-04 cutover. The live ones are under the MarginEngine: 32 (the futures
# maker) and 34 (the spot maker), probed through it.
DEFAULT_SRM = "0xDE0423D0a1E15536265C9513d2e0c10DAb5835D4"
DEFAULT_OTHER_MANAGERS = "0xA19E296021c9DF25b90D96C2A0793CC3D0800758"  # MarginEngine
DEFAULT_ACCOUNTS = "32,34"

# Verified with `cast sig`. A wrong selector here would eth_call into empty space and the
# node would answer 0x, which this script treats as a failure rather than a pass -- but the
# alert would name the wrong cause, so they are pinned and self-tested.
SEL_GET_MARGIN = "0x623bb445"      # getMargin(uint256,bool)
SEL_GET_MARKET_FEEDS = "0xa95371a4"  # getMarketFeeds(uint256)
SEL_LAST_MARKET_ID = "0x565eb87c"    # lastMarketId()
SEL_STABLE_FEED = "0xf4d0508a"       # stableFeed()
SEL_GET_SPOT = "0x2b37269c"          # getSpot()
SEL_CASH_ASSET = "0x5cd93cf3"        # cashAsset()
SEL_BALANCE_OF = "0x70a08231"        # balanceOf(address)
SEL_TOTAL_SUPPLY = "0x18160ddd"      # totalSupply()
SEL_TOTAL_BORROW = "0x8285ef40"      # totalBorrow()
SEL_NET_SETTLED = "0x73a46ad0"       # netSettledCash()
SEL_TOTAL_POSITION = "0xa9578774"    # totalPosition(address)
SEL_WRAPPED_ASSET = "0xd9a1836a"     # wrappedAsset()
SEL_DECIMALS = "0x313ce567"          # decimals()
SEL_SM_FEES = "0xcb5f01da"           # accruedSmFees()
SEL_OWNER_OF = "0x6352211e"          # ownerOf(uint256)
SEL_POS_ALLOWANCE = "0x4997e514"     # positiveAssetAllowance(uint256,address,address,address)
SEL_GET_BALANCE = "0x0806e640"       # getBalance(uint256,address,uint256)
SEL_SUB_ACCOUNTS = "0x779e5012"      # subAccounts()
SEL_MANAGER = "0x52981457"           # manager(uint256)
SEL_MARGIN_AND_MTM = "0x6691bc04"    # getMarginAndMarkToMarket(uint256,bool,uint256)
SEL_LAST_ACCOUNT_ID = "0x708c3593"   # lastAccountId()
SEL_BALANCE_WITH_INTEREST = "0x77df2e81"  # calculateBalanceWithInterest(uint256)
SEL_UNSETTLED_CASH = "0x7a4c2c3a"    # getUnsettledAndUnrealizedCash(uint256)
ASSET_TYPE_PERPETUAL = 2             # IStandardManager.AssetType.Perpetual
# netSettledCash and the perps' unsettled PnL are summed at one pinned block and agree to the wei
# (verified at blocks 52418900, 52419874 and 52420278); this only absorbs per-account rounding.
SETTLED_CASH_TOLERANCE = 10**12

# Borrowing cash is how cross-margin works: an account that posts cNGN can run its USDC cash
# below zero (account 27, 2026-10-10, -0.007365 after its first perp trade's fee). What must
# never happen is a borrower the manager would not cover. Enumerating every account is
# complete by construction; past this many, enumerate from balance events instead.
MAX_ENUMERATED_ACCOUNTS = 2000
# Interest accrues into totalBorrow lazily (on the next adjustment) and into an account's
# balance on read, so the two drift slightly. The sum check is for a borrower the scan missed,
# so it tolerates interest timing and nothing material: 1% of totalBorrow, or one cent.
BORROW_SUM_TOLERANCE_BPS = 100
BORROW_SUM_TOLERANCE_ABS = 10**16

# AssetWhitelisted(address,uint256,uint8) -- used to discover which assets to check, so a new
# market is covered without editing this file.
TOPIC_ASSET_WHITELISTED = "0x65e6c2e07fd179979855ae720448f582bc92322fc62ed1cd98a0cc9d4c33b94b"

# Revert selectors worth naming in an alert. Anything else is reported as raw returndata.
KNOWN_ERRORS = {
  "0x1141796d": "BLF_DataTooOld()",
  "0x1607767a": "BLF_InvalidSignature()",
}


def load_env_file(path: Path) -> None:
  if not path.exists():
    return
  for raw in path.read_text().splitlines():
    line = raw.strip()
    if not line or line.startswith("#") or "=" not in line:
      continue
    key, value = line.split("=", 1)
    os.environ.setdefault(key.strip().removeprefix("export ").strip(), value.strip())


# A rate limit is not an answer: the public RPC refuses with HTTP 429 often enough (8 of 67 runs on 2026-11-16) that a
# run failing on the first one made this check flap red and green and say nothing. Retried with backoff; anything else
# (a revert, a 5xx, a timeout) fails the run at once, as before.
RPC_429_RETRIES = 3


def rpc(url: str, method: str, params: list, _open=urllib.request.urlopen, _sleep=time.sleep):
  body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
  req = urllib.request.Request(
    url, data=body, headers={"Content-Type": "application/json", "User-Agent": "numo-settlement-canary/1"}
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


_logs_url: str | None = None


def logs_url(url: str) -> str:
  """Where the full-range eth_getLogs scans go. mainnet.base.org rate-limits a scan from block 0 (HTTP 429, or "request
  limit reached"), and both the wrapper and the settled-cash checks start with one, so they failed to run on most passes
  (2026-11-17). LOGS_RPC_URL, else the keyed endpoint named by LOGS_RPC_SSM (an SSM parameter, read once with the box's
  role, never printed), else `url` as before."""
  global _logs_url
  if _logs_url is None:
    _logs_url = os.environ.get("LOGS_RPC_URL", "").strip()
    name = os.environ.get("LOGS_RPC_SSM", "").strip()
    if not _logs_url and name:
      try:
        _logs_url = subprocess.run(
          ["aws", "ssm", "get-parameter", "--name", name, "--with-decryption", "--query", "Parameter.Value",
           "--output", "text", "--region", os.environ.get("AWS_REGION", "us-east-1")],
          capture_output=True, text=True, timeout=20, check=True,
        ).stdout.strip()
      except Exception as exc:  # noqa: BLE001
        print(f"LOGS_RPC_SSM {name} unreadable ({type(exc).__name__}); log scans use RPC_URL")
        _logs_url = ""
  return _logs_url or url


# The keyed endpoint was Alchemy until its monthly cap ran out on 2026-11-18 04:16 UTC; it is now publicnode, which
# refuses eth_getLogs over 50,000 blocks and is not an archive node, while mainnet.base.org rate-limits a scan from
# block 0. So the whitelist scans start at the SRM's deploy block, walk it in chunks, and cache what they have scanned:
# the first run reads ~145 chunks, later runs only the blocks since. The last LOGS_REORG_MARGIN blocks are re-read
# every run and never cached. Since 2026-12-01 the keyed endpoint is SolidRPC, which refuses eth_getLogs over 30,000
# blocks, so the chunk fits that.
LOGS_CHUNK = 29_999
LOGS_REORG_MARGIN = 64
DEFAULT_LOGS_FROM_BLOCK = 51_998_433  # the live SRM 0xDE04…35D4's deploy block (eth_getCode bisection, 2026-11-18)


def scan_logs(url: str, address: str, topics: list, from_block: int | None = None,
              cache_dir: Path | None = None) -> list:
  if from_block is None:
    from_block = int(os.environ.get("LOGS_FROM_BLOCK", DEFAULT_LOGS_FROM_BLOCK))
  if cache_dir is None:
    cache_dir = Path(os.environ.get("LOGS_CACHE_DIR", str(Path.home() / ".cache" / "numo-canary")))
  path = cache_dir / f"{address.lower()}-{'-'.join(t[2:10] for t in topics)}-{from_block}.json"
  where = logs_url(url)
  try:
    cached = json.loads(path.read_text())
    scanned_to, logs = int(cached["to"]), list(cached["logs"])
  except (OSError, ValueError, KeyError, TypeError):
    scanned_to, logs = from_block - 1, []

  def get(start: int, end: int) -> list:
    return rpc(where, "eth_getLogs", [{"fromBlock": hex(start), "toBlock": hex(end), "address": address, "topics": topics}])

  def save(to: int) -> None:
    try:
      cache_dir.mkdir(parents=True, exist_ok=True)
      tmp = path.with_suffix(".tmp")
      tmp.write_text(json.dumps({"to": to, "logs": logs}))
      tmp.replace(path)
    except OSError as exc:
      print(f"log cache {path} not written ({type(exc).__name__}); the next run rescans")

  head = int(rpc(where, "eth_blockNumber", []), 16)
  safe = head - LOGS_REORG_MARGIN
  start, before = scanned_to + 1, scanned_to
  try:
    while start <= safe:
      end = min(start + LOGS_CHUNK - 1, safe)
      logs += get(start, end)
      scanned_to, start = end, end + 1
  finally:
    if scanned_to > before:
      save(scanned_to)  # progress survives a failed chunk, so a first run cut short resumes where it stopped
  tail_from = max(scanned_to + 1, from_block)
  return logs + (get(tail_from, head) if tail_from <= head else [])


def call(url: str, to: str, data: str, block: str = "latest") -> str:
  return rpc(url, "eth_call", [{"to": to, "data": data}, block])


def describe_revert(exc: Exception) -> str:
  """Pull a named custom error out of an eth_call failure where the node returns one."""
  text = str(exc)
  for selector, name in KNOWN_ERRORS.items():
    if selector in text:
      return f"{name} [{selector}]"
  return text[:200]


def uint(url: str, to: str, data: str) -> int:
  return int(call(url, to, data), 16)


def as_int256(word: str) -> int:
  v = int(word, 16)
  return v - (1 << 256) if v >= (1 << 255) else v


def addr_arg(addr: str) -> str:
  return "0" * 24 + addr[2:].lower()


def to18(amount: int, decimals: int) -> int:
  """A token balance in its native decimals, restated at the 18dp the ledgers use.

  Both tokens here are 6dp while every ledger figure is 18dp, so comparing the raw numbers
  would make a fully-backed wrapper look 1e12 short. The scaling is the check.
  """
  if decimals > 18:
    raise RuntimeError(f"token has {decimals} decimals; refusing to round down to 18")
  return amount * (10 ** (18 - decimals))


def check_cash_backing(url: str, srm: str, failures: list, checked: list) -> None:
  """Every unit of cash backed by a real USDC, every borrower covered, nothing manager-printed.

  netSettledCash is the manager-credited component of totalSupply (CashAsset's own
  convention), so a non-zero value means cash exists that no deposit put there.
  """
  cash = "0x" + call(url, srm, SEL_CASH_ASSET)[26:]
  token = "0x" + call(url, cash, SEL_WRAPPED_ASSET)[26:]
  decimals = uint(url, token, SEL_DECIMALS)

  held = to18(uint(url, token, SEL_BALANCE_OF + addr_arg(cash)), decimals)
  supply = uint(url, cash, SEL_TOTAL_SUPPLY)
  borrow = uint(url, cash, SEL_TOTAL_BORROW)
  settled = as_int256(call(url, cash, SEL_NET_SETTLED))
  sm_fees = uint(url, cash, SEL_SM_FEES)

  # Backing as CashAsset itself defines it: _getTotalCash subtracts netSettledCash, because
  # manager-settled cash is recorded there so the contract does not treat it as requiring
  # backing. Comparing against raw totalSupply would be permanently red on any venue that has
  # settled asymmetrically -- red for a reason nobody can act on.
  total_cash = supply + sm_fees - borrow - settled
  ok = True
  if held < total_cash:
    ok = False
    failures.append(
      f"cash {cash} UNDER-BACKED: holds {held / 1e18:.6f} USDC against {total_cash / 1e18:.6f} "
      f"of backed cash (short {(total_cash - held) / 1e18:.6f})"
    )
  if borrow != 0 and not check_borrowers(url, srm, cash, borrow, failures, checked):
    ok = False

  # Pinned, not required-zero. donateBalance burns against total_cash, which already excludes
  # netSettledCash, so a max donate burns exactly 0 -- verified on a Base fork. Requiring zero
  # would page forever about a value no available call can change. What matters is movement.
  expected = os.environ.get("EXPECTED_NET_SETTLED_CASH")
  if expected is not None and expected.strip() != "":
    if not check_settled_cash(url, srm, cash, int(expected), failures, checked):
      ok = False
  if ok:
    checked.append(
      f"cash {cash} backed ({held / 1e18:.6f} USDC against {total_cash / 1e18:.6f} required; "
      f"netSettledCash {settled / 1e18:.6f})"
    )


def bool_arg(value: bool) -> str:
  return f"{int(value):064x}"


def uint_arg(value: int) -> str:
  return f"{value:064x}"


def perps_under(url: str, srm: str) -> list:
  """Every perp whitelisted under the manager, from its AssetWhitelisted logs (data: asset, marketId, assetType)."""
  logs = scan_logs(url, srm, [TOPIC_ASSET_WHITELISTED])
  perps = []
  for entry in logs:
    data = entry["data"][2:]
    asset, asset_type = "0x" + data[24:64], int(data[128:192], 16)
    if asset_type == ASSET_TYPE_PERPETUAL and asset not in perps:
      perps.append(asset)
  return perps


def check_settled_cash(url: str, srm: str, cash: str, baseline: int, failures: list, checked: list) -> bool:
  """Settled cash must be accounted for by perp positions: perp PnL is zero-sum.

  Every perp trade realizes the account's PnL and funding against the mark and pays it into
  cash through the manager, which records it in netSettledCash (BaseManager._applyCashDelta).
  Positions sum to zero across accounts, so what has been paid out equals minus what every
  account has yet to be paid (getUnsettledAndUnrealizedCash: stored and unrealized PnL plus
  funding). netSettledCash + that sum must equal the baseline, the settled cash no perp
  explains. A manager printing or burning cash breaks it; trading does not -- which the old
  pin did not know, and went red on the first perp trade that realized PnL (2026-10-10).
  All reads are pinned to one block: the mark moves between blocks, and the sum is exact only
  within one.
  """
  block = rpc(url, "eth_blockNumber", [])
  at = lambda to, data: call(url, to, data, block)
  settled = as_int256(at(cash, SEL_NET_SETTLED))
  sub_accounts = "0x" + at(srm, SEL_SUB_ACCOUNTS)[26:]
  last = int(at(sub_accounts, SEL_LAST_ACCOUNT_ID), 16)
  if last > MAX_ENUMERATED_ACCOUNTS:
    failures.append(f"cash {cash} netSettledCash unverified: {last} accounts, more than the {MAX_ENUMERATED_ACCOUNTS} this check enumerates")
    return False
  perps = perps_under(url, srm)
  unsettled = 0
  for perp in perps:
    for account in range(1, last + 1):
      unsettled += as_int256(at(perp, SEL_UNSETTLED_CASH + uint_arg(account)))
  gap = settled + unsettled - baseline
  if abs(gap) > SETTLED_CASH_TOLERANCE:
    failures.append(
      f"cash {cash} SETTLED CASH UNACCOUNTED: netSettledCash {settled / 1e18:.6f} + unsettled perp PnL "
      f"{unsettled / 1e18:.6f} = {(settled + unsettled) / 1e18:.6f}, baseline {baseline / 1e18:.6f} "
      f"(gap {gap / 1e18:+.6f}) -- cash settled that no perp position accounts for: a manager printed or burned cash"
    )
    return False
  checked.append(
    f"cash {cash} settled cash accounted for: netSettledCash {settled / 1e18:.6f} = -unsettled PnL across "
    f"{len(perps)} perp(s) at block {int(block, 16)}"
  )
  return True


def check_borrowers(url: str, srm: str, cash: str, borrow: int, failures: list, checked: list) -> bool:
  """Borrowed cash is fine while every borrower passes maintenance margin.

  Every account from 1 to lastAccountId is read, so no borrower can be missed; the found
  borrow must also add up to totalBorrow (within interest timing), so a scan that somehow did
  miss one goes red rather than passing on the accounts it saw.
  """
  sub_accounts = "0x" + call(url, srm, SEL_SUB_ACCOUNTS)[26:]
  last = uint(url, sub_accounts, SEL_LAST_ACCOUNT_ID)
  if last > MAX_ENUMERATED_ACCOUNTS:
    failures.append(
      f"cash {cash} totalBorrow is {borrow / 1e18:.6f} across {last} accounts, more than the "
      f"{MAX_ENUMERATED_ACCOUNTS} this check enumerates -- borrowers are unverified"
    )
    return False
  ok = True
  found = 0
  borrowers = []
  for account in range(1, last + 1):
    stored = as_int256(call(url, sub_accounts, SEL_GET_BALANCE + uint_arg(account) + addr_arg(cash) + uint_arg(0)))
    if stored >= 0:
      continue
    owed = -as_int256(call(url, cash, SEL_BALANCE_WITH_INTEREST + uint_arg(account)))
    found += owed
    manager = "0x" + call(url, sub_accounts, SEL_MANAGER + uint_arg(account))[26:]
    maintenance = as_int256(call(url, manager, SEL_GET_MARGIN + uint_arg(account) + bool_arg(False)))
    borrowers.append(f"{account} owes {owed / 1e18:.6f} (maintenance margin {maintenance / 1e18:+.6f})")
    if maintenance < 0:
      ok = False
      failures.append(
        f"cash {cash}: subaccount {account} borrows {owed / 1e18:.6f} and is BELOW MAINTENANCE "
        f"margin by {-maintenance / 1e18:.6f} under {manager} -- borrowed cash not covered"
      )
  tolerance = max(borrow * BORROW_SUM_TOLERANCE_BPS // 10_000, BORROW_SUM_TOLERANCE_ABS)
  if abs(found - borrow) > tolerance:
    ok = False
    failures.append(
      f"cash {cash} totalBorrow is {borrow / 1e18:.6f} but the {last} accounts borrow "
      f"{found / 1e18:.6f} -- a borrower is unaccounted for"
    )
  if ok:
    checked.append(f"cash {cash} borrow {borrow / 1e18:.6f}, every borrower above maintenance: {'; '.join(borrowers)}")
  return ok


# ---------------------------------------------------------------------------------------------
# STANDING EXCEPTION - wrapped USDC, 2026-09-10
#
#   0x364058aFF6f36E01505fB2Cc870f8B6BD4835e84 permanently holds 5.000000 USDC more than it has
#   credited.
#
# Cause: tx 0xfcf33112414f44cc53c493e28da4ec57cde8d029ac3920144aceab23dbe5656b, block 51125714.
# A plain ERC20 transfer of 5 USDC straight to the wrapper during the wrapped-quote cutover,
# sent through MPCVault's "Send USDC" flow instead of a Custom transaction. Send builds
# transfer(to, amount) and has nowhere to put calldata, so the intended deposit(15, 5000000)
# never happened: the tokens arrived, no position was credited, and the ERC20 allowance was
# left unspent -- which is how we knew within minutes that it was a transfer and not a deposit.
#
# RECOVERY: none. WrappedERC20Asset exposes exactly two external functions. deposit() always
# transfers in and credits the same amount; withdraw() requires msg.sender to own an account and
# reverts WERC_CannotBeNegative if the debit would take that account below zero. There is no
# rescue, skim or sweep, no owner-only path, and the contract is not behind a proxy -- both
# EIP-1967 slots read zero -- so the code cannot change. Nobody can withdraw these tokens,
# including the vault. They are inert over-collateral: every legitimate holder can still
# withdraw exactly what they deposited, and this 5 simply sits behind them.
#
# WHY PINNED RATHER THAN TOLERATED: the invariant keeps its teeth. Any NEW divergence moves the
# delta off 5e18 and fires immediately, in either direction. Widening the check to "over-backed
# is fine" would have thrown away the property that caught this within minutes of it happening.
# ---------------------------------------------------------------------------------------------


def wrapper_exceptions() -> dict:
  """Parse WRAPPER_DELTA_EXCEPTIONS into {lowercased address: expected delta at 18dp}."""
  raw = os.environ.get("WRAPPER_DELTA_EXCEPTIONS", "").strip()
  out = {}
  for entry in (e.strip() for e in raw.split(",") if e.strip()):
    addr, _, delta = entry.partition(":")
    if not delta:
      raise SystemExit(f"WRAPPER_DELTA_EXCEPTIONS entry {entry!r} must be <address>:<delta>")
    out[addr.strip().lower()] = int(delta)
  return out


def check_wrapper_backing(url: str, srm: str, failures: list, checked: list, others: list | None = None) -> None:
  """A WrappedERC20Asset's real token balance must equal the position it has credited.

  Discovered from AssetWhitelisted logs rather than hardcoded, so a new market is covered
  without editing this file. totalPosition is per-manager and the manager set is not
  enumerable on chain, so this sums the managers we were given (the SRM and `others`): a
  manager outside them holding a position makes the check go RED rather than silently pass,
  which is the safe direction to fail in.
  """
  managers = [srm, *(others or [])]
  exceptions = wrapper_exceptions()
  logs = scan_logs(url, srm, [TOPIC_ASSET_WHITELISTED])
  seen = set()
  for entry in logs:
    asset = "0x" + entry["data"][2:][24:64]
    if asset in seen:
      continue
    seen.add(asset)
    try:
      token = "0x" + call(url, asset, SEL_WRAPPED_ASSET)[26:]
      decimals = uint(url, token, SEL_DECIMALS)
    except Exception:
      continue  # not a wrapper (cash is excluded this way too); nothing to compare

    held = to18(uint(url, token, SEL_BALANCE_OF + addr_arg(asset)), decimals)
    credited = sum(uint(url, asset, SEL_TOTAL_POSITION + addr_arg(m)) for m in managers)
    delta = held - credited
    expected = exceptions.get(asset.lower(), 0)

    if delta != expected:
      note = (
        " -- tokens moved without deposit()/withdraw()" if expected == 0
        else f" -- this wrapper is pinned at {expected / 1e18:+.6f}; the delta MOVED by "
             f"{(delta - expected) / 1e18:+.6f}"
      )
      failures.append(
        f"wrapper {asset} BACKING MISMATCH: holds {held / 1e18:.6f} of {token} but has "
        f"credited {credited / 1e18:.6f} across {len(managers)} manager(s) (delta {delta / 1e18:+.6f}){note}"
      )
    elif expected:
      checked.append(
        f"wrapper {asset} backed with a pinned {expected / 1e18:+.6f} exception "
        f"({held / 1e18:.6f} held / {credited / 1e18:.6f} credited)"
      )
    else:
      checked.append(f"wrapper {asset} backed 1:1 ({held / 1e18:.6f})")


def check_fee_recipient(url: str, failures: list, checked: list) -> None:
  """The fee path, which fails silently and only under load.

  Two ways it breaks after the cutover, neither visible from a balance:

    - The fee subaccount changes owner. setAssetAllowances keys the grant by
      ownerOf(accountId), so a transfer silently voids it and every fee-bearing fill starts
      reverting NotEnoughSubIdOrAssetAllowances.
    - The allowance is spent down or revoked. _spendAbsAllowance decrements on every fill and
      has no max-value exemption, so a grant that is not type(uint).max is a scheduled outage.

  Skipped unless all four env vars are set: before the cutover the fee subaccount does not
  exist yet, and a check that invents an account id would be worse than no check.
  """
  account = os.environ.get("FEE_SUBACCOUNT", "").strip()
  vault = os.environ.get("FEE_VAULT", "").strip()
  module = os.environ.get("FEE_MODULE", "").strip()
  quote = os.environ.get("FEE_QUOTE_ASSET", "").strip()
  if not (account and vault and module and quote):
    return

  srm = os.environ.get("SRM_ADDRESS", DEFAULT_SRM)
  sub_accounts = "0x" + call(url, srm, SEL_SUB_ACCOUNTS)[26:]
  account_word = f"{int(account):064x}"

  owner = "0x" + call(url, sub_accounts, SEL_OWNER_OF + account_word)[26:]
  if owner.lower() != vault.lower():
    failures.append(
      f"fee subaccount {account} OWNER CHANGED: {owner}, expected {vault} "
      "-- the allowance is keyed by owner, so the grant is now void and every fee-bearing fill reverts"
    )
    return

  # A CashAsset credit needs no allowance -- handleAdjustment asks for one only on a negative amount
  # (risk-core CashAsset.sol) -- so on a cash-quoted module a zero grant is correct and fees land
  # without one. Only a WrappedERC20Asset quote leg needs the grant checked.
  cash = "0x" + call(url, srm, SEL_CASH_ASSET)[26:]
  allowance = None if cash.lower() == quote.lower() else uint(
    url, sub_accounts, SEL_POS_ALLOWANCE + account_word + addr_arg(owner) + addr_arg(quote) + addr_arg(module)
  )
  if allowance == 0:
    failures.append(
      f"fee subaccount {account} has NO positive {quote} allowance for module {module} "
      "-- every fee-bearing fill reverts NotEnoughSubIdOrAssetAllowances"
    )
    return

  # A finite grant is a scheduled outage: allowances decrement on every spend with no max-value
  # exemption. Warn well before it bites rather than at the moment a fill fails.
  if allowance is not None and allowance < (1 << 255):
    failures.append(
      f"fee subaccount {account} allowance is finite ({allowance}) and decrements on every fill "
      "-- it will run out; re-grant type(uint).max"
    )
    return

  # Fee accrual, so a venue that has switched fees on can be seen earning them -- and one that
  # thinks it has can be seen not earning them. A silently-zero fee account is the symptom of a
  # schedule that never reached the matcher.
  balance = int(call(url, sub_accounts, SEL_GET_BALANCE + account_word + addr_arg(quote) + "0" * 64), 16)
  if balance >= (1 << 255):
    balance -= 1 << 256
  grant = "cash-quoted, no allowance needed" if allowance is None else "unbounded allowance"
  checked.append(f"fee subaccount {account} vault-owned, {grant}, accrued {balance / 1e18:.6f} of {quote}")


def account_managers(url: str, srm: str, accounts: list) -> dict:
  """Each account's manager on chain, None where the read failed. Both managers share one SubAccounts."""
  sub_accounts = "0x" + call(url, srm, SEL_SUB_ACCOUNTS)[26:]
  out = {}
  for account_id in accounts:
    try:
      out[account_id] = "0x" + call(url, sub_accounts, SEL_MANAGER + f"{account_id:064x}")[26:]
    except Exception:
      out[account_id] = None
  return out


def check_accounts(url: str, srm: str, accounts: list, problems: list, checked: list,
                   others: list | None = None, owners: dict | None = None) -> None:
  """The canary's own configuration, checked against the chain on every run.

  getMargin succeeds on an account that was never opened and on one that holds nothing: the
  manager reads no feed for either, so check 1 goes green while proving nothing. That is how this
  canary watched an emptied account 15 for five days after the 2026-10-04 cutover. So every
  configured account must exist, sit under the manager being checked, and be worth at least
  CANARY_MIN_ACCOUNT_USD (default 10) by the manager's own mark-to-market -- a floor, not zero,
  because the emptied 15 still held 0.0008 of cash and would have passed a non-zero test.
  """
  floor = float(os.environ.get("CANARY_MIN_ACCOUNT_USD", "10"))
  managers = [srm, *(others or [])]
  owners = owners if owners is not None else account_managers(url, srm, accounts)
  for account_id in accounts:
    word = f"{account_id:064x}"
    manager = owners.get(account_id)
    if manager is None:
      problems.append(f"subaccount {account_id}'s manager could not be read")
      continue
    if int(manager, 16) == 0:
      problems.append(f"subaccount {account_id} does not exist -- getMargin on it passes while proving nothing")
      continue
    watched = next((m for m in managers if m.lower() == manager.lower()), None)
    if watched is None:
      problems.append(f"subaccount {account_id} is under manager {manager}, not {' or '.join(managers)} -- this canary is not watching it")
      continue
    word2 = call(url, watched, SEL_MARGIN_AND_MTM + word + f"{1:064x}" + f"{0:064x}")[2:][64:128]
    mtm = int(word2, 16)
    if mtm >= 1 << 255:
      mtm -= 1 << 256
    if mtm < floor * 10**18:
      problems.append(
        f"subaccount {account_id} is worth ${mtm / 1e18:,.6f}, under the ${floor:g} floor "
        "-- too little held for getMargin on it to prove anything"
      )
    else:
      checked.append(f"subaccount {account_id} under {'the SRM' if watched == srm else watched}, worth ${mtm / 1e18:,.2f}")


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


def self_test_logs_url() -> None:
  """Both whitelist scans go to logs_url; LOGS_RPC_URL wins, and unset everything stays on RPC_URL."""
  global _logs_url, rpc
  saved_env = {k: os.environ.get(k) for k in ("LOGS_RPC_URL", "LOGS_RPC_SSM", "LOGS_CACHE_DIR")}
  real_rpc, seen = rpc, []
  try:
    for k in saved_env:
      os.environ.pop(k, None)
    _logs_url = None
    assert logs_url("http://reads") == "http://reads", "unset: the read RPC"
    os.environ["LOGS_RPC_URL"] = "http://keyed"
    _logs_url = None
    rpc = lambda url, method, params: (seen.append((url, method)),  # noqa: E731
                                       hex(DEFAULT_LOGS_FROM_BLOCK) if method == "eth_blockNumber" else [])[1]
    with tempfile.TemporaryDirectory() as tmp:
      os.environ["LOGS_CACHE_DIR"] = tmp
      perps_under("http://reads", "0x" + "11" * 20)
      check_wrapper_backing("http://reads", "0x" + "11" * 20, [], [])
    scans = [u for u, m in seen if m in ("eth_getLogs", "eth_blockNumber")]
    assert scans and set(scans) == {"http://keyed"}, seen
    assert sum(m == "eth_getLogs" for _, m in seen) == 2, seen
  finally:
    os.environ.pop("LOGS_CACHE_DIR", None)
    rpc, _logs_url = real_rpc, None
    for k, v in saved_env.items():
      if v is None:
        os.environ.pop(k, None)
      else:
        os.environ[k] = v


def self_test_scan_logs() -> None:
  """Against a fake SolidRPC (no range over 30,000 blocks, nothing before the deploy block asked for): every log is
  found once, a second run reads only new blocks, the reorg margin is never cached, and a chunk that fails keeps the
  progress before it."""
  global rpc
  real_rpc = rpc
  deploy, chain = 1_000_000, {"head": 1_200_000}
  events = [deploy + 5, deploy + 49_999, deploy + 50_000, deploy + 150_123, 1_199_990]  # the last is in the margin
  calls: list = []
  fail_at: list = []

  def fake(url, method, params):
    calls.append(method)
    if method == "eth_blockNumber":
      return hex(chain["head"])
    q = params[0]
    lo, hi = int(q["fromBlock"], 16), int(q["toBlock"], 16)
    assert lo >= deploy and hi <= chain["head"] and hi - lo + 1 <= 30_000, ("refused range", lo, hi)
    if fail_at and lo >= fail_at[0]:
      raise RuntimeError("HTTP Error 429")
    return [{"blockNumber": hex(b), "data": "0x"} for b in events if lo <= b <= hi]

  saved = os.environ.get("LOGS_RPC_URL")
  global _logs_url
  try:
    rpc, _logs_url = fake, "http://keyed"
    with tempfile.TemporaryDirectory() as tmp:
      d = Path(tmp)
      found = lambda: sorted(int(e["blockNumber"], 16) for e in scan_logs("u", "0xAB", ["0x65e6c2e0ff"], deploy, d))  # noqa: E731
      assert found() == events, "first run finds each once"
      first = len(calls)
      calls.clear()
      assert found() == events, "cached run finds the same"
      assert calls == ["eth_blockNumber", "eth_getLogs"], calls  # head moved 0: only the margin tail
      chain["head"] += 120_000
      events.append(1_250_000)
      calls.clear()
      assert found() == events and calls.count("eth_getLogs") == 6, calls  # ~120k new blocks: 5 chunks plus the tail
      assert first > 4
      # a failing chunk keeps what came before it, and the next run resumes from there
      chain["head"] += 200_000
      events.append(1_400_000)
      fail_at.append(1_380_000)
      try:
        found()
        raise AssertionError("a failed chunk must fail the run")
      except RuntimeError:
        pass
      fail_at.clear()
      calls.clear()
      assert found() == events and calls.count("eth_getLogs") == 5, calls  # resumed: from scratch would be 8
  finally:
    rpc, _logs_url = real_rpc, None
    if saved is not None:
      os.environ["LOGS_RPC_URL"] = saved

def self_test_rpc_retry() -> None:
  """A 429 is retried with backoff and the answer returned; four in a row fail the run; nothing else is retried."""
  import io
  def opener(script):
    def _open(req, timeout):
      code = script.pop(0)
      if code != 200:
        raise urllib.error.HTTPError(req.full_url, code, "refused", {}, io.BytesIO(b""))
      return io.BytesIO(b'{"jsonrpc":"2.0","id":1,"result":"0x2a"}')
    return _open
  slept = []
  assert rpc("http://x", "eth_call", [], _open=opener([429, 429, 200]), _sleep=slept.append) == "0x2a"
  assert slept == [1, 2], slept
  try:
    rpc("http://x", "eth_call", [], _open=opener([429] * 4), _sleep=lambda s: None)
    raise AssertionError("four 429s in a row must fail the run")
  except urllib.error.HTTPError as exc:
    assert exc.code == 429
  calls = [503, 200]
  try:
    rpc("http://x", "eth_call", [], _open=opener(calls), _sleep=lambda s: None)
    raise AssertionError("a 503 is not retried")
  except urllib.error.HTTPError as exc:
    assert exc.code == 503 and calls == [200], "one attempt only"


def self_test(compiled_abis: bool = True) -> None:
  """Every selector matches its signature, and the fake-chain cases hold. main() runs this before every
  check, with compiled_abis=False: the ops box has no forge build (no out/ and no abi_selectors.py), so
  the compiled-ABI check, which only says the file is right, runs under --self-test in CI instead. With
  it on every run, no version of this canary from 2026-10-12 on could run on the box."""
  saved = os.environ.get("LOGS_CACHE_DIR")
  with tempfile.TemporaryDirectory() as tmp:
    os.environ["LOGS_CACHE_DIR"] = tmp  # fake chains' scans must never land in the real run's cache
    try:
      _self_test(compiled_abis)
    finally:
      if saved is None:
        os.environ.pop("LOGS_CACHE_DIR", None)
      else:
        os.environ["LOGS_CACHE_DIR"] = saved


def _self_test(compiled_abis: bool) -> None:
  self_test_rpc_retry()
  self_test_logs_url()
  self_test_scan_logs()
  # every selector and signature this script pins must name a compiled function, not just match `cast sig`
  if compiled_abis:
    from abi_selectors import assert_script
    assert_script(__file__)
  sys.path.insert(0, str(Path(__file__).resolve().parent))
  from resolve_cngn_action6 import keccak

  assert keccak(b"").hex() == "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470", "keccak broken"
  for signature, expected in {
    "getMargin(uint256,bool)": SEL_GET_MARGIN,
    "getMarketFeeds(uint256)": SEL_GET_MARKET_FEEDS,
    "lastMarketId()": SEL_LAST_MARKET_ID,
    "stableFeed()": SEL_STABLE_FEED,
    "getSpot()": SEL_GET_SPOT,
    "cashAsset()": SEL_CASH_ASSET,
    "balanceOf(address)": SEL_BALANCE_OF,
    "totalSupply()": SEL_TOTAL_SUPPLY,
    "totalBorrow()": SEL_TOTAL_BORROW,
    "netSettledCash()": SEL_NET_SETTLED,
    "totalPosition(address)": SEL_TOTAL_POSITION,
    "wrappedAsset()": SEL_WRAPPED_ASSET,
    "decimals()": SEL_DECIMALS,
    "accruedSmFees()": SEL_SM_FEES,
    "ownerOf(uint256)": SEL_OWNER_OF,
    "positiveAssetAllowance(uint256,address,address,address)": SEL_POS_ALLOWANCE,
    "getBalance(uint256,address,uint256)": SEL_GET_BALANCE,
    "subAccounts()": SEL_SUB_ACCOUNTS,
    "manager(uint256)": SEL_MANAGER,
    "getMarginAndMarkToMarket(uint256,bool,uint256)": SEL_MARGIN_AND_MTM,
    "lastAccountId()": SEL_LAST_ACCOUNT_ID,
    "calculateBalanceWithInterest(uint256)": SEL_BALANCE_WITH_INTEREST,
    "getUnsettledAndUnrealizedCash(uint256)": SEL_UNSETTLED_CASH,
  }.items():
    actual = "0x" + keccak(signature.encode()).hex()[:8]
    assert actual == expected, f"{signature}: hardcoded {expected}, actual {actual}"
  actual_topic = "0x" + keccak(b"AssetWhitelisted(address,uint256,uint8)").hex()
  assert actual_topic == TOPIC_ASSET_WHITELISTED, f"whitelist topic drifted: {actual_topic}"
  assert to18(5_000_000_000, 6) == 5_000 * 10**18, "6dp -> 18dp scaling is wrong"
  assert to18(1, 18) == 1, "18dp scaling must be a no-op"
  for selector, name in KNOWN_ERRORS.items():
    actual = "0x" + keccak(name.encode()).hex()[:8]
    assert actual == selector, f"{name}: hardcoded {selector}, actual {actual}"

  # describe_revert runs inside every except branch. It once held these self-test assertions,
  # with keccak unimported, so ANY failing check crashed the canary with NameError instead of
  # posting its reason (b1b12100 .. 2026-10-10). It must describe, not raise.
  assert describe_revert(RuntimeError("execution reverted: 0x1141796d")) == "BLF_DataTooOld() [0x1141796d]"
  assert describe_revert(RuntimeError("HTTP Error 429: Too Many Requests")) == "HTTP Error 429: Too Many Requests"

  self_test_borrowers()
  self_test_settled_cash()
  self_test_managers()


def self_test_managers() -> None:
  """Wrapper backing summed across managers, and each account read through its own manager, on a fake chain."""
  global call, rpc
  real_call, real_rpc = call, rpc
  srm, engine, stranger = "0x" + "a" * 40, "0x" + "e" * 40, "0x" + "f" * 40
  sub, wrapper, token = "0x" + "5" * 40, "0x" + "b" * 40, "0x" + "d" * 40
  e = 10**18

  def word(v: int) -> str:
    return "0x" + format(v % (1 << 256), "064x")

  def addr(a: str) -> str:
    return "0x" + "0" * 24 + a[2:]

  # Base, 2026-10-19: 401,131.96585 cNGN held, 5,000 credited to the SRM and 396,131.96585 to the MarginEngine.
  def fake_chain(credits: dict, owner_of: dict, reads: list):
    def fake(url: str, to: str, data: str, block: str = "latest") -> str:
      sel, args = data[:10], data[10:]
      if sel == SEL_SUB_ACCOUNTS:
        return addr(sub)
      if to == sub and sel == SEL_MANAGER:
        return addr(owner_of[int(args[:64], 16)])
      if to == wrapper and sel == SEL_WRAPPED_ASSET:
        return addr(token)
      if to == token and sel == SEL_DECIMALS:
        return word(6)
      if to == token and sel == SEL_BALANCE_OF:
        return word(401_131_965_850)
      if to == wrapper and sel == SEL_TOTAL_POSITION:
        return word(credits.get("0x" + args[24:64], 0))
      if sel == SEL_MARGIN_AND_MTM:
        reads.append((to, int(args[:64], 16)))
        return "0x" + format(0, "064x") + format(500 * e, "064x")
      raise AssertionError(f"unexpected call {to} {sel}")
    return fake

  credits = {srm: 5_000 * e, engine: 396_131_965_850 * 10**12}
  try:
    rpc = lambda url, method, params: (hex(DEFAULT_LOGS_FROM_BLOCK) if method == "eth_blockNumber"  # noqa: E731
                                       else [{"data": "0x" + "0" * 24 + wrapper[2:] + "0" * 64}])
    reads: list = []
    call = fake_chain(credits, {}, reads)
    failures, checked = [], []
    check_wrapper_backing("fake", srm, failures, checked, [engine])
    assert not failures, f"summed across both managers the wrapper is backed: {failures}"
    failures = []
    check_wrapper_backing("fake", srm, failures, checked)
    assert failures and "delta +396131.965850" in failures[0], f"the SRM alone is the five-day false alarm: {failures}"
    failures = []
    call = fake_chain({**credits, stranger: e, engine: credits[engine] - e}, {}, reads)
    check_wrapper_backing("fake", srm, failures, checked, [engine])
    assert failures, "a manager outside the set holding a position must still break backing"

    reads = []
    call = fake_chain(credits, {32: engine, 26: srm, 99: stranger}, reads)
    problems, checked = [], []
    check_accounts("fake", srm, [32, 26], problems, checked, [engine])
    assert not problems, f"accounts under configured managers pass: {problems}"
    assert (engine, 32) in reads and (srm, 26) in reads and (srm, 32) not in reads, f"each read through its own manager: {reads}"
    problems = []
    check_accounts("fake", srm, [99], problems, checked, [engine])
    assert problems and "not watching it" in problems[0], f"a stranger's account is still misconfigured: {problems}"
    problems = []
    check_accounts("fake", srm, [32], problems, checked)
    assert problems and "not watching it" in problems[0], f"without the engine configured, 32 is not watched: {problems}"
  finally:
    call, rpc = real_call, real_rpc


def self_test_borrowers() -> None:
  """check_borrowers against a fake chain: each rule broken once."""
  global call
  real_call = call
  sub, cash, srm = "0x" + "5" * 40, "0x" + "c" * 40, "0x" + "a" * 40

  def word(v: int) -> str:
    return "0x" + format(v % (1 << 256), "064x")

  def fake_chain(balances: dict, owed: dict, maintenance: dict):
    def fake(url: str, to: str, data: str) -> str:
      sel, args = data[:10], data[10:]
      ints = [int(args[i:i + 64], 16) for i in range(0, len(args), 64)]
      if to == srm and sel == SEL_SUB_ACCOUNTS:
        return "0x" + "0" * 24 + sub[2:]
      if to == sub and sel == SEL_LAST_ACCOUNT_ID:
        return word(max(balances))
      if to == sub and sel == SEL_GET_BALANCE:
        return word(balances.get(ints[0], 0))
      if to == sub and sel == SEL_MANAGER:
        return "0x" + "0" * 24 + srm[2:]
      if to == cash and sel == SEL_BALANCE_WITH_INTEREST:
        return word(-owed[ints[0]])
      if to == srm and sel == SEL_GET_MARGIN and ints[1] == 0:
        return word(maintenance[ints[0]])
      raise AssertionError(f"unexpected call {to} {data[:10]}")
    return fake

  e = 10**18
  cases = [
    # name, balances (stored), owed with interest, maintenance, totalBorrow, expect ok, expect text
    ("covered borrower (account 27, 2026-10-10)", {26: 372 * e, 27: -7365454709765709}, {27: 7366247165066985},
     {27: 1463972743057649929}, 7365454709765709, True, None),
    ("borrower below maintenance", {1: 5 * e, 2: -3 * e}, {2: 3 * e}, {2: -e // 2}, 3 * e, False, "BELOW MAINTENANCE"),
    ("borrower the scan missed", {1: 5 * e, 2: -3 * e}, {2: 3 * e}, {2: e}, 7 * e, False, "unaccounted for"),
    ("interest drift within tolerance", {1: -100 * e}, {1: 100 * e + e // 2}, {1: e}, 100 * e, True, None),
  ]
  try:
    for name, balances, owed, maintenance, borrow, want_ok, want_text in cases:
      call = fake_chain(balances, owed, maintenance)
      failures, checked = [], []
      got = check_borrowers("fake", srm, cash, borrow, failures, checked)
      assert got == want_ok, f"{name}: ok={got}, want {want_ok}; failures={failures}"
      if want_text:
        assert any(want_text in f for f in failures), f"{name}: no failure mentions {want_text!r}: {failures}"
      else:
        assert not failures, f"{name}: unexpected failures {failures}"
  finally:
    call = real_call


def self_test_settled_cash() -> None:
  """check_settled_cash against a fake chain: perp PnL zero-sum, each rule broken once."""
  global call, rpc
  real_call, real_rpc, real_cache = call, rpc, os.environ.get("LOGS_CACHE_DIR")
  srm, cash, sub = "0x" + "a" * 40, "0x" + "c" * 40, "0x" + "5" * 40
  perp1, perp2, wrapper = "0x" + "1" * 40, "0x" + "2" * 40, "0x" + "3" * 40
  e = 10**18

  def word(v: int) -> str:
    return "0x" + format(v % (1 << 256), "064x")

  def whitelisted(asset: str, asset_type: int) -> dict:
    return {"data": "0x" + "0" * 24 + asset[2:] + format(1, "064x") + format(asset_type, "064x")}

  def fake(settled: int, unsettled: dict, perps=(perp1,)):
    # a new chain behind the same SRM address: its own log cache, or it would read the previous case's history
    os.environ["LOGS_CACHE_DIR"] = tempfile.mkdtemp(dir=os.environ.get("LOGS_CACHE_DIR"))
    blocks = set()

    def fake_rpc(url: str, method: str, params: list):
      if method == "eth_blockNumber":
        return "0x31f8f3a"
      if method == "eth_getLogs":  # the whitelisting sits in one block, so a chunked scan sees it once
        q = params[0]
        if not int(q["fromBlock"], 16) <= DEFAULT_LOGS_FROM_BLOCK <= int(q["toBlock"], 16):
          return []
        return [whitelisted(p_, ASSET_TYPE_PERPETUAL) for p_ in perps] + [whitelisted(wrapper, 3)]
      raise AssertionError(method)

    def fake_call(url: str, to: str, data: str, block: str = "latest") -> str:
      blocks.add(block)
      sel, args = data[:10], data[10:]
      if to == cash and sel == SEL_NET_SETTLED:
        return word(settled)
      if to == srm and sel == SEL_SUB_ACCOUNTS:
        return "0x" + "0" * 24 + sub[2:]
      if to == sub and sel == SEL_LAST_ACCOUNT_ID:
        return word(3)
      if sel == SEL_UNSETTLED_CASH:
        return word(unsettled.get((to, int(args, 16)), 0))
      raise AssertionError(f"unexpected call {to} {sel}")
    return fake_rpc, fake_call, blocks

  # name, netSettledCash, unsettled[(perp, account)], perps, baseline, expect ok
  cases = [
    ("perp PnL accounted for (block 52420278, real numbers)", 155777905523754,
     {(perp1, 1): -10943022000000000, (perp1, 2): 10619464000000000, (perp1, 3): -155777905523754 + 10943022000000000 - 10619464000000000},
     (perp1,), 0, True),
    ("a manager printed cash", 5 * e, {(perp1, 1): -e, (perp1, 2): e}, (perp1,), 0, False),
    ("a non-zero baseline is the part no perp explains", 7 * e + 2 * e, {(perp1, 1): -2 * e}, (perp1,), 7 * e, True),
    ("every perp is summed, not just the first", 0, {(perp1, 1): e, (perp2, 2): -e}, (perp1, perp2), 0, True),
  ]
  try:
    for name, settled, unsettled, perps, baseline, want in cases:
      rpc, call, blocks = fake(settled, unsettled, perps)
      failures, checked = [], []
      got = check_settled_cash("fake", srm, cash, baseline, failures, checked)
      assert got == want, f"{name}: ok={got}, want {want}; failures={failures}"
      if not want:
        assert any("SETTLED CASH UNACCOUNTED" in f for f in failures), f"{name}: {failures}"
      assert blocks == {"0x31f8f3a"}, f"{name}: reads not pinned to one block: {blocks}"
  finally:
    call, rpc = real_call, real_rpc
    if real_cache is None:
      os.environ.pop("LOGS_CACHE_DIR", None)
    else:
      os.environ["LOGS_CACHE_DIR"] = real_cache


def main() -> int:
  if "--self-test" in sys.argv:
    self_test()
    print("self-test ok: every selector matches its signature")
    return 0

  load_env_file(Path.home() / ".numo-feeds.env")
  url = os.environ.get("RPC_URL", "https://mainnet.base.org")
  webhook = os.environ.get("ALERT_WEBHOOK_URL")
  srm = os.environ.get("SRM_ADDRESS", DEFAULT_SRM)
  others = [m.strip() for m in os.environ.get("OTHER_MANAGERS", DEFAULT_OTHER_MANAGERS).split(",") if m.strip()]
  accounts = [int(a) for a in os.environ.get("CANARY_ACCOUNTS", DEFAULT_ACCOUNTS).split(",") if a.strip()]

  self_test(compiled_abis=False)

  test_run = "--test" in sys.argv
  failures: list[str] = []      # cannot price -- the venue is halted
  misconfigured: list[str] = [] # the canary itself is not watching what it should
  solvency: list[str] = []      # can price, but what it would settle is not there
  checked: list[str] = []

  # 0. the canary's own configuration
  owners: dict = {}
  try:
    owners = account_managers(url, srm, accounts)
    check_accounts(url, srm, accounts, misconfigured, checked, others, owners)
  except Exception as exc:
    misconfigured.append(f"account configuration check FAILED to run: {describe_revert(exc)}")

  # 1. the manager path, per account, through the account's own manager: getMargin on any other prices nothing
  for account_id in accounts:
    payload = SEL_GET_MARGIN + f"{account_id:064x}" + f"{1:064x}"
    try:
      margin = call(url, owners.get(account_id) or srm, payload)
      value = int(margin, 16)
      if value >= 1 << 255:
        value -= 1 << 256
      checked.append(f"getMargin({account_id}) = {value / 1e18:.6f}")
    except Exception as exc:
      failures.append(f"getMargin({account_id}) REVERTED: {describe_revert(exc)}")

  # 2. every feed the SRM could read, whether or not anyone holds that market
  try:
    last_market = int(call(url, srm, SEL_LAST_MARKET_ID), 16)
  except Exception as exc:
    alert(webhook, f"NUMO SETTLEMENT CANARY FAILED\nlastMarketId() on {srm}: {exc}")
    return 1

  feeds: list[tuple[str, str]] = []
  for market_id in range(1, last_market + 1):
    try:
      word = call(url, srm, SEL_GET_MARKET_FEEDS + f"{market_id:064x}")
      feeds.append((f"market {market_id} spot", "0x" + word[26:66]))
    except Exception as exc:
      failures.append(f"getMarketFeeds({market_id}) REVERTED: {describe_revert(exc)}")
  try:
    feeds.append(("stableFeed", "0x" + call(url, srm, SEL_STABLE_FEED)[26:]))
  except Exception as exc:
    failures.append(f"stableFeed() REVERTED: {describe_revert(exc)}")

  for label, feed in feeds:
    if int(feed, 16) == 0:
      continue  # unset feed: only read for asset types this venue does not list
    try:
      spot = int(call(url, feed, SEL_GET_SPOT)[2:66], 16)
      checked.append(f"{label} {feed} getSpot = {spot / 1e18:.10f}")
    except Exception as exc:
      failures.append(f"{label} {feed} getSpot() REVERTED: {describe_revert(exc)}")

  # 3 & 4. solvency, independent of whether anything can be priced
  try:
    check_cash_backing(url, srm, solvency, checked)
  except Exception as exc:
    failures.append(f"cash backing check FAILED to run: {describe_revert(exc)}")
  try:
    check_wrapper_backing(url, srm, solvency, checked, others)
  except Exception as exc:
    failures.append(f"wrapper backing check FAILED to run: {describe_revert(exc)}")
  try:
    check_fee_recipient(url, solvency, checked)
  except Exception as exc:
    failures.append(f"fee recipient check FAILED to run: {describe_revert(exc)}")

  # Two different emergencies, deliberately not merged into one message. A halt stops trading
  # and is loud on its own; a backing failure lets trading continue against collateral that is
  # not there, which is worse and reads completely differently to whoever is woken up.
  if failures or solvency or misconfigured:
    parts = []
    if failures:
      parts.append(
        "NUMO SETTLEMENT HALTED\n"
        "The venue cannot price or settle. Orders will keep matching off-chain and every\n"
        "on-chain leg will revert, silently, until this is fixed.\n\n"
        + "\n".join(f"  - {f}" for f in failures)
      )
    if solvency:
      parts.append(
        "NUMO COLLATERAL BACKING FAILURE\n"
        "The venue can still price and settle -- and that is the problem. Ledger balances are\n"
        "not matched by the tokens behind them, so fills continue against collateral that is\n"
        "not there.\n\n"
        + "\n".join(f"  - {f}" for f in solvency)
      )
    if misconfigured:
      parts.append(
        "NUMO SETTLEMENT CANARY MISCONFIGURED\n"
        "The canary is not watching what it should, so its green would mean nothing.\n\n"
        + "\n".join(f"  - {m}" for m in misconfigured)
      )
    if checked:
      parts.append("still healthy:\n" + "\n".join(f"  - {c}" for c in checked))
    # A drill is labelled so nobody investigates a venue that is fine.
    alert(webhook, ("[TEST] " if test_run else "") + "\n\n".join(parts))
    return 1

  print("ok: " + "; ".join(checked))
  return 0


if __name__ == "__main__":
  sys.exit(main())
