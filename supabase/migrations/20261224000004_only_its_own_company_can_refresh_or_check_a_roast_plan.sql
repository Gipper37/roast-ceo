-- only its own company can refresh or check a roast plan (cc-1)
--
-- WHAT WAS WRONG
--  The stored roast plan (roast_plan per recipe, roast_origin_plan per origin) is read
--  through row level security, and that part was right: a signed-in person sees only the
--  rows of a company they belong to. The functions that keep the plan current are another
--  matter. Ten of them run as their owner (SECURITY DEFINER), act on whichever location
--  or company the caller names (two of them on every location), never ask who is
--  calling, and were open to every signed-in person of every company. Prod and staging,
--  read-only, 2026-12-24: all ten carried authenticated=X. With one direct call to
--  /rest/v1/rpc/<name> and another company's location id, a signed-in person could:
--
--    READ    roast_plan_verify(location) and roast_origin_plan_verify(location) return the
--            recipe ids and origin names of that location, with the stored and the live
--            figure of every plan column that differs (in stock, ordered, roasted, still
--            to roast, targets). They compute the live side as the owner, so row level
--            security never sees the caller. They answer whenever the stored plan is
--            behind, which is the minute after any roast, order or count.
--            roast_plan_stale(location) and roast_origin_plan_stale(location) say whether
--            that location has had a change since its plan was last built.
--    REFRESH roast_plan_recompute(location) and roast_origin_plan_recompute(location)
--            rebuild that location's plan on the spot, holding its plan lock: about 0.6 s
--            of the heaviest query in the database for the recipe plan (20261206000014).
--            roast_plan_drain(n) does it for every queued location.
--            roast_plan_mark_dirty(location), roast_plan_mark_company_dirty(company) and
--            roast_plan_mark_all_dirty() queue a rebuild for one location, one company or
--            every roastery at once, so the next page read at each of them pays for it.
--            roast_plan_fresh(location) and roast_origin_plan_fresh(location), which the
--            roast page reads through, also rebuilt a stale plan for whoever asked, then
--            returned nothing to an outsider because the read policy hid the rows.
--
--  20261026000012 and 20261026000013 meant some of this to be narrower: they wrote
--  "grant execute on roast_plan_drain to service_role" and revoked from public and anon.
--  But this database's default privileges hand every new function in public to
--  authenticated as well, so naming service_role narrowed nothing. 20261026000015 found
--  the same mistake on the tables and fixed it there; the functions were left.
--
-- WHAT THIS DOES
--  1. A new helper, public.roast_plan_caller_may_use(location), is the one place the rule
--     lives. A signed-in person may use a location's plan only when the location belongs
--     to a company they belong to: public.auth_company_ids(), the same list the read
--     policy on roast_plan uses, so an inactive membership or an expired support session
--     counts for nothing. A call with nobody signed in passes when it carries no role or
--     the service role: that is the per-minute drain, the hourly self-check, a migration
--     and the app's own server key. anon never passes. Nobody but the owner and the
--     service role can call the helper itself.
--  2. roast_plan_recompute and roast_origin_plan_recompute ask the helper first and refuse
--     anybody else with 42501 "You can only refresh the roast plan of your own roastery."
--  3. roast_plan_stale and roast_origin_plan_stale answer "not stale" to anybody else. So
--     roast_plan_fresh and roast_origin_plan_fresh, whose text is not touched, no longer
--     rebuild another company's plan: they skip the rebuild and return the empty list the
--     read policy always gave an outsider.
--  4. The six that nothing signed-in ever needs to call are closed to authenticated (and
--     to public and anon again, for a database whose defaults differ): roast_plan_drain,
--     roast_plan_verify, roast_origin_plan_verify, roast_plan_mark_dirty,
--     roast_plan_mark_company_dirty and roast_plan_mark_all_dirty. Their callers are the
--     cron jobs and four functions that run as the owner (roast_plan_reconcile and the
--     three roast_plan_touch trigger functions), and the owner keeps EXECUTE. The service
--     role keeps it too, as 20261026000012 intended.
--  The four changed bodies are exact-once insertions into the live text, never retyped.
--  SECURITY DEFINER, the search_path, the owner, volatility and grants of those four stay
--  as they are.
--
--  WHO LOSES SOMETHING. Nobody using the app. The app calls three of these, always for
--  the signed-in person's own location: roast_plan_fresh (lib/roast/blendRows.ts),
--  roast_origin_plan_fresh (roast/page.tsx) and roast_plan_recompute (roast/actions.ts,
--  after a charge or a count, where a refusal is logged and the save still stands). A
--  support session passes for as long as it lasts, because it is a real membership. The
--  drain and the hourly self-check run as postgres with nobody signed in and pass. Prod's
--  query statistics (read-only, 2026-12-24) show the six closed functions called by the
--  drain job and by hand, and no call through the API.
--
--  NOT CHANGED. The three roast_plan_touch functions return a trigger and cannot be called
--  directly. roast_plan_reconcile was already closed (20261026000016). roast_plan_fresh
--  and roast_origin_plan_fresh stay SECURITY INVOKER, so the read policy still scopes what
--  they return. facility_week_starts(location) still tells any signed-in person which day
--  a location's roast week and order week began; the live plan query calls it as the
--  reader, it gives two dates and nothing of the plan, and it is left for its own to-do.
--
-- ORDER. Database only, and it can go out in any release, before or after the app. The
--  app in production and the app waiting for release both call only the three functions
--  above, and only for the signed-in person's own location.
--  It builds on prod's live text of the four functions. Of the migrations not yet applied
--  that it follows (20261223000007 to 20261224000001), only 20261223000021 changes this
--  family, and it rewrites roast_plan_reconcile, which this file does not.
--
-- HOW IT IS PROVED
--  P1 pins the live text of the four functions by md5 (the same on prod and staging,
--  read-only, 2026-12-24), records their attributes and those of the six being closed,
--  and raises before anything changes if a function that does not run as its owner calls
--  one of the six, because closing them would break that caller for signed-in people.
--  V1 raises unless each of the four bodies is the pinned text with exactly its one
--  insertion (md5). V2 raises unless their security, search_path, owner, volatility and
--  grants are unchanged and each still has one overload.
--  V3 raises unless authenticated, anon and public hold no EXECUTE on the six closed
--  functions or on the helper, the owner and the service role still do, and nothing else
--  about the six moved. V4 raises unless authenticated can still execute the six the
--  roast page needs (fresh, stale and recompute, both grains), anon and public cannot,
--  and both fresh readers are still SECURITY INVOKER behind their stale check.
--  V5 is the behaviour, inside a savepoint that is always rolled back. With nobody signed
--  in, every location passes. Then, as a real member of one company (their id in
--  request.jwt.claims, as PostgREST sets it) against a location of a company they have no
--  membership in, with a change queued for both locations: the helper says no, both
--  recomputes are refused with 42501 and the plain message, and both stale checks say
--  "not stale" while they say "stale" with nobody signed in. For their own location the
--  helper says yes, both stale checks say "stale" and both recomputes run (or get as far
--  as the plan lock, which comes after the check, when the drain holds it). anon is
--  refused and the service role passes. Where no such pair of person and location
--  exists, V5 says so and skips that part. Prod has 13 signed-in members in 5 companies,
--  each with another company's location to be refused at; staging has 3 locations in 2
--  companies.
--  Rehearsed 2026-12-24 on a throwaway local PostgreSQL 17 holding the live text of all
--  sixteen roast plan functions, auth_company_ids and facility_week_starts (every md5
--  matched prod), with 20261223000021 applied first and the live plan query stood in for
--  by a table: two companies, three locations, row level security on, and the calls made
--  as the real authenticated, anon and service_role roles.
--  Before this file, a person from one company read the other's drift through both verify
--  functions, rebuilt its plan through both recomputes, both fresh readers and the drain,
--  and queued five rebuilds through the three mark functions. After it the verify, drain
--  and mark calls are "permission denied", both recomputes give the 42501 above, both
--  stale checks say false, and both fresh readers return nothing and rebuild nothing. The
--  member's own page read rebuilt and returned their plan, their direct recompute ran, a
--  signed-in save still queued the plan through roast_plan_touch and
--  roast_plan_touch_all, and the drain and the self-check ran as postgres. A person with
--  an expired support session into the other company was refused like any outsider.
--  Controls, each on a fresh copy and each leaving nothing behind: twelve broken variants
--  of this file (a body not rewritten; the six, or the helper, left open; a helper that
--  lets through any signed-in person, or anon, or refuses members, the system or the
--  service role; a check that never fires in a recompute or in a stale probe; a refusal
--  in other words) each raised at V1, V3 or V5 as intended. A changed body, and a caller
--  that does not run as its owner, raised at P1. A lost grant, an anon grant and a fresh
--  reader made SECURITY DEFINER raised at V4. With the member's plan lock held by another
--  session the file still applied, and said so.
--  Not dry-run on staging: testers were on it, and 20261223000007 onward are not there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the four functions
--  with each insertion taken out again, asserting it is found exactly once; grant execute
--  on the six closed functions to authenticated; drop function
--  public.roast_plan_caller_may_use(text). That reopens every hole above.

