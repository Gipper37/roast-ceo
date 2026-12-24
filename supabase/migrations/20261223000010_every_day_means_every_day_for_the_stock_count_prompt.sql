-- every day means every day for the stock count prompt
--
-- WHAT WAS WRONG
--  Configuration > Parameters offers three answers to "Ask for a roasted-stock count":
--  Never, Weekly and Every day (stock_count_prompt = 'off' / 'weekly' / 'daily').
--  public.stock_count_status reads that setting but only ever acts on 'off'. The period it
--  asks about is set by
--
--      case when flags.escalated then flags.local_today else flags.rws end as pstart
--
--  so with Every day chosen the period is still the roast week. One count or one "Not now"
--  clears the prompt until the next roast week starts, exactly as Weekly does.
--  The first version (20260926000011) had `case when wk.cadence = 'daily' then
--  wk.local_today else wk.rws end`. 20260926000012 moved the period onto the escalation, so
--  that a count could end an escalation, and the daily branch was dropped with no word
--  about it. 20261025000002 copied that forward and is the live text on prod and staging.
--
-- WHAT THIS DOES
--  The period is today when the setting is Every day, as well as when the estimate has
--  escalated:
--
--      case when flags.cadence = 'daily' or flags.escalated then flags.local_today else flags.rws end as pstart
--
--  Everything that keys on the period follows it in the same function: a count logged
--  today, a "Not now" given today (stock_count_dismissal.period_start, which the app writes
--  from period_start), and so `due`. So Every day asks once each day, and a count or a
--  "Not now" clears it for that day only. Weekly and Never are unchanged, and an escalation
--  still asks daily whatever the setting, as the threshold's help text says.
--  One exact-once replacement on the live text, never retyped. Same signature, return
--  type, security, search_path, owner, volatility and grants. stock_count_due reads this
--  function and needs no change. No data is touched.
--  No facility has the setting today (company_parameters, prod and staging, 2026-12-23:
--  0 rows for stock_count_prompt; the default is 'weekly'), so nobody's prompt changes
--  until somebody picks Every day.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 and records its attributes. The pin is the text of
--  20261025000002, and matches prod and staging, read 2026-12-23.
--  V1 raises unless the new period reads exactly as above once, the old one is gone, and
--  the body grew by exactly the replacement; V2 unless the attributes, grants and return
--  type are unchanged and there is one stock_count_status. V1 raised against the unchanged
--  function (control).
--  V3 is a probe on one facility of a non-demo company, always undone: with the setting
--  Every day, period_start is today, a "Not now" from yesterday no longer covers it, and
--  one from today clears the prompt; set back to Weekly, period_start is the roast week
--  start again (or today if that facility has escalated).
--  The whole change and every check are one statement, so a failed check undoes the
--  change whatever runs the file.
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP: P1, V1, V2
--  and V3 passed, V3 at 5cc581b9-2803-42c2-98de-0ba16ae42f8e. V3 is a real control there:
--  that facility is not escalated and its period starts 2026-12-17, the roast week start,
--  so the unchanged function would have failed V3's first check.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive with the replacement
--  swapped back, asserting the new text is found exactly once.

do $cc108$
declare
  v_fn     regprocedure := to_regprocedure('public.stock_count_status(text)');
  v_old    text := 'case when flags.escalated then flags.local_today else flags.rws end as pstart';
  v_new    text := 'case when flags.cadence = ''daily'' or flags.escalated then flags.local_today else flags.rws end as pstart';
  v_def    text;
  v_hits   int;
  v_src    text;
  v_len    int;
  v_before text;
  v_after  text;
  v_n      int;
  v_fac    text;
  v_co     text;
  r        record;
