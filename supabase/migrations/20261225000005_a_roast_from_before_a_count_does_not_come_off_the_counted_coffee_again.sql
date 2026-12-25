-- a roast from before a count does not come off the counted coffee again (o44)
--
-- WHAT WAS WRONG
--  When somebody counts the green coffee, the number they write down already leaves out
--  everything roasted before the count. Entering one of those earlier roasts afterwards
--  must not take its coffee off a second time. deduct_one_roast had one guard for this:
--
--      roast_date < created_at::date - 1 day  ->  do nothing
--
--  It fails in two ways. It never looks at a count at all, so yesterday's roast entered
--  this afternoon, after a count this morning, comes off the counted coffee. And on a row
--  with no created_at the comparison is NULL, so the guard never fires: that was 86% of
--  roasts when it was found (staging, 2026-09-15). The insert trigger fills created_at now, but the old rows are
--  still there, and correcting one that never had its green recorded takes it off today's
--  stock.
--  _recompute_origin_lot_consumption_owner (the replay) already has the right rule: it
--  starts from the count and takes off only the roasts after it. So the wrong number stood
--  until the next replay of that coffee, and then corrected itself.
--  Prod, read-only, 2026-12-25: 11,592 roasts have no created_at (5,796 in each of two
--  facilities), every one of them before a count of its coffee. In a third facility the
--  ledger holds draws written after a person's count for roasts from before it, as recent as
--  2026-12-08. No lot is still wrong because of it: each such lot stands at its count less
--  the roasts after it, because a replay has run since. So there is no stock to repair here.
--
-- WHAT THIS DOES
--  1. _roast_is_before_count(origin, facility, when) says whether a person has counted that
--     coffee since the roast. The day a count speaks for is read as the replay reads it.
--     The Sunday "system: replay checkpoint" rows do not count: they copy the book number
--     and nobody walked the shelf, so a forgotten roast is not in them.
--  2. _name_origin_lots(...) records which lots a roast used WITHOUT touching
--     remaining_lbs: attribution_only rows, the kind 20260908000019 introduced. Same lot
--     order as _deduct_origin_fifo, capped at what each lot was bought as less everything
--     already recorded against it. The roast keeps its cost and its lot trace, and whatever
--     cannot be named goes to the reconciliation queue as before.
--  3. deduct_one_roast asks 1 for each coffee it is about to draw. Before a count: name the
--     lots, take nothing. A roast with no created_at that is NOT before a count is skipped,
--     because the replay never draws one either. Everything else is as it was.
--  A blend is judged one coffee at a time, and a borrowed coffee by the count of the group
--  its lots live in.
--
-- WHAT THIS DOES NOT CHANGE
--  A roast entered more than a day late still takes nothing off, count or no count. That is
--  the old guard, kept as it is in both this function and the replay.
--  The replay is untouched, no existing row is rewritten, and no stock figure moves when
--  this is applied.
--
-- ORDER. Database only; no app change. It can go out in any release.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5. Prod and staging, read-only, 2026-12-25: md5(pg_get_functiondef)
--  9bf0273d47b7102d74bdbdd966d78cae on both.
--  V1 raises unless each new piece is in deduct_one_roast exactly once.
--  V2 raises unless taking the pieces out gives the pinned text byte for byte.
--  V3 raises unless its security, search_path, owner, volatility and grants are unchanged.
--  V4 raises if the public or a signed-out visitor can run either new function, or if a
--  signed-in roaster cannot (deduct_one_roast runs with the roaster's own rights).
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of
--  deduct_one_roast, _deduct_origin_fifo, the replay and the roast_log trigger function
--  (deduct_one_roast's md5 matched), over stub tables with no row security. Every lot stood
--  at 100 lb and each roast used 20:
--                                                        shelf before   shelf after this
--   roasted yesterday, counted this morning, entered now       80            100
--   the same, imported                                         80            100
--   the same, no created_at, weight corrected today            80            100
--   the same, borrowed from another group's lot                80            100
--   count entered today for the day of the roast               80            100
--   a blend, one coffee counted and one not            both drawn   only the uncounted one
--   needs 170, only 150 was ever bought                         0            100, 20 lb queued
--   roasted after the count, or never counted                  80             80
--   only a system checkpoint since                             80             80
--   no created_at, never counted                               80            100
--   entered five days late                                    100            100
--  Each "after" on a counted lot is what the replay then gives; it moved none of them. The
--  first case also ran as the authenticated role. A second run refuses at P1.
--  Not run on staging: row security and the real triggers are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive deduct_one_roast with
--  the three pieces taken out, then drop the two new functions.

begin;
set local lock_timeout = '5s';

-- P1. The function is the text this derives from. Records its attributes.
do $pre$
declare
  v_fn  regprocedure := to_regprocedure('public.deduct_one_roast(text)');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: public.deduct_one_roast(text) is missing';
  end if;
  v_md5 := md5(pg_get_functiondef(v_fn));
  if v_md5 is distinct from '9bf0273d47b7102d74bdbdd966d78cae' then
    raise exception 'P1: deduct_one_roast is not the text this migration derives from (md5 %)', v_md5;
  end if;
  perform set_config('strata.o44_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = v_fn),
                     true);
end
$pre$;

-- 1. Has a person counted this coffee since the roast?
create function public._roast_is_before_count(
  p_origin_id text, p_facility_id text, p_roast_utc timestamptz, p_roast_date timestamp)
returns boolean
language plpgsql
stable
as $function$
declare
  v_tz      text;
  v_counted timestamptz;
begin
  select coalesce(nullif(f.time_zone, ''), 'UTC') into v_tz
    from public.facilities f where f.facility_id = p_facility_id;
  v_tz := coalesce(v_tz, 'UTC');
  -- An unrecognized zone reads as UTC, as in the replay; it must never stop a roast.
  begin
    perform now() at time zone v_tz;
  exception when others then
    v_tz := 'UTC';
  end;

  -- The replay's own reading of a count: the moment it was entered, or the end of the
  -- counted day if it was entered for an earlier day.
  select max(least(clc.count_at, ((clc.count_date + 1)::timestamp at time zone v_tz)))
    into v_counted
    from public.coffee_lot_count clc
    join public.coffee_inventory_purchased cip on cip.origin_purchase_id = clc.origin_purchase_id
   where cip.origin = p_origin_id
     and cip.facility_id = p_facility_id
     -- The weekly checkpoint copies the book number. Nobody looked at the shelf.
     and clc.reason is distinct from 'system: replay checkpoint';

  return coalesce(coalesce(p_roast_utc, p_roast_date at time zone v_tz) <= v_counted, false);
end;
$function$;

comment on function public._roast_is_before_count(text, text, timestamptz, timestamp) is
  'True when a person has counted this coffee since the roast, so the count already leaves the roast out. Weekly system checkpoints are not counts.';

-- 2. Record which lots a roast used, without taking anything off them.
create function public._name_origin_lots(
  p_roast_log_id text, p_origin_id text, p_facility_id text, p_lbs numeric,
  p_preferred_source text, p_roast_date timestamp,
  p_force_origin_purchase_id text default null, p_force_source_id text default null)
returns void
language plpgsql
as $function$
declare
  v_lot   record;
  v_take  numeric;
  v_named numeric := 0;
begin
  if coalesce(p_lbs, 0) <= 0 then return; end if;

  -- The same lots in the same order as _deduct_origin_fifo. The one difference is what a
  -- lot can cover: what it was bought as less what is already recorded against it, because
  -- what is left on the shelf today says nothing about a roast from before the count.
  for v_lot in
    select cip.origin_purchase_id,
           cip.amount - coalesce((
             select sum(c.lbs_consumed) from public.roast_log_lot_consumption c
              where c.origin_purchase_id = cip.origin_purchase_id), 0) as headroom
      from public.coffee_inventory_purchased cip
      left join public.shipment_received sr on sr.shipment_id = cip.shipment_id
     where cip.facility_id = p_facility_id
       and coalesce(cip.amount, 0) > 0
       and (cip.origin = p_origin_id
            or cip.origin_purchase_id = p_force_origin_purchase_id
            or (p_force_source_id is not null and cip.coffee_source_id = p_force_source_id))
       -- it is here: no paperwork, here before its paperwork, or received and not voided
       and (cip.shipment_id is null
            or cip.here_first
            or (sr.date_received is not null and coalesce(sr.voided, false) = false))
       -- and it was here on the day of the roast, unless the roaster chose this very lot
       and (cip.origin_purchase_id = p_force_origin_purchase_id
            or p_roast_date is null
            or coalesce(sr.date_received, cip.created_at::date) <= p_roast_date::date)
     order by
       case when cip.origin_purchase_id = p_force_origin_purchase_id then 0 else 1 end,
       case when p_force_source_id is not null
                 and cip.coffee_source_id = p_force_source_id then 0 else 1 end,
       case when p_preferred_source is not null
                 and cip.coffee_source_id = p_preferred_source then 0 else 1 end,
       coalesce(sr.date_received, cip.created_at::date) asc,
       cip.created_at asc
  loop
    exit when v_named >= p_lbs;
    v_take := least(v_lot.headroom, p_lbs - v_named);
    if coalesce(v_take, 0) <= 0 then continue; end if;
    insert into public.roast_log_lot_consumption
      (roast_log_id, origin_purchase_id, lbs_consumed, attribution_only)
    values (p_roast_log_id, v_lot.origin_purchase_id, v_take, true);
    v_named := v_named + v_take;
  end loop;

  -- What could not be named goes to the reconciliation queue, as for any other roast.
  perform public._record_lot_shortfall(
    p_roast_log_id, p_origin_id, p_facility_id, p_lbs, v_named);
end;
$function$;

comment on function public._name_origin_lots(text, text, text, numeric, text, timestamp, text, text) is
  'Records which lots a roast from before a count used (attribution_only rows). Never changes remaining_lbs.';

revoke all on function public._roast_is_before_count(text, text, timestamptz, timestamp) from public, anon;
revoke all on function public._name_origin_lots(text, text, text, numeric, text, timestamp, text, text) from public, anon;
grant execute on function public._roast_is_before_count(text, text, timestamptz, timestamp) to authenticated, service_role;
grant execute on function public._name_origin_lots(text, text, text, numeric, text, timestamp, text, text) to authenticated, service_role;

-- 3. deduct_one_roast asks before it draws. Three pieces go in; nothing is retyped.
do $derive$
declare
  v_fn    regprocedure := to_regprocedure('public.deduct_one_roast(text)');
  v_def   text := pg_get_functiondef(v_fn);
  -- each piece goes in directly BEFORE its marker
  v_marks text[] := array[
    '    v_borrow_home text;' || chr(10) || 'BEGIN',
    'rl2.planned_lots, rl2.planned_lot_ids, rr.roast_type',
    '        PERFORM public._deduct_origin_fifo(rl.roast_log_id, o, rl.facility_id, v_needed, v_pref, rl.roast_date, v_force, v_force_source);'];
  v_adds  text[] := array[
    '    v_home text;' || chr(10),
    'rl2.roast_date_utc, ',
    $piece$        -- o44: a count already leaves out what was roasted before it. Judge the group
        -- the lots live in, which for a borrowed coffee is not this one.
        v_home := o;
        IF v_force_source IS NOT NULL THEN
            v_home := COALESCE((SELECT cs.origin_id FROM public.coffee_source cs
                                 WHERE cs.coffee_source_id = v_force_source), o);
        ELSIF v_force IS NOT NULL THEN
            v_home := COALESCE((SELECT cip.origin FROM public.coffee_inventory_purchased cip
                                 WHERE cip.origin_purchase_id = v_force), o);
        END IF;
        IF public._roast_is_before_count(v_home, rl.facility_id, rl.roast_date_utc, rl.roast_date) THEN
            -- Record which lots it used; take nothing off the counted coffee.
            PERFORM public._name_origin_lots(rl.roast_log_id, o, rl.facility_id, v_needed, v_pref, rl.roast_date, v_force, v_force_source);
            CONTINUE;
        END IF;
        -- No entry time: the clock guard above cannot judge it, and the replay never
        -- draws one. Drawing it here would only be handed back later.
        IF rl.external_roast_id IS NULL AND rl.created_at IS NULL THEN CONTINUE; END IF;

$piece$];
  v_hits  int;
  i       int;
begin
  for i in 1 .. array_length(v_marks, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_marks[i], ''))) / length(v_marks[i]);
    if v_hits <> 1 then
      raise exception 'deduct_one_roast: marker % was found % times, expected exactly 1', i, v_hits;
    end if;
    v_def := replace(v_def, v_marks[i], v_adds[i] || v_marks[i]);
    -- the verify block takes exactly this text back out
    perform set_config('strata.o44_add' || i, v_adds[i] || v_marks[i], true);
    perform set_config('strata.o44_mark' || i, v_marks[i], true);
  end loop;
  execute v_def;
