-- smartroast keeps the roasts it catches itself and learns from them (c7)
--
-- WHAT WAS WRONG
--  Every time a roast is charged or dropped the app saves one row in roast_smartroast_log.
--  A trigger, update_smartroast_calibrations(), then folds the reading into two running
--  averages: one for that roaster (roaster_unit_smartroast_calibration) and one shared by
--  every company with the same make and model (roaster_model_smartroast_calibration).
--  The trigger ran as the signed-in person. The shared table has row level security on and
--  no policy at all, on purpose (20260517000001), so no signed-in person may write it. The
--  trigger's write was refused, and that refusal took the log row down with it.
--
--  WHY ONLY SOME. The trigger stops early when a row has no temperature or no drop rate.
--  When a person presses the button the app sends no drop rate, so those rows saved. When
--  SmartRoast catches the event itself the row carries both, so the trigger went on to the
--  shared table and the row was lost. An automatic catch also logs the ordinary button row,
--  which is why about half were refused. Prod, read-only, 2026-12-25: 10,245 button rows
--  saved, and not one automatic row since 2026-05-14, when the only ten were written. So
--  SmartRoast has learned nothing since.
--
-- WHAT THIS DOES
--  The trigger function runs as its owner (SECURITY DEFINER), so its write to the shared
--  averages no longer depends on the person. The shared table stays exactly as closed as
--  it was: no policy is added, and nobody signed in can read or write it directly.
--  Running as the owner also means row level security no longer checks what the trigger
--  touches, so the function now checks two things itself before it learns:
--    1. The roaster belongs to the company the row is for. The row's company is already
--       checked by the log's own insert policy, but its roaster was not. Without this, a
--       person could name another company's roaster and move that roaster's averages.
--    2. The reading is possible: a peak of 100 to 1000 F and a fall of up to 200 F a
--       second. SmartRoast only fires on a fall, and a charge falls 80 to 200 F over
--       several seconds. One impossible number (or NaN) would spoil an average that every
--       company with that model shares, for good.
--  A row that fails either check is still saved. It just teaches nothing.
--  Nothing else in the function changes. It is also closed to direct calls; a trigger does
--  not need EXECUTE to fire.
--
--  NOT CHANGED. get_smartroast_thresholds still runs as the signed-in person, so it cannot
--  see the shared averages and answers from the roaster's own or the defaults. The refused
--  rows were never stored, so there is nothing to backfill.
--
-- WHAT STARTS AGAIN. Learning. Once a roaster has five automatic catches of a kind,
--  get_smartroast_thresholds replaces the default lowest temperature for that catch with
--  the average less one standard deviation. That formula is not touched here, but it is
--  strict: on prod's busiest roaster about one drop in six since 2026-11-01 sat below that
--  line (101 of 588, going by the temperature at the button press), and SmartRoast would
--  leave those for a person to press. Decide on that before this reaches prod.
--
-- ORDER. Database only. It can go out before or after any app release: the app sends the
--  same rows as before.
--
-- HOW IT IS PROVED
--  P1 pins the live function text by md5 (the same on prod and staging, 2026-12-25).
--  V1 raises unless the body is that text with exactly the one insertion. V2 raises unless
--  it runs as its owner with a fixed search_path, is closed to signed-in callers, and the
--  trigger is still on the log. V3 raises unless the shared table still has row level
--  security and no policy. V4 is the behaviour, as a real signed-in member and always
--  rolled back: an automatic row saves and moves both averages by one; the same row naming
--  another company's roaster, and one with an impossible reading, save and move nothing;
--  the person still cannot write the shared table directly. Where there is no such member
--  V4 says so and skips.
--  Rehearsed 2026-12-25 on a throwaway local PostgreSQL 17 with the live function text, the
--  same policies and stand-in helper functions: before, the automatic row was refused by
--  the shared table and the button row saved; after, both saved and both averages moved by
--  one. Four broken copies each failed as intended: not run as the owner, no company
--  check, no reading check (all at V4), and a policy added to the shared table (V3). Not
--  dry-run on staging: testers were on it.
--
-- ROLLBACK (no down file; never edit this once applied): take the insertion out of the
--  function again, asserting it is found exactly once; alter it to security invoker and
--  reset its search_path; grant execute to authenticated. Automatic rows are then refused
--  again.

