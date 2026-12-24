-- the roast plan self check covers locations with no plan
--
-- WHAT WAS WRONG
--  public.roast_plan_reconcile() is the roast plan's hourly self-check (pg_cron, :35, prod
--  only). For each location it compares the stored plan (roast_plan) with the live
--  computation (roast_plan_verify) and recomputes the ones that disagree. But its recipe
--  loop picks the locations to check out of the stored plan itself:
--
--      for r in select distinct facility_id from public.roast_plan
--
--  So a location whose stored rows have all gone, or that never had any, is never checked.
--  That is the case a self-check most needs to catch: an emptied plan shows the roast page
--  nothing to roast, and nothing else notices. The origin loop in the same function already
--  reads public.facilities for exactly this reason (20261026000020), and its comment says
--  the recipe loop's blind spot "is tracked separately". This is that.
--  Prod, read-only, 2026-12-23: 6 locations, 4 with a stored plan. All 6 agree with the
--  live computation today, so the 2 the loop skips hide no drift; they have no live plan.
--
-- WHAT THIS DOES
--  The recipe loop reads public.facilities, as the origin loop does. Nothing else in the
--  loop changes. roast_plan_verify already compares with a full outer join, so a location
--  with no stored rows but a live plan reports every recipe as missing; the reconcile then
--  writes a roast_plan_drift row (plan_age_s NULL, as there is no stored plan to be old)
--  and recomputes it. A location with neither reports nothing, as before.
--  The origin loop's comment that called the blind spot open is brought up to date. Two
--  exact-once replacements on the live text, never retyped. The schedule, grants, owner,
--  security and search_path are unchanged.
--  Cost on prod: 2 more verify calls an hour, about 0.7 s each.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 and records the attributes. The md5 pin was checked
--  against prod on 2026-12-23 and matches.
--  V1 raises unless the new body is exactly the old one with the two replacements (md5),
--  the old roast_plan loop is gone, and both loops read facilities. V2 raises unless
--  security, search_path, owner, volatility and grants are unchanged and there is still one
--  overload.
--  V3 runs the reconcile for real and raises unless every location agrees afterwards. It
--  runs it a second time before raising, because a write that lands between the reconcile
--  and the check makes a location disagree until the next drain pass, and that is not drift.
--  V4 is the behaviour itself. Inside a savepoint that is always rolled back, it empties
--  the stored plan of the location with the most rows, runs the reconcile, and raises
--  unless the plan came back, agrees with the live computation, and exactly one drift row
--  with no plan age was written for it. After the rollback it raises unless that plan is
--  still there and no drift row from the control is left. It takes that location's plan
--  lock (the one roast_plan_recompute takes) BEFORE the delete. Without it, a drain pass
--  (every minute on prod) recomputing the same location at that moment either deadlocks
--  with the control, and Postgres kills the drain's whole pass, or deletes first, so its
--  fresh rows survive the control's delete and V4 fails for no reason. Both were
--  reproduced in review on the local rehearsal below; with the lock first, both pass.
--  Rehearsed 2026-12-23 on a throwaway local PostgreSQL 17 holding the live text (its md5
--  matched the pin) beside stub plan functions, with one location whose stored rows were
--  gone: the old function repaired nothing and wrote no drift row; this file rebuilt it,
--  wrote one drift row with no plan age, and V1 to V4 passed. Against the unchanged
--  function V1, V3 and V4 each raised (control).
--  Staging 2026-12-23: the same md5, 3 locations, 2 with a stored plan, no pg_cron. Not
--  dry-run there (this file is begin ... commit, and staging was too loaded to answer a
--  single verify call that day). 20261026000012's backfill already proved that a
--  recompute leaves every location in agreement, which is what V3 relies on.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive with the two
--  replacements swapped, asserting each new text is found exactly once.

begin;
set local lock_timeout = '5s';

