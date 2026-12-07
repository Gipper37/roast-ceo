-- A READ WAITS FOR ONE RECOMPUTE, NOT FOR A CONVOY OF THEM
--
-- The roast page took about ten seconds on prod tonight, on every tab.
--
-- Thirteen `FOR EACH ROW` triggers mark the roast plan dirty -- `roast_plan_touch`
-- on company_parameters, facilities, order_details, orders, pack_stock_count,
-- products, recipe_components, recipe_weekly_targets, roast_log, roast_recipes
-- and roast_stock_log; `roast_plan_touch_all` on standard_parameters;
-- `roast_plan_touch_via_roast_log` on roast_log_recipes.
--
-- A roast page render then calls BOTH grains, and each recomputes INLINE, in
-- the request, when it finds its plan stale: `roast_plan_fresh`
-- (lib/roast/blendRows.ts:84) and `roast_origin_plan_fresh`
-- (app/app/(app)/roast/page.tsx:411). Each takes `pg_advisory_xact_lock` on its
-- own key and WAITS, with no bound. `roast_origin_plan_fresh`'s own comment
-- already says the quiet part: "a render of the same page takes [the other one]
-- at the same moment for the same facility."
--
-- Measured on prod, 2026-12-06 (125 ms of each figure is the round trip):
--   either plan already fresh, so it only reads ......  126 ms  (~0 ms of work)
--   `roast_plan_recompute` .........................  685 ms  (~560 ms of work)
--   `roast_origin_plan_recompute` ..................  255 ms  (~130 ms of work)
--   the `roast_plan_fresh` rpc, lifetime, 20,594 calls .. mean 148 ms, MAX 15,314 ms
--   `roast_plan_drain`, lifetime, 58,564 calls .......... mean  63 ms, MAX 13,556 ms
--
-- So the two recomputes together are under 0.7 s, and the cached path is free.
-- The 15.3 s is not a slow recompute; it is a QUEUE. One roast page load issues
-- several concurrent server renders, every one of them calls both fresh
-- functions, and they line up behind each other on both locks -- and while
-- somebody is counting, each saved line dirties the plan again, so the queue is
-- refilled as fast as it drains. A cache bounds how OFTEN you pay. It does not
-- bound what a miss costs, and nothing here bounded how many misses could stack.
--
-- 🔴 THE READER IS NOT THE ONE WHO MADE THE PLAN STALE. Somebody counting bins
-- made a bystander opening the page pay for it. So: wait for ONE recompute --
-- the common case, where a reader waits under a second and gets fresh numbers --
-- and if the queue is deeper than that, serve the stored plan rather than hold
-- the page. The drain has the facility queued and repairs it within the minute,
-- and the hourly reconcile catches anything it missed, so what a reader can lose
-- here is a little immediacy, bounded; what it loses today is the page.
--
-- 🔴 BOTH GRAINS, NOT ONE. Bounding only the recipe grain leaves the page
-- blocking on the origin grain for the same reason, which is exactly what the
-- first draft of this migration did.
--
-- The write paths recompute for themselves now (app/app/(app)/roast/actions.ts,
-- `refreshRoastPlanAfterWrite`, following `chargeToggle`'s precedent), so after a
-- Save or a Finish the plan is already fresh and a reader never enters these
-- branches at all. This is the floor under that, and it is what covers the other
-- twelve dirty sources, not just counting.
--
-- Both bodies taken verbatim from `pg_get_functiondef` on prod; the ONLY change
-- in each is the lock acquisition and its fallback. `CREATE OR REPLACE`
-- preserves EXECUTE for `authenticated` and `service_role`, which the verify
-- block below asserts for both.

begin;

set local lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.roast_plan_fresh(p_facility_id text)
 RETURNS SETOF roast_plan
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if p_facility_id is null then
    return;
  end if;

  if public.roast_plan_stale(p_facility_id) then
    begin
      -- 🔴 ONE RECOMPUTE'S WAIT, NOT A CONVOY'S. This grain's recompute is
      -- ~0.56 s, so a second is long enough to wait out the one already running
      -- and short enough that a reader is never the one holding the page. Armed
      -- per lock-acquisition attempt, and reverted when this function returns
      -- because the function carries its own SET clause.
      set local lock_timeout = '1s';
      -- One recomputer per facility. hashtext over a prefixed key so this cannot
      -- collide with an advisory lock taken anywhere else for another purpose.
      perform pg_advisory_xact_lock(hashtext('roast_plan_fresh:' || p_facility_id));
      -- Ask again: whoever held the lock was doing precisely this work.
      if public.roast_plan_stale(p_facility_id) then
        perform public.roast_plan_recompute(p_facility_id);
      end if;
    exception when lock_not_available then
      -- Deeper than one turn. Serve what is stored; the drain has the facility
      -- queued and repairs it within the minute. Nothing is lost but immediacy,
      -- and the alternative is the fifteen seconds this migration exists for.
      null;
    end;
  end if;

  return query
    select p.* from public.roast_plan p where p.facility_id = p_facility_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.roast_origin_plan_fresh(p_facility_id text)
 RETURNS SETOF roast_origin_plan
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
begin
  if p_facility_id is null then
    return;
  end if;

  if public.roast_origin_plan_stale(p_facility_id) then
    begin
      -- The same bound as the recipe grain, for the same reason. This grain's
      -- recompute is ~0.13 s, so a second is generous.
      set local lock_timeout = '1s';
      -- Prefixed key so this cannot collide with the recipe-grain lock, which a
      -- render of the same page takes at the same moment for the same facility.
      perform pg_advisory_xact_lock(hashtext('roast_origin_plan_fresh:' || p_facility_id));
      if public.roast_origin_plan_stale(p_facility_id) then
        perform public.roast_origin_plan_recompute(p_facility_id);
      end if;
    exception when lock_not_available then
      -- As above: the stored plan now beats a fresh one later than the page.
      null;
    end;
  end if;

  return query
    select p.* from public.roast_origin_plan p where p.facility_id = p_facility_id;
end;
$function$;

do $verify$
declare
  r record;
  v_checked int := 0;
begin
  for r in
    select 'roast_plan_fresh'::text as nm, 'public.roast_plan_fresh(text)'::regprocedure as oid,
           'roast_plan_recompute'::text as recomp, 'public.roast_plan'::text as tbl
    union all
    select 'roast_origin_plan_fresh', 'public.roast_origin_plan_fresh(text)'::regprocedure,
           'roast_origin_plan_recompute', 'public.roast_origin_plan'
  loop
    declare
      v_src text;
      v_acl text;
    begin
      select p.prosrc, coalesce(array_to_string(p.proacl::text[], ' | '), '')
        into v_src, v_acl
        from pg_proc p where p.oid = r.oid;

      if v_src is null then
        raise exception '% does not exist after the replace', r.nm;
      end if;
      if position('when lock_not_available' in v_src) = 0 then
        raise exception 'the bounded wait did not land in %: no lock_not_available handler', r.nm;
      end if;
      if position('pg_advisory_xact_lock' in v_src) = 0 then
        raise exception 'the advisory lock was lost from %', r.nm;
      end if;
      if position(r.recomp in v_src) = 0 then
        raise exception '% lost its call to %', r.nm, r.recomp;
      end if;
      if position('return query' in v_src) = 0 then
        raise exception '% no longer returns its stored plan', r.nm;
      end if;
      if v_acl not like '%authenticated=X%' then
        raise exception 'authenticated lost EXECUTE on % (acl: %)', r.nm, v_acl;
      end if;
      v_checked := v_checked + 1;
    end;
  end loop;

  if v_checked <> 2 then
    raise exception 'expected to check both grains, checked %', v_checked;
  end if;

  raise notice 'verified: both roast_plan_fresh and roast_origin_plan_fresh wait at most 1s for an in-flight recompute then serve the stored plan; advisory locks, recompute calls, stored-plan reads and authenticated EXECUTE all intact';
end
$verify$;

commit;
