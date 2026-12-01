-- Stop losses on BookCustodian accounts (internal/api/custodian_stops.go). A stop is a reduce-only BookCustodian Take
-- the wallet signed when it opened the position, held here until the book's price for closing it crosses
-- trigger_price, then relayed through execution-service like any other custodian take. The chain checks the
-- signature, the nonce (once), the deadline and the reduction; this table only decides when to send it.
--
-- Prices are the book's: quote per base, 1e18. A sell stop (closing a long) fires when selling `amount` would average
-- at or below trigger_price; a buy stop (closing a short) at or above it.
--
-- Idempotent: the test suites re-apply every migration file.
create table if not exists custodian_stops (
  id             bigserial      primary key,
  wallet         text           not null,
  account_id     numeric(78, 0) not null,
  book           text           not null,
  market_id      numeric(78, 0) not null,
  is_buy         boolean        not null,
  amount         numeric(78, 0) not null check (amount > 0),
  limit_price    numeric(78, 0) not null check (limit_price > 0),
  min_fill       numeric(78, 0) not null,
  max_fee        numeric(78, 0) not null,
  deadline       bigint         not null,
  max_levels     integer        not null,
  nonce          numeric(78, 0) not null,
  signature      text           not null,
  trigger_price  numeric(78, 0) not null check (trigger_price > 0),
  -- armed: watched; firing: claimed by one watcher, being relayed; filled: the take landed; cancelled: by the wallet;
  -- expired: past its deadline or the series' trading; spent: its nonce was used elsewhere (or by a relay whose
  -- outcome was not seen); closed: nothing left to reduce (the position was closed another way)
  status         text           not null default 'armed'
                   check (status in ('armed', 'firing', 'filled', 'cancelled', 'expired', 'spent', 'closed')),
  attempts       integer        not null default 0,
  last_error     text,
  tx_hash        text,
  triggered_at   timestamptz,
  created_at     timestamptz    not null default now(),
  updated_at     timestamptz    not null default now(),
  unique (wallet, nonce)
);

create index if not exists custodian_stops_armed on custodian_stops (book, market_id) where status = 'armed';
create index if not exists custodian_stops_wallet on custodian_stops (wallet, created_at desc);
