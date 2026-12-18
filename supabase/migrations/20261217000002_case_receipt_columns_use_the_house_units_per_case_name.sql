-- A case is a case: these columns take the name the app already uses.
--
-- 20261217000001 added pack_size / purchase_pack_size / inventory_count_pack_size.
-- "Pack" is not this app's word. The schema has said units_per_case since the
-- case sizes shipped (public.size.units_per_case), lib/products/caseSize.ts is
-- built on that name, and the screen that creates a case asks "Units per case".
-- A second vocabulary for one idea is a tax on every reader from here on, so it
-- goes now, while the columns are empty everywhere and prod has never seen them.
--
-- Renames only. No value changes, no behaviour changes. The six functions are
-- re-emitted because a plpgsql body stores the column name as TEXT: a rename
-- does not reach inside them, and they would break on the next call.

begin;

-- ---------------------------------------------------- the columns
do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory_purchased' and column_name='pack_size')
     and not exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory_purchased' and column_name='units_per_case') then
    alter table public.consumable_inventory_purchased rename column pack_size to units_per_case;
  end if;
end $$;

do $$
begin
  if exists (select 1 from pg_constraint where conname = 'consumable_purchased_pack_size_positive'
              and conrelid = 'public.consumable_inventory_purchased'::regclass) then
    alter table public.consumable_inventory_purchased rename constraint consumable_purchased_pack_size_positive to consumable_purchased_units_per_case_positive;
  end if;
end $$;

do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory' and column_name='purchase_pack_size')
     and not exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory' and column_name='purchase_units_per_case') then
    alter table public.consumable_inventory rename column purchase_pack_size to purchase_units_per_case;
  end if;
end $$;

do $$
begin
  if exists (select 1 from pg_constraint where conname = 'consumable_inventory_purchase_pack_size_positive'
              and conrelid = 'public.consumable_inventory'::regclass) then
    alter table public.consumable_inventory rename constraint consumable_inventory_purchase_pack_size_positive to consumable_inventory_purchase_units_per_case_positive;
  end if;
end $$;

do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory' and column_name='inventory_count_pack_size')
     and not exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory' and column_name='inventory_count_units_per_case') then
    alter table public.consumable_inventory rename column inventory_count_pack_size to inventory_count_units_per_case;
  end if;
end $$;

do $$
begin
  if exists (select 1 from pg_constraint where conname = 'consumable_inventory_count_pack_size_positive'
              and conrelid = 'public.consumable_inventory'::regclass) then
    alter table public.consumable_inventory rename constraint consumable_inventory_count_pack_size_positive to consumable_inventory_count_units_per_case_positive;
  end if;
end $$;

do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory_history' and column_name='pack_size')
     and not exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='consumable_inventory_history' and column_name='units_per_case') then
    alter table public.consumable_inventory_history rename column pack_size to units_per_case;
  end if;
end $$;

do $$
begin
  if exists (select 1 from pg_constraint where conname = 'consumable_inventory_history_pack_size_positive'
              and conrelid = 'public.consumable_inventory_history'::regclass) then
    alter table public.consumable_inventory_history rename constraint consumable_inventory_history_pack_size_positive to consumable_inventory_history_units_per_case_positive;
  end if;
end $$;

do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='staged_line_items' and column_name='pack_size')
     and not exists (select 1 from information_schema.columns
              where table_schema='public' and table_name='staged_line_items' and column_name='units_per_case') then
    alter table public.staged_line_items rename column pack_size to units_per_case;
  end if;
end $$;

do $$
begin
  if exists (select 1 from pg_constraint where conname = 'staged_line_items_pack_size_positive'
              and conrelid = 'public.staged_line_items'::regclass) then
    alter table public.staged_line_items rename constraint staged_line_items_pack_size_positive to staged_line_items_units_per_case_positive;
  end if;
end $$;

-- ------------------------------------------------- what they mean
comment on column public.consumable_inventory_purchased.units_per_case is
  'Base units in ONE unit of `amount`, as the supplier bills it. 1 = singles, 4 = a case of four. '
  'One base unit costs (cost_unit + shipping_cost_unit) / units_per_case; a receipt adds '
  'amount * units_per_case to stock. Mirrors public.size.units_per_case.';

