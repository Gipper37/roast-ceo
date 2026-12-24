-- a recipe lists each coffee once
--
-- WHAT WAS WRONG
--  Nothing stopped a recipe from listing the same green coffee on two lines. The table's
--  only unique keys are the primary key and recipe_components_one_parent_child, which covers
--  a blend of RECIPES (recipe_id, component_recipe_id) and not a coffee line. The app did not
--  stop it either: the add picker on a recipe offered coffees already on it, both
--  new-recipe forms let two rows pick the same coffee, addRecipeComponent inserted without
--  looking, and archiving a coffee with a replacement repointed a recipe onto a coffee it
--  already had.
--  The readers are written for one line per (recipe, coffee). A reader that walks the lines
--  of a recipe hands each line its own share, so a coffee on two lines takes a second share
--  of whatever is being divided up, loose roasted coffee included.
--  Prod, read-only, 2026-12-23: 225 lines, one repeat. Recipe "BR Blend" (Post-Blend, active,
--  not demo) lists coffee 787e3c83 "Chocolate" twice at 0.5 each, neither line with a
--  reference profile:
--      8b288f23-487a-4a88-9271-5d6396a7094c  created 2026-10-05 09:44:36.746
--      0cabf2b6-ebe4-40ed-8e8a-082e10b98d19  created 2026-10-05 09:44:37.495
--  0.75 s apart, right after the recipe itself: the multi-row create form. The only other
--  repeated recipe there is "Maui Blend - Dark/Light", a blend of two RECIPES, which is a
--  different key and is left alone. Nothing references recipe_components.component_id (no
--  foreign key, no other column of that name).
--  Staging, 2026-12-23: 49 lines, no repeats.
--
-- WHAT THIS DOES
--  1. Merges every repeated (recipe, coffee) into ONE line carrying the sum of their shares:
--     the oldest line is kept and its percentage set to the sum, the others are deleted. The
--     recipe still means what it meant: BR Blend becomes one Chocolate line at 1.0, which is
--     what 0.5 + 0.5 of the same coffee already was. Each recipe's total share per coffee is
--     recorded before and asserted unchanged after. trg_sync_recipe_costs re-costs the kept
--     line, and roast_plan_touch marks the plan stale. Its type is left as the roaster set it.
--     It refuses, and changes nothing, if any repeated pair disagrees on its reference
--     profile (that could be the same green on two curves, which a person has to decide), or
--     if a pair's shares add up past 1.
--  2. recipe_components_one_coffee_per_recipe UNIQUE (recipe_id, coffee_item) WHERE
--     coffee_item IS NOT NULL, the coffee twin of recipe_components_one_parent_child, so a
--     repeat cannot come back by any path. The app now refuses one in plain words before
--     this key is reached.
--  The table is locked against writers (readers pass) from the merge until the key exists,
--  so no new repeat can land in between. One statement, so it all lands or none of it does.
--  The file has no BEGIN/COMMIT so it could be rehearsed inside begin ... rollback.
--
-- HOW IT IS PROVED
--  P1 refuses to start if the key already exists, or on a pair it cannot merge by meaning.
--  V1 raises unless every recipe's total share per coffee is what it was, no (recipe,
--  coffee) appears twice, exactly the extra lines were removed, and the key exists, is
--  unique, valid and says exactly what is above.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop index public.recipe_components_one_coffee_per_recipe;
--  The merged lines are not split again: 0.5 + 0.5 of one coffee and 1.0 of it are the same
--  recipe.

do $merge$
declare
  v_split    int;
  v_over     int;
  v_before   jsonb;
  v_after    jsonb;
  v_rows_0   int;
  v_rows_1   int;
  v_extra    int;
  v_left     int;
  v_def      text;
  v_unique   boolean;
  v_valid    boolean;
  r          record;