begin;
set local lock_timeout = '5s';

-- P1. The function is the text this derives from, and its owner can pass row level security.
do $pre$
declare
  v_fn  regprocedure := to_regprocedure('public.update_smartroast_calibrations()');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: public.update_smartroast_calibrations() is missing';
  end if;
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = v_fn;
  if v_md5 is distinct from '3c8d175de30673344ed985f67a41a655' then
    raise exception 'P1: update_smartroast_calibrations is not the text this migration derives from (md5 %)', v_md5;
  end if;
  if exists (select 1
               from pg_proc p
               join pg_class c on c.oid in ('public.roaster_model_smartroast_calibration'::regclass,
                                            'public.roaster_unit_smartroast_calibration'::regclass)
              where p.oid = v_fn
                and (c.relowner <> p.proowner or c.relforcerowsecurity)) then
    raise exception 'P1: the function''s owner does not own the calibration tables, so running as the owner would not help';
  end if;
end
$pre$;

-- 1. The two checks, as one insertion into the live text; then run as the owner.
do $derive$
declare
  v_fn   regprocedure := 'public.update_smartroast_calibrations()'::regprocedure;
  v_def  text := pg_get_functiondef(v_fn);
  v_old  text := E'  IF NEW.roaster_unit_id IS NULL THEN RETURN NEW; END IF;\n';
  v_new  text :=
       E'  IF NEW.roaster_unit_id IS NULL THEN RETURN NEW; END IF;\n'
    || E'\n'
    || E'  -- This runs as its owner, so row level security does not check what it touches (c7).\n'
    || E'  -- Learn only from a company''s own roaster, and only from a possible reading: one\n'
    || E'  -- bad number would spoil an average every company with this model shares. The row\n'
    || E'  -- itself is saved either way. NaN sorts above every number, so BETWEEN refuses it.\n'
    || E'  IF NOT EXISTS (\n'
    || E'    SELECT 1 FROM roaster_units ru\n'
    || E'    WHERE ru.roaster_unit_id = NEW.roaster_unit_id AND ru.company_id = NEW.company_id\n'
    || E'  ) THEN RETURN NEW; END IF;\n'
    || E'  IF NEW.peak_bt NOT BETWEEN 100 AND 1000\n'
    || E'     OR NEW.cliff_rate NOT BETWEEN -200 AND 0 THEN RETURN NEW; END IF;\n';
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'update_smartroast_calibrations: the roaster check was found % times, expected exactly 1', v_hits;
  end if;
  perform set_config('strata.c7_old', v_old, true);
  perform set_config('strata.c7_new', v_new, true);
  execute replace(v_def, v_old, v_new);
end
$derive$;

alter function public.update_smartroast_calibrations()
  security definer
  set search_path to 'public', 'pg_temp';
revoke all on function public.update_smartroast_calibrations() from public, anon, authenticated;

comment on function public.update_smartroast_calibrations() is
  'Trigger on roast_smartroast_log: folds a confirmed charge or drop into the roaster''s own '
  'averages and the averages shared by make and model. Runs as its owner because nobody '
  'signed in may write the shared table; checks the roaster''s company and the reading '
  'itself (20261225000017).';

comment on table public.roaster_model_smartroast_calibration is
  'Averages shared by every company with the same roaster make and model. Row level security '
  'with no policy by design: only update_smartroast_calibrations(), which runs as its owner, '
  'and the service role write it.';

-- Verify, against the database as it now stands.
do $verify$
declare
  v_fn  regprocedure := 'public.update_smartroast_calibrations()'::regprocedure;
  v_p   pg_proc%rowtype;
  v_old text := current_setting('strata.c7_old', true);
  v_new text := current_setting('strata.c7_new', true);
