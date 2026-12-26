-- both stock calculations for supplies count imported orders (f14)
--
-- WHAT WAS WRONG
--  Two functions work out how much of a supply is on the shelf, and they disagreed about an
--  order brought in from another system (orders.is_legacy_import):
--    update_consumable_metrics            counts it. This one writes the figure people see:
--                                         it runs on every save of a consumable_inventory
--                                         row and replaces whatever in_stock the save carried.
--    calculate_current_stock_consumables  skipped it. It is asked after every order line,
--                                         receipt and voided shipment, and its answer is
--                                         then written over by the one above.
--  So the screens were right only because one function overwrites the other. Anything that
--  asked the second one directly got a higher number.
--
-- WHICH RULE WINS
--  An imported order counts. 20260923000004 settled it, at the owner's request: an order
--  dated after the last count is goods that left the building, wherever it was typed. It
--  changed the first function and missed this one. The last count is what keeps old history
--  out: anything dated before it is ignored by both.
--
-- WHAT THIS DOES
--  Takes the one filter line out of calculate_current_stock_consumables, in the two places
--  it stands. Nothing is retyped, and no row is written.
--  Prod, read-only, 2026-12-25: 25 supplies, all at one roastery, got a different answer
--  from the two functions because of this line, 3,461 units in all. All 389 stored in_stock
--  figures already follow the rule that wins, so no number on any screen moves.
--
-- WHAT THIS DOES NOT CHANGE
--  1. update_consumable_stock still passes over an imported LINE as it is written. That is
--     about speed, not about whether it counts: an import writes 300 lines a time, and
--     recounting every supply for every line would run past the 60 second limit and fail the
--     import. The stock catches up the next time the supply is saved, and at the latest at
--     the facility's midnight, when nudge_all_inventory saves every supply.
--  2. calculate_consumable_par and calculate_consumable_restock_level still leave imported
--     orders out of the last 92 days. Those are when-to-reorder figures, not stock.
--  3. The two functions still differ on the day of the count itself: one includes that
--     day's orders and receipts, the other starts the day after.
--  4. recost_orders_for_consumable_purchases still never re-prices an imported order.
--
-- RELEASE ORDER
--  Any. The app calls neither function.
--
-- HOW IT IS PROVED
--  One DO block, so one transaction: if any check raises, nothing has changed.
--  P1 pins the function by md5 of prosrc (the same on prod and staging, 2026-12-25), and
--  raises unless the line is in it exactly twice and update_consumable_metrics has no such
--  filter. Nothing in 20261224* or 20261225* before this file rewrites this function;
--  20261225000007 rewrites update_consumable_metrics but not this rule, and P1 takes either.
--  V1 the filter is gone and the two usage sums remain. V2 security, search_path, owner,
--  volatility and grants are unchanged. V3 for up to five supplies with an imported order
--  since their last count, the function's answer is the count, plus receipts, less every
--  order, added up separately here.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of both
--  functions (md5s matched) over stub tables: a supply used as an ingredient and one resold
--  by the case, each with an imported order before the count, one after it and a canceled
--  one. Before: 90 stored against 100, and 96 against 108. After: 90 and 90, 96 and 96. A
--  second run is refused in P1. NOT run on staging.
--
-- ROLLBACK (no down file; never edit this once applied): put the line
--    AND COALESCE(o.is_legacy_import, false) = false
--  back after each "AND o.order_status != 'Canceled'" in the function.