comment on column public.consumable_inventory.purchase_units_per_case is
  'How this item normally arrives, used only to offer the right unit on screen. NEVER a stock '
  'factor: only consumable_inventory_purchased.units_per_case is authoritative for what landed.';

comment on column public.consumable_inventory.inventory_count_units_per_case is
  'Base units in ONE unit COUNTED by the last count. NULL/1 = counted in base units, 4 = counted '
  'in cases of four. inventory_count keeps the figure the person actually counted.';

comment on column public.consumable_inventory_history.units_per_case is
  'Base units per unit counted on THIS count. Pushed to consumable_inventory.inventory_count_units_per_case.';

comment on column public.staged_line_items.units_per_case is
  'Base units per billed unit as read off the invoice. NULL = the extractor could not tell.';

-- --------------------------------- the bodies that name the columns
-- Re-emitted verbatim from the deployed definitions, with only the column
-- name changed. Nothing else in any of them moves.

CREATE OR REPLACE FUNCTION public.get_consumable_cost_on_date(p_consumable_id text, p_facility_id text, p_order_date date)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$
  select coalesce(
    -- Priority 1: the latest delivery received ON OR BEFORE that date.
    (select (cp.cost_unit + coalesce(sr.shipping_cost_unit, 0)) / coalesce(nullif(cp.units_per_case, 0), 1)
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
    (select (cp.cost_unit + coalesce(sr.shipping_cost_unit, 0)) / coalesce(nullif(cp.units_per_case, 0), 1)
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

CREATE OR REPLACE FUNCTION public.calculate_current_stock_consumables(p_consumable_id text, p_facility_id text)
 RETURNS numeric
 LANGUAGE plpgsql
AS $function$
DECLARE
    v_last_inventory_date DATE;
    v_inventory_count     NUMERIC;
    v_purchased_amount    NUMERIC;
    v_usage_amount        NUMERIC;
    v_resold_usage        NUMERIC;
BEGIN
    SELECT last_inventory_date, COALESCE(inventory_count, 0) * COALESCE(inventory_count_units_per_case, 1)
    INTO v_last_inventory_date, v_inventory_count
    FROM consumable_inventory
    WHERE consumable_inventory_id = p_consumable_id
      AND facility_id = p_facility_id;
    IF v_last_inventory_date IS NULL THEN v_last_inventory_date := '2000-01-01'; END IF;

SELECT COALESCE(SUM(cp.amount * COALESCE(cp.units_per_case, 1)), 0)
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

CREATE OR REPLACE FUNCTION public.refresh_last_consumable_cost(p_item_id text, p_facility_id text)
 RETURNS numeric
 LANGUAGE plpgsql
AS $function$
declare
  v_cost numeric;
begin
  -- 1. The last shipment that actually arrived.
  select (cp.cost_unit::numeric + coalesce(sr.shipping_cost_unit, 0)) / coalesce(nullif(cp.units_per_case, 0), 1)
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

SELECT COALESCE(SUM(cip.amount * COALESCE(cip.units_per_case, 1)), 0) INTO v_received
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

v_in_stock := GREATEST(0, COALESCE(NEW.inventory_count, 0) * COALESCE(NEW.inventory_count_units_per_case, 1)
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
             'received_on', sr.date_received, 'quantity', cp.amount * coalesce(cp.units_per_case, 1))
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
        inventory_count_units_per_case = NEW.units_per_case,
        updated_at = NOW()
    WHERE consumable_inventory_id = NEW.consumable_id
      AND facility_id = NEW.facility_id;

    RETURN NEW;
END;
$function$;

-- ------------------------------- the trigger that lists the column
-- update_consumable_metrics reads the renamed column, and this trigger fires on
-- a fixed column list, so the list has to carry the new name or a write that
-- sets only the case count would not recompute in_stock.
drop trigger if exists trg_update_consumable_ordering on public.consumable_inventory;
create trigger trg_update_consumable_ordering
  before insert or update of
    consumable_inventory_id,
    facility_id,
    last_inventory_date,
    inventory_count,
    inventory_count_units_per_case,
    par,
    restock_level,
    restock_category_id,
    updated_at
  on public.consumable_inventory
  for each row execute function update_consumable_metrics();

commit;
