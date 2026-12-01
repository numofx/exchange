-- A stop held as a BookCustodian act on the book (internal/api/custodian_stop_act.go) rather than a Take: a
-- reduce-only FillOrKill PlaceOrder that grants nothing on the series, so firing it leaves the cover of the account's
-- resting orders alone. act_data is the act's data as signed (hex) and act_grants its grants; the order it decodes to
-- fills the take columns, which the watcher quotes from. Null for a stop held as a Take.
--
-- Idempotent: the test suites re-apply every migration file.
alter table custodian_stops add column if not exists act_data text;
alter table custodian_stops add column if not exists act_grants jsonb;
