-- A saved draft is not an order.
--
-- Owner, 2026-12-14: "Add save draft for orders input modal. that order would not go into any
-- orders normal table stuff or feed demand. it would just be saved as a draft."
--
-- WHY ITS OWN TABLE, AND NOT orders.order_status = 'Draft'. That status exists (the standing-order
-- cron writes it, api/cron/standing-orders) and it is NOT out of everything: every reader that
-- excludes by `order_status <> 'Canceled'` counts it. The bagging plan's totals, left-to-pack,
-- backlog and average do (20261128000006, 20261128000007), the six-week average in
-- roast_detail_by_blend does (20261206000011), and the order page's coming-up and revised bars
-- use `not in (Canceled, Delivered)`. A row in `orders` is one more reader away from being demand.
-- A row here is in no order list, no plan and no total, because nothing that reads orders reads
-- this table. Shopify's model is the same: a draft order is its own resource until it is completed.
--
-- WHAT A DRAFT HOLDS. The New Order form as typed, in `form` (dates, PO, notes, zone, lines,
-- discount), so a later field on the form needs no migration here. The customer is a real column,
-- for the list and so a deleted customer cannot leave a dangling id behind. Creating the order
-- from a draft goes through the same createOrder as a fresh one, then deletes the draft.
--
-- THE KEY IS THE DEPLOY INTERLOCK (gotcha_the_key_is_the_deploy_interlock). `order.draft` is new
-- here, so the app's Save draft button stays hidden until this has applied. Its grants are copied
-- from `order.create`, role by role and plan by plan, as they stand when this runs: saving a draft
-- is part of entering an order, and whoever may create one may save one.

begin;

-- Taking a reference to companies, facilities and customers locks them briefly. Five seconds,
-- then roll back, rather than queue every order write behind this.
set local lock_timeout = '5s';

-- ── The table ────────────────────────────────────────────────────────────────
create table if not exists public.draft_orders (
  draft_order_id uuid primary key default gen_random_uuid(),
  company_id     text not null references public.companies(company_id) on delete cascade,
  facility_id    text not null references public.facilities(facility_id) on delete cascade,
  customer_id    text references public.customers(customer_id) on delete set null,
  form           jsonb not null default '{}'::jsonb,
  created_by     text,
  created_at     timestamptz not null default now(),
  updated_by     text,
  updated_at     timestamptz not null default now(),
  constraint draft_orders_form_is_an_object check (jsonb_typeof(form) = 'object'),
  -- A form is a few kilobytes. The cap is for a client that sends something else.
  constraint draft_orders_form_size check (pg_column_size(form) <= 262144)
);

comment on table public.draft_orders is
  'New Order forms saved to finish later. Not orders: in no order list, plan, stock figure or total. Creating the order from one goes through createOrder and then deletes the draft.';
comment on column public.draft_orders.form is
  'The New Order form as typed: dates, PO, notes, zone, lines, discount. The customer is customer_id, not in here.';
comment on column public.draft_orders.created_by is
  'auth.uid() of whoever first saved it, stamped by trg_draft_orders_stamp.';
comment on column public.draft_orders.updated_by is
  'auth.uid() of whoever last saved it, stamped by trg_draft_orders_stamp.';

create index if not exists draft_orders_facility_updated
  on public.draft_orders (facility_id, updated_at desc);

-- Who and when come from the session, not from the client.
create or replace function public.draft_orders_stamp()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    new.created_by := coalesce(auth.uid()::text, new.created_by);
    new.created_at := now();
  else
    new.created_by := old.created_by;
    new.created_at := old.created_at;
    new.company_id := old.company_id;
  end if;
  new.updated_by := coalesce(auth.uid()::text, new.updated_by);
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists trg_draft_orders_stamp on public.draft_orders;
create trigger trg_draft_orders_stamp
  before insert or update on public.draft_orders
  for each row execute function public.draft_orders_stamp();

-- ── Who may see and write one ────────────────────────────────────────────────
alter table public.draft_orders enable row level security;

drop policy if exists draft_orders_read on public.draft_orders;
create policy draft_orders_read on public.draft_orders
  for select to authenticated
  using (company_id in (select public.auth_company_ids())
         and public.auth_has_permission('order.draft', company_id));

-- The facility and the customer must be the company's own.
drop policy if exists draft_orders_insert on public.draft_orders;
create policy draft_orders_insert on public.draft_orders
  for insert to authenticated
  with check (
    company_id in (select public.auth_company_ids())
    and public.auth_has_permission('order.draft', company_id)
    and exists (select 1 from public.facilities f
                 where f.facility_id = draft_orders.facility_id and f.company_id = draft_orders.company_id)
    and (customer_id is null or exists (select 1 from public.customers c
                 where c.customer_id = draft_orders.customer_id and c.company_id = draft_orders.company_id)));

drop policy if exists draft_orders_update on public.draft_orders;
create policy draft_orders_update on public.draft_orders
  for update to authenticated
  using (company_id in (select public.auth_company_ids())
         and public.auth_has_permission('order.draft', company_id))
  with check (
    company_id in (select public.auth_company_ids())
    and public.auth_has_permission('order.draft', company_id)
    and exists (select 1 from public.facilities f
                 where f.facility_id = draft_orders.facility_id and f.company_id = draft_orders.company_id)
    and (customer_id is null or exists (select 1 from public.customers c
                 where c.customer_id = draft_orders.customer_id and c.company_id = draft_orders.company_id)));

