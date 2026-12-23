-- a blend recipe can only use its own roastery's coffee and recipes
--
-- WHAT WAS WRONG
--  recipe_components ties a recipe line to its coffee and its recipes by single-column
--  foreign keys only:
--      coffee_item          -> coffee_inventory(origin_id)
--      recipe_id            -> roast_recipes(recipe_id)
--      component_recipe_id  -> roast_recipes(recipe_id)
--  Nothing tied any of them to the line's own company_id, and its RLS policy
--  (tenant_company_access) checks only that company_id. The write paths take the coffee and
--  the recipe ids from the browser (recipes/actions.ts addRecipeComponent,
--  addRecipeComponentRecipe, the component's coffee change). So a member could write a line in
--  their own company that names another roastery's coffee or recipe with one direct call to
--  /rest/v1/recipe_components. A reader that walks a blend to its green with owner rights
--  (_pack_draw_plan_core is SECURITY DEFINER) would then follow it into the other company's
--  coffee, and the invoker readers would silently cost the line at nothing, because RLS
--  hides that coffee from them. 20261203000001 logged this as owed ("a composite FK on
--  recipe_components (coffee_item, company_id)").
--  The same fence went on purchases in 20261202000002, which is on prod and already
--  created coffee_inventory_origin_company_key UNIQUE (origin_id, company_id).
--
-- WHAT THIS DOES
--  1. roast_recipes_recipe_company_key UNIQUE (recipe_id, company_id). Redundant against
--     the primary key; it exists so the recipe foreign keys below can be declared.
--  2. Three composite foreign keys on recipe_components, each requiring the parent to
--     belong to the line's company:
--       (coffee_item, company_id)         -> coffee_inventory(origin_id, company_id)
--       (recipe_id, company_id)           -> roast_recipes(recipe_id, company_id)  on delete cascade
--       (component_recipe_id, company_id) -> roast_recipes(recipe_id, company_id)  on delete cascade
--     The single-column keys stay, as 20261202000002 kept its own, so what a delete of a
--     coffee or a recipe does is unchanged: the two recipe keys cascade as the old ones do.
--     The coffee key is NO ACTION. Its old key's SET NULL cannot be copied as it stands (it
--     would null company_id, which recipe_components_company_id_not_null refuses), and it
--     changes nothing anyway: nulling coffee_item on a coffee line breaks
--     recipe_components_one_source, so deleting a coffee a blend uses is refused today and
--     stays refused. Nothing in the app or the database deletes a coffee or a recipe.
--     MATCH SIMPLE leaves a line with no coffee (a recipe line) or no sub-recipe (a coffee
--     line) to the key it does have, as recipe_components_one_source intends. company_id is
--     never NULL (the CHECK above), so no line passes a key vacuously.
--  All are validated as they are added, not NOT VALID: a NOT VALID key has checked nothing
--  (20261206000013).
--  No app change: the screens only ever offer the company's own coffee and recipes, so a
--  refusal is reachable only by a crafted call.
--
-- HOW IT IS PROVED
--  P1 refuses to start, naming the count, if any line already crosses a tenant, dangles, or
--  has no company. Staging 2026-12-23: 48 lines, 0 of each.
--  Prod, read-only, 2026-12-23: 225 lines, 0 of each.
--  V1 raises unless all three keys and the unique key exist, are validated, and say exactly
--  what is above. V1 raised against the unchanged schema (control).
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP, then, in a
--  transaction that rolled back, as the demo company's company_admin:
--   a coffee line, a coffee change and a recipe line in the company's own data still save;
--   a line naming another company's coffee, recipe or sub-recipe is refused (23503), and
--   each of the three was accepted before (control);
--   deleting a recipe still deletes its lines; deleting a coffee a blend uses is still
--   refused, as before.
--
-- ROLLBACK (no down file; never edit this once applied):
--  alter table public.recipe_components drop constraint recipe_components_coffee_company_fkey,
--    drop constraint recipe_components_recipe_company_fkey,
--    drop constraint recipe_components_component_recipe_company_fkey;
--  alter table public.roast_recipes drop constraint roast_recipes_recipe_company_key;

begin;
set local lock_timeout = '5s';

-- P1. Preconditions: the parent key 20261202000002 created, none of these exists yet, and no
--     line would fail a key as it is added.
do $pre$
declare
  v_coffee_cross int;
  v_recipe_cross int;
  v_sub_cross    int;
  v_dangling     int;
  v_null_company int;
  v_null_recipe_company int;
begin
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.coffee_inventory'::regclass
                    and conname = 'coffee_inventory_origin_company_key'
                    and contype = 'u'
                    and pg_get_constraintdef(oid) = 'UNIQUE (origin_id, company_id)') then
    raise exception 'P1: coffee_inventory_origin_company_key UNIQUE (origin_id, company_id) is missing (20261202000002)';
  end if;
  if exists (select 1 from pg_constraint
              where conname in ('roast_recipes_recipe_company_key',
                                'recipe_components_coffee_company_fkey',
                                'recipe_components_recipe_company_fkey',
                                'recipe_components_component_recipe_company_fkey')) then
    raise exception 'P1: one of the constraints this adds already exists';
  end if;

  select count(*) filter (where ci.origin_id is not null and ci.company_id is distinct from rc.company_id),
         count(*) filter (where rr.recipe_id is not null and rr.company_id is distinct from rc.company_id),
         count(*) filter (where sub.recipe_id is not null and sub.company_id is distinct from rc.company_id),
         count(*) filter (where (rc.coffee_item is not null and ci.origin_id is null)
                             or (rc.recipe_id is not null and rr.recipe_id is null)
                             or (rc.component_recipe_id is not null and sub.recipe_id is null)),
         count(*) filter (where rc.company_id is null)
    into v_coffee_cross, v_recipe_cross, v_sub_cross, v_dangling, v_null_company
    from public.recipe_components rc
    left join public.coffee_inventory ci on ci.origin_id = rc.coffee_item
    left join public.roast_recipes rr   on rr.recipe_id  = rc.recipe_id
    left join public.roast_recipes sub  on sub.recipe_id = rc.component_recipe_id;
  select count(*) into v_null_recipe_company from public.roast_recipes where company_id is null;

  if v_coffee_cross + v_recipe_cross + v_sub_cross + v_dangling + v_null_company + v_null_recipe_company <> 0 then
    raise exception 'P1: recipe lines that a key would refuse: % name another company''s coffee, % another company''s recipe, % another company''s sub-recipe, % dangle, % have no company; % recipes have no company. Look at those rows; do not delete them to get past this.',
      v_coffee_cross, v_recipe_cross, v_sub_cross, v_dangling, v_null_company, v_null_recipe_company;
  end if;
