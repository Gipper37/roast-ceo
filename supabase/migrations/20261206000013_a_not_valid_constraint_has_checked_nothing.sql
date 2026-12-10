-- A NOT VALID constraint has never checked a single row.
--
-- `ADD CONSTRAINT ... NOT VALID` means one thing only: do not scan what is
-- already here. The constraint is still enforced on every INSERT and every
-- UPDATE from the moment it exists -- so it reads in the schema exactly like a
-- guarantee, and `\d` prints it beside the validated ones, while the rows that
-- were in the table when it was added have never been looked at. Whatever was
-- wrong before stays wrong, invisibly, forever.
--
-- 36 of the 228 check constraints in public were in that state. Two kinds:
--
--   26 are `CHECK (company_id IS NOT NULL)` on tenant tables. company_id is
--      the column RLS filters on, so a row with a NULL there is not a slightly
--      wrong row -- it is a row no tenant policy can match. It is invisible on
--      every screen, uneditable and undeletable through the app, and silently
--      absent from every total, while service_role and the SQL editor still
--      see it. That is the worst shape a bad row can have: it cannot be found
--      by the people whose data it is.
--
--   10 are value invariants -- par and restock_level non-negative on both
--      inventories, products.price non-negative, products.weight_lbs positive,
--      products.group_id not null, recipe_components.percentage within 0..1,
--      order_details.quantity positive unless it carries a short_reason, and
--      orders: an open invoice has a total.
--
-- MEASURED BEFORE WRITING THIS, against prod, on 2026-12-06: zero violations.
-- All 36 were probed, not a sample -- the expression came out of
-- pg_get_constraintdef per constraint rather than being retyped, so the scope
-- is generated and cannot quietly miss one (gotcha_a_hand_listed_sweep_misses
-- _most_of_it). Each was counted as `where not (<the constraint's own expr>)`,
-- which is the definitive negation: a CHECK PASSES when its expression is
-- NULL, so `where not (expr)` is the only form that asks the question the
-- constraint actually asks. Two controls ran alongside and both found rows
-- (16,624 each on orders), so a zero here is a zero and not a broken probe
-- (feedback_a_filter_is_not_a_verdict).
--
-- WHY THIS CANNOT FAIL ON PROD LATER. A NOT VALID check constraint rejects a
-- violating write -- verified, not assumed: inserting a NULL company_id into a
-- table carrying one errors 23514 today. So no row written between the
-- measurement and this release can violate one of these. The only rows that
-- could are the ones that were already there, and there are none. If that is
-- somehow wrong, VALIDATE raises and the whole release rolls back, which is
-- the correct outcome -- it would mean prod holds a row no tenant can see, and
-- that is worth stopping for.
--
-- WHY VALIDATE AND NOT `SET NOT NULL`. Different question. SET NOT NULL takes
-- ACCESS EXCLUSIVE, which queues every read and write on a hot table behind it
-- (gotcha_charging_a_roast_holds_locks_for_17_seconds). VALIDATE CONSTRAINT
-- takes SHARE UPDATE EXCLUSIVE -- verified -- which blocks neither reads nor
-- writes; it only conflicts with other DDL and with VACUUM, and the only thing
-- running DDL here is this release. All 36 locks are held to commit, so for a
-- few seconds no other migration could start; nothing a roaster does is
-- affected. And the question being asked is "do the rows already here comply",
-- which is precisely what VALIDATE answers and nothing else does.
--
-- NO NEW KEY, NO NEW COLUMN, NO GRANT. This adds no surface: it changes no
-- write path (the constraints already refused violating writes), exposes
-- nothing new to read, and creates no column that would need its own privilege
-- (gotcha_a_new_column_inherits_no_column_privilege). So there is no
-- permission key, role or plan row to ship with it.
--
-- NO POSTGREST RELOAD. No table, column, view or function changes here, so its
-- schema cache has nothing new to learn.
--
-- ONE THING THIS SURFACES AND DOES NOT FIX. Validating
-- size_company_id_not_null forbids nothing that was allowed a minute ago -- the
-- constraint has refused a NULL-company_id size row since the day it was
-- added. But the app still reads global catalogue sizes as
-- `.or('company_id.eq.<id>,company_id.is.null')`, and prod has 0 such rows.
-- That is a dead branch kept alive by a shape the database already refuses.
-- Left alone here; it is a code change, not a constraint change.

