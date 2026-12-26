-- a coffee's new cost only touches the products made with that coffee
--
-- WHAT WAS WRONG
--  When one green coffee's landed cost changes (a delivery is received, a price or
--  the freight is corrected), propagate_coffee_cost_change step 3 touched EVERY
--  active product with a recipe at that roastery. Each touch recomputes the product's
--  cost and marks the roast plan stale for every location of the company, twice.
--  Read on prod 2026-12-25: at the largest roastery one cost change touched 209
--  products, where the most any one of its coffees is really in is 58 and the average
--  is under 9.
--
-- HOW A RECIPE NAMES ITS COFFEE (why this is not just "coffee_item = the coffee")
--  recipe_components holds one row per line, a single-coffee recipe included: it is a
--  recipe with one line. A line names EITHER a coffee (coffee_item) OR another recipe
--  (component_recipe_id), never both (recipe_components_one_source). A blend of
--  recipes therefore has no coffee_item at all, and the product cost reads through it,
--  one level, in recipe_effective_green. A test on coffee_item alone would skip those
--  products: 26 active products on prod are made that way.
--
-- WHAT THIS DOES
--  1. propagate_coffee_cost_change, step 3: only products whose recipe holds the
--     coffee, directly or through a recipe it is made of. Same reach as
--     recipe_effective_green. Steps 1 and 2, and the location, company and active
--     tests in step 3, are unchanged.
--  2. propagate_roasted_cost_change (the twin, for the cost of the coffee as
--     roasted) is given the same rule. It already touched only products holding the
--     coffee directly, and so MISSED every product made from a blend of recipes. The
--     touch-everything in step 3 was hiding that: such a product was put right the
--     next time any coffee at the roastery changed cost. Narrowing step 3 alone would
--     leave it wrong for longer. It is not hypothetical: on prod 2026-12-25 exactly
--     10 active products hold a coffee cost that no longer matches their coffees, and
--     all 10 are made from a blend of recipes.
--
--  No data is written. Those 10 correct themselves the next time one of their own
--  coffees changes cost.
--
-- WHAT THIS DOES NOT DO
--  Changing a RECIPE (a coffee swapped, a percentage edited) has never recomputed
--  the products made with it; they waited for the next cost change. They still do,
--  but it now has to be a change to a coffee in that recipe. On prod 2026-12-25 no
--  active product was waiting on a recipe change.
--
-- WHY THERE IS NO begin; / commit; IN THIS FILE
--  Everything is one DO block, so one transaction on its own: if any check raises,
--  nothing changes. It also lets the file be rehearsed inside begin ... rollback.
--
-- HOW IT IS PROVED
--  P1 raises unless both functions are the text this was written against (md5 below,
--  the same on prod and staging 2026-12-25; no migration waiting to be applied
--  touches either). P2 raises unless recipe_effective_green is the text whose reach
--  the new rule copies.
--  V1 raises unless owner, security, search_path, volatility and grants of both
--  functions are as they were. V2 raises unless both triggers are still on and call
--  them. V3 raises unless, for every coffee and every product here, the new rule and
--  recipe_effective_green agree on whether the recipe holds the coffee.
--  scripts/verify/20261225000020_coffee_cost_reach_local_tests.sql drives the real
--  triggers on a local copy, before and after.
--
-- ROLLBACK (no down file; never edit this once applied): re-create
--  propagate_coffee_cost_change from 20260528000005 and propagate_roasted_cost_change
--  from 20260621000003.

do $cc493$
declare
  c_green   constant text := 'public.propagate_coffee_cost_change()';
  c_roasted constant text := 'public.propagate_roasted_cost_change()';
  c_reach   constant text := 'public.recipe_effective_green(text)';
  v_before  text;
  v_after   text;
  v_n       int;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. The two functions are the ones this was written against.
  if to_regprocedure(c_green) is null
     or md5(pg_get_functiondef(to_regprocedure(c_green))) <> '29e0e7dbbb72b6220ca56d1be7b67bd1' then
    raise exception 'P1: % is missing or is not the text this migration was written against', c_green;
  end if;
  if to_regprocedure(c_roasted) is null
     or md5(pg_get_functiondef(to_regprocedure(c_roasted))) <> '26eb959e4adf8efe1b8d4203ed779722' then
    raise exception 'P1: % is missing or is not the text this migration was written against', c_roasted;
  end if;

  -- P2. So is the function that decides which coffees a product's cost reads.
  if to_regprocedure(c_reach) is null
     or md5(pg_get_functiondef(to_regprocedure(c_reach))) <> 'ca40d481b896b4f09ceba1418924231e' then
    raise exception 'P2: % is missing or has changed, so the rule below may no longer match what a product cost reads', c_reach;
  end if;

  select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                              p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default')),
                    ' ; ' order by p.proname)
    into v_before
    from pg_proc p
   where p.oid in (to_regprocedure(c_green), to_regprocedure(c_roasted));

  -- 1. The green (landed) cost.
  execute $ddl$