end
$derive$;

-- Verify, against the functions as they now stand.
do $verify$
declare
  v_fn     regprocedure := to_regprocedure('public.deduct_one_roast(text)');
  v_def    text := pg_get_functiondef(v_fn);
  v_before text := current_setting('strata.o44_attrs', true);
  v_after  text;
  v_add    text;
  v_new    regprocedure;
  v_n      int;
  i        int;
begin
  -- V1. Each piece is there once.
  for i in 1 .. 3 loop
    v_add := current_setting('strata.o44_add' || i, true);
    if coalesce(v_add, '') = '' then
      raise exception 'V1 control: piece % was never recorded, so V1 and V2 prove nothing', i;
    end if;
    v_n := (length(v_def) - length(replace(v_def, v_add, ''))) / length(v_add);
    if v_n <> 1 then
      raise exception 'V1: piece % is in deduct_one_roast % times, expected 1', i, v_n;
    end if;
    v_def := replace(v_def, v_add, current_setting('strata.o44_mark' || i, true));
  end loop;

  -- V2. Nothing else moved.
  if md5(v_def) is distinct from '9bf0273d47b7102d74bdbdd966d78cae' then
    raise exception 'V2: more than the three pieces changed in deduct_one_roast';
  end if;

  -- V3. Attributes and grants unchanged.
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

  -- V4. Who can run the two new functions.
  foreach v_new in array array[
    'public._roast_is_before_count(text,text,timestamptz,timestamp)'::regprocedure,
    'public._name_origin_lots(text,text,text,numeric,text,timestamp,text,text)'::regprocedure] loop
    if has_function_privilege('anon', v_new, 'execute') then
      raise exception 'V4: a signed-out visitor can run %', v_new;
    end if;
    if not has_function_privilege('authenticated', v_new, 'execute') then
      raise exception 'V4: a signed-in roaster cannot run %, so saving a roast would fail', v_new;
    end if;
  end loop;

  raise notice 'deduct_one_roast: a roast from before a count names its lots and takes nothing off';
end
$verify$;

notify pgrst, 'reload schema';

commit;
