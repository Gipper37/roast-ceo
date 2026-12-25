-- a fresh database gets the read limit time zones management types and default settings live has
--
-- WHAT WAS WRONG
--  Four things live (prod) has were never written down in a migration, so a database built
--  from this folder comes out different, and so does the test database (staging):
--   1. The time limit on a signed-in request. Supabase gives the authenticated role 8
--      seconds. Live gives it 60: an archived migration (_archive/20260414000006) raised it
--      in April, and the squashed baseline carries table shapes, not role settings. The test
--      database still has 8, so a slow page that loads on live is cut off there.
--   2. Time zones. setup_timezones holds the 16 zones the Company page offers a location.
--      Live's rows were typed in February. No migration inserts one.
--   3. Management types. management_type holds the 7 ways a customer is looked after
--      (Standing Order, One-Off and so on), offered on a customer's page. No migration
--      inserts one.
--   4. Default settings. standard_parameters holds 42 on live. Ten are created by migrations
--      (resume_roast_window_secs, smartroast_autoload, bin_card_autoprint, bin_card_surface,
--      stock_count_prompt, stock_count_threshold_weeks, lot_tracking, roast_weight_source,
--      document_line_order, custom_label_4x6). The other 32 came from hand edits and from
--      migrations now in _archive, and the squashed baseline carries table shapes, not rows.
--      So a fresh build has no retention factor, no week reset days, no currency, no units.
--      company_parameters.parameter_id points at this table, so a setting with no row here
--      cannot be saved for a location at all, and Settings does not list it.
--  The test database holds its 16 zones, 7 types and 41 of the 42 settings only because
--  they were put there by hand (cc-477). The one held back was the backstock buffer
--  default, for this migration to decide.
--
-- WHAT THIS DOES
--  1. Gives the authenticated role 60 seconds, only where it does not already have exactly
--     that, and then tells the API layer to re-read its settings: it keeps each role's
--     limits in memory, and Supabase's guide says a changed limit needs "reload config",
--     which is not the "reload schema" every push sends. anon (3 s) and authenticator (8 s)
--     are the same on live and test and are left.
--  2. Inserts the 16 time zones, the 7 management types and the 32 settings, each only if
--     its key is not already there (ON CONFLICT DO NOTHING). Names and values are live's, to
--     the letter: the long dash in one setting's name and the short dash in five zone labels
--     are live's own (Settings shows the app's shorter name for that setting). A row that
--     exists is never updated, whatever it holds.
--  On live every key exists and the limit is already 60 s, so nothing is written and no
--  reload is sent. The BEFORE INSERT triggers do run on each offered row, and all they do
--  is fill its timestamps and day number and wave through a caller with no JWT; the row is
--  then not inserted, so the AFTER trigger that marks roast plans stale never fires.
--  On the test database the limit goes from 8 s to 60 s and one row is inserted: the
--  backstock buffer default.
--
-- THE BACKSTOCK BUFFER DEFAULT SHIPS (backstock_buffer_pct = 20)
--  Live has had it since 2026-04-18. Four of live's six locations have no figure of their
--  own, so their roast plan and bagging plan carry a 20 percent cushion today (the plan
--  reads the location's figure, then this default, then 0). Where the row is missing the
--  plan carries no cushion, Backstock Buffer is missing from Settings, and the roast page
--  cannot save a location's own figure (the foreign key refuses it): the test database has
--  no saved figure for any of its 3 locations. Leaving it out would keep the test database
--  unlike live in exactly the way this migration exists to end.
--  What changes on the test database: the insert marks every stored roast plan stale
--  (trg_standard_parameters_roast_plan_dirty), and the next opening of the roast page or
--  the every-minute job rebuilds it, so the 3 locations' plans gain the 20 percent cushion
--  at once. Whether 20 is the right starting figure for a new roastery is not reopened
--  here: this copies live.
--
-- WHAT IT LEAVES ALONE, ON PURPOSE
--  Rows that already exist. The test database has two that differ from live and stay as
--  they are, because this only fills gaps:
--   - require_coffee_source: live's default is 'on' (boolean). The test database's row was
--     made by hand with no default and no type, so a location with no choice of its own
--     reads as off on the roast page there and as on on live.
--   - units: named "Weight Units" on live, "Weight units" on the test database.
--  The ten settings the migrations already create. Tenant rows of any kind.
--
-- HOW IT IS PROVED
--  Prod, read-only, 2026-12-24: authenticated has statement_timeout=60s, anon 3s,
--  authenticator 8s. setup_timezones 16 rows, management_type 7 (all global), and
--  standard_parameters 42. The rows below were checked against prod by fingerprint, not by
--  eye: md5 over key=value joined in key order gives a105e7f078e88f7f804cf9f7fe3ee3e2 for
--  the zones, 7d21039b7361dd92d61efc71a932da1a for the types and
--  9553098fd56fe1895a44cf14bcf6edcd for the 32 settings (name, amount, text, type and day),
--  on prod and on a scratch database holding only what this file inserted.
--  Staging, read-only, 2026-12-24: authenticated 8s; the same 16 zones (same fingerprint)
--  and 7 types; 41 settings, backstock_buffer_pct the one missing; 0 company_parameters
--  rows for it.
--  V1 raises unless authenticated has the 60 s limit. V2, V3 and V4 raise unless every zone
--  has a label, every management type is there for every company (global), and every one of
--  the 32 settings is there. Each step says how many rows it added.
--  Rehearsed 2026-12-24 on a scratch Postgres 17.8 holding the three tables with prod's
--  keys, checks and insert triggers (the demo guard and the plan-stale marker as stand-ins,
--  the marker counting its calls), company_parameters with its foreign key, and an
--  authenticated role at 8 s:
--   - control: each V block alone raised on the empty tables.
--   - empty tables: the file set 60 s, added 16, 7 and 32 rows and every V passed; the three
--     fingerprints equal prod's; the day settings kept their numbers (Thursday 4, Saturday
--     6); all 16 zone names are zones Postgres knows; the reload reached a listener at
--     commit.
--   - a second run wrote nothing: 0, 0 and 0 added, no plan marked stale, no reload.
--   - shaped like the test database (41 settings, the two differing rows, 8 s): 60 s set,
--     0, 0 and 1 added, one stale mark, require_coffee_source and units left as they were.
--   - shaped like prod (the ten migration-made settings typed in as prod holds them, so
--     the whole table's fingerprint is prod's 07cb0653128333626f42df8215f7f776, and 60 s):
--     wrote nothing, marked no plan stale, sent no reload.
--   - V3 raised when a type was given a company; V2 raised on a blank label; with that V2
--     failing the whole file rolled back (limit back at 8 s, no row added, no reload).
--   - may the role that applies migrations change the limit? On staging that role
--     (postgres) is not a superuser: it has CREATEROLE and the ADMIN option on authenticated
--     (read 2026-12-24). A scratch role shaped that way changed the limit; one without the
--     ADMIN option was refused.
--  What a scratch database cannot show is Supabase's own layer on top (supautils) letting
--  that through. Supabase's timeouts guide gives this statement for the purpose, with the
--  "reload config" that follows, and prod's 60 s was set the same way. The test database is
--  where it runs for real; on prod the guard skips it.
--
-- ROLLBACK (no down file; never edit this once applied): nothing to undo on prod, where it
--  writes nothing. On the test database:
--    delete from public.standard_parameters where parameters_id = 'backstock_buffer_pct';
--    alter role authenticated set statement_timeout = '8s';  notify pgrst, 'reload config';
--  (the delete is refused once a location has saved its own buffer, as the rehearsal showed:
--  that is the foreign key doing its job, and by then the row is in use).

