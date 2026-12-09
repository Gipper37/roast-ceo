-- An older Shopify event cannot overwrite a newer one.
--
-- The drain applies orders/updated and orders/cancelled to the STRATA order by
-- writing order_status and payment_status from whatever payload it is holding.
-- Deliveries are not ordered: a retry of an older delivery can land after a
-- newer one, and the drain processes by OUR received_at, not by when the change
-- happened. So an update that said "pending" could be applied after the one
-- that said "paid", and the order went back into the Send-invoices queue for
-- money Shopify already had -- the double bill this whole feature exists to
-- prevent, reintroduced by delivery order.
--
-- 🔴 WHY NOT X-Shopify-Triggered-At. That header is the DELIVERY's clock. Two
-- deliveries about the same order can carry different triggered_at values for
-- one and the same state of the order (a redelivery; a cancelled event and the
-- updated event for the same change). Shopify's own `updated_at` on the order
-- payload is the ORDER's version stamp: every change bumps it, and two
-- payloads with the same updated_at describe the same order. That is the
-- row's own version, not a clock we compare against another clock
-- [[gotcha_two_clocks_for_one_event]]. The drain applies a payload only when
-- its updated_at is at or after the one stored here; a delete carries no
-- payload and is terminal, so it applies regardless.
--
-- The column is written by the drain through the service role and read by
-- nothing in the UI. orders is granted at TABLE level to authenticated and
-- service_role (checked on prod 2026-12-08: table_privileges, not column
-- grants), so a new column is covered without a GRANT of its own; the verify
-- block proves that rather than assuming it.

begin;

alter table public.orders
  add column if not exists shopify_updated_at timestamptz;

comment on column public.orders.shopify_updated_at is
  'Shopify''s own updated_at for this order as of the last payload the drain applied. '
  'An orders/updated or orders/cancelled payload is applied only when its updated_at is at or '
  'after this; a delete is terminal and applies regardless. Null for orders not from Shopify.';

-- ── Verify ────────────────────────────────────────────────────────────────────
do $$
declare
  typ  text;
  nul  text;
  ok   boolean;
begin
  select data_type, is_nullable into typ, nul
    from information_schema.columns
   where table_schema = 'public' and table_name = 'orders'
     and column_name = 'shopify_updated_at';
  if typ is null then
    raise exception 'orders.shopify_updated_at is missing';
  end if;
  if typ <> 'timestamp with time zone' then
    raise exception 'orders.shopify_updated_at must be timestamptz, is %', typ;
  end if;
  if nul <> 'YES' then
    raise exception 'orders.shopify_updated_at must be nullable: every order not from Shopify has no value';
  end if;

  -- CONTROL: the sibling column this one is keyed beside is still there, so the
  -- reads above hit the table this migration touched.
  if not exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'orders' and column_name = 'shopify_order_id'
  ) then
    raise exception 'control failed: orders.shopify_order_id is missing, so this is not the table under test';
  end if;

  -- The drain writes this column as service_role and the order pages read the
  -- row as authenticated. Both must hold on the NEW column, or the table-level
  -- grant this file relies on is not what the database has.
  select has_column_privilege('service_role', 'public.orders', 'shopify_updated_at', 'update') into ok;
  if not ok then
    raise exception 'service_role cannot UPDATE orders.shopify_updated_at: the grant is not table-level, add one';
  end if;
  select has_column_privilege('authenticated', 'public.orders', 'shopify_updated_at', 'select') into ok;
  if not ok then
    raise exception 'authenticated cannot SELECT orders.shopify_updated_at: a select * on orders would now fail for every user';
  end if;
  -- CONTROL: a role that holds no write anywhere answers false, so
  -- has_column_privilege is not answering true for every role. pg_read_all_data
  -- is predefined, exists on every database this file runs on, and is never
  -- granted UPDATE. anon was the control here first, and that read depended on
  -- which database ran it: prod grants anon nothing on orders, staging grants it
  -- the whole table, and the file failed there (CI run 48429713658).
  select has_column_privilege('pg_read_all_data', 'public.orders', 'shopify_updated_at', 'update') into ok;
  if ok then
    raise exception 'control failed: pg_read_all_data can UPDATE orders.shopify_updated_at, so the privilege read proves nothing';
  end if;

  raise notice 'orders.shopify_updated_at: timestamptz, nullable, service_role may update it and authenticated may read it (control: pg_read_all_data may not update it)';
end $$;

commit;
