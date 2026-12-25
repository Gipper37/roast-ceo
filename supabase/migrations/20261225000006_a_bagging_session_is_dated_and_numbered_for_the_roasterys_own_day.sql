-- a bagging session is dated and numbered for the roastery's own day (cc-551)
--
-- WHAT WAS WRONG
--  Starting a bagging session (open_pack_run) took the bagged date, and the day inside the
--  lot code, from
--
--      current_date
--
--  which is the day on the database session's clock, and that is UTC for every caller. In
--  Honolulu the UTC day turns over at 2 pm, so coffee bagged after 2 pm carried tomorrow's
--  bagged date and tomorrow's lot code, on the record and on the printed label.
--  record_pack_run did the same whenever it was not told a day, and its "has not happened
--  yet" refusal used the UTC day too: after 2 pm it let tomorrow through, and east of UTC it
--  would refuse the roastery's real today.
--  Prod, read-only, 2026-12-25: 326 recorded sessions, all dated by the UTC day they were
--  opened on. 82 of them are one day late on their facility's clock; none is early or off by
--  more. create_bin_card had the same fault and 20261225000001 fixed it.
--
-- WHAT THIS DOES
--  Both functions read today on the facility's clock. The facility is the one the run is
--  already stamped with (the caller's own, from team). A person with no facility gets the
--  company's first zone by name, and UTC only if there is none: the rule the app uses in
--  lib/locale/companyToday.ts.
--  record_pack_run still takes a day it is given as it is. Only the default and the
--  not-happened-yet check move to the facility's clock.
--  One line follows from that. record_pack_run asks actor_at who was on the floor at
--  v_day::timestamptz, which is midnight UTC. With the day now right, that instant for an
--  afternoon in Honolulu would be 2 pm YESTERDAY, and the run would name yesterday's packer.
--  So with no day given, which means now, it asks about now. With a day given it asks what
--  it always asked.
--  Exact-once replacements on the live text, never retyped. SECURITY DEFINER, search_path,
--  owner, volatility and grants stay as they are.
--  NEW sessions only. No bagged date or lot code already recorded is changed: they are on
--  printed bags. No clash either: numbers come from one counter per company and day, which
--  is not touched, so a day whose first numbers went to the evening before carries on from
--  where it stands, and uq_pack_run_lot still refuses a repeat.
--  next_lot_code is unchanged. These two are its only callers and both always pass a day.
--
-- ORDER. Database only, and the app needs nothing from it. It can go out in any release.
--
-- HOW IT IS PROVED
--  P1 pins both texts. Prod and staging, read-only, 2026-12-25, the same on both:
--    open_pack_run    md5(prosrc) 25b03bcf5a3f3a4ee6c7ac671cb7ce4d, length 3785
--    record_pack_run  md5(prosrc) ede747cdf90d70c3cd5de912224131bd, length 8981
--  V1 raises unless the session's date is gone from both and each new text is there once.
--  V2 raises unless putting the old text back gives the pinned text byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged and
--  there is one function of each name.
--  Rehearsed 2026-12-25 at 23:14 UTC on a throwaway local Postgres 17 (session clock UTC)
--  holding prod's exact text of these two and next_lot_code (md5s matched), over stub tables.
--  Before, every session was dated and numbered Dec 25, whatever the facility's zone. After:
--   a facility 24 hours behind UTC: Dec 24, 261224-001. Recording for Dec 25 is refused.
--   a facility at UTC+14: Dec 26, 261226-001, not refused as the future.
--   Honolulu, where it was still Dec 25: 261225-004, carrying on after the three out.
--   two facilities with the caller in the second: the caller's own zone, not the first.
--   a person with no facility: the company's zone. A blank zone: UTC.
--   with no day given, actor_at was asked about now each time.
--  Controls: the verify block raised V1 on an unchanged function, V2 on a second edit in the
--  body and V3 on a revoked grant. A second run refuses at P1. Not run on staging.
--
-- ROLLBACK (no down file; never edit this once applied): a new migration that swaps each new
--  text below for its old one, asserting each is found exactly once.

begin;
set local lock_timeout = '5s';

create temp table _cc551_fn (
  fn text primary key, pinned text not null, attrs text
) on commit drop;
create temp table _cc551_edit (
  fn text not null, n int not null, old_text text not null, new_text text not null,
  primary key (fn, n)
) on commit drop;

insert into _cc551_fn (fn, pinned) values
  ('public.open_pack_run(text,text,text)',
   '25b03bcf5a3f3a4ee6c7ac671cb7ce4d'),
  ('public.record_pack_run(text,text,numeric,jsonb,text,date,numeric,date,text,text,text,text,jsonb)',
   'ede747cdf90d70c3cd5de912224131bd');

insert into _cc551_edit (fn, n, old_text, new_text) values
-- open_pack_run: the day waits until the facility is known.
('public.open_pack_run(text,text,text)', 1,
$old$  v_day      date := current_date;
$old$,
$new$  v_day      date;
$new$),
('public.open_pack_run(text,text,text)', 2,
$old$  select facility_id into v_facility from public.team
   where auth_user_id = auth.uid() and company_id = p_company_id limit 1;
$old$,
$new$  select facility_id into v_facility from public.team
   where auth_user_id = auth.uid() and company_id = p_company_id limit 1;

  -- cc-551: today on the facility's clock. The session's own date is UTC, which in
  -- Honolulu is tomorrow from 2 pm. No facility: the company's first zone.
  v_day := (now() at time zone coalesce(
    (select f.time_zone from public.facilities f
      where f.company_id = p_company_id and nullif(f.time_zone, '') is not null
      order by (f.facility_id = v_facility) desc nulls last, f.time_zone
      limit 1), 'UTC'))::date;
$new$),
-- record_pack_run: the same day, for the default and for the not-happened-yet check.
('public.record_pack_run(text,text,numeric,jsonb,text,date,numeric,date,text,text,text,text,jsonb)', 1,
$old$  v_day         date := coalesce(p_packed_on, current_date);
$old$,
$new$  v_today       date;
  v_day         date;
$new$),
('public.record_pack_run(text,text,numeric,jsonb,text,date,numeric,date,text,text,text,text,jsonb)', 2,
$old$  if v_day > current_date then
$old$,
$new$  select facility_id into v_facility from public.team
   where auth_user_id = auth.uid() and company_id = p_company_id limit 1;

  -- cc-551: today on the facility's clock. The session's own date is UTC, which in
  -- Honolulu is tomorrow from 2 pm. No facility: the company's first zone.
  v_today := (now() at time zone coalesce(
    (select f.time_zone from public.facilities f
      where f.company_id = p_company_id and nullif(f.time_zone, '') is not null
      order by (f.facility_id = v_facility) desc nulls last, f.time_zone
      limit 1), 'UTC'))::date;
  v_day := coalesce(p_packed_on, v_today);
  if v_day > v_today then
$new$),
('public.record_pack_run(text,text,numeric,jsonb,text,date,numeric,date,text,text,text,text,jsonb)', 3,
$old$    left join public.coffee_inventory ci on ci.origin_id = cip.origin;

  select facility_id into v_facility from public.team
   where auth_user_id = auth.uid() and company_id = p_company_id limit 1;
$old$,
$new$    left join public.coffee_inventory ci on ci.origin_id = cip.origin;

  -- cc-551: v_facility is read above now, because the day needs it.
$new$),
('public.record_pack_run(text,text,numeric,jsonb,text,date,numeric,date,text,text,text,text,jsonb)', 4,
$old$  select * into v_actor from public.actor_at(v_day::timestamptz);
$old$,
$new$  -- cc-551: with no day given the bagging is happening now, so ask about now. The
  -- day's own midnight is UTC's, which in Honolulu is 2 pm the day before.
  select * into v_actor from public.actor_at(
    case when p_packed_on is null then now() else v_day::timestamptz end);
$new$);

-- P1. Preconditions: each function is the text this derives from. Records its attributes.
do $pre$
declare
  r     record;
  v_oid regprocedure;
  v_md5 text;
begin
  for r in select * from _cc551_fn loop
    v_oid := to_regprocedure(r.fn);
    if v_oid is null then
      raise exception 'P1: % is missing', r.fn;
    end if;
    select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = v_oid;
    if v_md5 is distinct from r.pinned then
      raise exception 'P1: % is not the text this migration derives from (md5 %)', r.fn, v_md5;
    end if;
    update _cc551_fn t
       set attrs = (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                      from pg_proc p where p.oid = v_oid)
     where t.fn = r.fn;
  end loop;
end
$pre$;

-- 1. Both functions take the facility's own day.
do $derive$
declare
  f      record;
  e      record;
  v_def  text;
  v_hits int;
begin
  for f in select * from _cc551_fn loop
    v_def := pg_get_functiondef(to_regprocedure(f.fn));
    for e in select * from _cc551_edit x where x.fn = f.fn order by x.n loop
      v_hits := (length(v_def) - length(replace(v_def, e.old_text, ''))) / length(e.old_text);
      if v_hits <> 1 then
        raise exception '%: edit % was found % times, expected exactly 1', f.fn, e.n, v_hits;
      end if;
      v_def := replace(v_def, e.old_text, e.new_text);
    end loop;
    execute v_def;
  end loop;
end
$derive$;

-- Verify, against the functions as they now stand.
do $verify$
declare
  f       record;
  e       record;
  v_oid   regprocedure;
  v_src   text;
  v_after text;
  v_n     int;
begin
  select count(*) into v_n from _cc551_fn where attrs is not null;
  if v_n <> 2 then
    raise exception 'V0 control: % functions recorded, expected 2, so the checks below prove nothing', v_n;
  end if;

  for f in select * from _cc551_fn loop
    v_oid := to_regprocedure(f.fn);
    select p.prosrc into v_src from pg_proc p where p.oid = v_oid;
    if v_src is null then
      raise exception 'V0: % is gone after the rewrite', f.fn;
    end if;

    -- V1. The session's date is gone, and each new text is there exactly once.
    if position('current_date' in lower(v_src)) <> 0 then
      raise exception 'V1: % still takes a day from the session''s date', f.fn;
    end if;
    -- Undone last edit first, so each step sees the text its edit made.
    for e in select * from _cc551_edit x where x.fn = f.fn order by x.n desc loop
      v_n := (length(v_src) - length(replace(v_src, e.new_text, ''))) / length(e.new_text);
      if v_n <> 1 then
        raise exception 'V1: %: new text % is there % times, expected 1', f.fn, e.n, v_n;
      end if;
      v_src := replace(v_src, e.new_text, e.old_text);
    end loop;

    -- V2. Nothing else moved: with the old text put back it is the pinned text again.
    if md5(v_src) is distinct from f.pinned then
      raise exception 'V2: more than the day changed in %', f.fn;
    end if;

    -- V3. Attributes and grants unchanged, one function of this name.
    select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_after from pg_proc p where p.oid = v_oid;
    if v_after is distinct from f.attrs then
      raise exception 'V3: % changed security, search_path, owner, volatility or grants (was %, now %)',
        f.fn, f.attrs, v_after;
    end if;
    select count(*) into v_n from pg_proc p
     where p.pronamespace = 'public'::regnamespace
       and p.proname = (select q.proname from pg_proc q where q.oid = v_oid);
    if v_n <> 1 then
      raise exception 'V3: there are % functions with the name of %; the app could reach the old one', v_n, f.fn;
    end if;
  end loop;

  raise notice 'bagging: the bagged date and the lot code take the day on the facility''s clock';
end
$verify$;

notify pgrst, 'reload schema';

commit;