begin;

-- 🔴 A LOCK TIMEOUT. VALIDATE takes SHARE UPDATE EXCLUSIVE, which does not
-- block the app -- but it still queues behind a long-running transaction or a
-- manual VACUUM, and everything behind it queues too. Five seconds, then fail
-- and roll back: a red release is cheaper than a stalled roastery.
set local lock_timeout = '5s';

do $validate$
declare
  r record;
  v_done   int := 0;
  v_absent int := 0;
  v_already int := 0;
begin
  for r in
    select * from (values
      ('coffee_inventory',          'coffee_inventory_company_id_not_null'),
      ('coffee_inventory',          'coffee_inventory_par_nonnegative'),
      ('coffee_inventory',          'coffee_inventory_restock_level_nonnegative'),
      ('coffee_inventory_history',  'coffee_inventory_history_company_id_not_null'),
      ('coffee_inventory_purchased', 'coffee_inventory_purchased_company_id_not_null'),
      ('consumable_inventory',      'consumable_inventory_company_id_not_null'),
      ('consumable_inventory',      'consumable_inventory_par_nonnegative'),
      ('consumable_inventory',      'consumable_inventory_restock_level_nonnegative'),
      ('consumable_inventory_history', 'consumable_inventory_history_company_id_not_null'),
      ('consumable_inventory_purchased', 'consumable_inventory_purchased_company_id_not_null'),
      ('customer_notes_detail',     'customer_notes_detail_company_id_not_null'),
      ('customers',                 'customers_company_id_not_null'),
      ('facilities',                'facilities_company_id_not_null'),
      ('order_details',             'order_details_company_id_not_null'),
      ('order_details',             'order_details_quantity_positive'),
      ('orders',                    'orders_company_id_not_null'),
      ('orders',                    'orders_open_has_total_chk'),
      ('product_consumables',       'product_consumables_company_id_not_null'),
      ('products',                  'products_company_id_not_null'),
      ('products',                  'products_group_id_not_null'),
      ('products',                  'products_price_nonnegative'),
      ('products',                  'products_weight_lbs_positive'),
      ('products_price_log',        'products_price_log_company_id_not_null'),
      ('recipe_components',         'recipe_components_company_id_not_null'),
      ('recipe_components',         'recipe_components_percentage_range'),
      ('roast_log',                 'roast_log_company_id_not_null'),
      ('roast_recipes',             'roast_recipes_company_id_not_null'),
      ('sales_area',                'sales_area_company_id_not_null'),
      ('sales_goals',               'sales_goals_company_id_not_null'),
      ('sales_notes',               'sales_notes_company_id_not_null'),
      ('sales_parameters',          'sales_parameters_company_id_not_null'),
      ('sales_tasks',               'sales_tasks_company_id_not_null'),
      ('shipment_received',         'shipment_received_company_id_not_null'),
      ('size',                      'size_company_id_not_null'),
      ('supplier',                  'supplier_company_id_not_null'),
      ('team',                      'team_company_id_not_null')
    ) as t(tbl, con)
  loop
    -- Guarded per constraint rather than 36 bare ALTERs, so a constraint a
    -- peer has since dropped skips with a notice instead of reddening the
    -- release, and a re-apply is a no-op. VALIDATE on an already-valid
    -- constraint is silently fine -- verified -- but counting it separately
    -- makes the release say which of the three cases each one hit.
    if not exists (
      select 1 from pg_constraint c
      join pg_class t2 on t2.oid = c.conrelid
      join pg_namespace n on n.oid = t2.relnamespace
      where n.nspname = 'public' and t2.relname = r.tbl and c.conname = r.con
        and c.contype::text = 'c'
    ) then
      raise notice 'skipped: %.% is not there any more', r.tbl, r.con;
      v_absent := v_absent + 1;
      continue;
    end if;

    if exists (
      select 1 from pg_constraint c
      join pg_class t2 on t2.oid = c.conrelid
      join pg_namespace n on n.oid = t2.relnamespace
      where n.nspname = 'public' and t2.relname = r.tbl and c.conname = r.con
        and c.convalidated
    ) then
      v_already := v_already + 1;
      continue;
    end if;

    execute format('alter table public.%I validate constraint %I', r.tbl, r.con);
    v_done := v_done + 1;
  end loop;

  raise notice 'validated %, already valid %, absent %', v_done, v_already, v_absent;
