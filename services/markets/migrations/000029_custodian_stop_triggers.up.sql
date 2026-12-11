-- What a stop's trigger is read against, and whether it outlives a flat position (internal/api/custodian_stops.go).
--
-- trigger_source: 'book' (the book's average for the stop's size on the closing side; every stop before this
-- migration), 'index' (the series' index, as the fill band reads it) or 'mark' (the mark variation margin settles
-- against). Index and mark cannot be moved by one print on a thin book.
--
-- keep_armed: a standing stop on a net position. With nothing on its side to reduce it stays armed rather than
-- closing, so a market maker can hold one sell stop and one buy stop, each signed oversized: the chain cuts a
-- reduce-only fill to the position when it fires, so inventory can move without re-signing.
--
-- Idempotent: the test suites re-apply every migration file.
alter table custodian_stops add column if not exists trigger_source text not null default 'book';
alter table custodian_stops drop constraint if exists custodian_stops_trigger_source_check;
alter table custodian_stops add constraint custodian_stops_trigger_source_check
  check (trigger_source in ('book', 'index', 'mark'));
alter table custodian_stops add column if not exists keep_armed boolean not null default false;
