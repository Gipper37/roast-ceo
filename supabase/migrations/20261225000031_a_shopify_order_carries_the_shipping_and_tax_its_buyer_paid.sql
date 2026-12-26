-- a shopify order carries the shipping and tax its buyer paid (cc-78)
--
-- WHAT WAS WRONG
--  An order imported from Shopify holds its products and nothing else. The shipping and
--  the tax the buyer paid at checkout were dropped, so the order's total and every revenue
--  figure read low. The app that ships with this writes both. It needs three things here.
--
-- WHAT THIS DOES
--  1. orders.tax_source may say 'shopify': the tax on this order is the figure Shopify
--     charged, not one STRATA worked out.
--  2. recompute_order_tax reads that mark. It runs on every line edit and once more as an
--     invoice is numbered, and it would have thrown Shopify's tax away: at a company with
--     tax switched off it writes 0. Now, on an order marked 'shopify':
--       Shopify has the money, or it is on its way (the app's cardMoneyAtCheckout: any
--         payment_status but failed, voided or returned) : the tax is what the buyer was
--         charged, and it stands.
--       STRATA will bill it, tax switched off here       : it stands. This switch is about
--         STRATA's tax, not about Shopify's.
--       STRATA will bill it, tax switched on, a rate     : STRATA's tax REPLACES it, and the
--         mark becomes 'computed'. Never one on top of the other.
--     order_tax_when_invoiced (20261225000008) gets the same rule, so the Record payment
--     window goes on quoting what the invoice will say.
--  3. ensure_shipping_product(company, facility) returns the product a roastery bills
--     shipping on, and makes one when there is none. Shipping is an order line, as it is on
--     the STRATA storefront (20260923000018), and only a company with a storefront that
--     charges shipping has a product for it (trg_shop_config_shipping_product). Same lookup
--     and same product as that trigger, so the two find each other's. Service role only:
--     the Shopify import is the only caller. It takes a lock per company, so two orders
--     arriving together cannot make two.
--
-- WHAT THIS DOES NOT CHANGE
--  No row is touched. No order says 'shopify' until the new app writes one, and for every
--  other order both functions do what they did. Prod, read-only, 2026-12-25: 0 Shopify
--  connections, 0 orders with a shopify_order_id; tax_source is empty on 16,687 orders,
--  legacy_import on 223, exempt on 11.
--
-- ORDER. This first, then the app that calls it. The app live today never writes 'shopify'
--  and does not call the new function.
--
-- HOW IT IS PROVED
--  P1 raises unless both tax functions are the text this derives from, by md5(prosrc):
--  recompute_order_tax as read from prod 2026-12-25, order_tax_when_invoiced as
--  20261225000008 leaves it. That file must have run first.
--  Each piece is put in by an exact-once replace; a marker found 0 or 2 times raises.
--  V1 raises unless taking the pieces out gives P1's text back, byte for byte.
--  V2 raises unless security, search_path, volatility, owner and grants are unchanged.
--  V3 raises unless the check admits 'shopify' and is validated.
--  V4 raises unless ensure_shipping_product is callable by the service role and nobody else.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of
--  recompute_order_tax and 20261225000008 as committed, over stub tables. Without 000008 it
--  stopped at P1; after it, exit 0; a second run stopped at P1. Orders holding $2.00 of
--  Shopify tax, a 5% rate, $108.00 of lines: paid and part-refunded kept $2.00 with tax on
--  and with tax off; one STRATA bills became $5.40 'computed' with tax on (not $7.40) and
--  kept $2.00 with tax off; a voided one became $5.40. Orders not marked 'shopify' did as
--  before. order_tax_when_invoiced named the figure recompute_order_tax then left, on all
--  nine. ensure_shipping_product returned the storefront's product, then the company's own
--  Shipping, else made one and returned it again; signed-in users are refused.
--  Not run on staging: the real product triggers, the check over real rows and a service
--  role insert are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): take the pieces back out of the
--  two functions, drop ensure_shipping_product(text, text), set tax_source to null where it
--  is 'shopify', then put the old check back.