end
$pre$;

-- 1. The parent key the recipe foreign keys need.
alter table public.roast_recipes
  add constraint roast_recipes_recipe_company_key
  unique (recipe_id, company_id);

-- 2. A recipe line may only name coffee and recipes of its own company.
alter table public.recipe_components
  add constraint recipe_components_coffee_company_fkey
  foreign key (coffee_item, company_id)
  references public.coffee_inventory (origin_id, company_id);

alter table public.recipe_components
  add constraint recipe_components_recipe_company_fkey
  foreign key (recipe_id, company_id)
  references public.roast_recipes (recipe_id, company_id)
  on delete cascade;

alter table public.recipe_components
  add constraint recipe_components_component_recipe_company_fkey
  foreign key (component_recipe_id, company_id)
  references public.roast_recipes (recipe_id, company_id)
  on delete cascade;

-- V1. Verify against the catalog as it now stands.
do $verify$
declare
  v_want text[][] := array[
    array['public.roast_recipes'::text, 'roast_recipes_recipe_company_key',
          'UNIQUE (recipe_id, company_id)'],
    array['public.recipe_components', 'recipe_components_coffee_company_fkey',
          'FOREIGN KEY (coffee_item, company_id) REFERENCES coffee_inventory(origin_id, company_id)'],
    array['public.recipe_components', 'recipe_components_recipe_company_fkey',
          'FOREIGN KEY (recipe_id, company_id) REFERENCES roast_recipes(recipe_id, company_id) ON DELETE CASCADE'],
    array['public.recipe_components', 'recipe_components_component_recipe_company_fkey',
          'FOREIGN KEY (component_recipe_id, company_id) REFERENCES roast_recipes(recipe_id, company_id) ON DELETE CASCADE']
  ];
  v_def text;
  v_ok  boolean;
begin
  for i in 1 .. array_length(v_want, 1) loop
    select pg_get_constraintdef(c.oid), c.convalidated into v_def, v_ok
      from pg_constraint c
     where c.conrelid = v_want[i][1]::regclass and c.conname = v_want[i][2];
    if v_def is null then
      raise exception 'V1: % is missing on %', v_want[i][2], v_want[i][1];
    end if;
    if v_def is distinct from v_want[i][3] then
      raise exception 'V1: % reads %, expected %', v_want[i][2], v_def, v_want[i][3];
    end if;
    if not v_ok then
      raise exception 'V1: % is not validated, so it has checked nothing', v_want[i][2];
    end if;
    v_def := null; v_ok := null;
  end loop;

  -- The old single-column keys are still there, so what a delete does is unchanged.
  if (select count(*) from pg_constraint
       where conrelid = 'public.recipe_components'::regclass
         and conname in ('recipe_components_coffee_item_fkey',
                         'recipe_components_recipe_id_fkey',
                         'recipe_components_component_recipe_id_fkey')) <> 3 then
    raise exception 'V1: a single-column key on recipe_components went missing';
  end if;

  raise notice 'recipe_components: a recipe line can only name its own company''s coffee, recipe and sub-recipe';
end
$verify$;

notify pgrst, 'reload schema';

commit;
