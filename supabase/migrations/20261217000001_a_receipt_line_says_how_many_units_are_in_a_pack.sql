-- A receipt line says how many units are in a pack.
--
-- public.consumable_inventory_purchased records what arrived as (amount, cost_unit),
-- and nothing in the schema has ever said WHAT A UNIT IS. Proven on production in a
-- single shipment, 2026-11-02:
--
--   750ml syrups     amount 288 / 432 / 144  at cost_unit  5.93   -> per BOTTLE
--   64oz sauces      amount  50              at cost_unit 57.19   -> per CASE OF FOUR
--
-- Both conventions, on one invoice, indistinguishable. Every consumer then guessed:
--
--   * get_consumable_cost_on_date returns cost_unit as the cost of ONE unit, and
--     get_product_cogs_on_date multiplies it by the sale variant's units_per_case.
--     For a case-priced line that multiplies a case price by the case size again:
--     Monin Caramel Sauce costed 235.23 against an 89.81 sale price, 262%.
--   * calculate_current_stock_consumables ADDS sum(amount) -- cases, for a sauce --
--     and SUBTRACTS sum(od.quantity * units_per_case) -- bottles. Mixed units in one
--     subtraction, so selling one case depleted four from a stock counted in cases.
--
-- The missing fact is the pack, and it belongs on the RECEIPT LINE, not on the item:
-- the same sauce arrived as cases of four (57.03) and cases of eight (102.15, which
-- is 8 x 12.77), so an item-level pack would be wrong for half its own history, and
-- editing it would silently re-price every past receipt.
--
-- pack_size is NOT NULL DEFAULT 1, which Postgres stores as metadata: no table
-- rewrite, no row triggers, and every existing row reads as 1. So this migration
-- changes NO current number anywhere. Costs and stock move only when a pack is
-- actually set on a line, which is a separate, reviewed data correction.
--
-- Deliberately NOT touched: order_details.unit_cost_at_sale, the per-line COGS
-- stamped at sale time and read by order_profitability, customer_profitability and
-- gross_margin_report. Historical margin is frozen in that stamp and stays frozen.
-- The one path that could overwrite it, trg_propagate_consumable_purchase_cost_to_orders,
-- is declared AFTER INSERT OR UPDATE **OF cost_unit** and its body returns early when
-- cost_unit is not distinct, so setting a pack cannot reach it on either gate.

begin;

-- ---------------------------------------------------------------- the pack itself

alter table public.consumable_inventory_purchased
  add column if not exists pack_size integer not null default 1;

comment on column public.consumable_inventory_purchased.pack_size is
  'Base units in each pack as billed on this line. 1 = received as singles. '
  'cost_unit is the price of ONE PACK and amount is a count of PACKS, so the cost of '
  'one base unit is (cost_unit + shipping_cost_unit) / pack_size and the quantity '
  'received in base units is amount * pack_size.';

alter table public.consumable_inventory_purchased
  drop constraint if exists consumable_purchased_pack_size_positive;
alter table public.consumable_inventory_purchased
  add constraint consumable_purchased_pack_size_positive check (pack_size > 0);

-- The default a receive starts from, so the person booking a delivery is offered the
-- pack this item normally arrives in instead of retyping it. Nullable: an item nobody
-- has told us about yet offers nothing, which reads differently from "arrives singly".
alter table public.consumable_inventory
  add column if not exists purchase_pack_size integer;

comment on column public.consumable_inventory.purchase_pack_size is
  'How many base units this item normally arrives in, used to pre-fill a receipt '
  'line. NULL = unknown, so the receive offers no default. Never read as a cost or '
  'stock factor; only consumable_inventory_purchased.pack_size is authoritative, '
  'because the pack can change between deliveries.';

alter table public.consumable_inventory
  drop constraint if exists consumable_inventory_purchase_pack_size_positive;
alter table public.consumable_inventory
  add constraint consumable_inventory_purchase_pack_size_positive
  check (purchase_pack_size is null or purchase_pack_size > 0);

-- ------------------------------------------------------- cost of ONE base unit

-- Unchanged from the deployed body except that each of the two delivery branches
-- divides the landed price by the pack. The per-PACK landed cost is therefore
-- identical to today's for every line (pack_size 1 divides by one), and a case-priced
-- line finally yields a per-bottle figure instead of a per-case one wearing its name.
create or replace function public.get_consumable_cost_on_date(p_consumable_id text, p_facility_id text, p_order_date date)
 returns numeric
 language sql
 stable
as $function$
  select coalesce(
    -- Priority 1: the latest delivery received ON OR BEFORE that date.
    (select (cp.cost_unit + coalesce(sr.shipping_cost_unit, 0)) / coalesce(nullif(cp.pack_size, 0), 1)
       from public.consumable_inventory_purchased cp
       join public.shipment_received sr on sr.shipment_id = cp.shipment_id
      where cp.consumable_inventory_item = p_consumable_id
        and cp.facility_id               = p_facility_id
        and cp.cost_unit is not null
        and cp.cost_unit                  > 0
        and coalesce(sr.voided, false) = false
        and sr.date_received is not null
        and sr.date_received <= p_order_date
      order by sr.date_received desc, cp.created_at desc
      limit 1),
    -- Priority 2: the order predates every delivery — use the earliest one
    -- rather than pretending the item was free.
    (select (cp.cost_unit + coalesce(sr.shipping_cost_unit, 0)) / coalesce(nullif(cp.pack_size, 0), 1)
       from public.consumable_inventory_purchased cp
       join public.shipment_received sr on sr.shipment_id = cp.shipment_id
      where cp.consumable_inventory_item = p_consumable_id
        and cp.facility_id               = p_facility_id
        and cp.cost_unit is not null
        and cp.cost_unit                  > 0
        and coalesce(sr.voided, false) = false
        and sr.date_received is not null
      order by sr.date_received asc, cp.created_at asc
      limit 1),
    -- Priority 3: nothing has ever shipped — the roaster's stated cost, from
    -- THIS facility.
    (select nullif(ci.fallback_unit_cost, 0)
       from public.consumable_inventory ci
      where ci.consumable_inventory_id = p_consumable_id
        and ci.facility_id             = p_facility_id
      limit 1)
  );