begin;
set local lock_timeout = '5s';

-- P1. The functions are the text this derives from. Records their attributes.
do $pre$
declare
  v_fns  text[] := array['public.recompute_order_tax(text)', 'public.order_tax_when_invoiced(text)'];
  v_md5s text[] := array['fe5f2a4f6b431277d03da300426cada5', '8772261a17bb434ab1e33888332cdcb1'];
  v_md5  text;
  i      int;
begin
  for i in 1 .. 2 loop
    if to_regprocedure(v_fns[i]) is null then
      raise exception 'P1: % is missing', v_fns[i];
    end if;
    select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = to_regprocedure(v_fns[i]);
    if v_md5 is distinct from v_md5s[i] then
      raise exception 'P1: % is not the text this migration derives from (md5 %)', v_fns[i], v_md5;
    end if;
    perform set_config('strata.cc78_def' || i, pg_get_functiondef(to_regprocedure(v_fns[i])), true);
    perform set_config('strata.cc78_attrs' || i,
                       (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                         p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                          from pg_proc p where p.oid = to_regprocedure(v_fns[i])),
                       true);
  end loop;
end
$pre$;

-- 1. The tax on an order may be Shopify's.
alter table public.orders drop constraint if exists orders_tax_source_check;
alter table public.orders add constraint orders_tax_source_check
  check (tax_source is null
         or tax_source in ('computed', 'legacy_import', 'manual_override', 'exempt', 'none', 'shopify'))
  not valid;
alter table public.orders validate constraint orders_tax_source_check;

-- 2. The two tax functions leave it alone where it is not STRATA's to work out.
do $derive$
declare
  -- which function, the marker, and what goes in directly BEFORE it
  v_fn    text[] := array[
    'public.recompute_order_tax(text)',
    'public.recompute_order_tax(text)',
    'public.order_tax_when_invoiced(text)'];
  v_marks text[] := array[
    '  -- IS TAX ON AT ALL? resolve_tax_rate returns null both',
    '         tax_passed_through = v_pass' || chr(10) || '   where order_id = p_order_id;',
    '  -- Tax off means it is cleared.'];
  v_adds  text[] := array[
    $piece$  -- SHOPIFY'S TAX (cc-78). Where Shopify took the money the buyer has been
  -- charged this figure, and where tax is switched off here there is nothing to
  -- replace it with. order_tax_when_invoiced carries the same test.
  if exists (
    select 1 from public.orders o
     where o.order_id = p_order_id
       and o.tax_source = 'shopify'
       and (coalesce(o.payment_status, 'failed') not in ('failed', 'voided', 'returned')
            or not exists (select 1 from public.billing_settings b
                            where b.company_id = o.company_id and b.tax_enabled))
  ) then
    return (select coalesce(o.tax_amount, 0) from public.orders o where o.order_id = p_order_id);
  end if;

$piece$,
    $piece$         -- STRATA's figure is on it now, so it no longer says Shopify's.
         tax_source = case when tax_source = 'shopify' then 'computed' else tax_source end,
$piece$,
    $piece$  -- Shopify's tax, where recompute_order_tax leaves it (cc-78).
  if exists (
    select 1 from public.orders o
     where o.order_id = p_order_id
       and o.tax_source = 'shopify'
       and (coalesce(o.payment_status, 'failed') not in ('failed', 'voided', 'returned')
            or not exists (select 1 from public.billing_settings b
                            where b.company_id = o.company_id and b.tax_enabled))
  ) then
    return v_o.stored_tax;
  end if;

$piece$];
  v_def  text;
  v_hits int;
  j      int;
begin
  for j in 1 .. 3 loop
    v_def := pg_get_functiondef(to_regprocedure(v_fn[j]));
    v_hits := (length(v_def) - length(replace(v_def, v_marks[j], ''))) / length(v_marks[j]);
    if v_hits <> 1 then
      raise exception '%: marker % was found % times, expected exactly 1', v_fn[j], j, v_hits;
    end if;
    execute replace(v_def, v_marks[j], v_adds[j] || v_marks[j]);
    -- V1 takes exactly this text back out
    perform set_config('strata.cc78_add' || j, v_adds[j], true);
  end loop;