begin;
set local lock_timeout = '5s';

-- P1. Preconditions: everything this relies on is there, and the four functions are the
--     text this derives from.
do $pre$
declare
  r      record;
  v_bad  text;
begin
  if to_regclass('public.facilities') is null or to_regclass('public.team') is null
     or to_regclass('public.roast_plan_dirty') is null then
    raise exception 'P1: facilities, team or roast_plan_dirty is missing';
  end if;
  if to_regprocedure('public.auth_company_ids()') is null then
    raise exception 'P1: public.auth_company_ids() is missing; the helper reads a person''s companies from it';
  end if;
  if to_regprocedure('public.roast_plan_caller_may_use(text)') is not null then
    raise exception 'P1: public.roast_plan_caller_may_use(text) already exists; this migration is the one that creates it';
  end if;

  -- The four that get the check, pinned to the text on prod and staging 2026-12-24
  -- (20261206000016's, all four).
  for r in
    select *
      from (values
        ('public.roast_plan_recompute(text)',        'c2b9eebe599de4a7e7a881a151b9b687'),
        ('public.roast_origin_plan_recompute(text)', '6c7fa56c7f15c9bbcd1adbf240703000'),
        ('public.roast_plan_stale(text)',            '45b6b787a0970a9fe34cc3b83babfea3'),
        ('public.roast_origin_plan_stale(text)',     'f9afb3cc9f6947dc0018665e99975676')
      ) as t(sig, want)
  loop
    if to_regprocedure(r.sig) is null then
      raise exception 'P1: % is missing', r.sig;
    end if;
    if (select md5(p.prosrc) from pg_proc p where p.oid = r.sig::regprocedure)
       is distinct from r.want then
      raise exception 'P1: % is not the text this migration derives from', r.sig;
    end if;
    if not (select p.prosecdef from pg_proc p where p.oid = r.sig::regprocedure) then
      raise exception 'P1: % is not SECURITY DEFINER, so it is not the function this migration fences', r.sig;
    end if;
  end loop;

  -- The six that get closed, and the two readers that stay open.
  for r in
    select *
      from (values
        ('public.roast_plan_drain(integer)'),
        ('public.roast_plan_verify(text)'),
        ('public.roast_origin_plan_verify(text)'),
        ('public.roast_plan_mark_dirty(text,text)'),
        ('public.roast_plan_mark_company_dirty(text,text)'),
        ('public.roast_plan_mark_all_dirty(text)'),
        ('public.roast_plan_fresh(text)'),
        ('public.roast_origin_plan_fresh(text)')
      ) as t(sig)
  loop
    if to_regprocedure(r.sig) is null then
      raise exception 'P1: % is missing', r.sig;
    end if;
  end loop;

  -- Closing the six must not break a caller. A function that runs as its owner keeps
  -- working, because the owner keeps EXECUTE. One that runs as the signed-in person would
  -- start failing with "permission denied", so refuse before anything changes.
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text)
    into v_bad
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and not p.prosecdef
     and p.prosrc ~ '(roast_plan_(drain|verify|mark_dirty|mark_company_dirty|mark_all_dirty)|roast_origin_plan_verify)\s*\(';
  if v_bad is not null then
    raise exception 'P1: % calls a function this migration closes and does not run as its owner', v_bad;
  end if;

  -- What must not move: everything about the four, and everything but the grants of the six.
  perform set_config('strata.cc1_four',
    (select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                 p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default')),
                       ' ; ' order by p.proname)
       from pg_proc p
      where p.oid in ('public.roast_plan_recompute(text)'::regprocedure,
                      'public.roast_origin_plan_recompute(text)'::regprocedure,
                      'public.roast_plan_stale(text)'::regprocedure,
                      'public.roast_origin_plan_stale(text)'::regprocedure)),
    true);
  perform set_config('strata.cc1_six',
    (select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                 p.proowner::regrole, p.provolatile, md5(p.prosrc)),
                       ' ; ' order by p.proname)
       from pg_proc p
      where p.oid in ('public.roast_plan_drain(integer)'::regprocedure,
                      'public.roast_plan_verify(text)'::regprocedure,
                      'public.roast_origin_plan_verify(text)'::regprocedure,
                      'public.roast_plan_mark_dirty(text,text)'::regprocedure,
                      'public.roast_plan_mark_company_dirty(text,text)'::regprocedure,
                      'public.roast_plan_mark_all_dirty(text)'::regprocedure)),
    true);
