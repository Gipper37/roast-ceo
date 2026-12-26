-- canceling an order gives back a supply sold as itself (cc-682)
--
-- WHAT WAS WRONG
--  A supply can leave the building two ways: packed into a product (product_consumables), or
--  sold as itself (products.source_consumable_id: a mug, a bottle of syrup). The sums that
--  work out stock count both. Two of the routines that decide WHICH supplies to work out
--  again missed one:
--    recalculate_consumables_on_order_status   an order is canceled or reopened. It looked
--        only for supplies packed into the order's products, so a canceled order for 5 mugs
--        gave its boxes back at once and left the mugs 5 short.
--    update_consumable_stock                   an order line is added, changed or removed. It
--        knows both kinds, but when a line is switched to another product (the variant picker
--        on an order) it looked only at the new product, so whatever the old one used, packed
--        in or sold as itself, stayed taken.
--  Both put themselves right at the location's next midnight, when nudge_all_inventory saves
--  every supply, or sooner if anything else saved that supply.
--  Prod, read-only, 2026-12-26: 116 supplies are sold as themselves, through 119 variants.
--
-- EVERY WAY AN ORDER CHANGES WHAT IS TAKEN, AND WHAT REFRESHES IT
--    canceled, reopened                 recalculate_consumables_on_order_status (fixed here)
--    voided by canceling, or replaced   the same: both set order_status to Canceled, and the
--                                       replacement's own lines are inserts
--    line added, removed, quantity      update_consumable_stock (already right)
--    line switched to another product   update_consumable_stock (fixed here)
--    order deleted                      its lines go with it (on delete cascade), and each
--                                       one runs update_consumable_stock (already right)
--    mixed case                         its contents are order lines of their own, so all of
--                                       the above covers them
--
-- WHAT THIS DOES
--  Re-derives the two functions from their live text, changing only which supplies each one
--  looks up. How stock, par and restock level are worked out is untouched. No stored figure
--  is rewritten here: any that is behind today is put right by the midnight save.
--
-- WHAT THIS DOES NOT CHANGE
--  1. Moving an order's DATE to the other side of a count still waits for midnight, for both
--     kinds of supply.
--  2. An imported order's lines are still passed over as they are written, on purpose: see
--     20261225000023.
--
-- RELEASE ORDER
--  Any. The app calls neither function and needs no change.
--
-- HOW IT IS PROVED
--  One DO block, so one transaction: if any check raises, nothing has changed.
--  P1 pins each function by md5 of prosrc to its text AFTER 20261225000007, read off staging
--  2026-12-26. Prod still holds the text from before that file; its own checks guarantee it
--  leaves this same text there. P1 also raises unless the text to change is there exactly once.
--  V1 putting the old text back gives the pinned text byte for byte. V2 security,
--  search_path, owner, volatility, grants and triggers are unchanged.
--  V3 runs both functions for real on one supply sold as itself, then undoes it: its stored
--  stock is set wrong on purpose, and canceling, reopening, and switching a line away from it
--  must each put it right. The events are made on temporary tables, so no real order is
--  touched. Skipped, with a notice, where no order holds such a supply.
--  Rehearsed 2026-12-26 on a throwaway local Postgres 17 with staging's exact text of the
--  functions (md5s matched) over stand-in tables. Before: a canceled order left the supply
--  sold as itself at 39 of 50 while the box went back to 100, and switching a line from the
--  mug to a bag left mug and box taken. After: 50 and 100, and the switch gives both back.
--  V3 against the old functions stopped at 'canceling left a supply sold as itself at 1049,
--  expected 49'. A second run is refused in P1. NOT run on staging.
--
-- ROLLBACK (no down file; never edit this once applied): put v_old below back in place of v_new.

