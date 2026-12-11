alter table custodian_stops drop column if exists keep_armed;
alter table custodian_stops drop constraint if exists custodian_stops_trigger_source_check;
alter table custodian_stops drop column if exists trigger_source;