end
$pre$;

-- 1. The rule, in one place.
create function public.roast_plan_caller_may_use(p_facility_id text)
returns boolean
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $function$
  select case
    -- Somebody is signed in: only a location of a company they belong to. The same list
    -- the read policy on roast_plan uses, so an inactive membership or an expired support
    -- session counts for nothing. A location that does not exist, or none at all, is not
    -- theirs either.
    when auth.uid() is not null then exists (
      select 1
        from public.facilities f
       where f.facility_id = p_facility_id
         and f.company_id in (select public.auth_company_ids())
    )
    -- Nobody is signed in. With no role at all this is the per-minute drain, the hourly
    -- self-check or a migration, and with the service role it is the app's own server
    -- key. Those keep every roastery's plan current, so any location passes. anon, or any
    -- other role without a person, does not.
    else coalesce(auth.role(), 'service_role') = 'service_role'
  end;
$function$;

comment on function public.roast_plan_caller_may_use(text) is
  'May the caller rebuild or probe this location''s roast plan? A signed-in person: only '
  'for a location of a company they belong to (auth_company_ids). Nobody signed in, with '
  'no role or the service role (the drain, the hourly self-check, a migration): yes. '
  'Asked by roast_plan_recompute, roast_origin_plan_recompute, roast_plan_stale and '
  'roast_origin_plan_stale, which all run as their owner (20261224000004).';

