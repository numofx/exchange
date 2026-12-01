# OnchainBook v3 run-sheet: one book for both pairs, the makers and the app moved to it

Prepared 2026-12-01. Each step that sends is its own go-ahead.

**Status 2026-12-01 ~14:20 UTC:** steps 1–5 done. Book `0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1` (block
64,710,358); setup landed; take module allows it; custodian queued, **unlocks Thu 2026-12-03 14:05 UTC**; markets 263f260b
index it; both markets enabled, no maker yet (`OPS_BOX_CHANGES.md`). Step 6 done 14:38 (makers stopped ~4 min, back on v2). Next: 7 and 8 on Thursday; 8's stop-and-grant is no longer needed.

## Decided (owner, 2026-12-01)

- **Deploy v3 and move the markets to it**, without an outside review: the owner's call, as for BookCustodian.
- **One book for both pairs** (the Phoenix shape: one program, a book per market): market 1 EURC-31DEC26 with the
  EURC adapter, market 2 cNGN-31DEC26 with none. A pause stays per market (`enabled`); margin was already shared
  (MarginEngine v2); per-account order limits are per market (`_fifo[marketId]`), so one book costs no capacity.
- **Hard switch**: each maker moves in one rollout, the app's books swap in the same apply, then the v2 markets are
  disabled. Positions live in the engine, not the book: nothing moves.

## Hold points

- **ETH first.** The feed signer (`0xC9F1…`) and the EURC keeper relayer (`0x35ee…`) had under a day on 2026-12-01
  (`check_signer_balance.py`). Nothing below matters if the index stops.
- **The custodian's 48 h.** BookCustodian allows a new book only through `queue`, 48 h, then `enable` (7-day grace).
  App futures orders go through it (custody flag on), so the makers move **after** that, never before: a switch
  inside the window leaves the app's users unable to trade for up to two days.

## Steps

| # | Step | Who | Tool |
|---|---|---|---|
| 1 | **Deploy** from a fresh, single-use key (~0.001 ETH: 19.3M gas at 0.006 gwei plus L1 data). Writes `ONCHAIN_BOOK_V3{,_VAULT_ACTIONS,_ENABLE_VAULT_ACTIONS}.json`; commit them | owner (hot key) | `deploy-onchain-book-v3.s.sol` (below) |
| 2 | **Setup**: accept, allow both makers (`0x3448…` EURC, `0x7b96…` cNGN) | vault | `propose_onchain_book_v3_batch.py book-setup` |
| 3 | **Allow**: take module now; custodian Book and Module queued (the 48 h starts) | vault | `propose_book_venue_v3.py allow` |
| 4 | **Indexer**: markets image with the v3 order indexer (migration 000026) and `onchain_book_v3_address` / `_start_block` (`deployBlock`). `BOOK_TAKE_BOOKS` unchanged | infra, go-ahead | `with-matcher-mute.sh` |
| 5 | **Enable** both markets. No maker yet, and the app is not routed there, so nothing fills | vault | `propose_onchain_book_v3_batch.py book-enable` |
| 6 | **Maker allowances** to v3: #58 (EURC future, cash), #60 (cNGN future, cash), max both ways. **Inside step 8, with both makers stopped**: each maker wallet has one sender, its bot (a first try on 2026-12-01 raced the live EURC bot for its nonce and was dropped; nothing landed). The script refuses while either service has a task | owner (maker keys) | `v3-maker-allowances.sh` |
| 7 | *48 h after 3:* custodian `enable` Book and Module | vault | `propose_book_venue_v3.py enable` |
| 8 | **Cutover**: (a) both makers' `desired_count` 0, apply, wait for STOPPED (their splines cancel on SIGTERM); (b) step 6; (c) one terraform apply (plan read first, every env delta intended), counts back to 1: `market-maker-book-v2` → v3 market **1**, `market-maker-book-cngn` → v3 market **2** (`MM_BOOK_ADDRESS`), and `book_take_books` → v3 only (markets and execution). The bots register themselves | infra, go-ahead | `with-matcher-mute.sh`, `wait-for-rollout.sh` for all four services |
| 9 | **Read back**: `makers(1)` [58], `makers(2)` [60], live splines; `quote` with no account ~3,012 a side each; `/book-depth` serves v3 for both symbols | — | |
| 10 | **Retire** the v2 books: their 31DEC26 markets disabled; take module and custodian disallow them. Gated on 9 | vault | `propose_book_venue_v3.py retire` |
| 11 | **Canaries**: #57 takes 5 and back on both v3 markets; an app-path order through the custodian (a resting order and its fill); on the tape | owner (#57 key), app | |
| 12 | **Write back** the same day; `ONCHAIN_BOOK_V3` in the infra variables; the run-sheet's status | | |