begin
  select * into v_p from pg_proc p where p.oid = v_fn;

  -- V1. The pinned text plus the one insertion, and nothing else.
  if coalesce(v_new, '') = '' or position(v_new in v_p.prosrc) = 0 then
    raise exception 'V1: the two checks are not in update_smartroast_calibrations';
  end if;
  if md5(replace(v_p.prosrc, v_new, v_old)) is distinct from '3c8d175de30673344ed985f67a41a655' then
    raise exception 'V1: more than the two checks changed in update_smartroast_calibrations';
  end if;

  -- V2. Runs as its owner, fixed search_path, closed to direct calls, still on the log.
  if not v_p.prosecdef or v_p.proconfig is distinct from array['search_path=public, pg_temp'] then
    raise exception 'V2: update_smartroast_calibrations does not run as its owner with a fixed search_path (%)', v_p.proconfig;
  end if;
  if has_function_privilege('authenticated', v_fn, 'execute')
     or has_function_privilege('anon', v_fn, 'execute') then
    raise exception 'V2: update_smartroast_calibrations is still open to direct calls';
  end if;
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.roast_smartroast_log'::regclass
                    and t.tgfoid = v_fn and t.tgenabled <> 'D' and not t.tgisinternal) then
    raise exception 'V2: the trigger on roast_smartroast_log is missing or off';
  end if;

  -- V3. The shared table is as closed as it was.
  if not (select c.relrowsecurity from pg_class c
           where c.oid = 'public.roaster_model_smartroast_calibration'::regclass)
     or exists (select 1 from pg_policy p
                 where p.polrelid = 'public.roaster_model_smartroast_calibration'::regclass) then
    raise exception 'V3: roaster_model_smartroast_calibration is open to signed-in people';
  end if;
end
$verify$;

-- V4. The behaviour. Everything it writes is inside a savepoint that is always rolled back.
do $behaviour$
declare
  r          record;
  v_claims   text := current_setting('request.jwt.claims', true);
  v_me       text := current_user;
  v_found    boolean := false;
  v_foreign  uuid;
  v_tag      text := 'c7 migration check';
  v_unit0    int;
  v_model0   int;
  v_for0     int;
  v_unit1    int;
  v_model1   int;
  v_unit2    int;
  v_model2   int;
  v_for2     int;
  v_saved    int;
  v_direct   text;
  c_rollback constant text := 'c7 control: rolled back on purpose';