-- The schema default hands a new function to authenticated. Only the four functions
-- above call this, and they run as the owner.
revoke all on function public.roast_plan_caller_may_use(text) from public, anon, authenticated;
grant execute on function public.roast_plan_caller_may_use(text) to service_role;

-- 2 and 3. The check goes into the four functions, each as one insertion into its live
--          text.
do $derive$
declare
  r        record;
  v_def    text;
  v_src    text;
  v_name   text;
  v_hits   int;
  c_guard  constant text :=
       E'  -- Only a location of the caller''s own company (cc-1, 2026-12-24). This function runs\n'
    || E'  -- as its owner, so before this any signed-in person could rebuild the plan of any\n'
    || E'  -- location they could name. roast_plan_caller_may_use lets through a signed-in member\n'
    || E'  -- of the location''s company, and the callers with nobody signed in: the drain, the\n'
    || E'  -- hourly self-check, a migration and the service role.\n'
    || E'  if not public.roast_plan_caller_may_use(p_facility_id) then\n'
    || E'    raise exception ''You can only refresh the roast plan of your own roastery.''\n'
    || E'      using errcode = ''42501'';\n'
    || E'  end if;\n'
    || E'\n';
  c_probe  constant text :=
       E'  -- Only for a location of the caller''s own company (cc-1, 2026-12-24); see\n'
    || E'  -- roast_plan_caller_may_use. Anybody else is told "not stale", so the fresh reader\n'
    || E'  -- never rebuilds another company''s plan for them, and then returns nothing,\n'
    || E'  -- because the read policy hides the rows.\n'
    || E'  select public.roast_plan_caller_may_use(p_facility_id)\n'
    || E'     and exists (\n';
  c_recipe_old constant text := E'begin\n  select w.roast_week_start, w.orders_week_start\n';
  c_origin_old constant text := E'begin\n  if p_facility_id is null then\n    return 0;\n  end if;\n';
  c_stale_old  constant text := E'  select exists (\n    select 1\n      from public.roast_plan_dirty d\n';
