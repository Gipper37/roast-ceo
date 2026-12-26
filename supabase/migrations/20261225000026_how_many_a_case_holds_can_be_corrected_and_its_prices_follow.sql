-- how many a case holds can be corrected, and its prices follow (cc-27)
--
-- WHAT WAS WRONG
--  A case is a size that names the bag it is built from and how many it holds
--  (size.base_size_id, size.units_per_case). Products, Variants could rename a case but not
--  change the count, so a case made as 12 that is really 10 could not be put right there.
--  The count cannot simply be written, because products.price is the price of the whole
--  case. Move 10 to 12 and leave the price, and every bag in it is sold for less than the
--  roaster set, on every product that uses the size.
--
-- WHAT THIS DOES
--  Adds change_case_count(size, count, name, confirmed). In one transaction it
--   1. writes the count and the name. The triggers already on size do the rest of that part:
--      the case's weight, each product's name, weight and cost;
--   2. restates the live price of every product on the case so the price PER BAG stays what
--      it was. It goes through products_price_log, which owns products.price, dated today at
--      the product's own location. Prices staged for a later day are restated in place;
--   3. keeps the weight of ONE bag right on labels reprinted for bagging already recorded.
--      pack_run.unit_weight_lbs holds the weight of the case, and the label divides it by the
--      count as it is now;
--   4. works out stock, par and restock level again for the supplies those products use,
--      because supply use since the last count is orders x bags in the case.
--
--  It REFUSES while an order that is not finished (Draft, Open, Packed) holds the case, and
--  names the orders. Their price and weight were fixed at the old count, so the customer
--  would get a different number of bags for the same money.
--
--  With confirmed = false and products on the case it writes nothing and hands back what the
--  change would reach, so the screen can ask first. Finished orders are in that answer, and
--  so are open quotes and customers' own prices, which are NOT changed: a quote or a price
--  agreed with a customer is the roaster's to move.
--
-- WHAT THIS DOES NOT CHANGE
--  No row moves when this is applied. No existing function, trigger, policy or grant is
--  touched. No order line is written by the function: price and weight on every existing
--  order stay as they were. So does the COST on an order already delivered, invoiced or paid.
--  The products' unit cost moves and trg_product_cogs_touch queues them, but 20261225000024
--  (cc-39), which runs before this file, narrowed drain_product_cogs_queue to orders still
--  open: no document_closed_at, no invoice number, not canceled, not imported. This function
--  refuses while a Draft, Open or Packed order holds the case, so hardly any line is left for
--  the drain to cost again. Cost at the time of sale is kept, as that file decided. (It also
--  found that the trigger never fired before it, so no past line was costed again then either.)
--  The question the screen asks first must not promise that past orders are costed again.
--
-- SECURITY. Definer, because the refusal has to see every order. It asks for the caller's
--  own company and for product.edit itself, the same key the size and price log policies ask
--  for. The demo guards still apply: they read auth.uid(), which definer does not change.
--
-- ORDER. Database first, then the app that calls it. The live app does not know it exists.
--  consumable_inventory.to_order is dropped by 20261225000007 and is not named here, so this
--  works before or after that one.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop function public.change_case_count(text, integer, text, boolean);

begin;
set local lock_timeout = '5s';

do $pre$
begin
  if to_regprocedure('public.change_case_count(text,integer,text,boolean)') is not null then
    raise exception 'P1: change_case_count is already there';
  end if;
end
$pre$;

create function public.change_case_count(
  p_size_id        text,
  p_units_per_case integer,
  p_size_name      text    default null,
  p_confirmed      boolean default false
) returns jsonb
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $fn$
declare
  v_size       public.size%rowtype;
  v_old        integer;
  v_name       text;
  v_twin       text;
  v_new_weight numeric;
  v_open       integer;
  v_open_nos   text;
  v_products   integer;
  v_priced     integer;
  v_past       integer;
  v_quotes     integer;
  v_customers  integer;
  v_answer     jsonb;
  r            record;