begin
  -- Bounded waits, unless whoever runs this already set one.
  if current_setting('lock_timeout') = '0' then
    perform set_config('lock_timeout', '5s', true);
  end if;

  -- P1. The function is the text this derives from. Record what must not move.
  if v_fn is null then
    raise exception 'P1: public.stock_count_status(text) is missing';
  end if;
  select md5(p.prosrc), length(p.prosrc),
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                   p.provolatile, coalesce(p.proacl::text, 'default'), pg_get_function_result(p.oid))
    into v_src, v_len, v_before
    from pg_proc p where p.oid = v_fn;
  -- 20261025000002's text, as on prod and staging 2026-12-23.
  if v_src is distinct from '1b6339a66efdeb04106d89fa5dd791c1' then
    raise exception 'P1: stock_count_status is not the text this migration derives from (md5 %)', v_src;
  end if;

  -- 1. Every day makes the period today.
  v_def  := pg_get_functiondef(v_fn);
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'stock_count_status: the period expression was found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_old, v_new);

  -- V1. The new period, once; the old one gone; nothing else moved. Raises on the old
  --     text, which has no 'daily' anywhere.
  select p.prosrc into v_src from pg_proc p where p.oid = v_fn;
  if v_src is null then
    raise exception 'V1: stock_count_status is gone after the rewrite';
  end if;
  select count(*) into v_n
    from regexp_matches(v_src, 'case when flags\.cadence = ''daily'' or flags\.escalated then flags\.local_today else flags\.rws end as pstart', 'g');
  if v_n <> 1 then
    raise exception 'V1: expected the Every day period once in stock_count_status, found %', v_n;
  end if;
  if position('case when flags.escalated then' in v_src) <> 0 then
    raise exception 'V1: the old escalation-only period is still in stock_count_status';
  end if;
  if length(v_src) - v_len <> length(v_new) - length(v_old) then
    raise exception 'V1: the body changed by % characters, expected %',
      length(v_src) - v_len, length(v_new) - length(v_old);
  end if;

  -- V2. Attributes, grants and return type unchanged; one function of the name.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                   p.provolatile, coalesce(p.proacl::text, 'default'), pg_get_function_result(p.oid))
    into v_after from pg_proc p where p.oid = v_fn;
  if v_after is distinct from v_before then
    raise exception 'V2: the rewrite changed stock_count_status''s security, search_path, owner, volatility, grants or return type (was %, now %)',
      v_before, v_after;
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'stock_count_status';
  if v_n <> 1 then
    raise exception 'V2: there are % stock_count_status functions', v_n;
  end if;

  -- V3. Behaviour, on one facility of a non-demo company (the demo guard refuses writes
  --     there), inside a block that is always undone.
  select f.facility_id, f.company_id into v_fac, v_co
    from public.facilities f
    join public.companies c on c.company_id = f.company_id
   where not coalesce(c.is_demo, false)
   order by f.facility_id
   limit 1;
  if v_fac is null then
    raise notice 'V3 skipped: no facility of a non-demo company to probe';
  else
    begin
      delete from public.company_parameters
       where parameter_id = 'stock_count_prompt' and facility_id = v_fac;
      insert into public.company_parameters (parameter_id, facility_id, company_id, value, created_by, updated_by)
      values ('stock_count_prompt', v_fac, v_co, 'daily', 'migration 20261223000010', 'migration 20261223000010');

      -- Every day: the period is today, and yesterday's "Not now" does not cover it.
      select s.* into r from public.stock_count_status(v_fac) s;
      delete from public.stock_count_dismissal
       where facility_id = v_fac and period_start in (r.local_today, r.local_today - 1);
      insert into public.stock_count_dismissal (facility_id, company_id, period_start, dismissed_by)
      values (v_fac, v_co, r.local_today - 1, 'migration 20261223000010');
      select s.* into r from public.stock_count_status(v_fac) s;
      if r.cadence is distinct from 'daily' or r.period_start is distinct from r.local_today then
        raise exception 'V3: with Every day at %, the period starts % (cadence %), not today %',
          v_fac, r.period_start, r.cadence, r.local_today;
      end if;
      if r.dismissed then
        raise exception 'V3: with Every day at %, yesterday''s "Not now" still covers today', v_fac;
      end if;

      -- A "Not now" today clears today.
      insert into public.stock_count_dismissal (facility_id, company_id, period_start, dismissed_by)
      values (v_fac, v_co, r.local_today, 'migration 20261223000010');
      select s.* into r from public.stock_count_status(v_fac) s;
      if not r.dismissed or r.due then
        raise exception 'V3: with Every day at %, a "Not now" today did not clear today (dismissed %, due %)',
          v_fac, r.dismissed, r.due;
      end if;

      -- Weekly: back to the roast week, unless this facility has escalated.
      update public.company_parameters set value = 'weekly'
       where parameter_id = 'stock_count_prompt' and facility_id = v_fac;
      select s.* into r from public.stock_count_status(v_fac) s;
      if r.cadence is distinct from 'weekly'
         or r.period_start is distinct from (case when r.escalated then r.local_today else r.roast_week_start end) then
        raise exception 'V3: with Weekly at %, the period starts % (cadence %, escalated %, roast week %)',
          v_fac, r.period_start, r.cadence, r.escalated, r.roast_week_start;
      end if;

      raise exception 'cc108_probe_undo';
    exception when others then
      if sqlerrm <> 'cc108_probe_undo' then
        raise;
      end if;
    end;
    raise notice 'V3: probed at %: Every day asks about today; Weekly asks about the roast week', v_fac;
  end if;

  raise notice 'stock_count_status: Every day now asks once each day';
end
$cc108$;

notify pgrst, 'reload schema';