begin
  for r in
    select *
      from (values
        ('public.roast_plan_recompute(text)',
           c_recipe_old,
           E'begin\n' || c_guard || E'  select w.roast_week_start, w.orders_week_start\n'),
        ('public.roast_origin_plan_recompute(text)',
           c_origin_old,
           E'begin\n' || c_guard || E'  if p_facility_id is null then\n    return 0;\n  end if;\n'),
        ('public.roast_plan_stale(text)',
           c_stale_old,
           c_probe || E'    select 1\n      from public.roast_plan_dirty d\n'),
        ('public.roast_origin_plan_stale(text)',
           c_stale_old,
           c_probe || E'    select 1\n      from public.roast_plan_dirty d\n')
      ) as t(sig, old_text, new_text)
  loop
    v_def := pg_get_functiondef(r.sig::regprocedure);
    select p.proname, p.prosrc into v_name, v_src from pg_proc p where p.oid = r.sig::regprocedure;
    v_hits := (length(v_def) - length(replace(v_def, r.old_text, ''))) / length(r.old_text);
    if v_hits <> 1 then
      raise exception '%: the place for the check was found % times, expected exactly 1', r.sig, v_hits;
    end if;
    -- What the body must read afterwards: the old body with exactly this one insertion.
    perform set_config('strata.cc1_want_' || v_name, md5(replace(v_src, r.old_text, r.new_text)), true);
    execute replace(v_def, r.old_text, r.new_text);
  end loop;
end
$derive$;

-- 4. The six that no signed-in caller needs. Their callers run as the owner.
revoke all on function public.roast_plan_drain(integer)                      from public, anon, authenticated;
revoke all on function public.roast_plan_verify(text)                        from public, anon, authenticated;
revoke all on function public.roast_origin_plan_verify(text)                 from public, anon, authenticated;
revoke all on function public.roast_plan_mark_dirty(text, text)              from public, anon, authenticated;
revoke all on function public.roast_plan_mark_company_dirty(text, text)      from public, anon, authenticated;
revoke all on function public.roast_plan_mark_all_dirty(text)                from public, anon, authenticated;
grant execute on function public.roast_plan_drain(integer)                   to service_role;
grant execute on function public.roast_plan_verify(text)                     to service_role;
grant execute on function public.roast_origin_plan_verify(text)              to service_role;
grant execute on function public.roast_plan_mark_dirty(text, text)           to service_role;
grant execute on function public.roast_plan_mark_company_dirty(text, text)   to service_role;
grant execute on function public.roast_plan_mark_all_dirty(text)             to service_role;

-- Verify, against the functions as they now stand.
do $verify$
declare
  r        record;
  v_four   text := current_setting('strata.cc1_four', true);
  v_six    text := current_setting('strata.cc1_six', true);
  v_want   text;
  v_now    text;
  v_n      int;
  v_ok     boolean;