begin
  select s.* into v_size
    from public.size s
   where s.size_id = p_size_id
     and s.company_id in (select public.auth_company_ids())
     for update;
  if not found then
    raise exception 'That size was not found, so nothing changed.' using errcode = 'P0001';
  end if;
  if not public.auth_has_permission('product.edit', v_size.company_id) then
    raise exception 'You do not have permission to change sizes.' using errcode = 'P0001';
  end if;

  v_old := v_size.units_per_case;
  if v_old is null or v_size.base_size_id is null then
    raise exception 'That size is a single bag, not a case, so it has no count to change.' using errcode = 'P0001';
  end if;
  -- The same limits the add-a-case form holds to (MAX_UNITS_PER_CASE in the app).
  if p_units_per_case is null or p_units_per_case < 2 then
    raise exception 'A case holds at least 2 bags.' using errcode = 'P0001';
  end if;
  if p_units_per_case > 500 then
    raise exception 'The most a case can hold here is 500 bags, so check the count for an extra zero.' using errcode = 'P0001';
  end if;
  if p_units_per_case = v_old then
    raise exception 'That case already holds %, so nothing changed.', v_old using errcode = 'P0001';
  end if;

  -- A name that still says the old count is refused by guard_size_case_name_matches_the_pack.
  v_name := coalesce(nullif(btrim(p_size_name), ''), v_size.size_name);
  select s.size_name into v_twin
    from public.size s
   where s.company_id = v_size.company_id
     and s.size_id <> p_size_id
     and lower(btrim(s.size_name)) = lower(btrim(v_name))
   limit 1;
  if found then
    raise exception 'A size named "%" already exists. Put the products on that one instead, or give this one a different name.', v_twin
      using errcode = 'P0001';
  end if;
  -- Nor a second case of the same bag and count under another name: the add-a-case form
  -- refuses that too (validateCase in the app), because products end up split across the two.
  select coalesce(nullif(btrim(s.size_name), ''), 'Another size') into v_twin
    from public.size s
   where s.company_id = v_size.company_id
     and s.size_id <> p_size_id
     and s.base_size_id = v_size.base_size_id
     and s.units_per_case = p_units_per_case
     and coalesce(s.is_active, true)
   limit 1;
  if found then
    raise exception '"%" is already a case of % of the same bag. Put the products on that one instead.', v_twin, p_units_per_case
      using errcode = 'P0001';
  end if;

  -- Held until this commits, so a new order line for one of these waits for the new price.
  perform 1 from public.products p
    where p.size = p_size_id and p.company_id = v_size.company_id
    order by p.product_id
      for update;

  select count(*),
         string_agg('#' || t.order_number, ', ' order by t.order_number) filter (where t.n <= 5)
    into v_open, v_open_nos
    from (select o.order_id, o.order_number,
                 row_number() over (order by o.order_number nulls last, o.order_id) as n
            from public.orders o
           where o.order_status in ('Draft', 'Open', 'Packed')
             and not o.is_legacy_import
             and exists (select 1
                           from public.order_details od
                           join public.products p on p.product_id = od.product_id
                          where od.order_id = o.order_id
                            and p.size = p_size_id
                            and p.company_id = v_size.company_id)) t;
  if v_open > 0 then
    raise exception '%',
      case when v_open = 1
        then 'An order that is not finished yet holds this case' || coalesce(' (' || v_open_nos || ')', '')
             || format('. It was priced and weighed at %s to a case. Finish it, or take the case off it, then change the count.', v_old)
        else v_open || ' orders that are not finished yet hold this case'
             || coalesce(' (' || v_open_nos || case when v_open > 5 then ' and more' else '' end || ')', '')
             || format('. They were priced and weighed at %s to a case. Finish them, or take the case off them, then change the count.', v_old)
      end
      using errcode = 'P0001';
  end if;

  select count(*) filter (where coalesce(p.is_active, true) and p.merge_into_id is null),
         count(*) filter (where coalesce(p.is_active, true) and p.merge_into_id is null and p.price > 0)
    into v_products, v_priced
    from public.products p
   where p.size = p_size_id and p.company_id = v_size.company_id;

  select count(distinct o.order_id) into v_past
    from public.products p
    join public.order_details od on od.product_id = p.product_id
    join public.orders o on o.order_id = od.order_id
   where p.size = p_size_id and p.company_id = v_size.company_id
     and o.order_status is distinct from 'Canceled';

  select count(distinct e.estimate_id) into v_quotes
    from public.products p
    join public.estimate_line el on el.product_id = p.product_id
    join public.estimate e on e.estimate_id = el.estimate_id
   where p.size = p_size_id and p.company_id = v_size.company_id
     and e.converted_order_id is null
     and e.status in ('open', 'accepted');

  -- Only money per case. A percent off means the same thing at any count.
  select count(*) into v_customers
    from public.customer_discount d
   where d.company_id = v_size.company_id
     and d.is_active
     and (d.effective_to is null or d.effective_to >= current_date)
     and d.kind in ('price', 'amount')
     and exists (select 1 from public.products p
                  where p.size = p_size_id and p.company_id = v_size.company_id
                    and coalesce(p.is_active, true)
                    and ((d.scope = 'variant' and d.scope_ref = p.product_id)
                      or (d.scope = 'product' and d.scope_ref = p.group_id::text)));

  v_answer := jsonb_build_object(
    'size_name', v_name, 'was', v_old, 'units_per_case', p_units_per_case,
    'products', v_products, 'priced', v_priced, 'past_orders', v_past,
    'open_quotes', v_quotes, 'customer_prices', v_customers);

  if not coalesce(p_confirmed, false) and (v_products > 0 or v_past > 0) then
    return v_answer || jsonb_build_object('status', 'confirm');
  end if;

  -- 1. The count. aab_derive_case_size_weight replaces the weight with bag x count whenever
  -- the bag has a weight; where it has none, a weight somebody typed is scaled instead.
  update public.size s
     set units_per_case = p_units_per_case,
         size_name      = v_name,
         weight         = s.weight * p_units_per_case / v_old
   where s.size_id = p_size_id
  returning s.weight into v_new_weight;

  -- 2 and 3, one product at a time.
  for r in
    select p.product_id, p.price,
           (now() at time zone coalesce(f.time_zone, 'UTC'))::date as today
      from public.products p
      left join public.facilities f on f.facility_id = p.facility_id
     where p.size = p_size_id and p.company_id = v_size.company_id
     order by p.product_id
  loop
    -- 2. The prices. Six places, as the app rounds a stored price: far below any price
    -- charged, and it stops a third of a cent running on for ever. The staged ones first:
    -- each fires the log's trigger, which works products.price out again, and the entry for
    -- today has to have the last word. It is the newest, so it wins a tie on the date.
    update public.products_price_log l
       set price = round(l.price * p_units_per_case / v_old, 6)
     where l.product_id = r.product_id
       and l.price > 0
       and l.date_updated > r.today;

    if r.price > 0 then
      insert into public.products_price_log (price_log_id, product_id, company_id, price, date_updated)
      values (gen_random_uuid()::text, r.product_id, v_size.company_id,
              round(r.price * p_units_per_case / v_old, 6), r.today);
    end if;

    -- 3. Bagging already recorded against the case's old weight. One that holds the weight
    -- of a single bag (the ones worked out from orders) does not match and is left alone.
    if v_size.weight > 0 and v_new_weight > 0 then
      update public.pack_run pr
         set unit_weight_lbs = v_new_weight
       where pr.product_id = r.product_id
         and abs(pr.unit_weight_lbs - v_size.weight) < 0.000001;
    end if;
  end loop;

  -- 4. The supplies. Three figures, by the functions update_consumable_stock uses.
  for r in
    select distinct x.consumable_id, x.facility_id
      from (select pc.consumable_id, p.facility_id
              from public.products p
              join public.product_consumables pc on pc.product_id = p.product_id
             where p.size = p_size_id and p.company_id = v_size.company_id
            union
            select p.source_consumable_id, p.facility_id
              from public.products p
             where p.size = p_size_id and p.company_id = v_size.company_id) x
     where x.consumable_id is not null and x.facility_id is not null
     order by 1, 2
  loop
    update public.consumable_inventory ci
       set in_stock      = public.calculate_current_stock_consumables(r.consumable_id, r.facility_id),
           par           = public.calculate_consumable_par(r.consumable_id, r.facility_id),
           restock_level = public.calculate_consumable_restock_level(r.consumable_id, r.facility_id),
           updated_at    = now()
     where ci.consumable_inventory_id = r.consumable_id
       and ci.facility_id = r.facility_id;
  end loop;

  return v_answer || jsonb_build_object('status', 'saved');