begin;

-- 1. The time limit on a signed-in request: 60 seconds, as on live.
do $limit$
declare
  v_have text;
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise exception 'L1: there is no authenticated role here, so there is nobody to give the 60 second limit to';
  end if;

  select s into v_have
    from pg_roles r
    cross join lateral unnest(r.rolconfig) as s
   where r.rolname = 'authenticated'
     and s like 'statement_timeout=%';

  if v_have = 'statement_timeout=60s' then
    raise notice 'signed-in requests already have 60 seconds here: nothing changed';
  else
    alter role authenticated set statement_timeout = '60s';
    -- The API layer keeps each role's limits in memory. Delivered at commit.
    perform pg_notify('pgrst', 'reload config');
    raise notice 'signed-in requests now have 60 seconds (it was %)',
      coalesce(split_part(v_have, '=', 2), 'the server default');
  end if;
end
$limit$;

-- 2. The time zones a location can be given.
do $zones$
declare
  n int;
begin
  insert into public.setup_timezones (timezone_name, display_label)
  values
    ('America/Anchorage',   '(UTC-09:00) Alaska'),
    ('America/Chicago',     '(UTC-06:00) Central Time (US & Canada)'),
    ('America/Denver',      '(UTC-07:00) Mountain Time (US & Canada)'),
    ('America/Los_Angeles', '(UTC-08:00) Pacific Time (US & Canada)'),
    ('America/New_York',    '(UTC-05:00) Eastern Time (US & Canada)'),
    ('America/Phoenix',     '(UTC-07:00) Arizona (No DST)'),
    ('Asia/Tokyo',          '(UTC+09:00) Tokyo'),
    ('Australia/Adelaide',  '(UTC+09:30) Central Australia – Adelaide'),
    ('Australia/Brisbane',  '(UTC+10:00) Eastern Australia – Brisbane (no DST)'),
    ('Australia/Darwin',    '(UTC+09:30) Central Australia – Darwin (no DST)'),
    ('Australia/Perth',     '(UTC+08:00) Western Australia – Perth'),
    ('Australia/Sydney',    '(UTC+10:00) Eastern Australia – Sydney, Melbourne'),
    ('Europe/London',       '(UTC+00:00) London'),
    ('Europe/Paris',        '(UTC+01:00) Paris'),
    ('Pacific/Honolulu',    '(UTC-10:00) Hawaii'),
    ('UTC',                 '(UTC+00:00) Universal Time Coordinated')
  on conflict (timezone_name) do nothing;
  get diagnostics n = row_count;
  raise notice 'time zones: % of 16 added, % were already here', n, 16 - n;
