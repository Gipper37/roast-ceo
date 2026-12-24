-- a closed pay period says its dates the way the rest of the app does
--
-- WHAT WAS WRONG
--  A change to a shift inside a closed pay period is refused by the trigger on
--  time_clock_entry, refuse_write_in_closed_pay_period() (20261123000006), with
--
--      Pay period 2026-11-01 to 2026-11-15 is closed, so these hours cannot be changed.
--      Ask an administrator to reopen it.
--
--  The two dates are raw date values, so they print the database way. The app shows the
--  message as it comes: app/app/(app)/time/actions.ts translateWrite rewords only
--  one_open_per_member and ends_after_start, and every time_clock_entry writer then returns
--  error.message. Everywhere else the app writes a period as "1 Nov – 15 Nov 2026"
--  (PayPeriodTab.tsx periodLabel: day, short month, the year once at the end).
--  Prod read-only, 2026-12-23: no pay period is closed yet, so nobody has seen it.
--
-- WHAT THIS DOES
--  The same message now reads
--
--      Pay period 1 Nov to 15 Nov 2026 is closed, so these hours cannot be changed.
--      Ask an administrator to reopen it.
--
--  Day without a leading zero, short month, the year once at the end; both years when a
--  period straddles New Year ("29 Dec 2026 to 11 Jan 2027"), as periodLabel does. 'Mon'
--  without the TM prefix is English whatever lc_time says, and each date is cast to
--  timestamp (not timestamptz) so the session time zone cannot move it a day.
--  Only the two arguments of that one RAISE change, by one exact-once replacement on the
--  live text, never retyped. Which shifts are refused, the error code (check_violation),
--  SECURITY DEFINER, the search_path, the owner and the grants stay as they are, and the
--  trigger is not touched. No app change: the new words reach the person as they are.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 and records the attributes. The md5 pin was read from prod
--  on 2026-12-23 (93a4a0c8..., 1470 characters, the text 20261123000006 wrote) and matches.
--  V1 raises unless the new arguments are there once, the old ones are gone, and the body
--  grew by exactly the difference; V2 unless security, search_path, owner, volatility and
--  grants are unchanged, there is one function of that name and its trigger is still on
--  time_clock_entry; V3 runs the two arguments, as they now stand in the body, on three
--  periods and checks the words they make.
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP: the md5
--  pin matched there too (staging carries the same text), and V1, V2 and V3 passed.
--  The whole change is one DO block, so it is atomic however the file is run, and the file
--  carries no BEGIN or COMMIT of its own. No PostgREST reload: a trigger function is not
--  part of the API.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive with the replacement
--  swapped, asserting the new text is found exactly once.

