-- Local tests for 20261225000020_a_coffees_new_cost_only_touches_the_products_made_with_that_coffee.
--
-- NOT FOR PROD OR STAGING. Run it on a throwaway local copy of the database that still
-- has the old functions, from the repository root:
--
--   createdb -T <a local copy of prod> cc493
--   psql -X -d cc493 -f scripts/verify/20261225000020_coffee_cost_reach_local_tests.sql
--
-- Everything, the migration included, runs in one transaction that is rolled back.
--
-- It changes the cost of EVERY coffee in turn, through the real triggers, each in its own
-- savepoint, and records for each one
--   touched   products the change rewrote (their row version moved)
--   users     active products whose recipe holds the coffee (recipe_effective_green)
--   missed    products still wrong afterwards: touching every active product, which is
--             what the old step 3 did, then changes one of their cost figures
--   plan_rows roast plan rebuild requests queued
-- once for the landed cost (latest_cost) and once for the roasted cost.
--
--  BEFORE (controls: the faults are real, and the test can see them)
--   C1 landed cost: products that do not use the coffee are touched.
--   C2 roasted cost: products made from a blend of recipes are missed.
--   C3 a step 3 that only tests coffee_item misses products too.
--  AFTER
--   T1 landed: touched = users for every coffee, nothing missed.
--   T2 roasted: the same.
--   T3 the plan is still marked stale for every coffee that is in a product.
--   T4 a signed-in member, under row level security, touches the same products.
--   T5 an archived product is not touched.
-- It ends with one line: ALL CHECKS PASSED. Any failed check raises and stops.

\set ON_ERROR_STOP on
\pset pager off
set client_min_messages = notice;

do $$
begin
  if inet_server_addr() is not null then
    raise exception 'This is not a local database (it was reached over the network). Do not run these tests here.';
  end if;
end $$;

begin;

create temp table results (phase text, field text, origin_id text, touched int, users int, missed int, wrongly int, plan_rows int);
grant all on results to public;

create function pg_temp.costs() returns table (product_id text, fig text) language sql as $$
  select p.product_id, concat_ws('|', p.total_coffee_cost, p.total_consumable_cost, p.total_unit_cogs,
                                 p.gross_profit_per_unit, p.cogs_pct, p.margin_pct)
    from public.products p where p.is_active
$$;

create function pg_temp.run(p_phase text, p_field text) returns void language plpgsql as $$
declare
  c record; v_t int; v_u int; v_m int; v_w int; v_d int; v_id bigint;
begin
  for c in select origin_id, facility_id from public.coffee_inventory order by 1 loop
    begin
      create temp table was on commit drop as select product_id, ctid as at, xmin::text as x from public.products;
      select coalesce(max(id), 0) into v_id from public.roast_plan_dirty;
      if p_field = 'latest_cost' then
        update public.coffee_inventory set latest_cost = coalesce(latest_cost, 0) + 1.2345 where origin_id = c.origin_id;
      else
        update public.coffee_inventory set latest_roasted_cost = coalesce(latest_roasted_cost, 0) + 1.2345 where origin_id = c.origin_id;
      end if;
      select count(*) into v_d from public.roast_plan_dirty where id > v_id and reason = 'products';
      create temp table hit on commit drop as
        select p.product_id from public.products p join was w using (product_id) where p.ctid <> w.at;
      create temp table uses on commit drop as
        select p.product_id from public.products p
         where p.is_active and exists (select 1 from public.recipe_effective_green(p.recipe_id) g where g.coffee_item = c.origin_id);
      select count(*) into v_t from hit;
      select count(*) into v_u from uses;
      select count(*) into v_w from hit where product_id not in (select product_id from uses);
      create temp table fig on commit drop as select * from pg_temp.costs();
      update public.products set updated_at = now() where is_active;
      select count(*) into v_m from fig f join pg_temp.costs() n using (product_id) where n.fig is distinct from f.fig;
      raise exception using errcode = 'ZZ493', message = 'undo';
    exception when sqlstate 'ZZ493' then null;
    end;
    insert into results values (p_phase, p_field, c.origin_id, v_t, v_u, v_m, v_w, v_d);
  end loop;
end $$;

-- Start level: every stored figure right, and no roasted cost on file, so that the
-- landed cost is the one a product's cost reads. The roasted runs put one on file.
update public.coffee_inventory set latest_roasted_cost = null where latest_roasted_cost is not null;
update public.products set updated_at = now() where is_active;

select pg_temp.run('1 before', 'latest_cost');
select pg_temp.run('1 before', 'latest_roasted_cost');

