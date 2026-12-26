-- changing a bag size leaves the coffee's stock weight alone
--
-- WHAT WAS WRONG (cc-499)
--  A coffee's stock weight (coffee_inventory.in_stock_lbs) is the sum of what is left in its
--  lots. The lot replay leaves it that way after a receipt, count, roast or void. One path
--  does not: saving a coffee's bag size, directly, by pressing Update standard on one of its
--  sources, or by receiving a shipment (sync_bag_size_on_shipment_received), fires
--  trg_manual_inventory_update, which works the weight out the old way, last count plus
--  receipts less roasts, and stores that. The Coffee table, the order form, the coffee's page
--  and the Roast page then show the wrong weight until the next count, receipt or roast, or
--  the self-check at 09:30 UTC. It happened even when the size saved was the one already there.
--  Prod, read-only, 2026-12-25: 81 coffees, every one equal to its lots today. The old
--  arithmetic would give a different weight for 22 of them, by as much as 6,536 lb.
--
-- WHAT THIS DOES
--  handle_manual_inventory_update only: when a coffee is saved and nothing about its count,
--  its identity or its location changed (so, a bag size), the weight is read from the lots by
--  calculate_current_stock_lbs, the same sum the replay stores. A new coffee and a new count
--  go on exactly as before. Par, restock level and bags are worked out as before.
--  The to-do proposed calling recompute_or_enqueue instead. Not done: that replays every roast
--  since the last count, refuses a person with no roasting or stock permission (which would
--  refuse the bag size itself), and past 50 roasts only queues, so the weight would still be
--  wrong for a minute. A bag size changes no lot, so there is nothing to replay.
--  The to-do also asked that propagate_coffee_source_bag_size skip a coffee already at the new
--  size. Not needed: such a save now leaves the weight right. That function belongs to cc-45
--  (20261225000010), and this file works before or after it.
--
-- RELEASE ORDER
--  After 20261225000004, which rewrites this function; the pin below is the text it leaves
--  (on staging now, on prod when that batch lands). No app change is needed.
--
-- HOW IT IS PROVED
--  One DO block, so one transaction: if any check raises, nothing has changed.
--  P1 raises unless the function is the text this was written from (md5 of prosrc) and holds
--  the line the new part goes above exactly once. V1 taking the new part out gives the pinned
--  text byte for byte, and security, search_path, owner, volatility and grants are unchanged.
--  V2 changes a real coffee's bag size, then saves that same size again, checks each time that
--  the weight equals the lots, then undoes it.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 with staging's exact text of the
--  functions and stand-in tables, one coffee holding 700 lb. Control, old code: a new standard
--  on its source stored 1,320 lb, and saving the same size again stored 1,520. This file run
--  whole: exit 0, and a new standard, a direct change and a same-size save all kept 700; a
--  new count was worked out as before. With the new part disabled V2 refused; a second run was
--  refused in P1; cc-45's file ran after it. NOT rehearsed on staging.
--
-- ROLLBACK (no down file; never edit this once applied): run the function's
--  pg_get_functiondef with v_new replaced by v_old, below.

do $cc499$
declare
  c_fn   constant text := 'public.handle_manual_inventory_update()';
  c_pin  constant text := '2f126844479c47d979b7f53549b21a3e';
  v_old  constant text :=
$o$    SELECT COALESCE(SUM(p.amount), 0) INTO v_purchased_lbs
$o$;
  v_new  constant text :=
$n$    -- cc-499: a bag size moves no coffee. Unless this is a new coffee, or its count,
    -- identity or location changed, the weight is what is left in its lots, the figure the
    -- lot replay stores. The arithmetic below can disagree with it.
    IF TG_OP = 'UPDATE' THEN
        IF NEW.origin_id                IS NOT DISTINCT FROM OLD.origin_id
           AND NEW.facility_id          IS NOT DISTINCT FROM OLD.facility_id
           AND NEW.last_inventory       IS NOT DISTINCT FROM OLD.last_inventory
           AND NEW.inventory_count_bags IS NOT DISTINCT FROM OLD.inventory_count_bags
           AND NEW.counted_lbs          IS NOT DISTINCT FROM OLD.counted_lbs THEN
            NEW.in_stock_lbs := public.calculate_current_stock_lbs(NEW.origin_id, NEW.facility_id);
            NEW.in_stock     := NEW.in_stock_lbs / NULLIF(v_bag_size, 0);
            RETURN NEW;
        END IF;
    END IF;

    SELECT COALESCE(SUM(p.amount), 0) INTO v_purchased_lbs
$n$;
  v_oid      oid;
  v_def      text;
  v_src      text;
  v_attr     text;
  v_attr2    text;
  v_hits     int;
  v_origin   text;
  v_facility text;
  v_size     text;
  v_other    text;
  v_lots     numeric;
  v_got      numeric;
  v_got_size text;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. The function is the text this was written from, and the line stands there once.
  v_oid := to_regprocedure(c_fn);
  if v_oid is null then
    raise exception 'P1: % is missing', c_fn;
  end if;
  select p.prosrc,
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_src, v_attr
    from pg_proc p where p.oid = v_oid;
  if md5(v_src) is distinct from c_pin then
    raise exception 'P1: % is not the text this was written from (md5 %); read it again first', c_fn, md5(v_src);
  end if;
  v_def  := pg_get_functiondef(v_oid);
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'P1: the line the new part goes above was found % times, expected once', v_hits;
  end if;

  execute replace(v_def, v_old, v_new);

  -- V1. Only that part was added, and attributes and grants did not move.
  select p.prosrc,
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_src, v_attr2
    from pg_proc p where p.oid = v_oid;
  if md5(v_src) = c_pin or md5(replace(v_src, v_new, v_old)) is distinct from c_pin then
    raise exception 'V1: the change to % is not exactly the part to add', c_fn;
  end if;
  if v_attr2 is distinct from v_attr then
    raise exception 'V1: the attributes or grants changed (was %, now %)', v_attr, v_attr2;
  end if;

  -- V2. A real coffee with stock. The inner block always ends by raising, which undoes what
  -- it did; any other error in it stops the migration with nothing changed.
  select ci.origin_id, ci.facility_id, ci.bag_size into v_origin, v_facility, v_size
    from public.coffee_inventory ci
   where ci.facility_id is not null and coalesce(ci.total_stock_lbs, 0) > 0
   order by ci.origin_id
   limit 1;
  select b.bag_size_id into v_other
    from public.bag_sizes b
   where b.company_id is null and b.bag_size_id is distinct from v_size
   order by b.bag_size_id
   limit 1;
  if v_origin is null or v_other is null then
    raise notice 'V2 skipped: no coffee with stock, or no other bag size to try';
  else
    v_lots := public.calculate_current_stock_lbs(v_origin, v_facility);
    begin
      for i in 1 .. 2 loop  -- a new size, then the same size again
        update public.coffee_inventory set bag_size = v_other
         where origin_id = v_origin and facility_id = v_facility;
        select ci.in_stock_lbs, ci.bag_size into v_got, v_got_size
          from public.coffee_inventory ci
         where ci.origin_id = v_origin and ci.facility_id = v_facility;
        if v_got_size is distinct from v_other or v_got is distinct from v_lots then
          raise exception 'V2: after saving bag size % (save %) the coffee weighs %, its lots hold %',
            v_other, i, v_got, v_lots;
        end if;
      end loop;
      raise exception 'cc-499 probe finished' using errcode = 'CC499';
    exception when sqlstate 'CC499' then
      null;
    end;
    raise notice 'V2: a bag size change left the stock weight at what the lots hold';
  end if;
end
$cc499$;
