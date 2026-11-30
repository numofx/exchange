-- Resting limit orders on OnchainBook v3 (risk-core docs/onchain-fifo-book-scope.md), as the book's own events state
-- them: OrderPosted, OrderFilled, OrderChanged, OrderRemoved. book_orders is each order's current state (the open
-- ones are a market's resting depth and an account's Open Orders); book_order_events is every event, its history.
--
-- Read by the book indexer in the same transaction as the range's fills and its cursor, so the two cannot disagree.
-- An event the stored state cannot explain (a fill or change of an order not open, more than it has left, at another
-- price or for another account) fails the range: nothing is written and the cursor does not move.
--
-- Units as trade_fills: price quote per base, size and remaining in the series' order units; remaining_wei is the
-- chain amount (1e18 a contract), the one the checks use. Order ids are per book market.
--
-- Idempotent: the test suites re-apply every migration file.
create table if not exists book_orders (
  book_address     text           not null,
  market_id        numeric(78, 0) not null,
  order_id         numeric(78, 0) not null,
  asset_address    text           not null,
  sub_id           numeric        not null,
  subaccount_id    numeric(78, 0) not null,
  side             text           not null check (side in ('buy', 'sell')),
  price            text           not null,
  -- as posted
  size             text           not null,
  remaining        text           not null,
  remaining_wei    numeric(78, 0) not null check (remaining_wei >= 0),
  -- null: the order has none of its own (every order ends at the series' last trade time)
  expires_at       timestamptz,
  reduce_only      boolean        not null,
  -- open; filled; cancelled, expired, self_trade, nothing_to_reduce, purged (OrderRemoved's reasons); replaced (by a
  -- larger size or a new expiry: replaced_by is the new order)
  status           text           not null check (status in ('open', 'filled', 'cancelled', 'expired', 'self_trade',
                                                            'nothing_to_reduce', 'purged', 'replaced')),
  replaced_by      numeric(78, 0),
  posted_tx_hash   text           not null,
  posted_block     bigint         not null,
  posted_at        timestamptz    not null,
  closed_tx_hash   text,
  closed_at        timestamptz,
  updated_at       timestamptz    not null,
  primary key (book_address, market_id, order_id),
  check ((status = 'open') = (closed_at is null)),
  check ((status = 'replaced') = (replaced_by is not null))
);
create index if not exists book_orders_open_idx on book_orders (asset_address, sub_id, side, price) where status = 'open';
create index if not exists book_orders_account_idx on book_orders (subaccount_id, status, posted_at desc);

create table if not exists book_order_events (
  tx_hash        text           not null,
  log_index      integer        not null,
  book_address   text           not null,
  market_id      numeric(78, 0) not null,
  order_id       numeric(78, 0) not null,
  subaccount_id  numeric(78, 0) not null,
  kind           text           not null check (kind in ('posted', 'filled', 'changed', 'removed')),
  -- posted: the size; filled: the fill; changed: the order's size after
  amount_wei     numeric(78, 0),
  size           text,
  -- posted and filled
  price          text,
  -- changed: the order's id after (itself when cut in place)
  new_order_id   numeric(78, 0),
  -- removed: OrderRemoved's reason, as book_orders.status
  reason         text,
  block_number   bigint         not null,
  block_time     timestamptz    not null,
  primary key (tx_hash, log_index)
);
create index if not exists book_order_events_order_idx on book_order_events (book_address, market_id, order_id, block_number);