begin
  -- A real member who may log roasts, with a roaster of their own that has a make and model.
  for r in
    select t.auth_user_id::text as user_id, u.company_id, u.facility_id, u.roaster_unit_id, u.brand, u.model
      from public.team t
      join public.companies c on c.company_id = t.company_id and not coalesce(c.is_demo, false)
      join public.roaster_units u on u.company_id = t.company_id
     where t.auth_user_id is not null
       and coalesce(t.is_active, true)
       and u.brand is not null and u.model is not null
     order by t.company_id, t.auth_user_id::text, u.roaster_unit_id
  loop
    perform set_config('request.jwt.claims',
                       json_build_object('sub', r.user_id, 'role', 'authenticated')::text, true);
    if r.company_id in (select public.auth_roast_log_company_ids()) and not public.auth_is_demo_only() then
      v_found := true;
      exit;
    end if;
  end loop;
  perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);
  if not v_found then
    raise notice 'V4: no signed-in member who logs roasts on a roaster with a make and model; the check is skipped';
    return;
  end if;

  select u.roaster_unit_id into v_foreign
    from public.roaster_units u
   where u.company_id <> r.company_id
     and u.brand is not null and u.model is not null
   order by u.roaster_unit_id
   limit 1;

  select coalesce(sum(sample_count), 0) into v_unit0 from public.roaster_unit_smartroast_calibration
   where roaster_unit_id = r.roaster_unit_id;
  select coalesce(sum(sample_count), 0) into v_for0 from public.roaster_unit_smartroast_calibration
   where roaster_unit_id = v_foreign;
  select coalesce(sum(sample_count), 0) into v_model0 from public.roaster_model_smartroast_calibration;

  begin
    -- As the person, the row the app sends when SmartRoast catches a drop.
    perform set_config('request.jwt.claims',
                       json_build_object('sub', r.user_id, 'role', 'authenticated')::text, true);
    execute 'set local role authenticated';
    insert into public.roast_smartroast_log
      (facility_id, company_id, roaster_unit_id, event_type, source, peak_bt, cliff_rate, sensitivity_used)
    values (r.facility_id, r.company_id, r.roaster_unit_id, 'drop', 'auto', 420, -3, v_tag);
    execute format('set local role %I', v_me);
    select coalesce(sum(sample_count), 0) into v_unit1 from public.roaster_unit_smartroast_calibration
     where roaster_unit_id = r.roaster_unit_id;
    select coalesce(sum(sample_count), 0) into v_model1 from public.roaster_model_smartroast_calibration;

    -- Rows that must save and teach nothing: impossible readings, and another company's roaster.
    execute 'set local role authenticated';
    insert into public.roast_smartroast_log
      (facility_id, company_id, roaster_unit_id, event_type, source, peak_bt, cliff_rate, sensitivity_used)
    values (r.facility_id, r.company_id, r.roaster_unit_id, 'drop', 'auto', 'NaN', -3, v_tag),
           (r.facility_id, r.company_id, r.roaster_unit_id, 'drop', 'auto', 420, -100000, v_tag),
           (r.facility_id, r.company_id, coalesce(v_foreign, r.roaster_unit_id), 'drop', 'auto', 420,
            case when v_foreign is null then 5 else -3 end, v_tag);
    begin
      insert into public.roaster_model_smartroast_calibration (brand, model, event_type, sample_count)
      values (v_tag, v_tag, 'drop', 1);
      v_direct := 'it was let in';
    exception when insufficient_privilege then
      v_direct := 'refused';
    end;
    execute format('set local role %I', v_me);
    select count(*) into v_saved from public.roast_smartroast_log where sensitivity_used = v_tag;
    select coalesce(sum(sample_count), 0) into v_unit2 from public.roaster_unit_smartroast_calibration
     where roaster_unit_id = r.roaster_unit_id;
    select coalesce(sum(sample_count), 0) into v_for2 from public.roaster_unit_smartroast_calibration
     where roaster_unit_id = v_foreign;
    select coalesce(sum(sample_count), 0) into v_model2 from public.roaster_model_smartroast_calibration;

    raise exception '%', c_rollback;
  exception when raise_exception then
    if sqlerrm is distinct from c_rollback then
      raise;
    end if;
  end;
  perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);

  if v_saved is distinct from 4 then
    raise exception 'V4: % of 4 rows were saved', v_saved;
  end if;
  if v_unit1 is distinct from v_unit0 + 1 or v_model1 is distinct from v_model0 + 1 then
    raise exception 'V4: an automatic catch did not teach once (roaster % to %, model % to %)',
      v_unit0, v_unit1, v_model0, v_model1;
  end if;
  if v_unit2 is distinct from v_unit1 or v_model2 is distinct from v_model1 or v_for2 is distinct from v_for0 then
    raise exception 'V4: an impossible reading or another company''s roaster changed the averages';
  end if;
  if v_direct is distinct from 'refused' then
    raise exception 'V4: a signed-in person could write the shared averages directly';
  end if;
  if exists (select 1 from public.roast_smartroast_log where sensitivity_used = v_tag) then
    raise exception 'V4: the check''s rows survived the rollback';
  end if;
  if v_foreign is null then
    raise notice 'V4: no other company has a roaster here, so that case was not tried';
  end if;

  raise notice 'smartroast: an automatic catch is saved and teaches; the shared averages stay closed';
end
$behaviour$;

notify pgrst, 'reload schema';

commit;