-- P1. Preconditions: the function is the text this derives from.
do $pre$
begin
  if to_regprocedure('public.roast_plan_reconcile()') is null then
    raise exception 'P1: public.roast_plan_reconcile() is missing';
  end if;
  if to_regprocedure('public.roast_plan_verify(text)') is null
     or to_regprocedure('public.roast_plan_recompute(text)') is null then
    raise exception 'P1: roast_plan_verify(text) or roast_plan_recompute(text) is missing';
  end if;
  -- 20261026000020's text, as on prod 2026-12-23.
  if (select md5(p.prosrc) from pg_proc p
       where p.oid = 'public.roast_plan_reconcile()'::regprocedure)
     is distinct from 'bc73eb0befbf5194e3c2102c8fb1f03f' then
    raise exception 'P1: roast_plan_reconcile is not the text this migration derives from';
  end if;
  perform set_config('strata.cc256_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile,
                                       coalesce(p.proacl::text, 'default'))
                        from pg_proc p
                       where p.oid = 'public.roast_plan_reconcile()'::regprocedure),
                     true);
end
$pre$;

-- 1. The recipe loop reads every location, not the stored plan.
do $derive$
declare
  v_def   text := pg_get_functiondef('public.roast_plan_reconcile()'::regprocedure);
  v_src   text := (select p.prosrc from pg_proc p
                    where p.oid = 'public.roast_plan_reconcile()'::regprocedure);
  v_old1  text := E'  for r in select distinct facility_id from public.roast_plan\n';
  v_new1  text := E'  -- Iterates `facilities`, NOT roast_plan, for the same reason as the origin\n'
               || E'  -- loop below: a facility whose stored rows have all gone, or that never had\n'
               || E'  -- any, is exactly the case this pass has to catch (cc-256, 2026-12-23).\n'
               || E'  for r in select facility_id from public.facilities\n';
  v_old2  text := E'  -- that iterates its own output cannot see it. (The roast_plan loop above\n'
               || E'  -- still has that blind spot; it is tracked separately rather than changed\n'
               || E'  -- here, because widening it is a behaviour change this migration did not\n'
               || E'  -- set out to make.)\n';
  v_new2  text := E'  -- that iterates its own output cannot see it. The roast_plan loop above\n'
               || E'  -- reads `facilities` too, since 2026-12-23.\n';
  v_hits1 int;
  v_hits2 int;
begin
  v_hits1 := (length(v_def) - length(replace(v_def, v_old1, ''))) / length(v_old1);
  v_hits2 := (length(v_def) - length(replace(v_def, v_old2, ''))) / length(v_old2);
  if v_hits1 <> 1 or v_hits2 <> 1 then
    raise exception 'roast_plan_reconcile: the recipe loop was found % times and the blind-spot comment % times, expected exactly 1 each',
      v_hits1, v_hits2;
  end if;
  -- What the body must read afterwards: the old body with exactly these two replacements.
  perform set_config('strata.cc256_want',
                     md5(replace(replace(v_src, v_old1, v_new1), v_old2, v_new2)), true);
  execute replace(replace(v_def, v_old1, v_new1), v_old2, v_new2);
end
$derive$;

-- Verify, against the function as it now stands.
do $verify$
declare
  v_src    text;
  v_before text := current_setting('strata.cc256_attrs', true);
  v_want   text := current_setting('strata.cc256_want', true);
  v_after  text;
  v_n      int;
begin
  select p.prosrc into v_src from pg_proc p
   where p.oid = 'public.roast_plan_reconcile()'::regprocedure;
  if v_src is null then
    raise exception 'V0: roast_plan_reconcile is gone after the rewrite';
  end if;
  if coalesce(v_before, '') = '' or coalesce(v_want, '') = '' then
    raise exception 'V0 control: the old attributes or the wanted body were never recorded, so V1 and V2 prove nothing';
  end if;

  -- V1. The recipe loop reads facilities, the old loop is gone, and nothing else moved.
  --     Raises on the old text, whose recipe loop read roast_plan.
  if position('select distinct facility_id from public.roast_plan' in v_src) <> 0 then
    raise exception 'V1: the recipe loop still picks its locations out of roast_plan';
  end if;
  select count(*) into v_n
    from regexp_matches(v_src, 'for r in select facility_id from public\.facilities', 'g');
  if v_n <> 2 then
    raise exception 'V1: expected both loops to read facilities, found % that do', v_n;
  end if;
  if md5(v_src) is distinct from v_want then
    raise exception 'V1: the rewritten body is not the old one with exactly the two replacements';
  end if;

  -- V2. Attributes and grants unchanged, one overload.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p
   where p.oid = 'public.roast_plan_reconcile()'::regprocedure;
  if v_after is distinct from v_before then
    raise exception 'V2: the rewrite changed roast_plan_reconcile''s security, search_path, owner, volatility or grants (was %, now %)',
      v_before, v_after;
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'roast_plan_reconcile';
  if v_n <> 1 then
    raise exception 'V2: there are % roast_plan_reconcile overloads; the hourly job may run the wrong one', v_n;
  end if;

  raise notice 'roast_plan_reconcile: the recipe loop reads every location';
