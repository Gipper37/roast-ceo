-- a bag count cannot replace the lot counts made that day in a mixed bin (cc-41)
--
-- WHAT WAS WRONG
--  When the sacks of one coffee on hand are not all one size, "20 bags" does not say how
--  much coffee there is, so guard_group_count_needs_weight refuses a count row that gives
--  bags and no weight. It had one way round it: if any lot of that coffee already had a
--  count for that day, the row went through. So counting each lot in the morning opened the
--  door for a bag count of the whole coffee in the afternoon, and the rough figure replaced
--  the exact one on the coffee's own row (bags x one size, which can invent coffee).
--  20261119000001 put that exception in on purpose, for the hours between that database
--  release and the app release after it: the app then live wrote its lot-by-lot totals with
--  no weight. It said a later migration must take it out. This is that migration.
--
-- WHY IT CAN GO NOW
--  The two places in the app that total up a lot-by-lot count (Count by lot, and Mark
--  depleted) both write the weight, in the live app as well as the next one. Prod, read-only,
--  2026-12-25: every count row since the 2026-11-19 release carries a weight (17 of 17).
--
-- ONE OTHER WRITER NEEDED THE EXCEPTION, AND NOBODY HAD NOTICED
--  record_group_count_bags (the bags box) checks for mixed sizes BEFORE it shares the count
--  out over the lots, newest first. That sharing can put coffee back on a used-up lot of
--  another size, so the bin is mixed by the time the count row is written, with no weight on
--  it. Only the exception let that row in. Taking the exception out alone would refuse an
--  ordinary count, on a bin holding one size, with a message about mixed sizes. Prod,
--  read-only, 2026-12-25: 14 of 57 coffees hold one size now and have had a lot of another
--  (all companies, demo included), so this could happen there.
--
-- WHAT THIS DOES
--  1. record_group_count_bags looks at the lots again after sharing the count out, and if
--     they are now of more than one size it records the weight it used. That weight is known
--     exactly: the bags typed x the one size that was on hand. The count is accepted and the
--     stock is the same as before. For such a coffee the screen says "Last count" in weight.
--  2. guard_group_count_needs_weight loses the exception. Mixed sizes and no weight is
--     refused, whatever was counted that day.
--
-- WHAT THIS DOES NOT CHANGE
--  A coffee whose sacks are all one size can still be counted in bags after a lot-by-lot
--  count the same day, and the later count stands: a bag count is exact there and a recount
--  is a recount. A mixed coffee can still be counted by weight, or lot by lot, any number of
--  times a day. No existing row is touched.
--
-- ORDER. Database only; no app change. It can go out in any release.
--
-- HOW IT IS PROVED
--  P1 pins both live texts by md5. Prod and staging, read-only, 2026-12-25:
--  guard_group_count_needs_weight 12e114d25a9bf6ff3f19f66fa09e1fe8,
--  record_group_count_bags 396ed1ada1801f7295c546e491d2c066, the same on both.
--  V1 raises if the guard still reads the lot counts, or lost any of its other terms.
--  V2 raises unless putting the old pieces back gives both pinned texts byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged.
--  V4 raises unless the guard still runs before a count row is written.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of both
--  functions, record_per_lot_count and the copy to the coffee's row (md5s matched), over
--  stub tables with no row security and a stand-in replay with no roasts, as a signed-in
--  person:
--                                                      before    exception only   this file
--   mixed coffee: lot count, then its total by weight  saves     saves            saves
--   then a bags-only row the same day                  REPLACES  refused          refused
--     what the coffee's row says afterwards            20 bags   2,536 lb         2,536 lb
--   bags box on the mixed coffee                       refused   refused          refused
--   bags box, one size on hand, spills onto a
--     used-up lot of another size                      saves     REFUSED          saves
--   one size: lot count, then the bags box             saves     saves            saves
--  A second run refuses at P1. Not run on staging: row security, the real replay and the
--  other triggers are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive both functions with the
--  replacements below reversed.

begin;
set local lock_timeout = '5s';

-- P1. Both functions are the text this derives from. Records their attributes.
do $pre$
declare
  v_guard regprocedure := to_regprocedure('public.guard_group_count_needs_weight()');
  v_bags  regprocedure := to_regprocedure('public.record_group_count_bags(text,text,date,numeric,text,text)');
