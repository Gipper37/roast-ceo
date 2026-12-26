-- Local tests for 20261225000035_changing_a_recipe_updates_the_cost_of_its_products_once_its_shares_add_up_to_100.
--
-- NOT FOR PROD OR STAGING. Run it on a throwaway local copy that holds products and recipes
-- and does not have the migration yet, from the repository root:
--
--   createdb -T <a local copy of prod> cc623
--   psql -X -d cc623 -f scripts/verify/20261225000035_recipe_change_cost_local_tests.sql
--
-- Everything, the migration included, runs in one transaction that is rolled back.
-- The copy needs a real auth.uid() for T7, and every row its products and recipe lines point at.
--
--  BEFORE  C1 swapping a coffee leaves the products' cost old (the fault is real).
--  AFTER   T1 swapping a coffee re-costs every active product of the recipe, exactly.
--          T2 taking 10% off one line changes no product; putting it on another re-costs them.
--          T3 removing a line changes no product; adding it back elsewhere re-costs them.
--          T4 changing a recipe inside a blend of recipes re-costs the blend's products.
--          T5 leaving that inner recipe at 90% changes no product of the blend.
--          T6 a write that changes no coffee or share touches no product.
--          T7 a signed-in member, under row level security, gets T1 too.
--          T8 an archived product is not touched.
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

-- Every stored figure right, and every coffee at its own price, so a swap always shows.
update public.coffee_inventory ci set latest_roasted_cost = 3 + n.rn * 0.37
  from (select origin_id, row_number() over (order by origin_id) rn from public.coffee_inventory) n
 where n.origin_id = ci.origin_id;
update public.products set updated_at = now() where is_active;

create temp table pick (what text primary key, recipe_id text);
grant all on pick to public;
-- a two-coffee recipe, at 100%, in products, in no other recipe, owned by a company with a member
insert into pick
select 'blend', r.recipe_id
  from public.roast_recipes r
  join public.companies co on co.company_id = r.company_id and not coalesce(co.is_demo, false)
 where (select count(*) from public.recipe_components c where c.recipe_id = r.recipe_id and c.coffee_item is not null and c.percentage > 0.15) >= 2
   and (select abs(sum(percentage) - 1) < 0.0001 from public.recipe_components c where c.recipe_id = r.recipe_id)
   and not exists (select 1 from public.recipe_components c where c.component_recipe_id = r.recipe_id)
   and exists (select 1 from public.team t where t.company_id = r.company_id and t.auth_user_id is not null
                  and coalesce(t.is_active, true) and t.session_expires_at is null)
 order by (select count(*) from public.products p where p.recipe_id = r.recipe_id and p.is_active and p.weight_lbs > 0) desc limit 1;
-- a recipe made of recipes, with products, and one of the recipes in it
insert into pick
select 'parent', p.recipe_id from public.products p
 where p.is_active and p.weight_lbs > 0
   and exists (select 1 from public.recipe_components c where c.recipe_id = p.recipe_id and c.component_recipe_id is not null)
 group by p.recipe_id order by count(*) desc limit 1;
insert into pick
select 'child', c.component_recipe_id from public.recipe_components c join pick k on k.what = 'parent' and k.recipe_id = c.recipe_id
 order by c.component_recipe_id limit 1;

create function pg_temp.rid(text) returns text language sql stable as $$ select recipe_id from pick where what = $1 $$;
create function pg_temp.line(p_what text, p_n int) returns text language sql stable as $$
  select component_id from public.recipe_components where recipe_id = pg_temp.rid(p_what) and percentage > 0.15
   order by component_id offset p_n - 1 limit 1 $$;
-- a coffee of the same roastery that is not in the recipe
create function pg_temp.other(p_what text) returns text language sql stable as $$
  select ci.origin_id from public.coffee_inventory ci join public.roast_recipes r on r.recipe_id = pg_temp.rid(p_what)
   where ci.facility_id = r.facility_id and ci.company_id = r.company_id
     and not exists (select 1 from public.recipe_components c where c.recipe_id = r.recipe_id and c.coffee_item = ci.origin_id)
   order by ci.latest_roasted_cost desc limit 1 $$;

create temp table snap (product_id text, fig numeric, at tid);
create function pg_temp.keep() returns void language sql as $$
  delete from snap; insert into snap select product_id, total_unit_cogs, ctid from public.products $$;
-- how many products of the recipe hold: a new cost / a rewritten row / a cost that a fresh touch would change
create function pg_temp.look(p_what text, out total int, out changed int, out touched int, out stale int, out strays int) language plpgsql as $$
begin
  select count(*), count(*) filter (where p.total_unit_cogs is distinct from s.fig), count(*) filter (where p.ctid <> s.at)
    into total, changed, touched
    from public.products p join snap s using (product_id)
   where p.recipe_id = pg_temp.rid(p_what) and p.is_active and p.merge_into_id is null and p.weight_lbs > 0;
  select count(*) into strays from public.products p join snap s using (product_id)
   where p.ctid <> s.at and (p.recipe_id is distinct from pg_temp.rid(p_what) or not p.is_active);
  create temp table now_ on commit drop as select product_id, total_unit_cogs fig from public.products where recipe_id = pg_temp.rid(p_what) and is_active;
  update public.products set updated_at = now() where recipe_id = pg_temp.rid(p_what) and is_active;
  select count(*) into stale from now_ n join public.products p using (product_id) where p.total_unit_cogs is distinct from n.fig;
  drop table now_;
end $$;

