-- only its own company can ask when a location's weeks began (cc-561)
--
-- WHAT WAS WRONG
--  facility_week_starts(location) answers with two dates: the day the location's roast
--  week began and the day its order week began. It runs as its owner (SECURITY DEFINER),
--  never asked who was calling, and is open to every signed-in person. So with one direct
--  call to /rest/v1/rpc/facility_week_starts, a person from any company could read both
--  dates for any location whose id they could name. 20261225000002 closed the same gap in
--  the roast plan functions and left this one for its own to-do.
--
-- WHAT THIS DOES
--  Adds one condition to the function: it answers only when
--  public.roast_plan_caller_may_use(location) says yes. That helper, from
--  20261225000002, is the rule the roast plan functions already use: a signed-in person
--  only for a location of a company they belong to (auth_company_ids, so an inactive
--  membership or an expired support session counts for nothing), and a call with nobody
--  signed in when it carries no role or the service role. Anybody else gets no row, the
--  same answer an unknown location has always given. It is an empty answer and not an
--  error because the function is read in the middle of larger queries.
--  The body is the live text with one exact-once insertion. SECURITY DEFINER, the
--  search_path, the owner, volatility and grants stay as they are. EXECUTE stays with
--  authenticated: the shelf and stock count functions below run as the signed-in person.
--
--  WHO LOSES SOMETHING. Nobody using the app, which never calls this function itself.
--  Its callers in the database, read on prod and staging 2026-12-25:
--    roast_plan_recompute       refuses an outsider before it gets here (20261225000002);
--    roast_plan_drain           closed to signed-in people; the cron job has nobody
--                               signed in and passes;
--    roast_detail_by_blend, pack_shelf_counts_at_many and stock_count_open run as the
--                               reader and take the location from facilities, whose read
--                               policy is the same auth_company_ids list;
--    stock_count_rules          a trigger on stock_count, whose write policies use that
--                               same list.
--  So wherever one of them has a location to ask about, the helper says yes.
--
-- ORDER. Database only, any release, before or after the app. Needs 20261225000002 first
--  (P1 raises without it). No migration between that one and this rewrites the function.
--
-- HOW IT IS PROVED
--  P1 pins the live body by md5 (the same on prod and staging, read-only, 2026-12-25) and
--  records the attributes and every location's two dates.
--  V1 raises unless the body is the pinned text with exactly the one insertion. V2 raises
--  unless the attributes and grants are unchanged, anon and public cannot call it, and
--  there is one overload. V3 raises unless, with nobody signed in, every location still
--  gets the same two dates. V4 is the behaviour, in a savepoint that is always rolled
--  back: as a real member of one company, under the authenticated role, their own location
--  gives its row and a location of a company they are not in gives none; the service role
--  gets both. Where no such person and location exist, V4 says so and skips.
--  Rehearsed 2026-12-25 on a throwaway local PostgreSQL 17 with the live text of
--  facility_week_starts, stock_count_open, stock_count_rules and auth_company_ids, the
--  helper as 20261225000002 creates it, two companies and three locations. Before: a
--  person from one company, one with an expired support session and an inactive member
--  each read another location's dates. After: none of them did, a member still started
--  and finished their own stock count, and all three locations kept their dates with
--  nobody signed in. Broken variants (no rewrite, a check that never refuses, one that
--  refuses everybody, no helper, a helper that is wrong either way, anon let in) each
--  raised and left the function as it was. Not dry-run on staging: testers were on it.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the function with the
--  insertion taken out again, asserting it is found exactly once. That reopens the gap.

begin;
set local lock_timeout = '5s';

