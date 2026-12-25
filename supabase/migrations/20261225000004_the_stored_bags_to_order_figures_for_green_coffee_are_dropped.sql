-- the stored bags to order figures for green coffee are dropped
--
-- WHAT WAS WRONG
--  coffee_inventory keeps two "bags to order" numbers, to_order and to_order_bags. Both are
--  par less what is on the floor, never below zero. Neither knows what is already bought and
--  on its way, so for a coffee with a container at sea they say to buy it again.
--  recent_coffee_order.recommended_pallets is the same number once more: every to_order_bags
--  at the facility added up and divided by ten.
--  No screen shows any of the three and nothing in the app reads them. The inventory pages
--  and the coffee order form work the figure out themselves, counting what is on its way.
--  The stored ones are still written on every roast, count and receipt, and would mislead
--  whoever next picked them up.
--  Prod, read-only, 2026-12-25: 81 coffees, 38 with a number above zero in each column.
--
-- WHAT THIS DOES
--  1. Re-derives the eleven functions that write or add up those columns from their live
--     text, taking out only those lines. In stock, par, restock level, daily usage, pounds
--     ordered and bags left are worked out exactly as before. process_company_signup is one
--     of them: it set recommended_pallets to 0 for a new company.
--  2. Re-creates the trigger trg_update_green_metrics_update without to_order_bags in its
--     column list. That column was there only to keep recommended_pallets in step. Pounds
--     ordered and bags left come from purchase lines, which have a trigger of their own.
--  3. Drops the three columns. No CASCADE.
--  It does NOT touch consumable_inventory.to_order (supplies). The app on prod still reads
--  that one; cc-253 holds its migration for a later release, and the two do not overlap.
--
-- RELEASE ORDER
--  Safe ahead of the app: origin/main (57e4acb4), which prod serves, names these columns
--  only in its generated types file, and no read of coffee_inventory asks for "*".
--  ONE READER OUTSIDE THE APP. Prod's query statistics (kept since 2026-04-02) hold two
--  statements in the retired AppSheet's style, run as the postgres login, that name them:
--    SELECT "origin_id", ... "to_order", "to_order_bags", ... FROM "public"."coffee_inventory"
--      WHERE "facility_id" = $1                                         1,526 calls
--    SELECT ... "recommended_pallets", ... FROM "public"."recent_coffee_order" ...
--                                                                       1,360 calls
--  Counted 2026-12-25. Count again before this reaches prod: if either has grown, that
--  program still runs and will break on this drop.
--
-- HOW IT IS PROVED
--  One DO block, so one transaction: if any check raises, nothing has changed.
--  P1 raises unless the columns are there; unless each function is the text this was written
--  from (md5 of prosrc, read 2026-12-25, the same on prod and staging) and holds each line
--  to be removed exactly as often as expected; unless no other function's code names the
--  columns; and unless nothing hangs off them but their defaults and the one trigger.
--  V1 the columns are gone. V2 no function names them, and putting the old lines back gives
--  the pinned text byte for byte. V3 security, search_path, owner, volatility and grants of
--  each function are unchanged, and the trigger is on. V4 a coffee row is saved and
--  refreshed for real, then undone: a trigger still reaching for a dropped column would
--  refuse every roast, count and receipt.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 with prod's exact text of the
--  eleven functions and stand-in tables. Control, columns dropped without the rewrite:
--  saving a coffee raised 'record "new" has no field "to_order"'. The file run whole: exit
--  0, and a count, a sack size change, a restock category change, roasts (single and
--  pre-blend: added, edited, deleted) and a voided receipt all went through and left the
--  same figures as before the change. A second run, a view on a column, another function
--  reading one, and a missing function were each refused in P1. NOT rehearsed on staging.
--
-- ROLLBACK (no down file; never edit this once applied):
--  alter table public.coffee_inventory add column to_order numeric, add column to_order_bags numeric;
--  alter table public.recent_coffee_order add column recommended_pallets numeric default 0;
--  then put the old lines (v_old below) back in place of the cc-295 comments, and
--  to_order_bags back in the trigger's column list.

