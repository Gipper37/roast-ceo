-- changing a recipe updates the cost of its products once its shares add up to 100% (cc-623)
--
-- WHAT WAS WRONG
--  A product's coffee cost is worked out from its recipe, but only when the PRODUCT row is
--  written (trg_update_product_cogs). Changing the recipe (a coffee swapped, a share edited, a
--  line added or removed) wrote only recipe_components, so its products kept the old cost until
--  one of the recipe's coffees next changed price. 20261225000020 narrowed that second step to
--  the products made with the coffee, so the wait can now be longer.
--
-- WHY NOT ON EVERY EDIT
--  A recipe is edited one line at a time. Moving 10% from one coffee to another is two saves,
--  and between them the shares add up to 90%. Costing the products then would price nine tenths
--  of a pound of coffee, and that figure goes on to open orders.
--
-- WHAT THIS DOES
--  After any change to recipe lines, looks at the recipe as it now stands. If its shares add up
--  to 100% its active products are re-costed, in the same save. If they do not, nothing happens:
--  the products keep the cost they have, and the save that brings the recipe back to 100% is the
--  one that updates them. Swapping a coffee leaves the total at 100%, so it updates at once.
--  "100%" is the recipe page's own test: within half a percent, so three thirds of 33.3% count.
--
--  A recipe can be made of other recipes, one level deep (recipe_effective_green). Changing a
--  child recipe re-costs the parent's products too, and a parent counts as finished only when
--  its own shares and those of every recipe in it add up to 100%.
--
--  One trigger per kind of write, once per statement, so an import or a coffee being replaced in
--  many recipes re-costs each product once. A write that changes no coffee, recipe or share is
--  ignored: a coffee's price change rewrites these rows only to refresh them, and re-costs the
--  products itself.
--
--  SECURITY DEFINER because the person changing a recipe needs recipe.edit, not a right to edit
--  products, and a refused product row would be skipped in silence. It writes only updated_at,
--  only on products of the recipe's own company. Nobody can call it directly.
--
-- WHAT THIS DOES NOT DO
--  No product is written by this file. On prod, 2026-12-25, no active product was waiting on a
--  recipe change, and 146 of 147 recipes add up to 100% (the other has no active product).
--  A new cost reaches order lines by the existing path (20261225000024: open orders only).
--
-- HOW IT IS PROVED
--  P1 raises unless recipe_effective_green is the text whose one-level reach is copied here (the
--  same on prod and staging 2026-12-25). V1 raises unless all three triggers are on and call the
--  function; V2 unless it is SECURITY DEFINER with a fixed search_path and closed to app roles.
--  scripts/verify/20261225000035_recipe_change_cost_local_tests.sql drives the real triggers on a
--  local copy. Run 2026-12-25: all passed, 20 products of a blend and 14 of a blend of recipes;
--  two people moving 10% between two lines at the same moment also ended on the right cost.
--
-- ORDER. No app change is needed: the app live today works with this applied.
--
-- ROLLBACK (no down file; never edit this once applied): drop the three triggers
--  trg_recipe_lines_cost_products_ins / _upd / _del, then the function.

do $cc623$
declare
  c_reach constant text := 'public.recipe_effective_green(text)';
  v_n     int;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1.
  if to_regprocedure(c_reach) is null
     or md5(pg_get_functiondef(to_regprocedure(c_reach))) <> 'ca40d481b896b4f09ceba1418924231e' then
    raise exception 'P1: % is missing or has changed, so the reach below may no longer match what a product cost reads', c_reach;
  end if;

  execute $ddl$
create function public.recipe_lines_cost_products()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public', 'pg_temp'
as $function$
declare
  v_changed text[];
  v_reached text[];