$function$;

-- ------------------------------------------------------------- stock in base units

-- Unchanged from the deployed body except that what was received is counted in base
-- units. Usage was already in base units on both legs -- the BOM leg multiplies by
-- the recipe quantity, the resold leg by units_per_case -- so this is the term that
-- was in the wrong unit, not the ones subtracted from it.
create or replace function public.calculate_current_stock_consumables(p_consumable_id text, p_facility_id text)
 returns numeric
 language plpgsql
as $function$
DECLARE
    v_last_inventory_date DATE;
    v_inventory_count     NUMERIC;
    v_purchased_amount    NUMERIC;
    v_usage_amount        NUMERIC;
    v_resold_usage        NUMERIC;
BEGIN
    SELECT last_inventory_date, COALESCE(inventory_count, 0) * COALESCE(inventory_count_pack_size, 1)
    INTO v_last_inventory_date, v_inventory_count
    FROM consumable_inventory
    WHERE consumable_inventory_id = p_consumable_id
      AND facility_id = p_facility_id;
    IF v_last_inventory_date IS NULL THEN v_last_inventory_date := '2000-01-01'; END IF;

SELECT COALESCE(SUM(cp.amount * COALESCE(cp.pack_size, 1)), 0)
    INTO v_purchased_amount
    FROM consumable_inventory_purchased cp
    JOIN shipment_received sr ON cp.shipment_id = sr.shipment_id
    WHERE cp.consumable_inventory_item = p_consumable_id
      AND sr.date_received > v_last_inventory_date
      AND sr.date_received IS NOT NULL
      AND COALESCE(sr.voided, false) = false
      AND cp.facility_id = p_facility_id;

-- BOM usage (this consumable is an ingredient of a made good).
    SELECT COALESCE(SUM(od.quantity * pc.quantity), 0)
    INTO v_usage_amount
    FROM order_details od
    JOIN orders o ON od.order_id = o.order_id
    JOIN public.product_consumables_effective pc ON od.product_id = pc.product_id
    WHERE pc.consumable_id = p_consumable_id
      AND o.order_date::DATE > v_last_inventory_date
      AND o.order_status != 'Canceled'
      AND COALESCE(o.is_legacy_import, false) = false
      AND o.facility_id = p_facility_id;

-- ▼▼ RESOLD usage: a product that IS this consumable (source_consumable_id)
    --    depletes 1 unit per unit sold. Same exclusions as BOM usage. ▼▼
    SELECT COALESCE(SUM(od.quantity * COALESCE(s.units_per_case, 1)), 0)
    INTO v_resold_usage
    FROM order_details od
    JOIN orders o   ON od.order_id = o.order_id
    JOIN products p ON od.product_id = p.product_id
  LEFT JOIN size s ON s.size_id = p.size
    WHERE p.source_consumable_id = p_consumable_id
      AND o.order_date::DATE > v_last_inventory_date
      AND o.order_status != 'Canceled'
      AND COALESCE(o.is_legacy_import, false) = false
      AND o.facility_id = p_facility_id;

RETURN GREATEST(0, (v_inventory_count + v_purchased_amount - v_usage_amount - v_resold_usage));
END;
$function$;


-- ------------------------------------- the pack survives invoice extraction

-- staged_line_items is where an extracted supplier invoice waits for review. With
-- no pack here the reviewer could read "50 @ 57.19" off the page, confirm it, and
-- land a case line that nothing marks as a case -- the exact row this migration
-- exists to prevent. Nullable, because the extractor usually cannot tell: NULL
-- means nobody said, and confirmStagedShipment writes 1 rather than guessing.
alter table public.staged_line_items
  add column if not exists pack_size integer;

comment on column public.staged_line_items.pack_size is
  'Base units per pack on an extracted invoice line, as billed. NULL = the '
  'extractor could not tell and the reviewer has not said; confirming writes 1.';

alter table public.staged_line_items
  drop constraint if exists staged_line_items_pack_size_positive;
alter table public.staged_line_items
  add constraint staged_line_items_pack_size_positive
  check (pack_size is null or pack_size > 0);

-- ------------------------------------------- a count says what it counted in

-- A person standing in front of forty cases should be able to write "40 cases",
-- not do arithmetic. inventory_count keeps the number they actually counted and
-- this says the unit, exactly as a receipt line keeps the price as billed and
-- says its pack. Nothing is rewritten into base units, so the figure on the
-- screen stays the figure that was counted.
--
-- It has to be a new column rather than a conversion of inventory_count:
-- guard_consumable_inventory_baseline raises
--   'Direct edits to last_inventory_date / inventory_count are not allowed'
-- on any write to that column from outside consumable_inventory_history, so
-- multiplying the stored counts was never actually available.
alter table public.consumable_inventory
  add column if not exists inventory_count_pack_size integer;

comment on column public.consumable_inventory.inventory_count_pack_size is
  'Base units per unit COUNTED in inventory_count. NULL or 1 = counted in base '
  'units. 4 = the count is in cases of four, so stock is inventory_count * 4. '
  'Keeps a physical count in the unit the person counting actually used.';

alter table public.consumable_inventory
  drop constraint if exists consumable_inventory_count_pack_size_positive;
alter table public.consumable_inventory
  add constraint consumable_inventory_count_pack_size_positive
  check (inventory_count_pack_size is null or inventory_count_pack_size > 0);