```
EURC_EXPIRY=1798729200 CNGN_EXPIRY=1798725600 EURC_TAKER_FEE_RATE=500000000000000 \
CNGN_TAKER_FEE_RATE=1500000000000000 EURC_MAKER_OWNER=0x3448ac0A3283951A2AFD5B3A582329ECA43CB47B \
CNGN_MAKER_OWNER=0x7b96cFc1C909318Ed55F50ABD7D2EFC52f1eBE4d \
  forge script scripts/deploy-onchain-book-v3.s.sol --rpc-url $BASE_RPC_URL --account <fresh keystore> --broadcast
```

Order parameters (deployer-set, checked by the proposer's parity): minimum 10 lots on EURC (10 EURC), 20 on cNGN
(20,000 cNGN), at most 1,000 resting orders a market. `EURC_MIN_LOTS`, `CNGN_MIN_LOTS`, `MAX_ORDERS` override.

## Rehearsed, 2026-12-01 (Base forks at ~64.69M, chain 8453)

- **Contracts** (`test/fork/OnchainBookV3DeployFork.t.sol`, 9 tests, pinned at 64,690,000): the script's deploy and
  postconditions; its bounds; an unlisted series refused; setup then enable from the script's own JSON; a self-priced
  take on each pair with no reports; a resting cNGN bid margined at post and filled at its price before the spline;
  dust refused; on the **live BookCustodian**, the 48 h queue, then an app user's resting ask through `act`, another's
  IOC through `act` filling it, and a `BookCustodian.take` against the spline. Mutations (order params dropped, cNGN
  given EURC's adapter, the markets swapped) each turned it red.
- **Deploy and proposers on the exact path** (anvil, the script broadcast with a fresh key): setup gates passed (51
  settings); the parity gate failed when the deployer changed cNGN's minimum (2 findings: the setting, and its
  unaudited transaction); enable failed on a stale EURC index (true on the fork) and passed once a live report was
  replayed; `allow` landed; `enable` refused at 48.0 h and passed after it; `retire` refused while the app's depth
  serves v2.
- **The production makers, unchanged**: market-maker `67de39e9` (EURC, #58, market 1) and `0f8c5b26` (cNGN, #60,
  market 2, a stand-in rate service) against v3: `book_v2=true` (v3 keeps v2's interface: every v2 selector, event
  and error), curves set, registered, preflight ok, quoting at the forward, cancelled on SIGINT; a no-account `quote`
  on cNGN fills 3.012 contracts a side, as on v2. The EURC bot refreshed every poll on the fork only: anvil's clock
  ran 20–33 s behind the wall clock the bot measures spline age against.
- **Markets** (`7ee09261`): `/book-depth` serves the one enabled market on a series, re-read each lookup, and
  refuses two (503) rather than letting map order pick the app's book.

## Not covered here

- The app has no UI for resting orders yet: v3 orders reach the book through the custodian's `act`, which the app's
  backend relays, but nothing in the app places one. A resting or IOC order's price must be a tick under 2^24
  (0.167 USDC on cNGN, 16.7 on EURC): a far limit is refused, unlike a take's `limitPrice`.
- An outside review of v3.