end
$zones$;

-- 3. The ways a customer is looked after. Global: company_id stays null.
do $types$
declare
  n int;
begin
  insert into public.management_type (management_type, company_id)
  values
    ('Customer-Initiated',                null),
    ('Customer-Initiated with Reminders', null),
    ('Manually Tracked',                  null),
    ('One-Off',                           null),
    ('Standing Order',                    null),
    ('Vendor-Managed Inventory',          null),
    ('Vendor-Placed Orders',              null)
  on conflict (management_type) do nothing;
  get diagnostics n = row_count;
  raise notice 'management types: % of 7 added, % were already here', n, 7 - n;
end
$types$;

-- 4. The 32 default settings no migration creates. A day setting's number is worked out
--    from its day name on insert (trg_sync_day_of_week_standard); the two agree here.
do $settings$
declare
  n int;
begin
  insert into public.standard_parameters
    (parameters_id, parameter, amount, text_value, data_type, day_of_week)
  values
    -- Roasting and the roast week
    ('1de271df',   'Weight Retention',                    0.82, null, 'decimal', null),
    ('761fd894',   'Charge Weight',                       23,   null, 'number',  null),
    ('minimum_charge_weight', 'Minimum charge weight (lbs)', null, null, 'decimal', null),
    ('RF1iFWjOh7', 'Roast Week Reset Day',                4,    null, 'day',     'Thursday'),
    ('orders_reset_day', 'Orders Week Reset Day',         6,    null, 'day',     'Saturday'),
    ('roast_capacity_hrs', 'Roast Week Capacity Hours',   35,   null, 'number',  null),
    ('xd38srqb',   'Chaff Cleaning Interval',             15,   null, 'number',  null),
    ('backstock_buffer_pct', 'Backstock buffer (% of weekly avg)', 20, null, 'number', null),
    ('require_coffee_source', 'Require coffee source on CHARGE', null, 'on', 'boolean', null),
    ('roast_profiler_enabled', 'STRATA Roast Profiler',   null, 'on',     'text', null),
    ('roast_ror_unit', 'Rate of Rise Display Unit',       null, 'minute', 'text', null),
    ('roast_temp_unit', 'Roast Temperature Unit',         null, 'F',      'text', null),
    ('smartroast_enabled', 'SMARTroast — auto-detect CHARGE/DROP', null, 'off', 'boolean', null),
    ('smartroast_sensitivity', 'SMARTroast detection sensitivity', null, 'normal', 'text', null),
    ('smartroast_cancel_window_secs', 'SMARTroast cancel window (seconds)', 5, null, 'number', null),
    -- Green coffee and supplies: stock cover and reorder points
    ('66526a57',   'Standard Green Coffee Bag Size',      152,  null, 'number',  null),
    ('5131610b',   'Stock Buffer',                        1.3,  null, 'decimal', null),
    ('3e6f5909',   'Coffee Par Multiple (Months)',        3,    null, 'decimal', null),
    ('dae6cd4b',   'Coffee Trigger Multiple (Months)',    1.5,  null, 'decimal', null),
    ('cbe65c03',   'Bag Par Multiple (Months)',           12,   null, 'number',  null),
    ('5f4b7b5d',   'Bag Trigger Multiple (Months)',       6,    null, 'decimal', null),
    ('560c3d5d',   'Label Par Multiple (Months)',         6,    null, 'decimal', null),
    ('b802ecb5',   'Label Trigger Multiple (Months)',     1,    null, 'decimal', null),
    ('c4deab33',   'Barcode Par Multiple (Months)',       6,    null, 'decimal', null),
    ('08c88d8d',   'Barcode Trigger Multiple (Months)',   1,    null, 'decimal', null),
    ('3a2c413d',   'Misc Par Multiple (Months)',          6,    null, 'decimal', null),
    ('0da28680',   'Misc Trigger Multiple (Months)',      1,    null, 'decimal', null),
    -- Units, money, clock and reminders
    ('units',           'Weight Units',                   null, 'lbs', 'text', null),
    ('weight_unit_001', 'Display Weight Unit',            null, 'lbs', 'text', null),
    ('currency_001',    'Currency',                       null, 'USD', 'text', null),
    ('time_display',    'Time Display Format',            null, '12',  'text', null),
    ('reminder_lead_days', 'Reminder Lead Days',          3,    null, 'number', null)
  on conflict (parameters_id) do nothing;
  get diagnostics n = row_count;
  raise notice 'default settings: % of 32 added, % were already here', n, 32 - n;