-- P1. Preconditions, and what must not move.
do $pre$
begin
  if to_regprocedure('public.roast_plan_caller_may_use(text)') is null then
    raise exception 'P1: public.roast_plan_caller_may_use(text) is missing; 20261225000002 creates it and must run first';
  end if;
  if to_regprocedure('public.facility_week_starts(text)') is null then
    raise exception 'P1: public.facility_week_starts(text) is missing';
  end if;
  if (select md5(p.prosrc) from pg_proc p where p.oid = 'public.facility_week_starts(text)'::regprocedure)
     is distinct from '5b75db8fea8a34b83a38ab52afae5a65' then
    raise exception 'P1: facility_week_starts is not the text this migration derives from';
  end if;

  perform set_config('strata.cc561_attrs',
    (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                      p.provolatile, coalesce(p.proacl::text, 'default'), pg_get_function_result(p.oid))
       from pg_proc p where p.oid = 'public.facility_week_starts(text)'::regprocedure),
    true);
  -- current_timestamp stands still inside a transaction, so V3 can compare the dates.
  perform set_config('strata.cc561_dates',
    (select coalesce(string_agg(concat_ws('|', f.facility_id, ws.roast_week_start, ws.orders_week_start),
                                ' ; ' order by f.facility_id), 'none')
       from public.facilities f
       cross join lateral public.facility_week_starts(f.facility_id) ws),
    true);
end
$pre$;

-- The one insertion.
do $derive$
declare
  v_def  text := pg_get_functiondef('public.facility_week_starts(text)'::regprocedure);
  v_src  text;
  v_hits int;
  c_old  constant text := E'    where f.facility_id = p_facility_id\n';
  c_new  constant text :=
       E'    where f.facility_id = p_facility_id\n'
    || E'      -- Only a location of the caller''s own company (cc-561, 2026-12-25). This\n'
    || E'      -- function runs as its owner, so before this any signed-in person could read\n'
    || E'      -- the dates of any location they could name. Anybody else gets no row. The\n'
    || E'      -- cron jobs and the service role, with nobody signed in, still get theirs.\n'
    || E'      and public.roast_plan_caller_may_use(p_facility_id)\n';
begin
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.facility_week_starts(text)'::regprocedure;
  v_hits := (length(v_def) - length(replace(v_def, c_old, ''))) / length(c_old);
  if v_hits <> 1 then
    raise exception 'facility_week_starts: the place for the check was found % times, expected exactly 1', v_hits;
  end if;
  perform set_config('strata.cc561_want', md5(replace(v_src, c_old, c_new)), true);
  execute replace(v_def, c_old, c_new);
end
$derive$;

comment on function public.facility_week_starts(text) is
  'The day this location''s roast week and order week began, in its own time zone. Answers '
  'only for a location roast_plan_caller_may_use lets the caller through for: a signed-in '
  'person''s own company, or a system call with nobody signed in. Otherwise no row '
  '(20261225000030).';

comment on function public.roast_plan_caller_may_use(text) is
  'May the caller rebuild or probe this location''s roast plan? A signed-in person: only '
  'for a location of a company they belong to (auth_company_ids). Nobody signed in, with '
  'no role or the service role (the drain, the hourly self-check, a migration): yes. '
  'Asked by roast_plan_recompute, roast_origin_plan_recompute, roast_plan_stale and '
  'roast_origin_plan_stale (20261225000002) and by facility_week_starts (20261225000030), '
  'which all run as their owner.';

-- Verify, against the function as it now stands.
do $verify$
declare
  c_fn    constant regprocedure := 'public.facility_week_starts(text)'::regprocedure;
  v_attrs text := current_setting('strata.cc561_attrs', true);
  v_dates text := current_setting('strata.cc561_dates', true);
  v_want  text := current_setting('strata.cc561_want', true);
  v_now   text;
  v_n     int;