do $cc295$
declare
  c_fns constant text[] := array[
    'public.calculate_recent_order_totals()',
    'public.handle_manual_inventory_update()',
    'public.process_company_signup()',
    'public.recalculate_green_purchasing_metrics(text)',
    'public.refresh_coffee_stock_par(text,text)',
    'public.refresh_par_on_bag_size_change()',
    'public.sync_in_stock_bags()',
    'public.trg_recalc_coffee_on_category_change()',
    'public.trg_recalc_coffee_on_nudge()',
    'public.trg_roast_log_inventory_update()',
    'public.void_shipment_cascade()'];
  c_pins constant text[] := array[
    '7b40dc0c84492d79cea0153d7e3cf3f2',
    'c76f4b23469ed5ba9f59fd56ce878420',
    'bae110a22283c6e1e155aaff8b3f00e2',
    'f8593891488baae74812d8393f0ccdec',
    '560667446fae9cd322cc7e830e5b3cc0',
    '672a1f61300797734980a9e588fc0b27',
    '40dda5a1d3bb8479b093d0d57c44e364',
    '213b7eb25310703cf80daa0cd4ed5d02',
    'f80cd4606f86744edbe74908d4b81963',
    '460c21418c6108d36ad4031a21e87971',
    'fb2447e2ffca9da44d3e51fe311a1994'];

  -- One entry per edit: which function, how many times the old text stands in it, the old
  -- text, and what takes its place. No replacement holds a dropped column's name.
  c_fn   constant int[] := array[1, 2, 3, 4, 4, 4, 5, 6, 7, 8, 9, 10, 11];
  c_hits constant int[] := array[1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 4, 1];
  c_note constant text  := '-- cc-295: the stored bags to order figure is gone. The app works it out, counting what is on its way.';
  v_old  constant text[] := array[
    -- 1 calculate_recent_order_totals
$o$    UPDATE recent_coffee_order
    SET recommended_pallets = (
        SELECT CEILING(COALESCE(SUM(ci.to_order_bags), 0) / 10.0)
        FROM coffee_inventory ci
        JOIN supplier s ON ci.supplier_id = s.supplier_id
        WHERE s.supplier_category = 'PlmoC2'
          AND ci.facility_id = NEW.facility_id
    )
    WHERE recent_coffee_order_id = NEW.recent_coffee_order_id;$o$,
    -- 2 handle_manual_inventory_update
    'NEW.to_order_bags := GREATEST(0, COALESCE(NEW.par, 0) - NEW.in_stock);',
    -- 3 process_company_signup
$o$       total_pallets, lbs_ordered, recommended_pallets, bags_left, created_by)
    VALUES
      (gen_random_uuid()::text, v_company_id, v_facility_id,
       0, 0, 0, 0, v_team_id);$o$,
    -- 4 recalculate_green_purchasing_metrics, three places
    'v_total_to_order_bags   NUMERIC;',
$o$    -- 3. Sum to_order_bags from coffee_inventory (recommended_pallets unchanged)
    SELECT COALESCE(SUM(to_order_bags), 0)
    INTO v_total_to_order_bags
    FROM public.coffee_inventory
    WHERE facility_id = p_facility_id;$o$,
    'recommended_pallets = CEIL(v_total_to_order_bags / 10.0),',
    -- 5 refresh_coffee_stock_par
    'to_order_bags = GREATEST(0, COALESCE(v_par, 0) - (v_current_lbs / NULLIF(v_bag_size, 0))),',
    -- 6 refresh_par_on_bag_size_change: the last column of its SET, so the comma goes too
$o$restock_level = v_restock,
        to_order_bags = GREATEST(0, COALESCE(v_par, 0) - NEW.in_stock)$o$,
    -- 7 sync_in_stock_bags
    'NEW.to_order_bags := GREATEST(0, COALESCE(NEW.par,0) - NEW.in_stock);',
    -- 8 trg_recalc_coffee_on_category_change
    'NEW.to_order := GREATEST(0, NEW.par - COALESCE(NEW.in_stock, 0));',
    -- 9 trg_recalc_coffee_on_nudge
    'NEW.to_order := GREATEST(0, NEW.par - COALESCE(NEW.in_stock, 0));',
    -- 10 trg_roast_log_inventory_update, four times
    'to_order_bags = GREATEST(0, COALESCE(v_par, 0) - v_current_bags),',
    -- 11 void_shipment_cascade
    'to_order_bags = GREATEST(0, COALESCE(v_par, 0) - v_current_bags),'];
  v_new  constant text[] := array[
    '    -- cc-295: the pallets figure added up from the stored bags to order is gone.',
    c_note,
$n$       total_pallets, lbs_ordered, bags_left, created_by)
    VALUES
      (gen_random_uuid()::text, v_company_id, v_facility_id,
       0, 0, 0, v_team_id);$n$,
    '-- cc-295: the bags to order total is gone.',
    '    -- 3. cc-295: the stored bags to order are gone, and so is their total.',
    '-- cc-295: the pallets figure added up from them is gone.',
    c_note,
    'restock_level = v_restock ' || c_note,
    c_note, c_note, c_note, c_note, c_note];

  c_strip constant text := '--[^\n]*';
  -- to_order on its own is also a supplies column, so it counts only beside green coffee.
  c_names constant text := '\m(to_order_bags|recommended_pallets)\M';
  v_oids   oid[]  := '{}';
  v_attrs  text[] := '{}';
  v_fn     regprocedure;
  v_def    text;
  v_src    text;
  v_md5    text;
  v_attr   text;
  v_hits   int;
  v_n      int;
  v_names  text;
  v_rows   int;
  v_pos    int;
  v_probe_id       text;
  v_probe_facility text;