drop policy if exists draft_orders_delete on public.draft_orders;
create policy draft_orders_delete on public.draft_orders
  for delete to authenticated
  using (company_id in (select public.auth_company_ids())
         and public.auth_has_permission('order.draft', company_id));

-- 🔴 A bare create table hands authenticated every privilege through the default ACL
-- (gotcha_a_new_table_in_public_grants_authenticated_by_default). Take it all back, then give
-- exactly what the policies above govern.
revoke all on public.draft_orders from public, anon, authenticated;
grant select, insert, update, delete on public.draft_orders to authenticated;
grant all on public.draft_orders to service_role;
revoke all on function public.draft_orders_stamp() from public, anon, authenticated;

drop trigger if exists zzz_guard_demo_readonly on public.draft_orders;
create trigger zzz_guard_demo_readonly
  before insert or update or delete on public.draft_orders
  for each row execute function public.guard_demo_readonly();

-- ── The key ──────────────────────────────────────────────────────────────────
-- The plan gate and the module switch come across too: a tenant whose plan or modules leave them
-- without order entry gets no drafts either.
insert into public.permissions (permission_id, category, label, description, is_plan_gated, feature_key, sort_order)
select 'order.draft', p.category, 'Save draft orders',
       'Save a new order as a draft to finish later. A draft is not an order: it is in no order list, plan or total until the order is created from it.',
       p.is_plan_gated, p.feature_key, p.sort_order
  from public.permissions p
 where p.permission_id = 'order.create'
on conflict (permission_id) do update
  set category = excluded.category, label = excluded.label, description = excluded.description,
      is_plan_gated = excluded.is_plan_gated, feature_key = excluded.feature_key,
      sort_order = excluded.sort_order, updated_at = now();

insert into public.role_permissions (role_id, permission_id, granted, deny_message, updated_by)
select rp.role_id, 'order.draft', rp.granted, null, 'migration:20261214000001'
  from public.role_permissions rp
 where rp.permission_id = 'order.create'
on conflict (role_id, permission_id) do update
  set granted = excluded.granted, deny_message = null,
      updated_at = now(), updated_by = excluded.updated_by;

insert into public.plan_permissions (plan_id, permission_id, granted, updated_reason)
select pp.plan_id, 'order.draft', pp.granted, 'migration:20261214000001, as order.create'
  from public.plan_permissions pp
 where pp.permission_id = 'order.create'
on conflict (plan_id, permission_id) do update
  set granted = excluded.granted, updated_at = now(), updated_reason = excluded.updated_reason;

-- ── Verify ───────────────────────────────────────────────────────────────────
do $$
declare
  v_priv text;
  v_n    int;
begin
  if not exists (select 1 from pg_class where oid = 'public.draft_orders'::regclass and relrowsecurity) then
    raise exception 'draft_orders has no row level security';
  end if;

  select count(*) into v_n from pg_policies where schemaname = 'public' and tablename = 'draft_orders';
  if v_n <> 4 then
    raise exception 'draft_orders: expected 4 policies, found %', v_n;
  end if;

  foreach v_priv in array array['SELECT', 'INSERT', 'UPDATE', 'DELETE'] loop
    if has_table_privilege('anon', 'public.draft_orders', v_priv) then
      raise exception 'anon holds % on draft_orders', v_priv;
    end if;
    -- The control: the same question asked of a grantee that must hold it. Without this the
    -- loop only proves has_table_privilege can say no.
    if not has_table_privilege('authenticated', 'public.draft_orders', v_priv) then
      raise exception 'authenticated lacks % on draft_orders, so the app cannot use it', v_priv;
    end if;
  end loop;
  if has_table_privilege('authenticated', 'public.draft_orders', 'TRUNCATE')
     or has_table_privilege('authenticated', 'public.draft_orders', 'REFERENCES') then
    raise exception 'authenticated kept a default privilege on draft_orders beyond the four it needs';
  end if;

  -- The key is known, and grants exactly what order.create grants, role by role and plan by plan.
  if not exists (select 1 from public.permissions where permission_id = 'order.draft') then
    raise exception 'order.draft is missing: order.create was not found to copy from';
  end if;
  if exists (select 1 from public.permissions d, public.permissions c
              where d.permission_id = 'order.draft' and c.permission_id = 'order.create'
                and (d.is_plan_gated is distinct from c.is_plan_gated or d.feature_key is distinct from c.feature_key)) then
    raise exception 'order.draft is gated differently from order.create (plan or module)';
  end if;
  select count(*) into v_n
    from (select role_id, granted from public.role_permissions where permission_id = 'order.create') c
    full join (select role_id, granted from public.role_permissions where permission_id = 'order.draft') d
      using (role_id)
   where c.granted is distinct from d.granted;
  if v_n > 0 then
    raise exception 'order.draft differs from order.create for % role(s)', v_n;
  end if;
  select count(*) into v_n
    from (select plan_id, granted from public.plan_permissions where permission_id = 'order.create') c
    full join (select plan_id, granted from public.plan_permissions where permission_id = 'order.draft') d
      using (plan_id)
   where c.granted is distinct from d.granted;
  if v_n > 0 then
    raise exception 'order.draft differs from order.create for % plan(s)', v_n;
  end if;

  raise notice 'verified: draft_orders with RLS on order.draft, four policies, anon shut out, authenticated holds exactly select/insert/update/delete, order.draft granted and gated as order.create for every role and plan';
end $$;

commit;