end
$verify$;

-- V3. Run it for real. Every location, with a stored plan or not, must agree afterwards.
do $run$
declare
  v_fixed int;
  v_bad   int;
  v_fac   int;
  v_try   int := 0;
begin
  loop
    v_try := v_try + 1;
    v_fixed := public.roast_plan_reconcile();
    raise notice 'V3: reconcile pass % repaired % location(s)', v_try, v_fixed;

    select count(*), coalesce(sum(x.c), 0) into v_fac, v_bad
      from (select (select count(*) from public.roast_plan_verify(f.facility_id)) as c
              from public.facilities f) x;
    -- A second pass only for a write that landed between the reconcile and this check.
    exit when v_bad = 0 or v_try >= 2;
  end loop;

  if v_bad <> 0 then
    raise exception 'V3: the reconcile ran twice but % disagreement(s) remain across % location(s)',
      v_bad, v_fac;
  end if;
  raise notice 'V3: all % location(s) agree with the live computation', v_fac;
end
$run$;

-- V4. The blind spot itself: an emptied plan is found and rebuilt. Always rolled back.
do $control$
declare
  v_fac      text;
  v_before   int;
  v_drift_hw bigint;
  v_back     int;
  v_bad      int;
  v_no_age   int;
  c_rollback constant text := 'cc-256 control: rolled back on purpose';
begin
  select p.facility_id, count(*) into v_fac, v_before
    from public.roast_plan p
   group by p.facility_id
   order by count(*) desc, p.facility_id
   limit 1;
  if v_fac is null then
    raise notice 'V4 skipped: no location has a stored roast plan to empty';
    return;
  end if;
  select coalesce(max(d.id), 0) into v_drift_hw from public.roast_plan_drift d;

  -- A block with an exception handler is a savepoint: everything in it is undone when the
  -- deliberate raise below is caught. Variables keep what they were given.
  begin
    -- The plan's lock first, as roast_plan_recompute takes it, so a drain already
    -- recomputing this location finishes before the delete and cannot deadlock with it.
    -- Taken inside the savepoint, so the rollback below releases it.
    perform pg_advisory_xact_lock(hashtext('roast_plan_fresh:' || v_fac));
    delete from public.roast_plan where facility_id = v_fac;
    perform public.roast_plan_reconcile();

    select count(*) into v_back from public.roast_plan where facility_id = v_fac;
    select count(*) into v_bad from public.roast_plan_verify(v_fac);
    -- The recipe loop's row has no plan age (there was no stored plan to be old). An origin
    -- row, from a write racing this check, would carry one, so it is not counted.
    select count(*) into v_no_age
      from public.roast_plan_drift d
     where d.facility_id = v_fac and d.id > v_drift_hw and d.plan_age_s is null;

    raise exception '%', c_rollback;
  exception when raise_exception then
    if sqlerrm is distinct from c_rollback then
      raise;
    end if;
  end;

  if v_back is null then
    raise exception 'V4: the control never reached its checks';
  end if;
  if v_back = 0 then
    raise exception 'V4: the reconcile left the emptied plan of % empty (it had % rows); the blind spot is still open',
      v_fac, v_before;
  end if;
  if v_bad <> 0 then
    raise exception 'V4: the rebuilt plan of % has % disagreement(s) with the live computation', v_fac, v_bad;
  end if;
  if v_no_age <> 1 then
    raise exception 'V4: expected one drift row with no plan age for %, found %', v_fac, v_no_age;
  end if;

  -- The control left nothing behind.
  if not exists (select 1 from public.roast_plan where facility_id = v_fac) then
    raise exception 'V4: after the rollback the plan of % is empty', v_fac;
  end if;
  if exists (select 1 from public.roast_plan_drift d where d.facility_id = v_fac and d.id > v_drift_hw) then
    raise exception 'V4: the control''s drift row for % survived the rollback', v_fac;
  end if;

  raise notice 'V4: emptying the plan of % (% rows) was found and rebuilt (% rows), then rolled back',
    v_fac, v_before, v_back;
end
$control$;

notify pgrst, 'reload schema';

commit;