begin
  if v_guard is null or v_bags is null then
    raise exception 'P1: guard_group_count_needs_weight or record_group_count_bags is missing';
  end if;
  if md5(pg_get_functiondef(v_guard)) is distinct from '12e114d25a9bf6ff3f19f66fa09e1fe8' then
    raise exception 'P1: guard_group_count_needs_weight is not the text this migration derives from (md5 %)',
      md5(pg_get_functiondef(v_guard));
  end if;
  if md5(pg_get_functiondef(v_bags)) is distinct from '396ed1ada1801f7295c546e491d2c066' then
    raise exception 'P1: record_group_count_bags is not the text this migration derives from (md5 %)',
      md5(pg_get_functiondef(v_bags));
  end if;
  perform set_config('strata.cc41_attrs',
    (select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                 p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default')),
                       ' ; ' order by p.proname)
       from pg_proc p where p.oid in (v_guard, v_bags)), true);
end
$pre$;

-- Three exact replacements, each found exactly once. Nothing else is retyped.
do $derive$
declare
  v_fns  regprocedure[] := array[
    'public.record_group_count_bags(text,text,date,numeric,text,text)'::regprocedure,
    'public.guard_group_count_needs_weight()'::regprocedure,
    'public.guard_group_count_needs_weight()'::regprocedure];
  v_olds text[] := array[
$old1$    GET DIAGNOSTICS v_lots = ROW_COUNT;

    INSERT INTO public.coffee_inventory_history
$old1$,
$old2$    v_anchored boolean;
$old2$,
$old3$    -- 🔴 MIXED, AND NO WEIGHT. Allowed only if the LOT LAYER WAS ALREADY
    -- ANCHORED at this date, because then the group figure is a roll-up of
    -- counts that really happened. Both per-lot writers call
    -- record_per_lot_count first and insert their roll-up at the same date, so
    -- they pass; the group-bag two-step inserts BEFORE it anchors, so it does
    -- not. 🔴 THIS TERM IS A WINDOW MEASURE WITH A KNOWN HOLE -- a per-lot
    -- count and a group bag count on the same bin on the same day slips
    -- through it. A follow-up migration drops it once the frontend is promoted
    -- and the roll-ups carry their own weight.
    SELECT EXISTS (
      SELECT 1
        FROM public.coffee_lot_count clc
        JOIN public.coffee_inventory_purchased cip
          ON cip.origin_purchase_id = clc.origin_purchase_id
       WHERE cip.origin = NEW.origin_id AND cip.facility_id = NEW.facility_id
         AND clc.count_date = NEW.inventory_date
    ) INTO v_anchored;

    IF COALESCE(v_anchored, false) THEN
        RETURN NEW;
    END IF;

$old3$];
  v_news text[] := array[
$new1$    GET DIAGNOSTICS v_lots = ROW_COUNT;

    -- cc-41: sharing the count out newest-first can put coffee back on a used-up
    -- lot of another size, so the bin may be mixed NOW though it was not above.
    -- Then bags alone no longer say the weight, and the guard on the history
    -- table refuses a row without one. The weight is known, so record it.
    SELECT COUNT(DISTINCT NULLIF(cip.bag_size, '')),
           COUNT(*) FILTER (WHERE NULLIF(cip.bag_size, '') IS NULL)
      INTO v_sizes_on_hand, v_unsized
      FROM public.coffee_inventory_purchased cip
      LEFT JOIN public.shipment_received sr ON sr.shipment_id = cip.shipment_id
     WHERE cip.origin = p_origin_id AND cip.facility_id = p_facility_id
       AND COALESCE(cip.remaining_lbs, 0) > 0
       AND (cip.shipment_id IS NULL
            OR (sr.date_received IS NOT NULL AND COALESCE(sr.voided, false) = false));
    IF COALESCE(v_sizes_on_hand, 0) > 1 OR COALESCE(v_unsized, 0) > 0 THEN
        v_counted_lbs := v_total_lbs;
    END IF;

    INSERT INTO public.coffee_inventory_history
$new1$,
'',
$new3$    -- MIXED, AND NO WEIGHT: refused, whatever was counted that day (cc-41).
    -- Every lot-by-lot total states its weight and returned above, so a row that
    -- gets here is a number of bags that cannot be turned into coffee, and it
    -- must not replace a lot count made earlier the same day.
$new3$];
  v_def text;
  v_n   int;
  i     int;