end
$derive$;

-- 3. The product shipping is billed on.
create function public.ensure_shipping_product(p_company_id text, p_facility_id text)
returns text
language plpgsql
security invoker
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_product text;
  v_group   uuid;
begin
  if p_company_id is null then
    raise exception 'A shipping product needs a company.';
  end if;

  -- Two orders arriving together must not each make one.
  perform pg_advisory_xact_lock(hashtextextended('ensure_shipping_product:' || p_company_id, 0));

  -- The storefront's own, so shipping is one product however an order arrived.
  select sc.shipping_product_id into v_product
    from public.shop_config sc
   where sc.company_id = p_company_id;
  if v_product is not null then
    return v_product;
  end if;

  -- The rest is shop_config_shipping_product()'s lookup and its product.
  select p.product_id into v_product
    from public.products p
   where p.company_id = p_company_id
     and p.is_active
     and p.product_name ilike 'shipping'
   order by p.product_id
   limit 1;
  if v_product is not null then
    return v_product;
  end if;

  v_group   := gen_random_uuid();
  v_product := gen_random_uuid()::text;

  insert into public.product_groups (group_id, group_name, company_id, facility_id)
  values (v_group, 'Shipping', p_company_id, p_facility_id);

  -- No price: each order says what its shipping cost, as amount_override.
  insert into public.products (
    product_id, group_id, product_name, product_type, company_id, facility_id, is_active, price
  ) values (
    v_product, v_group, 'Shipping', 'ptype_service', p_company_id, p_facility_id, true, null
  );
  return v_product;
end;
$function$;

revoke all on function public.ensure_shipping_product(text, text) from public, anon, authenticated;
grant execute on function public.ensure_shipping_product(text, text) to service_role;

comment on function public.ensure_shipping_product(text, text) is
  'The product a company bills shipping on: its storefront''s, else its active product named Shipping, else one made here. For the Shopify import, which writes shipping as an order line. Service role only.';

do $verify$
declare
  v_fns   text[] := array['public.recompute_order_tax(text)', 'public.order_tax_when_invoiced(text)'];
  v_def   text;
  v_attrs text;
  v_new   regprocedure := to_regprocedure('public.ensure_shipping_product(text,text)');
  i       int;
begin
  for i in 1 .. 2 loop
    v_def := pg_get_functiondef(to_regprocedure(v_fns[i]));
    if i = 1 then
      v_def := replace(replace(v_def, current_setting('strata.cc78_add1'), ''), current_setting('strata.cc78_add2'), '');
    else
      v_def := replace(v_def, current_setting('strata.cc78_add3'), '');
    end if;
    if v_def is distinct from current_setting('strata.cc78_def' || i)
       or pg_get_functiondef(to_regprocedure(v_fns[i])) = current_setting('strata.cc78_def' || i) then
      raise exception 'V1: % changed by something other than the pieces put in', v_fns[i];
    end if;

    select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                     p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_attrs from pg_proc p where p.oid = to_regprocedure(v_fns[i]);
    if v_attrs is distinct from current_setting('strata.cc78_attrs' || i) then
      raise exception 'V2: % changed its security, settings, owner or grants', v_fns[i];
    end if;
  end loop;

  if not exists (
    select 1 from pg_constraint c
     where c.conrelid = 'public.orders'::regclass
       and c.conname = 'orders_tax_source_check'
       and c.convalidated
       and pg_get_constraintdef(c.oid) like '%''shopify''%'
  ) then
    raise exception 'V3: orders.tax_source does not admit shopify';
  end if;

  if v_new is null
     or has_function_privilege('anon', v_new, 'execute')
     or has_function_privilege('authenticated', v_new, 'execute')
     or not has_function_privilege('service_role', v_new, 'execute') then
    raise exception 'V4: ensure_shipping_product is missing or can be called by the wrong roles';
  end if;
end
$verify$;

notify pgrst, 'reload schema';

commit;
