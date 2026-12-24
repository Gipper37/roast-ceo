-- a roastmaster roast keeps the day and time it was roasted (cc-371)
--
-- WHAT WAS WRONG
--  The Roastmaster import (Configuration, Imports, Roastmaster, with roast log entries
--  turned on) stages each roast from the browser and then calls
--  public.process_staged_imports, which writes the new roast_log row with
--
--      roast_date = ((v_payload->>'started_at')::timestamptz)::date
--
--  started_at is the real instant the roast began (the browser sends an ISO string ending
--  in Z). Casting it to a date uses the session's clock, and that is UTC for every caller
--  (prod, read-only, 2026-12-24: TimeZone is UTC and no role overrides it). So the row got
--  the UTC (London) day, at midnight. In Honolulu every roast started after 2 pm landed on
--  the next day, and every roast lost its time of day.
--  public.trg_stamp_roasted_weight then takes the row for a back-dated roast (charged, on
--  insert, no external_roast_id), keeps that roast_date, and sets roast_date_utc to
--  midnight of the wrong day read in the facility's zone. The Roast page, the week's plan
--  and every report that buckets on roast_date follow it.
--  Nothing needs repairing. Prod, read-only, 2026-12-24: data_imports holds 2 completed and
--  4 failed Roastmaster imports, and between them they created 0 roast_log rows.
--
-- WHAT THIS DOES
--  roast_date holds the facility's wall clock, as it does for a roast charged live. The one
--  expression becomes
--
--      started_at AT TIME ZONE <the import's facility's time zone, or UTC when it has none>
--
--  with the zone read the way trg_stamp_roasted_weight reads it:
--  COALESCE(NULLIF(time_zone, ''), 'UTC') from public.facilities, by facility_id (the
--  primary key). The trigger turns the wall clock back with AT TIME ZONE in that same zone,
--  so roast_date_utc comes out as started_at itself. A roast at 3 pm in Honolulu stays on
--  its own day, at 3 pm.
--  One exact-once replacement on the live text, never retyped. SECURITY DEFINER, the
--  search_path, the owner, volatility and grants stay as they are. It drops, renames and
--  restricts nothing, so no other reader of these tables is touched.
--  A staged roast with no started_at is as before: the session insert above this one
--  refuses it (roast_sessions.started_at is NOT NULL), that roast is counted as an error,
--  and no roast_log row is written. The new expression gives NULL for a NULL, as the old
--  one did.
--  No app change. The browser already stages the real instant
--  (app/app/(app)/configuration/roastmasterImportRunner.ts).
--
--  ONE EDGE THIS DOES NOT CHANGE. In a zone with daylight saving, one hour a year happens
--  twice (the autumn clock change). A roast in the first pass of that hour keeps the right
--  wall clock, and the trigger reads it back as the second pass, so roast_date_utc is one
--  hour late. That is how the trigger treats every back-dated roast. Honolulu has no
--  daylight saving.
--
-- ORDER. Database only, and it can go out in any release. Alone it changes what a new
--  Roastmaster import writes and nothing else.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 and records the attributes. Prod and staging, read-only,
--  2026-12-24: md5(prosrc) 98f3209da2a0551e5ed30a1686404bc9, length 13281, the same on
--  both (20260910000013's text).
--  V1 raises unless the UTC-day cast is gone and the wall-clock expression is there once,
--  reading the import's own facility. It raised against the unchanged function (control).
--  V2 raises unless putting the old cast back gives the pinned text byte for byte, so
--  nothing else in the body moved.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged and
--  there is still one function of this name.
--  V4 raises unless a roast at 01:00 UTC on 3 April reads as 3 pm on 2 April in Honolulu,
--  and the trigger's reading of that gives the instant back.
--
--  Rehearsed 2026-12-24 on a throwaway local Postgres 17 holding prod's exact text of this
--  function and of trg_stamp_roasted_weight (both md5s matched prod), session clock UTC as
--  on prod, by staging roasts and calling the function as a signed-in member. The tables
--  were stubs with prod's column types, and of roast_log's triggers only
--  trg_stamp_roasted_weight was loaded.
--  Before, the roast at 3 pm on 2 April in a Honolulu facility (01:00 UTC on the 3rd):
--   roast_date 2026-04-03 00:00, roast_date_utc 2026-04-03 10:00 UTC. Wrong day, no time.
--   The 8:15 am roast kept its day and lost its time (2026-04-02 00:00).
--  After:
--   3 pm Honolulu: roast_date 2026-04-02 15:00, roast_date_utc 2026-04-03 01:00 UTC.
--   8:15 am Honolulu: roast_date 2026-04-02 08:15, roast_date_utc 18:15 UTC that day.
--   11:30 pm Honolulu: roast_date 2026-04-02 23:30, roast_date_utc 09:30 UTC on the 3rd.
--   a facility with no zone, and one with a blank zone: the UTC wall clock, and
--     roast_date_utc is the roast's own instant.
--   7:45 pm on 10 July in Chicago (daylight time): roast_date 2026-07-10 19:45, and
--     roast_date_utc 00:45 UTC on the 11th, the roast's own instant.
--   half past midnight on 11 July in London (summer time): roast_date 2026-07-11 00:30,
--     and roast_date_utc 23:30 UTC on the 10th, the roast's own instant.
--   1:30 am in Chicago on the night the clocks go back (06:30 UTC on 1 November):
--     roast_date 2026-11-01 01:30, roast_date_utc 07:30 UTC. That is the edge above.
--   no started_at: counted as one error, no roast_log row, the import still completes,
--     before and after alike.
--   a roast linked to an existing roast_log row: that row's dates are not touched.
--  A diff of the whole function before and after shows the one expression and nothing
--  else. V2 and V3 each raised when the local copy was tampered with inside a transaction
--  that rolled back (a second edit elsewhere in the body; a revoked grant).
--  A second run refuses at P1 and leaves the function as the first run left it.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the function with the
--  wall-clock expression replaced by ((v_payload->>'started_at')::timestamptz)::date,
--  asserting it is found exactly once.

begin;
set local lock_timeout = '5s';

-- P1. Preconditions: the function is the text this derives from. Records its attributes.
do $pre$
declare
  v_fn  regprocedure := to_regprocedure('public.process_staged_imports(text,boolean,integer)');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: public.process_staged_imports(text,boolean,integer) is missing';
  end if;
  -- 20260910000013's text, as on prod and staging 2026-12-24.
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = v_fn;
  if v_md5 is distinct from '98f3209da2a0551e5ed30a1686404bc9' then
    raise exception 'P1: process_staged_imports is not the text this migration derives from (md5 %)', v_md5;
  end if;
  perform set_config('strata.cc371_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = v_fn),
                     true);
end
$pre$;

-- 1. The roast date becomes the facility's wall clock.
do $derive$
declare
  v_fn   regprocedure := to_regprocedure('public.process_staged_imports(text,boolean,integer)');
  v_def  text := pg_get_functiondef(v_fn);
  v_old  text := '((v_payload->>''started_at'')::timestamptz)::date';
  v_new  text :=
       '-- cc-371: the facility''s wall clock. trg_stamp_roasted_weight reads it back' || chr(10)
    || '              -- in the same zone. A plain date cast took the UTC day, at midnight.' || chr(10)
    || '              ((v_payload->>''started_at'')::timestamptz AT TIME ZONE COALESCE(' || chr(10)
    || '                (SELECT NULLIF(f.time_zone, '''') FROM public.facilities f' || chr(10)
    || '                  WHERE f.facility_id = v_facility), ''UTC''))';
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'process_staged_imports: the roast date cast was found % times, expected exactly 1', v_hits;
  end if;
  -- V2 puts the old cast back in place of exactly this text.
  perform set_config('strata.cc371_new', v_new, true);
  execute replace(v_def, v_old, v_new);
end
$derive$;

-- Verify, against the function as it now stands.
do $verify$
declare
  v_fn     regprocedure := to_regprocedure('public.process_staged_imports(text,boolean,integer)');
  v_src    text;
  v_old    text := '((v_payload->>''started_at'')::timestamptz)::date';
  v_new    text := current_setting('strata.cc371_new', true);
  v_before text := current_setting('strata.cc371_attrs', true);
  v_after  text;
  v_n      int;
  v_local  timestamp;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = v_fn;
  if v_src is null then
    raise exception 'V0: process_staged_imports is gone after the rewrite';
  end if;

  -- V1. The UTC-day cast is gone and the wall-clock expression is there once, reading the
  --     import's own facility the way the trigger does. Raises on the old text.
  if position('::timestamptz)::date' in v_src) <> 0 then
    raise exception 'V1: process_staged_imports still casts started_at to a UTC date';
  end if;
  select count(*) into v_n
    from regexp_matches(v_src, '\(\(v_payload->>''started_at''\)::timestamptz AT TIME ZONE COALESCE\(', 'g');
  if v_n <> 1 then
    raise exception 'V1: the wall-clock roast date is in process_staged_imports % times, expected 1', v_n;
  end if;
  if position('(SELECT NULLIF(f.time_zone, '''') FROM public.facilities f' in v_src) = 0
     or position('WHERE f.facility_id = v_facility), ''UTC''))' in v_src) = 0 then
    raise exception 'V1: the roast date does not read the import''s own facility zone the way the trigger does';
  end if;

  -- V2. Nothing else moved: with the old cast put back, the body is the pinned text again.
  if coalesce(v_new, '') = '' then
    raise exception 'V2 control: the new text was never recorded, so V2 proves nothing';
  end if;
  v_n := (length(v_src) - length(replace(v_src, v_new, ''))) / length(v_new);
  if v_n <> 1 then
    raise exception 'V2: the new roast date text is in process_staged_imports % times, expected 1', v_n;
  end if;
  if md5(replace(v_src, v_new, v_old)) is distinct from '98f3209da2a0551e5ed30a1686404bc9' then
    raise exception 'V2: more than the roast date changed in process_staged_imports';
  end if;

  -- V3. Attributes and grants unchanged, one function of this name.
  if coalesce(v_before, '') = '' then
    raise exception 'V3 control: the attributes were never recorded, so V3 proves nothing';
  end if;
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p where p.oid = v_fn;
  if v_after is distinct from v_before then
    raise exception 'V3: the rewrite changed security, search_path, owner, volatility or grants (was %, now %)',
      v_before, v_after;
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'process_staged_imports';
  if v_n <> 1 then
    raise exception 'V3: there are % functions named process_staged_imports; the app could reach the old one', v_n;
  end if;

  -- V4. The arithmetic the new text relies on: 3 pm in Honolulu keeps its day and time,
  --     and the trigger's AT TIME ZONE in the same zone gives the instant back.
  v_local := '2026-04-03 01:00:00+00'::timestamptz AT TIME ZONE 'Pacific/Honolulu';
  if v_local is distinct from '2026-04-02 15:00:00'::timestamp then
    raise exception 'V4: 01:00 UTC on 3 April read as % in Honolulu, expected 2026-04-02 15:00', v_local;
  end if;
  if (v_local AT TIME ZONE 'Pacific/Honolulu') is distinct from '2026-04-03 01:00:00+00'::timestamptz then
    raise exception 'V4: the round trip gave %, expected the roast''s own instant',
      v_local AT TIME ZONE 'Pacific/Honolulu';
  end if;

  raise notice 'process_staged_imports: a Roastmaster roast is dated by its facility''s clock, day and time';
end
$verify$;

notify pgrst, 'reload schema';

commit;