begin
  for i in 1 .. 3 loop
    v_def := pg_get_functiondef(v_fns[i]);
    v_n := (length(v_def) - length(replace(v_def, v_olds[i], ''))) / length(v_olds[i]);
    if v_n <> 1 then
      raise exception '%: piece % was found % times, expected exactly 1', v_fns[i], i, v_n;
    end if;
    -- Pieces 2 and 3 are the same function, so they go in together at 3.
    if i = 2 then
      continue;
    end if;
    v_def := replace(v_def, v_olds[i], v_news[i]);
    if i = 3 then
      v_def := replace(v_def, v_olds[2], v_news[2]);
    end if;
    execute v_def;
  end loop;

  -- The verify block puts these back to show nothing else moved.
  perform set_config('strata.cc41_old1', v_olds[1], true);
  perform set_config('strata.cc41_new1', v_news[1], true);
  perform set_config('strata.cc41_old2', v_olds[2], true);
  perform set_config('strata.cc41_old3', v_olds[3], true);
  perform set_config('strata.cc41_new3', v_news[3], true);
end
$derive$;

comment on function public.guard_group_count_needs_weight() is
  'Refuses a stock count row that gives bags and no weight when the sacks on hand are not all one known size, whatever else was counted that day. Runs before the row is written, so nothing is left behind.';

-- Verify, against the functions as they now stand.
do $verify$
declare
  v_guard  regprocedure := to_regprocedure('public.guard_group_count_needs_weight()');
  v_bags   regprocedure := to_regprocedure('public.record_group_count_bags(text,text,date,numeric,text,text)');
  v_g      text := pg_get_functiondef(v_guard);
  v_b      text := pg_get_functiondef(v_bags);
  v_before text := current_setting('strata.cc41_attrs', true);
  v_after  text;
begin
  -- V1. The exception is gone, and the guard's other terms are not.
  if v_g ~ 'coffee_lot_count' or v_g ~ 'v_anchored' then
    raise exception 'V1: the guard still lets a row through because of a lot count that day';
  end if;
  if v_g !~ 'auth\.uid\(\) IS NULL' or v_g !~ 'NEW\.counted_lbs IS NOT NULL'
     or v_g !~ 'COALESCE\(v_sizes, 0\) <= 1 AND COALESCE\(v_unsized, 0\) = 0'
     or v_g !~ 'RAISE EXCEPTION' then
    raise exception 'V1: the guard lost one of its other terms';
  end if;

  -- V2. Nothing else moved in either function.
  if coalesce(current_setting('strata.cc41_new1', true), '') = ''
     or coalesce(current_setting('strata.cc41_new3', true), '') = '' then
    raise exception 'V2 control: the pieces were never recorded, so V2 proves nothing';
  end if;
  if md5(replace(v_b, current_setting('strata.cc41_new1', true), current_setting('strata.cc41_old1', true)))
       is distinct from '396ed1ada1801f7295c546e491d2c066' then
    raise exception 'V2: more than the one piece changed in record_group_count_bags';
  end if;
  v_g := replace(v_g, current_setting('strata.cc41_new3', true), current_setting('strata.cc41_old3', true));
  v_g := replace(v_g, '    v_name     text;' || chr(10),
                 current_setting('strata.cc41_old2', true) || '    v_name     text;' || chr(10));
  if md5(v_g) is distinct from '12e114d25a9bf6ff3f19f66fa09e1fe8' then
    raise exception 'V2: more than the exception changed in guard_group_count_needs_weight';
  end if;

  -- V3. Attributes and grants unchanged.
  if coalesce(v_before, '') = '' then
    raise exception 'V3 control: the attributes were never recorded, so V3 proves nothing';
  end if;
  select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                              p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default')),
                    ' ; ' order by p.proname)
    into v_after from pg_proc p where p.oid in (v_guard, v_bags);
  if v_after is distinct from v_before then
    raise exception 'V3: security, search_path, owner, volatility or grants changed (was %, now %)', v_before, v_after;
  end if;

  -- V4. The guard still runs before a count row is written.
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.coffee_inventory_history'::regclass
                    and t.tgname = 'trg_aaa_guard_group_count_weight'
                    and t.tgfoid = v_guard and t.tgenabled <> 'D'
                    and pg_get_triggerdef(t.oid) ~* 'BEFORE INSERT') then
    raise exception 'V4: the guard is not attached to coffee_inventory_history';
  end if;

  raise notice 'a bag count of a mixed coffee is refused even after a lot count the same day';
end
$verify$;

commit;