begin
  if coalesce(v_four, '') = '' or coalesce(v_six, '') = '' then
    raise exception 'V0 control: the old attributes were never recorded, so V2 and V3 prove nothing';
  end if;

  -- V1. Each of the four is the pinned body with exactly its one insertion, and asks the
  --     helper. Raises on the old text, which never asked.
  v_n := 0;
  for r in
    select p.proname, p.prosrc
      from pg_proc p
     where p.oid in ('public.roast_plan_recompute(text)'::regprocedure,
                     'public.roast_origin_plan_recompute(text)'::regprocedure,
                     'public.roast_plan_stale(text)'::regprocedure,
                     'public.roast_origin_plan_stale(text)'::regprocedure)
  loop
    v_want := current_setting('strata.cc1_want_' || r.proname, true);
    if coalesce(v_want, '') = '' then
      raise exception 'V1 control: the wanted body of % was never recorded', r.proname;
    end if;
    if position('public.roast_plan_caller_may_use(p_facility_id)' in r.prosrc) = 0 then
      raise exception 'V1: % does not ask whose location it was given', r.proname;
    end if;
    if md5(r.prosrc) is distinct from v_want then
      raise exception 'V1: the rewritten body of % is not the old one with exactly its one insertion', r.proname;
    end if;
    v_n := v_n + 1;
  end loop;
  if v_n <> 4 then
    raise exception 'V1: checked % of the four functions', v_n;
  end if;

  -- V2. Nothing else about the four moved, and there is one of each.
  select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                              p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default')),
                    ' ; ' order by p.proname)
    into v_now
    from pg_proc p
   where p.oid in ('public.roast_plan_recompute(text)'::regprocedure,
                   'public.roast_origin_plan_recompute(text)'::regprocedure,
                   'public.roast_plan_stale(text)'::regprocedure,
                   'public.roast_origin_plan_stale(text)'::regprocedure);
  if v_now is distinct from v_four then
    raise exception 'V2: the rewrite changed security, search_path, owner, volatility or grants (was %, now %)',
      v_four, v_now;
  end if;
  select count(*) into v_n
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('roast_plan_recompute', 'roast_origin_plan_recompute',
                       'roast_plan_stale', 'roast_origin_plan_stale', 'roast_plan_caller_may_use');
  if v_n <> 5 then
    raise exception 'V2: expected one each of the four functions and the helper, found % in all', v_n;
  end if;

  -- V3. The six are closed to every signed-in and signed-out caller, still open to the
  --     owner and the service role, and otherwise as they were. So is the helper.
  for r in
    select p.oid, p.proname, p.proowner
      from pg_proc p
     where p.oid in ('public.roast_plan_drain(integer)'::regprocedure,
                     'public.roast_plan_verify(text)'::regprocedure,
                     'public.roast_origin_plan_verify(text)'::regprocedure,
                     'public.roast_plan_mark_dirty(text,text)'::regprocedure,
                     'public.roast_plan_mark_company_dirty(text,text)'::regprocedure,
                     'public.roast_plan_mark_all_dirty(text)'::regprocedure,
                     'public.roast_plan_caller_may_use(text)'::regprocedure)
  loop
    if has_function_privilege('authenticated', r.oid, 'execute')
       or has_function_privilege('anon', r.oid, 'execute')
       or has_function_privilege('public', r.oid, 'execute') then
      raise exception 'V3: % can still be called by authenticated, anon or public', r.proname;
    end if;
    if not has_function_privilege(r.proowner, r.oid, 'execute')
       or not has_function_privilege('service_role', r.oid, 'execute') then
      raise exception 'V3: the owner or the service role lost % (the drain, the self-check and the triggers call it)', r.proname;
    end if;
  end loop;
  select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                              p.proowner::regrole, p.provolatile, md5(p.prosrc)),
                    ' ; ' order by p.proname)
    into v_now
    from pg_proc p
   where p.oid in ('public.roast_plan_drain(integer)'::regprocedure,
                   'public.roast_plan_verify(text)'::regprocedure,
                   'public.roast_origin_plan_verify(text)'::regprocedure,
                   'public.roast_plan_mark_dirty(text,text)'::regprocedure,
                   'public.roast_plan_mark_company_dirty(text,text)'::regprocedure,
                   'public.roast_plan_mark_all_dirty(text)'::regprocedure);
  if v_now is distinct from v_six then
    raise exception 'V3: closing the six changed more than their grants (was %, now %)', v_six, v_now;
  end if;
  -- Every caller of the six runs as an owner that can still call them.
  select count(*) into v_n
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.prosrc ~ '(roast_plan_(drain|verify|mark_dirty|mark_company_dirty|mark_all_dirty)|roast_origin_plan_verify)\s*\('
     and (not p.prosecdef
          or not has_function_privilege(p.proowner, 'public.roast_plan_drain(integer)'::regprocedure, 'execute')
          or not has_function_privilege(p.proowner, 'public.roast_plan_verify(text)'::regprocedure, 'execute')
          or not has_function_privilege(p.proowner, 'public.roast_origin_plan_verify(text)'::regprocedure, 'execute')
          or not has_function_privilege(p.proowner, 'public.roast_plan_mark_dirty(text,text)'::regprocedure, 'execute')
          or not has_function_privilege(p.proowner, 'public.roast_plan_mark_company_dirty(text,text)'::regprocedure, 'execute')
          or not has_function_privilege(p.proowner, 'public.roast_plan_mark_all_dirty(text)'::regprocedure, 'execute'));
  if v_n <> 0 then
    raise exception 'V3: % function(s) that call the closed six can no longer call them', v_n;
  end if;
  select p.prosecdef and coalesce(p.proconfig::text, '') like '%search_path=%' and p.provolatile = 's'
    into v_ok
    from pg_proc p
   where p.oid = 'public.roast_plan_caller_may_use(text)'::regprocedure;
  if not coalesce(v_ok, false) then
    raise exception 'V3: the helper is not a stable SECURITY DEFINER function with its search_path pinned';
  end if;

  -- V4. The roast page still has what it reads through, and only a signed-in person or
  --     the system can reach it: that is what makes "nobody signed in" mean the system.
  for r in
    select p.oid, p.proname
      from pg_proc p
     where p.oid in ('public.roast_plan_fresh(text)'::regprocedure,
                     'public.roast_origin_plan_fresh(text)'::regprocedure,
                     'public.roast_plan_stale(text)'::regprocedure,
                     'public.roast_origin_plan_stale(text)'::regprocedure,
                     'public.roast_plan_recompute(text)'::regprocedure,
                     'public.roast_origin_plan_recompute(text)'::regprocedure)
  loop
    if not has_function_privilege('authenticated', r.oid, 'execute') then
      raise exception 'V4: authenticated lost %; the roast page reads the plan through it', r.proname;
    end if;
    if has_function_privilege('anon', r.oid, 'execute') or has_function_privilege('public', r.oid, 'execute') then
      raise exception 'V4: anon or public can call %', r.proname;
    end if;
  end loop;
  for r in
    select p.proname, p.prosecdef, p.prosrc,
           case p.proname when 'roast_plan_fresh' then 'if public.roast_plan_stale(p_facility_id) then'
                          else 'if public.roast_origin_plan_stale(p_facility_id) then' end as gate
      from pg_proc p
     where p.oid in ('public.roast_plan_fresh(text)'::regprocedure,
                     'public.roast_origin_plan_fresh(text)'::regprocedure)
  loop
    if r.prosecdef then
      raise exception 'V4: % must stay SECURITY INVOKER; the read policy is what scopes its rows', r.proname;
    end if;
    if position(r.gate in r.prosrc) = 0 then
      raise exception 'V4: % no longer rebuilds only behind its stale check, so an outsider''s read would be refused loudly instead of returning nothing', r.proname;
    end if;
  end loop;

  raise notice 'roast plan: four functions ask whose location it is, six are closed to signed-in callers';