begin
  perform set_config('lock_timeout', '5s', true);
  -- The order the functions themselves write in: coffee first, then the order guide.
  lock table public.coffee_inventory in access exclusive mode;
  lock table public.recent_coffee_order in access exclusive mode;

  -- P1a. The three columns are there.
  select count(*) into v_n from pg_attribute a
   where not a.attisdropped
     and ((a.attrelid = 'public.coffee_inventory'::regclass and a.attname in ('to_order', 'to_order_bags'))
       or (a.attrelid = 'public.recent_coffee_order'::regclass and a.attname = 'recommended_pallets'));
  if v_n <> 3 then
    raise exception 'P1: found % of the 3 columns this drops', v_n;
  end if;

  -- P1b. Each function is the text this was written from.
  for i in 1 .. array_length(c_fns, 1) loop
    v_fn := to_regprocedure(c_fns[i]);
    if v_fn is null then
      raise exception 'P1: % is missing', c_fns[i];
    end if;
    select md5(p.prosrc),
           concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_md5, v_attr
      from pg_proc p where p.oid = v_fn;
    if v_md5 is distinct from c_pins[i] then
      raise exception 'P1: % is not the text this was written from (md5 %); read it again first', c_fns[i], v_md5;
    end if;
    v_oids  := v_oids || v_fn::oid;
    v_attrs := v_attrs || v_attr;
  end loop;

  -- P1c. Each line to be removed stands there exactly as often as expected.
  for e in 1 .. array_length(c_fn, 1) loop
    v_def  := pg_get_functiondef(v_oids[c_fn[e]]::regprocedure);
    v_hits := (length(v_def) - length(replace(v_def, v_old[e], ''))) / length(v_old[e]);
    if v_hits <> c_hits[e] then
      raise exception 'P1: edit % was found % times in %, expected %', e, v_hits, c_fns[c_fn[e]], c_hits[e];
    end if;
  end loop;

  -- P1d. No other function's code names them (comments stripped).
  select string_agg(p.oid::regprocedure::text, ', ') into v_names
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    cross join lateral (select regexp_replace(p.prosrc, c_strip, '', 'g') as code) c
   where n.nspname not in ('pg_catalog', 'information_schema')
     and p.oid <> all (v_oids)
     and (c.code ~* c_names
       or (c.code ~* '\mto_order\M'
           and (c.code ~* '\mcoffee_inventory\M'
             or exists (select 1 from pg_trigger t
                         where t.tgfoid = p.oid
                           and t.tgrelid = 'public.coffee_inventory'::regclass))));
  if v_names is not null then
    raise exception 'P1: these functions still name the figures: %', v_names;
  end if;

  -- P1e. Nothing hangs off the columns but their defaults and the one trigger.
  select string_agg(pg_describe_object(d.classid, d.objid, d.objsubid), ', ') into v_names
    from pg_depend d
    join pg_attribute a on a.attrelid = d.refobjid and a.attnum = d.refobjsubid
   where d.refclassid = 'pg_class'::regclass
     and ((d.refobjid = 'public.coffee_inventory'::regclass and a.attname in ('to_order', 'to_order_bags'))
       or (d.refobjid = 'public.recent_coffee_order'::regclass and a.attname = 'recommended_pallets'))
     and d.classid <> 'pg_attrdef'::regclass
     and not (d.classid = 'pg_trigger'::regclass
              and exists (select 1 from pg_trigger t
                           where t.oid = d.objid and t.tgname = 'trg_update_green_metrics_update'));
  if v_names is not null then
    raise exception 'P1: these depend on the columns: %', v_names;
  end if;

  -- P1f. No scheduled job names them. Not every database has pg_cron.
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    execute 'select count(*) from cron.job where command ~* $1' into v_n using c_names;
    if v_n > 0 then
      raise exception 'P1: % scheduled job(s) still name the figures', v_n;
    end if;
  end if;

  select count(*), count(*) filter (where ci.to_order_bags > 0)
    into v_rows, v_pos from public.coffee_inventory ci;

  -- 1. The functions stop writing them.
  for i in 1 .. array_length(c_fns, 1) loop
    v_def := pg_get_functiondef(v_oids[i]::regprocedure);
    for e in 1 .. array_length(c_fn, 1) loop
      if c_fn[e] = i then
        v_def := replace(v_def, v_old[e], v_new[e]);
      end if;
    end loop;
    execute v_def;
  end loop;

  -- 2. The trigger stops watching one.
  drop trigger trg_update_green_metrics_update on public.coffee_inventory;
  create trigger trg_update_green_metrics_update
    after update of facility_id, supplier_id, bags_ordered on public.coffee_inventory
    for each row execute function public.calculate_green_purchasing_metrics();

  -- 3. The drop. No CASCADE: anything P1 missed stops it.
  alter table public.coffee_inventory drop column to_order, drop column to_order_bags;
  alter table public.recent_coffee_order drop column recommended_pallets;

  -- V1. The columns are gone.
  if exists (select 1 from pg_attribute a
              where not a.attisdropped
                and ((a.attrelid = 'public.coffee_inventory'::regclass and a.attname in ('to_order', 'to_order_bags'))
                  or (a.attrelid = 'public.recent_coffee_order'::regclass and a.attname = 'recommended_pallets'))) then
    raise exception 'V1: a column is still there';
  end if;

  for i in 1 .. array_length(c_fns, 1) loop
    select p.prosrc,
           concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_src, v_attr
      from pg_proc p where p.oid = v_oids[i];

    -- V2. No name left, and nothing else moved.
    if v_src ~* c_names or v_src ~* '\mto_order\M' then
      raise exception 'V2: % still names a dropped column', c_fns[i];
    end if;
    for e in 1 .. array_length(c_fn, 1) loop
      if c_fn[e] = i then
        v_src := replace(v_src, v_new[e], v_old[e]);
      end if;
    end loop;
    if md5(v_src) is distinct from c_pins[i] then
      raise exception 'V2: more than the bags to order lines changed in %', c_fns[i];
    end if;

    -- V3. Attributes and grants unchanged.
    if v_attr is distinct from v_attrs[i] then
      raise exception 'V3: the attributes or grants of % changed (was %, now %)', c_fns[i], v_attrs[i], v_attr;
    end if;
  end loop;

  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.coffee_inventory'::regclass
                    and t.tgname = 'trg_update_green_metrics_update'
                    and t.tgfoid = 'public.calculate_green_purchasing_metrics()'::regprocedure
                    and t.tgenabled = 'O') then
    raise exception 'V3: trg_update_green_metrics_update is not on coffee_inventory';
  end if;

  -- V4. A coffee can still be saved. The inner block always ends by raising, which undoes
  -- what it did; any other error in it stops the migration with nothing changed.
  select ci.origin_id, ci.facility_id into v_probe_id, v_probe_facility
    from public.coffee_inventory ci
   where ci.facility_id is not null
   order by ci.origin_id limit 1;
  if v_probe_id is not null then
    begin
      update public.coffee_inventory
         set updated_at = updated_at, bag_size = bag_size, bags_ordered = bags_ordered
       where origin_id = v_probe_id and facility_id = v_probe_facility;
      get diagnostics v_n = row_count;
      perform public.refresh_coffee_stock_par(v_probe_id, v_probe_facility);
      perform public.recalculate_green_purchasing_metrics(v_probe_facility);
      raise exception 'cc-295 probe finished' using errcode = 'CC295';
    exception when sqlstate 'CC295' then
      null;
    end;
    if v_n < 1 then
      raise exception 'V4: the trial save of a coffee touched no row';
    end if;
  end if;

  raise notice 'green coffee bags to order dropped: % coffees, % had a number above zero; eleven functions no longer write it',
    v_rows, v_pos;
end
$cc295$;

notify pgrst, 'reload schema';