-- C3. The tempting wrong fix, then the original text put back for the migration to pin.
do $$
declare v_old text := pg_get_functiondef('public.propagate_coffee_cost_change()'::regprocedure); v_new text;
begin
  v_new := replace(v_old, 'AND p.is_active = true;',
    'AND p.is_active = true AND EXISTS (SELECT 1 FROM recipe_components rc WHERE rc.recipe_id = p.recipe_id AND rc.coffee_item = NEW.origin_id);');
  if v_new = v_old then raise exception 'C3: the wrong fix was not planted'; end if;
  execute v_new;
  perform pg_temp.run('2 wrong fix', 'latest_cost');
  execute v_old;
end $$;

\i supabase/migrations/20261225000020_a_coffees_new_cost_only_touches_the_products_made_with_that_coffee.sql

select pg_temp.run('3 after', 'latest_cost');
select pg_temp.run('3 after', 'latest_roasted_cost');

select phase, field, count(*) as coffees, max(touched) as most_touched, round(avg(touched), 1) as avg_touched,
       max(users) as most_users, sum(wrongly) as touched_for_nothing, sum(missed) as missed,
       max(plan_rows) as most_plan_rows, sum(plan_rows) as all_plan_rows
  from results group by 1, 2 order by 1, 2 desc;

do $$
declare v_n int; v_o record; v_user uuid; v_want int; v_got int;
begin
  if (select count(*) from results where phase = '3 after' and users > 0) = 0
     or not exists (select 1 from public.products p join public.recipe_components rc on rc.recipe_id = p.recipe_id
                     where p.is_active and rc.component_recipe_id is not null) then
    raise exception 'This copy has no product made from a blend of recipes, so it proves nothing';
  end if;
  if (select sum(wrongly) from results where phase = '1 before' and field = 'latest_cost') = 0 then
    raise exception 'C1: the fault did not show'; end if;
  if (select sum(missed) from results where phase = '1 before' and field = 'latest_roasted_cost') = 0 then
    raise exception 'C2: the fault did not show'; end if;
  if (select sum(missed) from results where phase = '2 wrong fix') = 0 then
    raise exception 'C3: the test cannot see a missed product'; end if;
  select count(*) into v_n from results where phase = '3 after' and (touched <> users or wrongly <> 0 or missed <> 0);
  if v_n <> 0 then raise exception 'T1/T2: % coffee run(s) touched the wrong products or missed one', v_n; end if;
  select count(*) into v_n from results where phase = '3 after' and users > 0 and plan_rows = 0;
  if v_n <> 0 then raise exception 'T3: % coffee run(s) did not mark the roast plan', v_n; end if;

  -- T4. A signed-in member of the company that owns the most used coffee.
  select r.origin_id, r.users, ci.company_id into v_o
    from results r join public.coffee_inventory ci using (origin_id)
    join public.companies co on co.company_id = ci.company_id and not coalesce(co.is_demo, false)
   where r.phase = '3 after' and r.field = 'latest_cost'
     and exists (select 1 from public.team t where t.company_id = ci.company_id and t.auth_user_id is not null
                    and coalesce(t.is_active, true) and t.session_expires_at is null)
   order by r.users desc limit 1;
  if v_o.origin_id is null or v_o.users = 0 then raise exception 'T4: no roastery with a member to test as'; end if;
  select t.auth_user_id into v_user from public.team t
   where t.company_id = v_o.company_id and t.auth_user_id is not null
     and coalesce(t.is_active, true) and t.session_expires_at is null limit 1;
  create temp table was4 on commit drop as select product_id, ctid as at from public.products;
  perform set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  set local role authenticated;
  update public.coffee_inventory set latest_cost = coalesce(latest_cost, 0) + 1 where origin_id = v_o.origin_id;
  get diagnostics v_n = row_count;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  if v_n <> 1 then raise exception 'T4: the member could not change the coffee (% rows)', v_n; end if;
  select count(*) into v_got from public.products p join was4 w using (product_id) where p.ctid <> w.at;
  if v_got <> v_o.users then raise exception 'T4: a member touched % products, expected %', v_got, v_o.users; end if;

  -- T5. Archive one product made with that coffee: one fewer is touched.
  update public.products set is_active = false
   where product_id = (select p.product_id from public.products p
                        where p.is_active and exists (select 1 from public.recipe_effective_green(p.recipe_id) g
                                                       where g.coffee_item = v_o.origin_id) limit 1);
  create temp table was5 on commit drop as select product_id, ctid as at from public.products;
  update public.coffee_inventory set latest_cost = latest_cost + 1 where origin_id = v_o.origin_id;
  select count(*) into v_got from public.products p join was5 w using (product_id) where p.ctid <> w.at;
  if v_got <> v_o.users - 1 then raise exception 'T5: % products touched, expected %', v_got, v_o.users - 1; end if;

  raise notice 'ALL CHECKS PASSED';
end $$;

rollback;