end
$settings$;

-- V1. A signed-in request has 60 seconds.
do $verify$
begin
  if not exists (select 1 from pg_roles r
                  where r.rolname = 'authenticated'
                    and 'statement_timeout=60s' = any (r.rolconfig)) then
    raise exception 'V1: the authenticated role does not have the 60 second limit';
  end if;
end
$verify$;

-- V2. Every time zone is there and has the label the Company page shows.
do $verify$
declare
  v_name  text;
  v_label text;
begin
  foreach v_name in array array[
    'America/Anchorage', 'America/Chicago', 'America/Denver', 'America/Los_Angeles',
    'America/New_York', 'America/Phoenix', 'Asia/Tokyo', 'Australia/Adelaide',
    'Australia/Brisbane', 'Australia/Darwin', 'Australia/Perth', 'Australia/Sydney',
    'Europe/London', 'Europe/Paris', 'Pacific/Honolulu', 'UTC'] loop
    select z.display_label into v_label
      from public.setup_timezones z
     where z.timezone_name = v_name;
    if not found then
      raise exception 'V2: time zone % is missing', v_name;
    end if;
    if nullif(btrim(v_label), '') is null then
      raise exception 'V2: time zone % has no label, so the Company page would show a blank choice', v_name;
    end if;
  end loop;
end
$verify$;

-- V3. Every management type is there, for every company.
do $verify$
declare
  v_type text;
  v_co   text;
begin
  foreach v_type in array array[
    'Customer-Initiated', 'Customer-Initiated with Reminders', 'Manually Tracked', 'One-Off',
    'Standing Order', 'Vendor-Managed Inventory', 'Vendor-Placed Orders'] loop
    select m.company_id into v_co
      from public.management_type m
     where m.management_type = v_type;
    if not found then
      raise exception 'V3: management type "%" is missing', v_type;
    end if;
    if v_co is not null then
      raise exception 'V3: management type "%" belongs to company %, so only that company can see it', v_type, v_co;
    end if;
  end loop;
end
$verify$;

-- V4. Every one of the 32 settings is there, so a location can save its own value for it.
do $verify$
declare
  v_id      text;
  v_missing text[] := '{}';
begin
  foreach v_id in array array[
    '1de271df', '761fd894', 'minimum_charge_weight', 'RF1iFWjOh7', 'orders_reset_day',
    'roast_capacity_hrs', 'xd38srqb', 'backstock_buffer_pct', 'require_coffee_source',
    'roast_profiler_enabled', 'roast_ror_unit', 'roast_temp_unit', 'smartroast_enabled',
    'smartroast_sensitivity', 'smartroast_cancel_window_secs',
    '66526a57', '5131610b', '3e6f5909', 'dae6cd4b', 'cbe65c03', '5f4b7b5d', '560c3d5d',
    'b802ecb5', 'c4deab33', '08c88d8d', '3a2c413d', '0da28680',
    'units', 'weight_unit_001', 'currency_001', 'time_display', 'reminder_lead_days'] loop
    if not exists (select 1 from public.standard_parameters s where s.parameters_id = v_id) then
      v_missing := v_missing || v_id;
    end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'V4: these default settings are missing: %', array_to_string(v_missing, ', ');
  end if;
  raise notice 'default settings here now: %', (select count(*) from public.standard_parameters);
end
$verify$;

commit;