end
$validate$;

do $verify$
declare
  v_stuck text;
  v_left  int;
begin
  -- The assertion: none of the 36 is still sitting there unvalidated. This
  -- passes when a constraint was validated and when a peer has dropped it, and
  -- fails only in the one case that matters -- it is still NOT VALID, meaning
  -- this migration did not do its job. So it can pass and it can raise
  -- (gotcha_a_verify_block_that_can_only_raise).
  select string_agg(t.relname || '.' || c.conname, ', ' order by c.conname)
    into v_stuck
    from pg_constraint c
    join pg_class t on t.oid = c.conrelid
    join pg_namespace n on n.oid = t.relnamespace
   where n.nspname = 'public'
     and c.contype::text = 'c'
     and not c.convalidated
     and c.conname in (
       'coffee_inventory_company_id_not_null','coffee_inventory_par_nonnegative',
       'coffee_inventory_restock_level_nonnegative',
       'coffee_inventory_history_company_id_not_null',
       'coffee_inventory_purchased_company_id_not_null',
       'consumable_inventory_company_id_not_null','consumable_inventory_par_nonnegative',
       'consumable_inventory_restock_level_nonnegative',
       'consumable_inventory_history_company_id_not_null',
       'consumable_inventory_purchased_company_id_not_null',
       'customer_notes_detail_company_id_not_null','customers_company_id_not_null',
       'facilities_company_id_not_null','order_details_company_id_not_null',
       'order_details_quantity_positive','orders_company_id_not_null',
       'orders_open_has_total_chk','product_consumables_company_id_not_null',
       'products_company_id_not_null','products_group_id_not_null',
       'products_price_nonnegative','products_weight_lbs_positive',
       'products_price_log_company_id_not_null','recipe_components_company_id_not_null',
       'recipe_components_percentage_range','roast_log_company_id_not_null',
       'roast_recipes_company_id_not_null','sales_area_company_id_not_null',
       'sales_goals_company_id_not_null','sales_notes_company_id_not_null',
       'sales_parameters_company_id_not_null','sales_tasks_company_id_not_null',
       'shipment_received_company_id_not_null','size_company_id_not_null',
       'supplier_company_id_not_null','team_company_id_not_null');

  if v_stuck is not null then
    raise exception 'still NOT VALID after this migration: %', v_stuck;
  end if;

  -- Informational, deliberately NOT an assertion: a peer may add a NOT VALID
  -- constraint on purpose for a table with known bad rows, and that is theirs
  -- to validate, not this release's business.
  select count(*) into v_left
    from pg_constraint c
    join pg_class t on t.oid = c.conrelid
    join pg_namespace n on n.oid = t.relnamespace
   where n.nspname = 'public' and c.contype::text = 'c' and not c.convalidated;

  raise notice 'verified: none of the 36 is unvalidated; % NOT VALID check constraint(s) remain in public', v_left;
end
$verify$;

commit;