do $$
declare r record;
begin
  if (select count(*) from pick) <> 3 or pg_temp.other('blend') is null or pg_temp.other('child') is null then
    raise exception 'This copy has no recipes to test with, so it proves nothing';
  end if;
  perform pg_temp.keep();
  update public.recipe_components set coffee_item = pg_temp.other('blend') where component_id = pg_temp.line('blend', 1);
  select * into r from pg_temp.look('blend');
  raise notice 'C1 before: %', r;
  if r.total = 0 or r.changed <> 0 or r.stale <> r.total then raise exception 'C1: the fault did not show: %', r; end if;
end $$;

\i supabase/migrations/20261225000035_changing_a_recipe_updates_the_cost_of_its_products_once_its_shares_add_up_to_100.sql

do $$
declare
  r record; v_line public.recipe_components; v_user uuid; v_n int; v_id text;
begin
  perform pg_temp.keep();
  update public.recipe_components set coffee_item = pg_temp.other('blend') where component_id = pg_temp.line('blend', 1);
  select * into r from pg_temp.look('blend'); raise notice 'T1 %', r;
  if r.changed <> r.total or r.stale <> 0 or r.strays <> 0 then raise exception 'T1 failed'; end if;

  perform pg_temp.keep();
  update public.recipe_components set percentage = percentage - 0.10 where component_id = pg_temp.line('blend', 1);
  select count(*) into v_n from public.products p join snap s using (product_id) where p.ctid <> s.at;
  if v_n <> 0 then raise exception 'T2: a recipe at 90%% touched % products', v_n; end if;
  update public.recipe_components set percentage = percentage + 0.10 where component_id = pg_temp.line('blend', 2);
  select * into r from pg_temp.look('blend'); raise notice 'T2 %', r;
  if r.changed <> r.total or r.stale <> 0 or r.strays <> 0 then raise exception 'T2 failed'; end if;

  perform pg_temp.keep();
  delete from public.recipe_components where component_id = pg_temp.line('blend', 1) returning * into v_line;
  select count(*) into v_n from public.products p join snap s using (product_id) where p.ctid <> s.at;
  if v_n <> 0 then raise exception 'T3: a recipe missing a line touched % products', v_n; end if;
  insert into public.recipe_components (component_id, recipe_id, coffee_item, percentage, facility_id, company_id)
  values ('cc623-new-line', v_line.recipe_id, (select origin_id from public.coffee_inventory ci where ci.facility_id = v_line.facility_id and ci.company_id = v_line.company_id
            and ci.origin_id <> v_line.coffee_item
            and not exists (select 1 from public.recipe_components c where c.recipe_id = v_line.recipe_id and c.coffee_item = ci.origin_id)
            order by latest_roasted_cost limit 1), v_line.percentage, v_line.facility_id, v_line.company_id);
  select * into r from pg_temp.look('blend'); raise notice 'T3 %', r;
  if r.changed <> r.total or r.stale <> 0 or r.strays <> 0 then raise exception 'T3 failed'; end if;

  perform pg_temp.keep();
  update public.recipe_components set coffee_item = pg_temp.other('child') where component_id = pg_temp.line('child', 1);
  select * into r from pg_temp.look('parent'); raise notice 'T4 %', r;
  if r.total = 0 or r.changed <> r.total or r.stale <> 0 then raise exception 'T4 failed'; end if;

  perform pg_temp.keep();
  update public.recipe_components set percentage = percentage - 0.10 where component_id = pg_temp.line('child', 1);
  select count(*) into v_n from public.products p join snap s using (product_id) where p.ctid <> s.at;
  if v_n <> 0 then raise exception 'T5: a blend with an unfinished recipe in it touched % products', v_n; end if;
  update public.recipe_components set percentage = percentage + 0.10 where component_id = pg_temp.line('child', 1);

  perform pg_temp.keep();
  update public.recipe_components set updated_at = now(), reference_profile_session_id = null;
  select count(*) into v_n from public.products p join snap s using (product_id) where p.ctid <> s.at;
  if v_n <> 0 then raise exception 'T6: a write that changed no coffee or share touched % products', v_n; end if;

  select t.auth_user_id into v_user from public.team t join public.roast_recipes rr on rr.company_id = t.company_id
   where rr.recipe_id = pg_temp.rid('blend') and t.auth_user_id is not null
     and coalesce(t.is_active, true) and t.session_expires_at is null limit 1;
  v_id := pg_temp.line('blend', 1);
  perform pg_temp.keep();
  create temp table swap on commit drop as select pg_temp.other('blend') as coffee;
  grant select on swap to public;
  perform set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);
  set local role authenticated;
  update public.recipe_components set coffee_item = (select coffee from swap) where component_id = v_id;
  get diagnostics v_n = row_count;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  if v_n <> 1 then raise exception 'T7: the member could not change the recipe'; end if;
  select * into r from pg_temp.look('blend'); raise notice 'T7 %', r;
  if r.changed <> r.total or r.stale <> 0 or r.strays <> 0 then raise exception 'T7 failed'; end if;

  select product_id into v_id from public.products where recipe_id = pg_temp.rid('blend') and is_active limit 1;
  update public.products set is_active = false where product_id = v_id;
  perform pg_temp.keep();
  update public.recipe_components set coffee_item = pg_temp.other('blend') where component_id = pg_temp.line('blend', 1);
  if (select p.ctid <> s.at from public.products p join snap s using (product_id) where product_id = v_id) then
    raise exception 'T8: an archived product was touched'; end if;

  raise notice 'ALL CHECKS PASSED';
end $$;

rollback;