-- ------------------- the recompute has to FIRE on the column it now reads

-- 🔴 trg_update_consumable_ordering is BEFORE INSERT OR UPDATE **OF a fixed
-- column list**, and update_consumable_metrics (replaced above) now reads
-- NEW.inventory_count_pack_size. A write that sets ONLY the pack is not in that
-- list, so in_stock would never recompute: setting a sauce to packs of four
-- would leave stock at the CASE figure and nothing would say so. `UPDATE OF`
-- keys on the statement's SET list, not on what a BEFORE trigger changed, so
-- trg_audit_update stamping updated_at does NOT rescue it.
--
-- Recreated with the same name, so it keeps its place in alphabetical firing
-- order, and with the same timing, function and the original columns.
drop trigger if exists trg_update_consumable_ordering on public.consumable_inventory;
create trigger trg_update_consumable_ordering
  before insert or update of
    consumable_inventory_id,
    facility_id,
    last_inventory_date,
    inventory_count,
    inventory_count_pack_size,
    par,
    restock_level,
    restock_category_id,
    updated_at
  on public.consumable_inventory
  for each row execute function update_consumable_metrics();

-- ---------------------------------------- a count carries its own unit

-- A count is recorded by inserting into consumable_inventory_history, never by
-- writing consumable_inventory directly -- guard_consumable_inventory_baseline
-- refuses that. So the unit has to travel with the count, on the history row,
-- and be pushed up with it. Without this the count box could offer "cases" and
-- the choice would be dropped on the way to the figure stock actually reads.
alter table public.consumable_inventory_history
  add column if not exists pack_size integer;

comment on column public.consumable_inventory_history.pack_size is
  'Base units per unit COUNTED on this count. NULL or 1 = counted in base units; '
  '4 = counted in cases of four. Pushed to consumable_inventory.inventory_count_pack_size.';

alter table public.consumable_inventory_history
  drop constraint if exists consumable_inventory_history_pack_size_positive;
alter table public.consumable_inventory_history
  add constraint consumable_inventory_history_pack_size_positive
  check (pack_size is null or pack_size > 0);

-- Carries it up. NULL propagates deliberately: a count taken before this column
-- existed says nothing about its unit, and NULL reads as 1 everywhere.
CREATE OR REPLACE FUNCTION public.push_consumable_history_to_parent()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
    PERFORM set_config('app.from_history_trigger', 'true', true);

    UPDATE consumable_inventory
    SET
        last_inventory_date = NEW.inventory_date,
        inventory_count = NEW.inventory_count,
        inventory_count_pack_size = NEW.pack_size,
        updated_at = NOW()
    WHERE consumable_inventory_id = NEW.consumable_id
      AND facility_id = NEW.facility_id;

    RETURN NEW;
END;
$function$;

-- --------------------------------- the cached cost, which had the same expression

-- refresh_last_consumable_cost writes consumable_inventory.last_cost_unit from the
-- same landed-cost expression get_consumable_cost_on_date reads. Divided here too,
-- or the cached figure and the computed one disagree the moment a pack is set.
-- The fallback_unit_cost branch is deliberately NOT divided: production proves that
-- column is already per base unit (Monin Caramel Sauce 12.30 a bottle against a
-- 57.19 case), so the two branches disagree about the unit TODAY and this settles it.
CREATE OR REPLACE FUNCTION public.refresh_last_consumable_cost(p_item_id text, p_facility_id text)
 RETURNS numeric
 LANGUAGE plpgsql
AS $function$
declare
  v_cost numeric;
begin
  -- 1. The last shipment that actually arrived.
  select (cp.cost_unit::numeric + coalesce(sr.shipping_cost_unit, 0)) / coalesce(nullif(cp.pack_size, 0), 1)
    into v_cost
    from public.consumable_inventory_purchased cp
    join public.shipment_received sr on sr.shipment_id = cp.shipment_id
   where cp.consumable_inventory_item = p_item_id
     and cp.facility_id               = p_facility_id
     and cp.cost_unit is not null
     and cp.cost_unit::text <> ''
     and cp.cost_unit::numeric > 0
     and coalesce(sr.voided, false) = false
     and sr.date_received is not null
   order by sr.date_received desc, cp.created_at desc
   limit 1;

  -- 2. Nothing has shipped: the roaster's stated cost. Facility-scoped — the
  --    same item at two sites can be bought on different terms.
  if v_cost is null then
    select nullif(fallback_unit_cost, 0) into v_cost
      from public.consumable_inventory
     where consumable_inventory_id = p_item_id
       and facility_id = p_facility_id;
  end if;

  if v_cost is null then return null; end if;

  update public.consumable_inventory
     set last_cost_unit = v_cost, updated_at = now()
   where consumable_inventory_id = p_item_id
     and facility_id = p_facility_id
     and last_cost_unit is distinct from v_cost;

  return v_cost;
end;
$function$;

-- ------------------------------------------ the stock writer that has the last word

-- update_consumable_metrics is a BEFORE trigger on consumable_inventory that
-- recomputes NEW.in_stock itself, so it OVERRIDES calculate_current_stock_consumables
-- on every path whose SET list includes updated_at -- which is every stock write in
-- the system. Fixing only the other function leaves stock exactly as wrong as before.
-- Both the received term and the counted term gain their pack here.
CREATE OR REPLACE FUNCTION public.update_consumable_metrics()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
DECLARE
  v_baseline   DATE;
  v_received   NUMERIC;
  v_used       NUMERIC;
  v_resold     NUMERIC;
  v_in_stock   NUMERIC;
  v_par        NUMERIC;
  v_restock    NUMERIC;
  v_92day      NUMERIC;
  v_92_resold  NUMERIC;