begin
  if coalesce(v_attrs, '') = '' or coalesce(v_dates, '') = '' or coalesce(v_want, '') = '' then
    raise exception 'V0 control: the old state was never recorded, so nothing below proves anything';
  end if;

  -- V1. The pinned body with exactly the one insertion.
  select p.prosrc into v_now from pg_proc p where p.oid = c_fn;
  if position('and public.roast_plan_caller_may_use(p_facility_id)' in v_now) = 0
     or md5(v_now) is distinct from v_want then
    raise exception 'V1: facility_week_starts is not the old body with exactly the one check added';
  end if;

  -- V2. Nothing else about it moved.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                   p.provolatile, coalesce(p.proacl::text, 'default'), pg_get_function_result(p.oid))
    into v_now from pg_proc p where p.oid = c_fn;
  if v_now is distinct from v_attrs then
    raise exception 'V2: the rewrite changed more than the body (was %, now %)', v_attrs, v_now;
  end if;
  if has_function_privilege('anon', c_fn, 'execute') or has_function_privilege('public', c_fn, 'execute') then
    raise exception 'V2: anon or public can call facility_week_starts';
  end if;
  if not has_function_privilege('authenticated', c_fn, 'execute')
     or not has_function_privilege('service_role', c_fn, 'execute') then
    raise exception 'V2: authenticated or the service role lost facility_week_starts; the shelf and stock counts read it';
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'facility_week_starts';
  if v_n <> 1 then
    raise exception 'V2: expected one facility_week_starts, found %', v_n;
  end if;

  -- V3. With nobody signed in (the cron jobs), every location keeps its two dates.
  select coalesce(string_agg(concat_ws('|', f.facility_id, ws.roast_week_start, ws.orders_week_start),
                             ' ; ' order by f.facility_id), 'none')
    into v_now
    from public.facilities f
    cross join lateral public.facility_week_starts(f.facility_id) ws;
  if v_now is distinct from v_dates then
    raise exception 'V3: with nobody signed in, a location''s week dates changed or went missing (was %, now %)', v_dates, v_now;
  end if;
end
$verify$;

-- V4. The behaviour, as a real person. Always rolled back.
do $behaviour$
declare
  v_user    text;
  v_mine    text;
  v_foreign text;
  v_in      int;
  v_out     int;
  v_svc     int;
  c_rollback constant text := 'cc-561 control: rolled back on purpose';
begin
  -- A real member, one of their own company's locations, and a location of a company they
  -- hold no membership in at all.
  select t.auth_user_id::text, mine.facility_id, other.facility_id
    into v_user, v_mine, v_foreign
    from public.team t
   cross join lateral (select f.facility_id
                         from public.facilities f
                        where f.company_id = t.company_id
                        order by f.facility_id
                        limit 1) mine
   cross join lateral (select f.facility_id
                         from public.facilities f
                        where f.company_id not in (select t2.company_id
                                                     from public.team t2
                                                    where t2.auth_user_id = t.auth_user_id
                                                      and t2.company_id is not null)
                        order by f.facility_id
                        limit 1) other
   where t.auth_user_id is not null
     and coalesce(t.is_active, true)
     and t.company_id is not null
     and (t.session_expires_at is null or t.session_expires_at > now())
   order by t.company_id, t.auth_user_id::text
   limit 1;

  if v_user is null then
    raise notice 'V4: no signed-in member with another company''s location here; the person checks are skipped';
    return;
  end if;

  -- The exception handler makes this a savepoint: the role and the claims set in it are
  -- undone when the deliberate raise is caught. Variables keep what they were given.
  begin
    perform set_config('request.jwt.claims',
                       json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
    perform set_config('role', 'authenticated', true);
    select count(*) into v_in  from public.facility_week_starts(v_mine);
    select count(*) into v_out from public.facility_week_starts(v_foreign);

    perform set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
    perform set_config('role', 'service_role', true);
    select (select count(*) from public.facility_week_starts(v_mine))
         + (select count(*) from public.facility_week_starts(v_foreign)) into v_svc;

    raise exception '%', c_rollback;
  exception when raise_exception then
    if sqlerrm is distinct from c_rollback then
      raise;
    end if;
  end;

  if v_out is distinct from 0 then
    raise exception 'V4: a signed-in person still got the week dates of another company''s location';
  end if;
  if v_in is distinct from 1 then
    raise exception 'V4: a member did not get the week dates of their own location (% rows)', v_in;
  end if;
  if v_svc is distinct from 2 then
    raise exception 'V4: the service role did not get the week dates of both locations (% rows)', v_svc;
  end if;
  raise notice 'V4: a member gets their own location''s dates and nothing for another company''s; the service role gets both';
end
$behaviour$;

notify pgrst, 'reload schema';

commit;