end
$fn$;

comment on function public.change_case_count(text, integer, text, boolean) is
  'Corrects how many bags a case size holds and restates its products'' prices so the price per bag stays put. Refuses while an unfinished order holds the case. Unconfirmed, it writes nothing and says what the change would reach. cc-27.';

revoke all on function public.change_case_count(text, integer, text, boolean) from public, anon;
grant execute on function public.change_case_count(text, integer, text, boolean) to authenticated;

-- Verify.
do $verify$
declare
  v_fn regprocedure := to_regprocedure('public.change_case_count(text,integer,text,boolean)');
  v_missing text;
begin
  if v_fn is null then
    raise exception 'V1: change_case_count was not created';
  end if;
  if not (select p.prosecdef and p.proconfig::text like '%search_path=public, pg_temp%'
            from pg_proc p where p.oid = v_fn) then
    raise exception 'V1: change_case_count is not definer with a fixed search_path';
  end if;
  if has_function_privilege('anon', v_fn, 'execute')
     or not has_function_privilege('authenticated', v_fn, 'execute') then
    raise exception 'V2: change_case_count has the wrong grants';
  end if;
  -- V3. It leans on these to carry the count to the weight, the names, the costs and the
  -- live price. Without one of them it would save half a change.
  select string_agg(t.tg, ', ') into v_missing
    from (values ('public.size', 'aaa_guard_size_case_name'),
                 ('public.size', 'aab_derive_case_size_weight'),
                 ('public.size', 'zzb_cascade_size_name'),
                 ('public.products', 'trg_build_product_name'),
                 ('public.products', 'trg_update_product_cogs'),
                 ('public.products_price_log', 'trg_sync_product_price_from_log')) as t(tbl, tg)
   where not exists (select 1 from pg_trigger g
                      where g.tgrelid = t.tbl::regclass and g.tgname = t.tg
                        and not g.tgisinternal and g.tgenabled <> 'D');
  if v_missing is not null then
    raise exception 'V3: missing or switched off: %', v_missing;
  end if;
  raise notice 'cc-27: how many a case holds can be corrected, and its prices follow';
end
$verify$;

notify pgrst, 'reload schema';

commit;