CREATE OR REPLACE FUNCTION public.propagate_coffee_cost_change()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
    -- 1. Performance Check
    IF NEW.latest_cost IS NOT DISTINCT FROM OLD.latest_cost THEN
        RETURN NEW;
    END IF;

    -- 2. "Touch" the Components
    -- We just update 'updated_at'. This is enough to fire the
    -- 'sync_recipe_component_costs' trigger, which will see the
    -- new inventory cost and recalculate the math automatically.
    UPDATE recipe_components rc
    SET updated_at = NOW()
    FROM roast_recipes rr
    WHERE rc.recipe_id = rr.recipe_id
      AND rc.coffee_item = NEW.origin_id
      AND rr.facility_id = NEW.facility_id;

    -- 3. Touch the Products made with this coffee (to sum up the new costs)
    -- A recipe holds the coffee on a line of its own, or through a recipe it is
    -- made of. Keep this reach the same as recipe_effective_green, which is what
    -- update_product_total_cogs reads, and as propagate_roasted_cost_change.
    -- Skip archived products — they short-circuit in update_product_total_cogs
    -- anyway, AND legacy archived rows may have NULL group_id which would
    -- trip the products_group_id_not_null CHECK and roll back the shipment.
    UPDATE products p
    SET updated_at = NOW()
    FROM roast_recipes rr
    WHERE p.recipe_id = rr.recipe_id
      AND rr.facility_id = NEW.facility_id
      AND p.company_id = NEW.company_id
      AND p.is_active = true
      AND p.recipe_id IN (
          SELECT rc.recipe_id
            FROM recipe_components rc
           WHERE rc.coffee_item = NEW.origin_id
          UNION
          SELECT parent.recipe_id
            FROM recipe_components child
            JOIN recipe_components parent ON parent.component_recipe_id = child.recipe_id
           WHERE child.coffee_item = NEW.origin_id
      );

    RETURN NEW;
END;
$function$
$ddl$;

  -- 2. The roasted cost.
  execute $ddl$
CREATE OR REPLACE FUNCTION public.propagate_roasted_cost_change()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
    IF NEW.latest_roasted_cost IS NOT DISTINCT FROM OLD.latest_roasted_cost THEN
        RETURN NEW;
    END IF;
    -- The products made with this coffee, on a line of their recipe or through a
    -- recipe it is made of. Keep this reach the same as recipe_effective_green
    -- and as propagate_coffee_cost_change.
    UPDATE public.products p
    SET updated_at = NOW()
    WHERE p.facility_id = NEW.facility_id
      AND p.is_active   = true
      AND p.recipe_id IN (
          SELECT rc.recipe_id
            FROM public.recipe_components rc
           WHERE rc.coffee_item = NEW.origin_id
          UNION
          SELECT parent.recipe_id
            FROM public.recipe_components child
            JOIN public.recipe_components parent ON parent.component_recipe_id = child.recipe_id
           WHERE child.coffee_item = NEW.origin_id
      );
    RETURN NEW;
END;
$function$
$ddl$;

  -- V1. Only the bodies moved.
  select string_agg(concat_ws('|', p.proname, p.prosecdef, coalesce(p.proconfig::text, 'null'),
                              p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default')),
                    ' ; ' order by p.proname)
    into v_after
    from pg_proc p
   where p.oid in (to_regprocedure(c_green), to_regprocedure(c_roasted));
  if v_before is null or v_after is distinct from v_before then
    raise exception 'V1: security, search_path, owner, volatility or grants changed (was %, now %)', v_before, v_after;
  end if;

  -- V2. Both triggers are still on, and still call these functions.
  select count(*) into v_n
    from pg_trigger t
   where t.tgrelid = 'public.coffee_inventory'::regclass
     and t.tgenabled = 'O'
     and ((t.tgname = 'trg_propagate_coffee_cost' and t.tgfoid = to_regprocedure(c_green))
       or (t.tgname = 'trg_propagate_roasted_cost' and t.tgfoid = to_regprocedure(c_roasted)));
  if v_n <> 2 then
    raise exception 'V2: % of the 2 cost triggers on coffee_inventory are on and call these functions', v_n;
  end if;

  -- V3. The rule finds exactly the coffees each product's cost reads.
  with reach as (
    select r.recipe_id, g.coffee_item
      from (select distinct recipe_id from public.products where recipe_id is not null) r
      cross join lateral public.recipe_effective_green(r.recipe_id) g
  ), rule as (
    select rc.recipe_id, rc.coffee_item
      from public.recipe_components rc
     where rc.coffee_item is not null
    union
    select parent.recipe_id, child.coffee_item
      from public.recipe_components child
      join public.recipe_components parent on parent.component_recipe_id = child.recipe_id
     where child.coffee_item is not null
  ), ruled as (
    select * from rule
     where recipe_id in (select recipe_id from public.products where recipe_id is not null)
  )
  select (select count(*) from (select * from reach except select * from ruled) a)
       + (select count(*) from (select * from ruled except select * from reach) b)
    into v_n;
  if v_n <> 0 then
    raise exception 'V3: % recipe and coffee pair(s) differ between the new rule and what a product cost reads', v_n;
  end if;

  raise notice 'a coffee cost change now touches only the products made with that coffee';
end
$cc493$;