do $cc682$
declare
  c_fns constant text[] := array[
    'public.recalculate_consumables_on_order_status()',
    'public.update_consumable_stock()'];
  c_pins constant text[] := array[
    '34ab08cef19023633861b5e6652607ab',
    'bd98a8c5b028a86ff32be06ae3b58fa9'];

  -- One edit per function, in the same order.
  v_old constant text[] := array[
$o$            SELECT DISTINCT pc.consumable_id
            FROM order_details od
            JOIN product_consumables pc ON od.product_id = pc.product_id
            WHERE od.order_id = NEW.order_id
$o$,
$o$        SELECT consumable_id FROM public.product_consumables WHERE product_id = v_product_id
        UNION
        SELECT source_consumable_id FROM public.products
         WHERE product_id = v_product_id AND source_consumable_id IS NOT NULL
$o$];
  v_new constant text[] := array[
$n$            -- cc-682: those packed into a product, AND a supply sold as itself.
            SELECT pc.consumable_id
            FROM order_details od
            JOIN product_consumables pc ON od.product_id = pc.product_id
            WHERE od.order_id = NEW.order_id
            UNION
            SELECT p.source_consumable_id
            FROM order_details od
            JOIN products p ON od.product_id = p.product_id
            WHERE od.order_id = NEW.order_id
              AND p.source_consumable_id IS NOT NULL
$n$,
$n$        -- cc-682: a line switched to another product also gives back what the old one used.
        SELECT consumable_id FROM public.product_consumables
         WHERE product_id IN (v_product_id, OLD.product_id)
        UNION
        SELECT source_consumable_id FROM public.products
         WHERE product_id IN (v_product_id, OLD.product_id) AND source_consumable_id IS NOT NULL
$n$];

  v_oids   oid[]  := '{}';
  v_attrs  text[] := '{}';
  v_trgs   text;
  v_trgs2  text;
  v_fn     regprocedure;
  v_src    text;
  v_md5    text;
  v_attr   text;
  v_hits   int;
  v_order_id text;
  v_line_id  text;
  v_supply   text;
  v_facility text;
  v_right    numeric;
  v_now      numeric;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. Each function is the text this was written from, and holds the edit once.
  for i in 1 .. array_length(c_fns, 1) loop
    v_fn := to_regprocedure(c_fns[i]);
    if v_fn is null then
      raise exception 'P1: % is missing', c_fns[i];
    end if;
    select p.prosrc, md5(p.prosrc),
           concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_src, v_md5, v_attr
      from pg_proc p where p.oid = v_fn;
    if v_md5 is distinct from c_pins[i] then
      raise exception 'P1: % is not the text this was written from (md5 %); read it again first', c_fns[i], v_md5;
    end if;
    v_hits := (length(v_src) - length(replace(v_src, v_old[i], ''))) / length(v_old[i]);
    if v_hits <> 1 then
      raise exception 'P1: the text to change was found % times in %, expected 1', v_hits, c_fns[i];
    end if;
    v_oids  := v_oids || v_fn::oid;
    v_attrs := v_attrs || v_attr;
  end loop;

  select string_agg(concat_ws('/', t.tgrelid::regclass, t.tgname, t.tgenabled), ', ' order by t.oid)
    into v_trgs from pg_trigger t where t.tgfoid = any (v_oids);

  -- The change.
  for i in 1 .. array_length(c_fns, 1) loop
    execute replace(pg_get_functiondef(v_oids[i]::regprocedure), v_old[i], v_new[i]);
  end loop;

  for i in 1 .. array_length(c_fns, 1) loop
    select p.prosrc,
           concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_src, v_attr
      from pg_proc p where p.oid = v_oids[i];

    -- V1. The new text is in, and nothing else moved.
    if strpos(v_src, v_new[i]) = 0 then
      raise exception 'V1: % did not take the change', c_fns[i];
    end if;
    if md5(replace(v_src, v_new[i], v_old[i])) is distinct from c_pins[i] then
      raise exception 'V1: more than the lookup changed in %', c_fns[i];
    end if;

    -- V2. Attributes and grants unchanged.
    if v_attr is distinct from v_attrs[i] then
      raise exception 'V2: the attributes or grants of % changed (was %, now %)', c_fns[i], v_attrs[i], v_attr;
    end if;
  end loop;

  select string_agg(concat_ws('/', t.tgrelid::regclass, t.tgname, t.tgenabled), ', ' order by t.oid)
    into v_trgs2 from pg_trigger t where t.tgfoid = any (v_oids);
  if v_trgs2 is distinct from v_trgs then
    raise exception 'V2: the triggers changed (was %, now %)', v_trgs, v_trgs2;
  end if;

  -- V3. A line whose product IS a supply that nothing else in that order is packed with, so
  -- only the new lookup can find it.
  select od.order_id, od.order_detail_id, p.source_consumable_id, o.facility_id
    into v_order_id, v_line_id, v_supply, v_facility
    from public.order_details od
    join public.orders o   on o.order_id = od.order_id
    join public.products p on p.product_id = od.product_id
    join public.consumable_inventory ci
      on ci.consumable_inventory_id = p.source_consumable_id and ci.facility_id = o.facility_id
   where od.facility_id = o.facility_id
     and coalesce(o.is_legacy_import, false) = false
     and not exists (
       select 1 from public.order_details od2
         join public.product_consumables pc on pc.product_id = od2.product_id
        where od2.order_id = od.order_id and pc.consumable_id = p.source_consumable_id)
   order by od.order_detail_id limit 1;

  if v_supply is null then
    raise notice 'V3 skipped: no order here holds a supply sold as itself';
  else
    -- The inner block always ends by raising, which undoes all it did. Any other error in it
    -- stops the migration.
    begin
      create temporary table cc682_order as
        select o.order_id, o.facility_id, 'Open'::text as order_status
          from public.orders o where o.order_id = v_order_id;
      create temporary table cc682_line as
        select od.order_id, od.facility_id, od.product_id
          from public.order_details od where od.order_detail_id = v_line_id;
      create trigger cc682_status after update on cc682_order
        for each row execute function public.recalculate_consumables_on_order_status();
      create trigger cc682_switch after update on cc682_line
        for each row execute function public.update_consumable_stock();

      -- The right answer: what a plain save of the supply works out.
      update public.consumable_inventory set updated_at = now()
       where consumable_inventory_id = v_supply and facility_id = v_facility
       returning in_stock into v_right;

      for i in 1 .. 3 loop
        -- Setting in_stock alone does not work it out again, so the wrong figure stays put.
        update public.consumable_inventory set in_stock = v_right + 1000
         where consumable_inventory_id = v_supply and facility_id = v_facility
         returning in_stock into v_now;
        if v_now is distinct from v_right + 1000 then
          raise exception 'V3: the trial could not set a wrong figure, so it proves nothing';
        end if;

        if i = 1 then
          update cc682_order set order_status = 'Canceled';
        elsif i = 2 then
          update cc682_order set order_status = 'Open';
        else
          update cc682_line set product_id = 'cc-682 no such product';
        end if;

        select ci.in_stock into v_now from public.consumable_inventory ci
         where ci.consumable_inventory_id = v_supply and ci.facility_id = v_facility;
        if v_now is distinct from v_right then
          raise exception 'V3: % left a supply sold as itself at %, expected %',
            (array['canceling', 'reopening', 'switching the line'])[i], v_now, v_right;
        end if;
      end loop;

      raise exception 'cc-682 probe finished' using errcode = 'CC682';
    exception when sqlstate 'CC682' then
      null;
    end;
    raise notice 'V3: canceling, reopening and switching a line each refreshed a supply sold as itself';
  end if;
end
$cc682$;