begin
  -- 1. The recipes whose coffees, recipes or shares really changed.
  if tg_op = 'INSERT' then
    select array_agg(distinct n.recipe_id) into v_changed from new_lines n;
  elsif tg_op = 'DELETE' then
    select array_agg(distinct o.recipe_id) into v_changed from old_lines o;
  else
    select array_agg(distinct r.recipe_id) into v_changed
      from old_lines o
      full join new_lines n using (component_id)
      cross join lateral (values (o.recipe_id), (n.recipe_id)) r(recipe_id)
     where (o.recipe_id, o.coffee_item, o.component_recipe_id, o.percentage)
           is distinct from
           (n.recipe_id, n.coffee_item, n.component_recipe_id, n.percentage);
  end if;
  v_changed := array_remove(v_changed, null);
  if coalesce(cardinality(v_changed), 0) = 0 then
    return null;
  end if;

  -- 2. Those, and the recipes made of them. Same one level as recipe_effective_green.
  select array_agg(x.recipe_id) into v_reached
    from (select unnest(v_changed) as recipe_id
          union
          select rc.recipe_id
            from public.recipe_components rc
           where rc.component_recipe_id = any (v_changed)) x
   where x.recipe_id is not null;

  -- Two people editing lines of one recipe at the same moment would each see the
  -- other's old share, and neither would see 100%. The second waits here, and the
  -- statement below then reads what the first one saved.
  perform 1 from public.roast_recipes rr
    where rr.recipe_id = any (v_reached)
    order by rr.recipe_id
    for no key update;

  -- 3. Touch the products of the finished ones; update_product_total_cogs does the
  -- arithmetic. Finished: the recipe's own shares, and those of every recipe in it,
  -- add up to 100% within half a percent (pctOk on the recipe page).
  update public.products p
     set updated_at = now()
    from public.roast_recipes rr
   where rr.recipe_id = any (v_reached)
     and p.recipe_id  = rr.recipe_id
     and p.company_id = rr.company_id
     and p.is_active  = true
     and p.merge_into_id is null
     and not exists (
         select 1
           from (select rr.recipe_id as part
                 union all
                 select rc.component_recipe_id
                   from public.recipe_components rc
                  where rc.recipe_id = rr.recipe_id
                    and rc.component_recipe_id is not null) parts
          where abs(coalesce((select sum(l.percentage)
                                from public.recipe_components l
                               where l.recipe_id = parts.part), 0) - 1) >= 0.005);
  return null;
end;
$function$
$ddl$;

  execute 'revoke all on function public.recipe_lines_cost_products() from public, anon, authenticated';

  execute $ddl$
comment on function public.recipe_lines_cost_products() is
  'After recipe lines change: re-cost the active products of each recipe touched, and of the recipes made of it, but only where the shares add up to 100%. A half-edited recipe leaves its products alone.'
$ddl$;

  -- A trigger with a transition table takes one kind of write and no column list.
  execute $ddl$
create trigger trg_recipe_lines_cost_products_ins
  after insert on public.recipe_components
  referencing new table as new_lines
  for each statement execute function public.recipe_lines_cost_products()
$ddl$;
  execute $ddl$
create trigger trg_recipe_lines_cost_products_upd
  after update on public.recipe_components
  referencing old table as old_lines new table as new_lines
  for each statement execute function public.recipe_lines_cost_products()
$ddl$;
  execute $ddl$
create trigger trg_recipe_lines_cost_products_del
  after delete on public.recipe_components
  referencing old table as old_lines
  for each statement execute function public.recipe_lines_cost_products()
$ddl$;

  -- V1. tgtype for an AFTER statement trigger: insert 4, delete 8, update 16.
  select count(*) into v_n
    from pg_trigger t
   where t.tgrelid = 'public.recipe_components'::regclass
     and t.tgfoid  = 'public.recipe_lines_cost_products()'::regprocedure
     and t.tgenabled = 'O'
     and (t.tgname, t.tgtype) in (('trg_recipe_lines_cost_products_ins', 4),
                                  ('trg_recipe_lines_cost_products_del', 8),
                                  ('trg_recipe_lines_cost_products_upd', 16));
  if v_n <> 3 then
    raise exception 'V1: % of the 3 triggers on recipe_components are on and call the function', v_n;
  end if;

  -- V2.
  if not exists (select 1 from pg_proc p
                  where p.oid = 'public.recipe_lines_cost_products()'::regprocedure
                    and p.prosecdef
                    and p.proconfig::text like '%search_path=public, pg_temp%')
     or has_function_privilege('authenticated', 'public.recipe_lines_cost_products()', 'execute')
     or has_function_privilege('anon', 'public.recipe_lines_cost_products()', 'execute') then
    raise exception 'V2: the function is not a closed SECURITY DEFINER function with a fixed search_path';
  end if;

  raise notice 'cc-623: a recipe whose shares add up to 100%% now updates the cost of its products when it is changed';
end
$cc623$;