BEGIN
  v_baseline := COALESCE(NEW.last_inventory_date, '2000-01-01');

SELECT COALESCE(SUM(cip.amount * COALESCE(cip.pack_size, 1)), 0) INTO v_received
  FROM consumable_inventory_purchased cip
  JOIN shipment_received sr ON cip.shipment_id = sr.shipment_id
  WHERE cip.consumable_inventory_item = NEW.consumable_inventory_id
    AND sr.date_received >= v_baseline
    AND (sr.voided IS NULL OR sr.voided = false);

-- Units consumed since baseline. Imports count: see the header.
  SELECT COALESCE(SUM(od.quantity * pc.quantity), 0) INTO v_used
  FROM order_details od
  JOIN orders o ON od.order_id = o.order_id
  JOIN public.product_consumables_effective pc ON od.product_id = pc.product_id
  WHERE pc.consumable_id = NEW.consumable_inventory_id
    AND o.order_date >= v_baseline
    AND o.order_status != 'Canceled'
    AND o.facility_id = NEW.facility_id;

-- ▼▼ RESOLD since baseline: a product that IS this consumable. Imports count. ▼▼
  SELECT COALESCE(SUM(od.quantity * COALESCE(s.units_per_case, 1)), 0) INTO v_resold
  FROM order_details od
  JOIN orders o   ON od.order_id = o.order_id
  JOIN products p ON od.product_id = p.product_id
  LEFT JOIN size s ON s.size_id = p.size
  WHERE p.source_consumable_id = NEW.consumable_inventory_id
    AND o.order_date >= v_baseline
    AND o.order_status != 'Canceled'
    AND o.facility_id = NEW.facility_id;

v_in_stock := GREATEST(0, COALESCE(NEW.inventory_count, 0) * COALESCE(NEW.inventory_count_pack_size, 1)
                            + v_received - v_used - v_resold);
  NEW.in_stock := v_in_stock;

v_par := calculate_consumable_par(NEW.consumable_inventory_id, NEW.facility_id);
  v_restock := calculate_consumable_restock_level(NEW.consumable_inventory_id, NEW.facility_id);
  NEW.par := v_par;
  NEW.restock_level := v_restock;
  NEW.to_order := CASE WHEN v_in_stock <= v_restock THEN GREATEST(0, v_par - v_in_stock) ELSE 0 END;

-- Daily usage from 92-day order history. Imports COUNT: see the header.
  SELECT COALESCE(SUM(od.quantity * pc.quantity), 0) INTO v_92day
  FROM order_details od
  JOIN orders o ON od.order_id = o.order_id
  JOIN public.product_consumables_effective pc ON od.product_id = pc.product_id
  WHERE pc.consumable_id = NEW.consumable_inventory_id
    AND o.order_date >= CURRENT_DATE - interval '92 days'
    AND o.order_status != 'Canceled'
    AND o.facility_id = NEW.facility_id;

-- ▼▼ RESOLD 92-day usage (drives daily_usage → par/restock). Imports count. ▼▼
  SELECT COALESCE(SUM(od.quantity * COALESCE(s.units_per_case, 1)), 0) INTO v_92_resold
  FROM order_details od
  JOIN orders o   ON od.order_id = o.order_id
  JOIN products p ON od.product_id = p.product_id
  LEFT JOIN size s ON s.size_id = p.size
  WHERE p.source_consumable_id = NEW.consumable_inventory_id
    AND o.order_date >= CURRENT_DATE - interval '92 days'
    AND o.order_status != 'Canceled'
    AND o.facility_id = NEW.facility_id;

NEW.daily_usage := (v_92day + v_92_resold) / 92.0;

RETURN NEW;
END;
$function$;

-- ------------------------------------------------------------ recall scope