end
$verify$;

-- V5. The behaviour. Everything it writes is inside a savepoint that is always rolled back.
do $behaviour$
declare
  v_user        text;
  v_mine        text;
  v_foreign     text;
  v_claims      text := current_setting('request.jwt.claims', true);
  v_n           int;
  v_sys_stale   boolean;
  v_in_may      boolean;
  v_in_stale    boolean;
  v_in_run      text;
  v_out_may     boolean;
  v_out_none    boolean;
  v_out_stale   boolean;
  v_out_recipe  text;
  v_out_origin  text;
  v_anon_may    boolean;
  v_svc_may     boolean;
  c_refusal     constant text := '42501 You can only refresh the roast plan of your own roastery.';
  c_busy        constant text := 'let through, then the plan lock was busy';
  c_rollback    constant text := 'cc-1 control: rolled back on purpose';
begin
  -- Nobody signed in, as this migration, the drain and the self-check run: every location
  -- passes. If this fails the plan would stop keeping itself current.
  select count(*) into v_n
    from public.facilities f
   where not public.roast_plan_caller_may_use(f.facility_id);
  if v_n <> 0 then
    raise exception 'V5: with nobody signed in, % location(s) are refused; the drain and the hourly self-check would stop', v_n;
  end if;

  -- A real member, one of their own company's locations, and a location of a company
  -- they hold no membership in at all.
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
    raise notice 'V5: no signed-in member with another company''s location here; the person checks are skipped';
    return;
  end if;

  -- A block with an exception handler is a savepoint: everything in it, the queued rows,
  -- the rebuilt plan and the plan locks, is undone when the deliberate raise below is
  -- caught. Variables keep what they were given.
  begin
    -- A change queued for both locations, later than any plan was computed.
    insert into public.roast_plan_dirty (facility_id, enqueued_at, reason)
    values (v_mine,    clock_timestamp() + interval '1 hour', 'migration 20261224000004 check'),
           (v_foreign, clock_timestamp() + interval '1 hour', 'migration 20261224000004 check');
    v_sys_stale := public.roast_plan_stale(v_foreign) and public.roast_origin_plan_stale(v_foreign)
               and public.roast_plan_stale(v_mine)    and public.roast_origin_plan_stale(v_mine);

    -- As the person.
    perform set_config('request.jwt.claims',
                       json_build_object('sub', v_user, 'role', 'authenticated')::text, true);

    v_in_may    := public.roast_plan_caller_may_use(v_mine);
    v_in_stale  := public.roast_plan_stale(v_mine) and public.roast_origin_plan_stale(v_mine);
    v_out_may   := public.roast_plan_caller_may_use(v_foreign);
    v_out_none  := public.roast_plan_caller_may_use(null)
                or public.roast_plan_caller_may_use('no such location ' || v_foreign);
    v_out_stale := public.roast_plan_stale(v_foreign) or public.roast_origin_plan_stale(v_foreign);

    begin
      perform public.roast_plan_recompute(v_foreign);
      v_out_recipe := 'it ran';
    exception when others then
      v_out_recipe := sqlstate || ' ' || sqlerrm;
    end;
    begin
      perform public.roast_origin_plan_recompute(v_foreign);
      v_out_origin := 'it ran';
    exception when others then
      v_out_origin := sqlstate || ' ' || sqlerrm;
    end;
    begin
      perform public.roast_plan_recompute(v_mine);
      perform public.roast_origin_plan_recompute(v_mine);
      v_in_run := 'it ran';
    exception
      when lock_not_available then
        -- Both functions take the plan lock only after the check, so waiting on it means
        -- the member was let through. The drain is rebuilding this location right now;
        -- that is not a refusal, and must not fail a release.
        v_in_run := c_busy;
      when others then
        v_in_run := sqlstate || ' ' || sqlerrm;
    end;

    -- No person at all: anon is refused, the service role passes.
    perform set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
    v_anon_may := public.roast_plan_caller_may_use(v_mine);
    perform set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
    v_svc_may := public.roast_plan_caller_may_use(v_foreign);

    raise exception '%', c_rollback;
  exception when raise_exception then
    if sqlerrm is distinct from c_rollback then
      raise;
    end if;
  end;
  perform set_config('request.jwt.claims', coalesce(v_claims, ''), true);

  if v_svc_may is null then
    raise exception 'V5: the control never reached its checks';
  end if;
  if not v_sys_stale then
    raise exception 'V5 control: with a change queued and nobody signed in, a stale check said "not stale", so the outsider''s "not stale" below would prove nothing';
  end if;

  -- The outsider.
  if v_out_may or v_out_none then
    raise exception 'V5: a signed-in person was let through for another company''s location, or for no location';
  end if;
  if v_out_recipe is distinct from c_refusal then
    raise exception 'V5: an outsider''s roast_plan_recompute was not refused as it should be (%)', v_out_recipe;
  end if;
  if v_out_origin is distinct from c_refusal then
    raise exception 'V5: an outsider''s roast_origin_plan_recompute was not refused as it should be (%)', v_out_origin;
  end if;
  if v_out_stale then
    raise exception 'V5: a stale check told an outsider that another company''s plan is stale, so the fresh reader would rebuild it for them';
  end if;

  -- The member, at their own location.
  if not v_in_may then
    raise exception 'V5: a member was refused their own company''s location';
  end if;
  if not v_in_stale then
    raise exception 'V5: a member''s own stale plan was reported "not stale"; their roast page would show an old plan';
  end if;
  if v_in_run is null or v_in_run not in ('it ran', c_busy) then
    raise exception 'V5: a member could not rebuild their own location''s plan (%)', v_in_run;
  end if;
  if v_in_run = c_busy then
    raise notice 'V5: the member was let through to their own plan, which the drain was rebuilding at that moment';
  end if;

  -- Nobody signed in.
  if v_anon_may then
    raise exception 'V5: anon was let through';
  end if;
  if not v_svc_may then
    raise exception 'V5: the service role was refused';
  end if;

  -- Nothing of the control is left.
  if exists (select 1 from public.roast_plan_dirty d where d.reason = 'migration 20261224000004 check') then
    raise exception 'V5: the control''s queued rows survived the rollback';
  end if;

  raise notice 'V5: an outsider is refused at both recomputes and told "not stale"; a member, the drain and the service role are not';
end
$behaviour$;

notify pgrst, 'reload schema';

commit;