do $cc393$
declare
  v_fn     regprocedure := to_regprocedure('public.refuse_write_in_closed_pay_period()');
  v_using  text := '        using errcode = ''check_violation'';' || chr(10);
  v_old    text := '        blocking.starts_on, blocking.ends_on' || chr(10);
  v_new    text :=
       '        to_char(blocking.starts_on::timestamp,' || chr(10)
    || '                case when extract(year from blocking.starts_on) = extract(year from blocking.ends_on)' || chr(10)
    || '                     then ''FMDD Mon'' else ''FMDD Mon YYYY'' end),' || chr(10)
    || '        to_char(blocking.ends_on::timestamp, ''FMDD Mon YYYY'')' || chr(10);
  v_md5    text;
  v_len    int;
  v_before text;
  v_after  text;
  v_def    text;
  v_src    text;
  v_hits   int;
  v_n      int;
  v_from   text;
  v_to     text;
  v_cases  text[][] := array[
    array['2026-11-01', '2026-11-15', 'Pay period 1 Nov to 15 Nov 2026'],
    array['2026-11-16', '2026-11-30', 'Pay period 16 Nov to 30 Nov 2026'],
    array['2026-12-29', '2027-01-11', 'Pay period 29 Dec 2026 to 11 Jan 2027']
  ];
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. Preconditions: the function is the text this derives from. Records the attributes.
  if v_fn is null then
    raise exception 'P1: public.refuse_write_in_closed_pay_period() is missing';
  end if;
  select md5(p.prosrc), length(p.prosrc),
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_md5, v_len, v_before
    from pg_proc p where p.oid = v_fn;
  -- 20261123000006's text, as on prod 2026-12-23.
  if v_md5 is distinct from '93a4a0c83d37bcebad601881c3d9addc' then
    raise exception 'P1: refuse_write_in_closed_pay_period is not the text this migration derives from (md5 %)', v_md5;
  end if;

  -- 1. The two dates, said the way the app says them.
  v_def  := pg_get_functiondef(v_fn);
  v_hits := (length(v_def) - length(replace(v_def, v_old || v_using, ''))) / length(v_old || v_using);
  if v_hits <> 1 then
    raise exception 'refuse_write_in_closed_pay_period: the RAISE''s date arguments were found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_old || v_using, v_new || v_using);

  -- Verify, against the function as it now stands.
  select p.prosrc,
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_src, v_after
    from pg_proc p where p.oid = to_regprocedure('public.refuse_write_in_closed_pay_period()');
  if v_src is null then
    raise exception 'V0: refuse_write_in_closed_pay_period is gone after the rewrite';
  end if;

  -- V1. The new arguments once, the old ones gone, and nothing else moved. Raises on the
  --     old text, which has no to_char at all.
  v_hits := (length(v_src) - length(replace(v_src, v_new || v_using, ''))) / length(v_new || v_using);
  if v_hits <> 1 then
    raise exception 'V1: the new date arguments were found % times, expected exactly 1', v_hits;
  end if;
  if position(v_old in v_src) <> 0 then
    raise exception 'V1: the raw date arguments are still in refuse_write_in_closed_pay_period';
  end if;
  if length(v_src) - v_len <> length(v_new) - length(v_old) then
    raise exception 'V1: the body changed by % characters, expected %',
      length(v_src) - v_len, length(v_new) - length(v_old);
  end if;
  if position('Pay period % to % is closed, so these hours cannot be changed. Ask an administrator to reopen it.' in v_src) = 0
     or position('and p.state = ''closed''' in v_src) = 0
     or position('if tg_op = ''DELETE'' then return old; end if;' in v_src) = 0 then
    raise exception 'V1: the rewritten refuse_write_in_closed_pay_period is missing body that was there before';
  end if;

  -- V2. Attributes and grants unchanged, one function, and its trigger still in place.
  if v_after is distinct from v_before then
    raise exception 'V2: the rewrite changed the security, search_path, owner, volatility or grants (was %, now %)',
      v_before, v_after;
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'refuse_write_in_closed_pay_period';
  if v_n <> 1 then
    raise exception 'V2: there are % functions named refuse_write_in_closed_pay_period', v_n;
  end if;
  if not exists (select 1 from pg_trigger t
                  where t.tgfoid = v_fn
                    and t.tgrelid = 'public.time_clock_entry'::regclass
                    and t.tgname = 'time_clock_entry_respect_closed_period'
                    and t.tgenabled <> 'D') then
    raise exception 'V2: time_clock_entry_respect_closed_period no longer calls refuse_write_in_closed_pay_period';
  end if;

  -- V3. The two arguments, exactly as they now stand in the body, on three periods.
  for i in 1 .. array_length(v_cases, 1) loop
    execute 'select ' || replace(replace(rtrim(v_new, chr(10)),
                                         'blocking.starts_on', quote_literal(v_cases[i][1]) || '::date'),
                                 'blocking.ends_on', quote_literal(v_cases[i][2]) || '::date')
       into v_from, v_to;
    if format('Pay period %s to %s', v_from, v_to) is distinct from v_cases[i][3] then
      raise exception 'V3: % to % would read "Pay period % to %", expected "%"',
        v_cases[i][1], v_cases[i][2], v_from, v_to, v_cases[i][3];
    end if;
  end loop;

  raise notice 'refuse_write_in_closed_pay_period: a closed pay period now names its dates as "1 Nov to 15 Nov 2026"';
end
$cc393$;