begin
  -- Wait at most 5 s for the lock, so a long transaction elsewhere fails this rather than
  -- queueing every writer behind it. Local to this statement's transaction.
  perform set_config('lock_timeout', '5s', true);

  -- P1. Preconditions.
  if to_regclass('public.recipe_components_one_coffee_per_recipe') is not null then
    raise exception 'P1: recipe_components_one_coffee_per_recipe already exists';
  end if;

  -- Writers wait; readers pass. Held until this statement's transaction ends.
  lock table public.recipe_components in share row exclusive mode;

  select count(*) filter (where n_profiles > 1 or n_facilities > 1 or n_companies > 1),
         count(*) filter (where total > 1)
    into v_split, v_over
    from (select count(distinct coalesce(reference_profile_session_id, '')) as n_profiles,
                 count(distinct coalesce(facility_id, ''))                  as n_facilities,
                 count(distinct coalesce(company_id, ''))                   as n_companies,
                 sum(percentage)                                            as total
            from public.recipe_components
           where coffee_item is not null
           group by recipe_id, coffee_item
          having count(*) > 1) g;
  if v_split <> 0 then
    raise exception 'P1: % recipes list one coffee on lines with different reference profiles, facilities or companies. That may be the same green on two curves; a person has to decide. Nothing was changed.', v_split;
  end if;
  if v_over <> 0 then
    raise exception 'P1: % recipes list one coffee on lines whose shares add up past 100%%. Nothing was changed.', v_over;
  end if;

  select count(*) into v_rows_0 from public.recipe_components;
  select coalesce(sum(n - 1), 0) into v_extra
    from (select count(*) as n from public.recipe_components
           where coffee_item is not null group by recipe_id, coffee_item having count(*) > 1) g;
  select coalesce(jsonb_object_agg(recipe_id || '|' || coffee_item, total), '{}'::jsonb) into v_before
    from (select recipe_id, coffee_item, sum(percentage) as total from public.recipe_components
           where coffee_item is not null group by recipe_id, coffee_item) t;

  -- 1. One line per (recipe, coffee), carrying the sum of the shares.
  for r in
    select recipe_id, coffee_item, count(*) as n, sum(percentage) as total,
           (array_agg(component_id order by created_at nulls last, component_id))[1] as keep_id
      from public.recipe_components
     where coffee_item is not null
     group by recipe_id, coffee_item
    having count(*) > 1
  loop
    delete from public.recipe_components
     where recipe_id = r.recipe_id
       and coffee_item = r.coffee_item
       and component_id <> r.keep_id;
    update public.recipe_components
       set percentage = r.total
     where component_id = r.keep_id;
    raise notice 'recipe %: coffee % was on % lines, now on one (%) at %',
      r.recipe_id, r.coffee_item, r.n, r.keep_id, r.total;
  end loop;

  -- 2. And it stays that way.
  execute 'create unique index recipe_components_one_coffee_per_recipe '
       || 'on public.recipe_components (recipe_id, coffee_item) '
       || 'where coffee_item is not null';

  -- V1. Verify, inside the same statement, so a failure undoes all of it.
  select coalesce(jsonb_object_agg(recipe_id || '|' || coffee_item, total), '{}'::jsonb) into v_after
    from (select recipe_id, coffee_item, sum(percentage) as total from public.recipe_components
           where coffee_item is not null group by recipe_id, coffee_item) t;
  if v_after is distinct from v_before then
    raise exception 'V1: a recipe''s share of a coffee changed in the merge';
  end if;

  select count(*) into v_left
    from (select 1 from public.recipe_components
           where coffee_item is not null group by recipe_id, coffee_item having count(*) > 1) g;
  if v_left <> 0 then
    raise exception 'V1: % recipes still list a coffee twice', v_left;
  end if;

  select count(*) into v_rows_1 from public.recipe_components;
  if v_rows_0 - v_rows_1 <> v_extra then
    raise exception 'V1: % lines were removed, expected exactly the % repeats', v_rows_0 - v_rows_1, v_extra;
  end if;

  select pg_get_indexdef(i.indexrelid), i.indisunique, i.indisvalid
    into v_def, v_unique, v_valid
    from pg_index i
   where i.indexrelid = to_regclass('public.recipe_components_one_coffee_per_recipe');
  if v_def is distinct from
     'CREATE UNIQUE INDEX recipe_components_one_coffee_per_recipe ON public.recipe_components USING btree (recipe_id, coffee_item) WHERE (coffee_item IS NOT NULL)' then
    raise exception 'V1: recipe_components_one_coffee_per_recipe reads %', coalesce(v_def, '(missing)');
  end if;
  if not (v_unique and v_valid) then
    raise exception 'V1: recipe_components_one_coffee_per_recipe is not a valid unique index';
  end if;

  raise notice 'recipe_components: % repeated lines merged; a recipe now lists each coffee once', v_extra;
end
$merge$;

notify pgrst, 'reload schema';