-- A recall has to say how much actually shipped. Door 3 reports cp.amount, which for
-- a case line is a count of cases, so a recall would have understated a Monin sauce
-- delivery fourfold. One expression changed; the body is re-emitted whole because
-- CREATE OR REPLACE rewrites all of it.
CREATE OR REPLACE FUNCTION public.recall_report(p_lot_code text DEFAULT NULL::text, p_origin_purchase_id text DEFAULT NULL::text, p_packaging_lot_code text DEFAULT NULL::text, p_scope text DEFAULT 'green'::text, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_company text;
  v_green   text[];
  v_roasts  text[];
  v_runs    text[];
  v_trigger jsonb;
  v_report  jsonb;
  v_doors   int;
  v_scope   text := coalesce(p_scope, 'green');
  v_trace_from date;
  v_untraceable jsonb := '[]'::jsonb;
  v_from date;
  v_to   date;
  v_day     date;
  v_scope_label text;
begin
  v_doors := (p_lot_code is not null)::int
           + (p_origin_purchase_id is not null)::int
           + (p_packaging_lot_code is not null)::int;
  if v_doors <> 1 then
    raise exception 'Give exactly one starting point: a bag lot code, a green purchase, or a packaging lot.'
      using errcode = 'invalid_parameter_value';
  end if;
  if v_scope not in ('lot','roast','day','green') then
    raise exception 'Unknown scope.' using errcode = 'invalid_parameter_value';
  end if;

  -- ── Door 1: a bag came back ───────────────────────────────────────────────
  if p_lot_code is not null then
    select pr.company_id, pr.packed_on,
           jsonb_build_object('kind','packed bag','lot_code',pr.lot_code,
             'product', coalesce(pr.product_name_snapshot, p.product_name),
             'packed_on', pr.packed_on, 'packed_by', pr.packed_by_name,
             'location', pr.location, 'best_before', pr.best_before)
      into v_company, v_day, v_trigger
      from public.pack_run pr
      left join public.products p on p.product_id = pr.product_id
     where pr.lot_code = p_lot_code
       and pr.company_id in (select auth_company_ids());
    if v_company is null then
      return jsonb_build_object('found', false, 'looked_for', p_lot_code);
    end if;

    -- The roasts that fed the returned bag. Every scope but 'green' is measured
    -- from here rather than from the green lot.
    select coalesce(array_agg(distinct s.roast_log_id), '{}')
      into v_roasts
      from public.pack_run pr
      join public.pack_run_source s on s.pack_run_id = pr.pack_run_id
     where pr.lot_code = p_lot_code and pr.company_id = v_company;

    if v_scope = 'lot' then
      v_scope_label := 'This bagging run only';
      select coalesce(array_agg(pr.pack_run_id), '{}') into v_runs
        from public.pack_run pr
       where pr.lot_code = p_lot_code and pr.company_id = v_company and pr.voided_at is null;

    elsif v_scope = 'roast' then
      v_scope_label := 'Everything off the same roast batches';
      select coalesce(array_agg(distinct x.pack_run_id), '{}') into v_runs
        from (select pr.pack_run_id
                from public.pack_run_source s
                join public.pack_run pr on pr.pack_run_id = s.pack_run_id
               where s.roast_log_id = any (v_roasts)
                 and pr.company_id = v_company and pr.voided_at is null
              union
              -- the lot the recall started from is always in its own report,
              -- even when it has no drums (a withdrawn guess)
              select pr.pack_run_id from public.pack_run pr
               where pr.lot_code = p_lot_code and pr.company_id = v_company
                 and pr.voided_at is null) x;

    elsif v_scope = 'day' then
      -- The bagger or the line shed something: everything through it that day,
      -- whatever coffee it was.
      v_scope_label := 'Everything bagged that day';
      -- 🔴 A GUESS HAS NO BAGGING DAY OF ITS OWN. It is dated by its order,
      -- yet may hold coffee roasted up to 7 days later (the replay's lead), so
      -- matching its date put customers in a bagging-line recall whose coffee
      -- was not roasted yet and left out others (review 2). It is in scope on
      -- every day it could have been bagged: from its newest drum's roast day
      -- (or its order day, if later) to its order day plus the lead.
      select coalesce(array_agg(pr.pack_run_id), '{}') into v_runs
        from public.pack_run pr
       where pr.company_id = v_company and pr.voided_at is null
         and ((pr.origin = 'observed' and pr.packed_on = v_day)
              or (pr.origin = 'inferred' and pr.withdrawn_at is null
                  and v_day between greatest(pr.packed_on,
                                             coalesce((select max(rl.roast_date)::date
                                                         from public.pack_run_source s
                                                         join public.roast_log rl on rl.roast_log_id = s.roast_log_id
                                                        where s.pack_run_id = pr.pack_run_id),
                                                      pr.packed_on))
                                and pr.packed_on + 7))
         -- and the lot the recall started from is always in its own report
         or (pr.lot_code = p_lot_code and pr.company_id = v_company and pr.voided_at is null);
      select coalesce(array_agg(distinct s.roast_log_id), '{}') into v_roasts
        from public.pack_run_source s where s.pack_run_id = any (v_runs);

    else
      v_scope_label := 'Everything sharing the green';
      select coalesce(array_agg(distinct c.origin_purchase_id), '{}')
        into v_green
        from public.roast_log_lot_consumption c
       where c.roast_log_id = any (v_roasts);
    end if;

  -- ── Door 2: a supplier says a green lot is bad ────────────────────────────
  elsif p_origin_purchase_id is not null then
    v_scope := 'green';
    v_scope_label := 'Everything made from this green lot';
    select cip.company_id,
           jsonb_build_object('kind','green lot',
             'origin', coalesce(ci.origin, cip.origin),
             'supplier_lot', cip.lot_id, 'harvest_year', cip.harvest_year,
             'received_lbs', cip.amount, 'supplier', sup.supplier)
      into v_company, v_trigger
      from public.coffee_inventory_purchased cip
      left join public.coffee_inventory ci on ci.origin_id = cip.origin
      left join public.supplier sup on sup.supplier_id = cip.supplier_id
     where cip.origin_purchase_id = p_origin_purchase_id
       and cip.company_id in (select auth_company_ids());
    if v_company is null then
      return jsonb_build_object('found', false, 'looked_for', p_origin_purchase_id);
    end if;
    v_green := array[p_origin_purchase_id];
    v_roasts := null;

  -- ── Door 3: a run of bags or labels is bad ────────────────────────────────
  else
    v_scope := 'lot';
    v_scope_label := 'Every run that used this packaging';
    select cp.company_id,
           jsonb_build_object('kind','packaging lot','lot_code', cp.lot_code,
             'item', ci.consumable_inventory_item, 'supplier', sup.supplier,
             'received_on', sr.date_received, 'quantity', cp.amount * coalesce(cp.pack_size, 1))
      into v_company, v_trigger
      from public.consumable_inventory_purchased cp
      left join public.consumable_inventory ci on ci.consumable_inventory_id = cp.consumable_inventory_item
      left join public.shipment_received sr on sr.shipment_id = cp.shipment_id
      left join public.supplier sup on sup.supplier_id = sr.supplier_id
     where cp.lot_code = p_packaging_lot_code
       and cp.company_id in (select auth_company_ids())
     limit 1;
    if v_company is null then
      return jsonb_build_object('found', false, 'looked_for', p_packaging_lot_code);
    end if;

    select coalesce(array_agg(distinct pr.pack_run_id), '{}')
      into v_runs
      from public.pack_run pr
      join public.consumable_inventory_purchased cp
        on cp.consumable_purchase_id in (pr.bag_purchase_id, pr.label_purchase_id)
     where cp.lot_code = p_packaging_lot_code
       and cp.company_id = v_company
       and pr.company_id = v_company
       and pr.voided_at is null;
  end if;

  -- ── Fill in whichever arrays the chosen scope did not set ─────────────────
  if v_runs is null then
    -- Green-scoped: green → roasts → runs. Roasts come from the green rather
    -- than from the runs on purpose — coffee roasted from a bad lot and not yet
    -- bagged is still affected, and it is the easiest batch to actually stop.
    select coalesce(array_agg(distinct c.roast_log_id), '{}')
      into v_roasts
      from public.roast_log_lot_consumption c
      join public.roast_log rl on rl.roast_log_id = c.roast_log_id
     where c.origin_purchase_id = any (v_green) and rl.company_id = v_company;

    select coalesce(array_agg(distinct pr.pack_run_id), '{}')
      into v_runs
      from public.pack_run_source s
      join public.pack_run pr on pr.pack_run_id = s.pack_run_id
     where s.roast_log_id = any (v_roasts)
       and pr.company_id = v_company and pr.voided_at is null;

    -- The bag that came back is affected whatever the ledger says.
    if p_lot_code is not null then
      select coalesce(array_agg(distinct r), '{}') into v_runs
        from unnest(v_runs || array(
          select pr.pack_run_id from public.pack_run pr
           where pr.lot_code = p_lot_code and pr.company_id = v_company
             and pr.voided_at is null)) r;
    end if;
  end if;

  if v_roasts is null then
    select coalesce(array_agg(distinct s.roast_log_id), '{}')
      into v_roasts
      from public.pack_run_source s where s.pack_run_id = any (v_runs);
  end if;

  if v_green is null then
    -- Context, not accusation: on a narrow scope this says what coffee is in the
    -- affected bags, not that the coffee is suspect.
    select coalesce(array_agg(distinct c.origin_purchase_id), '{}')
      into v_green
      from public.roast_log_lot_consumption c where c.roast_log_id = any (v_roasts);
  end if;

  -- Clip the trace to its dates. The trigger that fired this recall is
  -- exempt: you are holding that bag, whatever its date.
  select st.trace_start_date into v_trace_from
    from public.fs_settings st where st.company_id = v_company;

  -- p_from may narrow the window but never widen it past the day lot
  -- tracking began — that would print history nobody tracked and imply
  -- somebody checked it.
  v_from := greatest(p_from, v_trace_from);
  if v_from is null then v_from := coalesce(p_from, v_trace_from); end if;
  v_to := coalesce(p_to, current_date);

  if v_from is not null or p_to is not null then
    select coalesce(array_agg(rl.roast_log_id), '{}')
      into v_roasts
      from public.roast_log rl
     where rl.roast_log_id = any (coalesce(v_roasts, '{}'))
       and (v_from is null or rl.roast_date::date >= v_from)
       and (v_to   is null or rl.roast_date::date <= v_to);

    select coalesce(array_agg(pr.pack_run_id), '{}')
      into v_runs
      from public.pack_run pr
     where pr.pack_run_id = any (coalesce(v_runs, '{}'))
       and (
         -- the bag that came back is never clipped out of its own recall
         (p_lot_code is not null and pr.lot_code = p_lot_code)
         or ((v_from is null or pr.packed_on >= v_from)
             and (v_to is null or pr.packed_on <= v_to)));
  end if;

  if v_scope = 'green' then
    select coalesce(jsonb_agg(jsonb_build_object(
             'roast_log_id', sf.roast_log_id,
             'roast_date', rl.roast_date,
             'recipe', coalesce(rl.recipe_name_snapshot, rr.recipe_name),
             'coffee', ci2.origin,
             'lbs_unaccounted', sf.lbs_unmet) order by rl.roast_date desc), '[]'::jsonb)
      into v_untraceable
      from public.roast_lot_shortfall sf
      join public.roast_log rl on rl.roast_log_id = sf.roast_log_id
      left join public.roast_recipes rr on rr.recipe_id = rl.recipe_id
      left join public.coffee_inventory ci2
             on ci2.origin_id = sf.origin_id and ci2.facility_id = sf.facility_id
     where sf.company_id = v_company
       and sf.waived_at is null
       -- Pre-implementation history is out of scope, not an open question.
       and (v_from is null or rl.roast_date::date >= v_from)
       and (v_to   is null or rl.roast_date::date <= v_to)
       -- Only green this recall actually implicates.
       and exists (select 1 from public.coffee_inventory_purchased cip2
                    where cip2.origin_purchase_id = any (v_green)
                      and cip2.origin = sf.origin_id
                      and cip2.facility_id = sf.facility_id)
       -- Already traced by the normal path: not a gap.
       and not (sf.roast_log_id = any (coalesce(v_roasts, '{}')));
  end if;

  with roasts as (
    select rl.roast_log_id, rl.roast_date, rl.charge_weight_lbs, rl.session_id
      from public.roast_log rl where rl.roast_log_id = any (v_roasts)
  ), runs as (
    select pr.pack_run_id, pr.lot_code, pr.packed_on, pr.bags, pr.location,
           pr.best_before, pr.coffee_prep, pr.bag_purchase_id, pr.label_purchase_id,
           coalesce(pr.product_name_snapshot, p.product_name) as product,
           (p_lot_code is not null and pr.lot_code = p_lot_code) as is_the_trigger,
           -- 🔴 OBSERVED AND INFERRED TRAVEL TOGETHER AND ARRIVE LABELLED.
           -- Leaving them out of the report would have been the safe-looking
           -- choice and the wrong one: coffee that shipped is in the recall
           -- whether or not anyone logged bagging it. What must never happen is
           -- the two reading alike, so every row says which it is and, if
           -- inferred, whether a human has since put their name to it.
           pr.origin,
           pr.confirmed_at is not null as confirmed,
           pr.confirmed_by, pr.confirm_note,
           -- A withdrawn guess is still FOUND (a draft triggered on its lot must
           -- be able to finalise) and says so; it has no drums and no customer,
           -- because what it guessed did not happen as recorded.
           pr.withdrawn_at is not null as withdrawn,
           -- mid-redraw: its drums are the last ones it had, until the drain
           -- replaces them, and it cannot be signed until then
           exists (select 1 from public.pack_run_redraw q
                    where q.pack_run_id = pr.pack_run_id and q.redrawn_at is null) as redrawing
      from public.pack_run pr
      left join public.products p on p.product_id = pr.product_id
     where pr.pack_run_id = any (v_runs)
  ), allocs as (
    select a.pack_run_allocation_id, a.pack_run_id, a.order_detail_id, a.customer_id,
           a.bags, a.created_at, a.released_at, a.released_by, a.release_reason,
           o.order_id, o.order_number, o.order_date, o.delivery_date,
           o.shipped_at, o.carrier, o.tracking_number,
           coalesce(a.customer_id, o.customer_id) as cust
      from public.pack_run_allocation a
      left join public.order_details od on od.order_detail_id = a.order_detail_id
      left join public.orders o on o.order_id = od.order_id
     where a.pack_run_id = any (v_runs)
    union all
    -- 🔴 AN INFERRED RUN'S CUSTOMER IS THE ORDER THAT IMPLIED IT. It has no
    -- allocation row (that row would have blocked refunds; section 3), so
    -- without this branch a recall would find the lot and lose who got it --
    -- the one thing a recall exists to find.
    -- A WITHDRAWN guess whose line still exists (its order cancelled or voided
    -- after it went out, say) is kept and flagged exactly like a released
    -- allocation: the customer may have the coffee, and missing a consignee is
    -- the failure a recall exists to prevent (review 2).
    select null::text, pr.pack_run_id, od.order_detail_id,
           coalesce(od.customer_id, o.customer_id),
           pr.bags, pr.created_at, pr.withdrawn_at, null::text, pr.withdrawn_reason,
           o.order_id, o.order_number, o.order_date, o.delivery_date,
           o.shipped_at, o.carrier, o.tracking_number,
           coalesce(od.customer_id, o.customer_id)
      from public.pack_run pr
      join public.order_details od on od.order_detail_id = pr.implied_by_order_detail_id
      left join public.orders o on o.order_id = od.order_id
     where pr.pack_run_id = any (v_runs) and pr.origin = 'inferred'
  )
  select jsonb_build_object(
    'found', true,
    'run_at', now(),
    'triggered_by', v_trigger,
    'scope', v_scope,
    'scope_label', v_scope_label,
    'green_is_suspect', v_scope = 'green',

    'green_coffee', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'origin', coalesce(ci.origin, cip.origin),
               'supplier_lot', cip.lot_id,
               'harvest_year', cip.harvest_year, 'received_lbs', cip.amount,
               'supplier', sup.supplier, 'contact', sup.contact_name,
               'email', sup.contact_email, 'phone', sup.contact_phone,
               'received_on', sr.date_received, 'invoice_number', sr.invoice_number
             ) order by coalesce(ci.origin, cip.origin)), '[]'::jsonb)
        from public.coffee_inventory_purchased cip
        left join public.coffee_inventory ci on ci.origin_id = cip.origin
        left join public.supplier sup on sup.supplier_id = cip.supplier_id
        left join public.shipment_received sr on sr.shipment_id = cip.shipment_id
       where cip.origin_purchase_id = any (v_green)),

    'roast_batches', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'roast_log_id', r.roast_log_id, 'roast_date', r.roast_date,
               'charged_lbs', r.charge_weight_lbs,
               'roasted_by', rs.roasted_by_name,
               'green_attributed_lbs', (select coalesce(sum(c2.lbs_consumed),0)
                                          from public.roast_log_lot_consumption c2
                                         where c2.roast_log_id = r.roast_log_id),
               'unattributed_lbs', greatest(coalesce(r.charge_weight_lbs,0)
                 - (select coalesce(sum(c2.lbs_consumed),0) from public.roast_log_lot_consumption c2
                     where c2.roast_log_id = r.roast_log_id), 0)
             ) order by r.roast_date desc nulls last), '[]'::jsonb)
        from roasts r left join public.roast_sessions rs on rs.session_id = r.session_id),

    'packed_lots', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'lot_code', lot_code, 'product', product, 'coffee_prep', coffee_prep,
               'packed_on', packed_on, 'bags', bags, 'location', location,
               'best_before', best_before, 'is_the_trigger', is_the_trigger,
               'origin', origin, 'confirmed', confirmed,
               'confirmed_by', confirmed_by, 'confirm_note', confirm_note,
               'withdrawn', withdrawn, 'redrawing', redrawing,
               -- The id the review step confirms against. A lot code is not
               -- enough: it is unique per company, but confirming by it would
               -- make the screen's selection a lookup instead of a fact.
               'pack_run_id', pack_run_id
             ) order by packed_on desc), '[]'::jsonb) from runs),

    'packaging', (
      select coalesce(jsonb_agg(distinct jsonb_build_object(
               'lot_code', cp.lot_code, 'item', ci.consumable_inventory_item,
               'supplier', sup.supplier, 'received_on', sr.date_received,
               'is_the_trigger', p_packaging_lot_code is not null
                                 and cp.lot_code = p_packaging_lot_code)), '[]'::jsonb)
        from runs rn
        join public.consumable_inventory_purchased cp
          on cp.consumable_purchase_id in (rn.bag_purchase_id, rn.label_purchase_id)
        left join public.consumable_inventory ci on ci.consumable_inventory_id = cp.consumable_inventory_item
        left join public.shipment_received sr on sr.shipment_id = cp.shipment_id
        left join public.supplier sup on sup.supplier_id = sr.supplier_id),

    'customers', (
      select coalesce(jsonb_agg(x order by x->>'customer'), '[]'::jsonb) from (
        select distinct jsonb_build_object(
                 'customer_id', cu.customer_id,
                 'customer', cu.name_company,
                 -- A customer reachable only at a notification address IS
                 -- reachable. Before this, a blank `email` froze a notice with
                 -- no address, the screen said "fill one in" with ap@ sitting
                 -- in the column next door, and confirm_recall_send left them
                 -- out of the send entirely.
                 'email', coalesce(
                            nullif(trim(cu.email), ''),
                            (select e from unnest(cu.notification_emails) e
                              where public.is_sendable_email(e) limit 1)),
                 -- Which column it came from, so the notice can say so and a
                 -- bounce on ap@ does not stamp email_bounced_at on a customer
                 -- whose own address is fine.
                 'email_source', case
                   when nullif(trim(cu.email), '') is not null then 'customer'
                   when exists (select 1 from unnest(cu.notification_emails) e
                                 where public.is_sendable_email(e)) then 'notification'
                   else null end,
                 'phone', cu.phone,
                 'address', concat_ws(', ', nullif(cu.street,''), nullif(cu.city,''),
                                            nullif(cu.state,''), nullif(cu.zip,'')),
                 -- 🔴 THE LOTS THIS CUSTOMER RECEIVED, NOT EVERY LOT IN THE
                 -- RECALL. The notice says "you received product from the lots
                 -- listed below", and with guesses in the report every notice
                 -- listed some 260 lot codes from other customers' orders.
                 'lot_codes', (select coalesce(jsonb_agg(distinct r2.lot_code), '[]'::jsonb)
                                 from allocs a2 join runs r2 on r2.pack_run_id = a2.pack_run_id
                                where a2.cust = cu.customer_id)) as x
          from allocs a join public.customers cu on cu.customer_id = a.cust) c),

    'deliveries', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'order_number', a.order_number, 'order_date', a.order_date,
               'delivery_date', a.delivery_date, 'shipped_at', a.shipped_at,
               'carrier', a.carrier, 'tracking', a.tracking_number,
               'customer', cu.name_company, 'bags', a.bags,
               -- Kept and FLAGGED, never filtered out. A released allocation
               -- can be an order that was delivered and then reopened for an
               -- edit: the customer HAS the coffee. Missing a consignee is
               -- the failure a recall exists to prevent.
               'released', (a.released_at is not null),
               'released_reason', a.release_reason
             ) order by a.order_date desc nulls last), '[]'::jsonb)
        from allocs a left join public.customers cu on cu.customer_id = a.cust),

    'trace_start_date', v_trace_from,
    'covers_from', v_from,
    'covers_to', v_to,
    -- Roasts this recall KNOWS it could not follow. An empty green trace
    -- with a non-empty list here means "we could not trace N roasts", not
    -- "nothing else is affected".
    'untraceable_roasts', v_untraceable,

    'totals', jsonb_build_object(
      'green_lots',    coalesce(array_length(v_green,1), 0),
      'roast_batches', (select count(*) from roasts),
      -- A withdrawn guess is listed but was never filled, so it is in none of
      -- the counts: left in, it read as bags packed and never accounted for.
      'packed_lots',   (select count(*) from runs where not withdrawn),
      -- The two numbers that decide whether this report can be signed: how much
      -- of it is inference, and how much of that inference nobody has confirmed.
      'packed_lots_inferred',    (select count(*) from runs where origin = 'inferred' and not withdrawn),
      'packed_lots_unconfirmed', (select count(*) from runs where origin = 'inferred' and not confirmed and not withdrawn),
      'bags_inferred', (select coalesce(sum(bags),0) from runs where origin = 'inferred' and not withdrawn),
      'bags_packed',   (select coalesce(sum(bags),0) from runs where not withdrawn),
      'bags_shipped',  (select coalesce(sum(bags),0) from allocs where released_at is null),
      'bags_released', (select coalesce(sum(bags),0) from allocs where released_at is not null),
      'bags_unaccounted', (select coalesce(sum(bags),0) from runs where not withdrawn)
                          - (select coalesce(sum(bags),0) from allocs where released_at is null),
      'customers',     (select count(distinct cust) from allocs where cust is not null),
      'untraceable_roasts', jsonb_array_length(v_untraceable),
      'lbs_unaccounted', (select coalesce(sum((e->>'lbs_unaccounted')::numeric), 0)
                              from jsonb_array_elements(v_untraceable) e))
  ) into v_report;

  return v_report;
end;
$function$;

-- NOT TOUCHED, and both deliberately:
--
--   calculate_shipping_per_unit / calculate_shipment_totals_for still divide shipping
--   by SUM(amount), leaving freight allocated per PACKAGE shipped rather than per
--   bottle. Dividing by SUM(amount * pack_size) instead would move shipping_cost_unit
--   on the 2026-11-02 shipment from 1.6178952473326867 to 1.33444 and silently
--   re-cost the fourteen 750ml syrup items that shipped alongside the sauces -- a
--   change to figures that are already stamped. One case is also one box moving, so
--   per package is the more defensible allocation anyway.
--
--   trg_propagate_consumable_purchase_cost_to_orders stays AFTER INSERT OR UPDATE OF
--   cost_unit, WITHOUT pack_size. Adding it would make a later pack correction re-stamp
--   every order line that receipt ever priced. A pack correction changes what future
--   sales stamp; it does not reach back.
--
--   mv_monthly_consumable_stock_by_item reports amount unscaled AND omits resale usage
--   altogether. Scaling only the purchased side would widen that gap, and either edit
--   moves historical monthly figures, so it is left for a decision of its own.

commit;