do $f14$
declare
  c_fn   constant text := 'public.calculate_current_stock_consumables(text,text)';
  c_pin  constant text := 'dff959d694b5406396772457ef4855f4';
  c_line constant text := '      AND COALESCE(o.is_legacy_import, false) = false' || chr(10);
  v_fn      regprocedure := to_regprocedure(c_fn);
  v_metrics regprocedure := to_regprocedure('public.update_consumable_metrics()');
  v_src     text;
  v_attr    text;
  v_attr2   text;
  v_hits    int;
  v_got     numeric;
  v_want    numeric;
  v_checked int := 0;
  r         record;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. The text this was written from, the line twice, and the other function on the
  -- winning rule.
  if v_fn is null or v_metrics is null then
    raise exception 'P1: one of the two stock functions is missing';
  end if;
  select p.prosrc,
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_src, v_attr
    from pg_proc p where p.oid = v_fn;
  if md5(v_src) is distinct from c_pin then
    raise exception 'P1: % is not the text this was written from (md5 %); read it again first', c_fn, md5(v_src);
  end if;
  v_hits := (length(v_src) - length(replace(v_src, c_line, ''))) / length(c_line);
  if v_hits <> 2 then
    raise exception 'P1: the filter was found % times in %, expected 2', v_hits, c_fn;
  end if;
  if exists (select 1 from pg_proc p where p.oid = v_metrics and p.prosrc ~ 'is_legacy_import') then
    raise exception 'P1: update_consumable_metrics mentions imported orders again; decide the rule before this runs';
  end if;

  -- The change.
  execute replace(pg_get_functiondef(v_fn), c_line, '');

  comment on function public.calculate_current_stock_consumables(text, text) is
    'Supplies on the shelf: last count, plus receipts, less orders since. An imported order counts like any other, the same as in update_consumable_metrics, which writes the stored figure. Keep the two on one rule.';

  -- V1. The filter is gone, everything else stands.
  select p.prosrc,
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_src, v_attr2
    from pg_proc p where p.oid = v_fn;
  if v_src ~ 'is_legacy_import' then
    raise exception 'V1: % still leaves imported orders out', c_fn;
  end if;
  v_hits := (length(v_src) - length(replace(v_src, 'o.facility_id = p_facility_id', '')))
            / length('o.facility_id = p_facility_id');
  if v_hits <> 2 then
    raise exception 'V1: expected 2 usage sums in %, found %', c_fn, v_hits;
  end if;

  -- V2. Attributes and grants unchanged.
  if v_attr2 is distinct from v_attr then
    raise exception 'V2: the attributes or grants of % changed (was %, now %)', c_fn, v_attr, v_attr2;
  end if;

  -- V3. The answer, against a separate sum, where an imported order is in play.
  for r in
    select ci.consumable_inventory_id as id, ci.facility_id as fac,
           coalesce(ci.last_inventory_date, date '2000-01-01') as since,
           coalesce(ci.inventory_count, 0) * coalesce(ci.inventory_count_units_per_case, 1) as counted
      from public.consumable_inventory ci
     where exists (
             select 1
               from public.orders o
               join public.order_details od on od.order_id = o.order_id
               left join public.products p on p.product_id = od.product_id
              where o.is_legacy_import
                and o.facility_id = ci.facility_id
                and o.order_status <> 'Canceled'
                and o.order_date > coalesce(ci.last_inventory_date, date '2000-01-01')
                and (p.source_consumable_id = ci.consumable_inventory_id
                     or exists (select 1 from public.product_consumables_effective e
                                 where e.product_id = od.product_id
                                   and e.consumable_id = ci.consumable_inventory_id)))
     order by ci.consumable_inventory_id
     limit 5
  loop
    select greatest(0, r.counted
             + coalesce((select sum(cp.amount * coalesce(cp.units_per_case, 1))
                           from public.consumable_inventory_purchased cp
                           join public.shipment_received sr on sr.shipment_id = cp.shipment_id
                          where cp.consumable_inventory_item = r.id and cp.facility_id = r.fac
                            and sr.date_received > r.since and not coalesce(sr.voided, false)), 0)
             - coalesce((select sum(od.quantity * e.quantity)
                           from public.order_details od
                           join public.orders o on o.order_id = od.order_id
                           join public.product_consumables_effective e on e.product_id = od.product_id
                          where e.consumable_id = r.id and o.facility_id = r.fac
                            and o.order_date > r.since and o.order_status <> 'Canceled'), 0)
             - coalesce((select sum(od.quantity * coalesce(s.units_per_case, 1))
                           from public.order_details od
                           join public.orders o on o.order_id = od.order_id
                           join public.products p on p.product_id = od.product_id
                           left join public.size s on s.size_id = p.size
                          where p.source_consumable_id = r.id and o.facility_id = r.fac
                            and o.order_date > r.since and o.order_status <> 'Canceled'), 0))
      into v_want;
    v_got := public.calculate_current_stock_consumables(r.id, r.fac);
    if v_got is distinct from v_want then
      raise exception 'V3: supply % works out at %, but the count, receipts and orders add up to %', r.id, v_got, v_want;
    end if;
    v_checked := v_checked + 1;
  end loop;

  raise notice 'both stock calculations count imported orders; checked against % supplies with one', v_checked;
end
$f14$;
