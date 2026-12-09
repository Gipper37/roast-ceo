-- A NULL ORDER STATUS IS NOT A CANCELLED ORDER.
--
-- 🔴 THIS FILE WAS 20261207000001 AND MOVED HERE WITHOUT CHANGING ITS BODY. That
-- version number was burned on staging by a sibling branch's hand-push (see the
-- tombstone that now sits at 20261207000001 for the whole story). Under the old
-- number this migration was SKIPPED on staging with no message, because
-- `db push` lists only versions the remote does not already have, and staging
-- already had that one -- with different content. Nothing below this paragraph
-- changed; it was never applied anywhere under the old number.
--
-- `order_status <> 'Canceled'` is NULL when order_status is NULL, and a NULL
-- predicate is not true, so every view carrying it SILENTLY DROPS every order
-- whose status was never set. There are 233 such orders on prod, worth
-- $150,660.20 -- one QuickBooks import batch, all created 2026-11-15, order
-- dates 2026-05-21 .. 2026-10-26, every one invoice_state='paid', invoiced,
-- document-closed, and carrying lines. Real revenue, dropped from every figure
-- built on these views: the Customers table's Revenue column, the chain
-- rollups, customer detail, Cost Center's by-customer totals, the tax filing
-- report and the recognized-revenue report.
--
-- 🔴 WHY THE VIEWS AND NOT THE DATA. Backfilling order_status on those 233 rows
-- looks like the smaller fix and is a trap. `orders` carries 20 triggers, and
-- stamp_order_allocated_at reads:
--     if new.order_status = any (array['Packed','Delivered','Shipped']) then
--       if tg_op='UPDATE' and old.order_status is distinct from new.order_status then
--         if old.order_status = any (array[...]) then ... else
--           new.allocated_at := now();
-- With old.order_status NULL, `NULL = any(array[...])` is NULL, so the else
-- branch fires and all 233 orders would be stamped allocated NOW. The roast
-- plan's drawdown leg reads COALESCE(allocated_at, status_changed_at,
-- order_date), so $150,660.20 of May-to-October orders would be subtracted from
-- THIS week's stock. guard_posted_order_immutable does not lock order_status,
-- so nothing would stop it. The data repair is still worth doing; it needs its
-- own migration that handles allocated_at, and it is not this one.
--
-- SCOPE. 16 relations carry the predicate, 25 occurrences in all. This
-- migration changes the 8 views that report MONEY, where the 233 orders belong
-- in the answer without qualification: the money is real, banked and invoiced.
--
-- THE WINDOW IS PER COLUMN, NOT PER VIEW. Three of the eight left behind do
-- exhibit the bug today, and it is worth being exact about which, because a
-- view-level look says otherwise:
--   * weekly_grand_total (4), weekly_roast_current (3) and roast_detail_by_blend
--     (2) are genuinely out of reach -- every occurrence sits inside
--     `order_date >= order_week_start` or a 42-day trailing average, and the
--     NULL rows are all older. These are correct today.
--   * totals carries SIX occurrences and only three are week-windowed.
--     first_order_date is a lifetime min() with no window at all, and one
--     product-facility pair's value is wrong because of it. left_to_pack and
--     open_backlog are worse: open_backlog is by definition everything OLDER
--     than this week, and both legs admit a row when
--     COALESCE(production_date, requested_delivery_date) IS NULL.
--   * pack_totals_by_prep and bagging_demand_by_prep put the predicate in an
--     unwindowed outer WHERE; their per-column windows live in FILTER clauses.
--
-- All 233 lines are item_status='Open', and all 233 orders have BOTH
-- production_date and requested_delivery_date NULL, so they take that IS NULL
-- branch and are bounded at neither end. totals.left_to_pack,
-- totals.open_backlog and pack_totals_by_prep.left_to_pack are each short by
-- 233 units right now.
--
-- They are still not fixed here, and not because they are out of reach. Making
-- them null-safe would put 233 units of PHANTOM PACKING WORK on the roast and
-- pack screens -- orders that are invoiced, paid and document-closed, whose
-- lines the import simply never marked packed. The defect on that side is the
-- stale item_status, not the predicate, and the predicate must not be fixed
-- before the data is, or the pack queue grows work nobody will ever do. That
-- repair is its own migration and has to handle the allocated_at trigger above.
--
-- The two matviews (mv_order_graphs_week, mv_monthly_consumable_stock_by_item)
-- cannot be CREATE OR REPLACE'd and need a drop, their indexes and a dependent
-- wrapper view rebuilt; they follow in their own migration.
--
-- Bodies are taken from prod's own pg_get_viewdef, not from the migration that
-- first created each view, so a later ALTER cannot be silently reverted here.
-- security_invoker is re-stated explicitly on every one: pg_get_viewdef DROPS
-- it, and a view that loses it answers as its owner instead of as the caller.
-- All 8 read security_invoker=true on prod today.

begin;

set local lock_timeout = '5s';

-- customer_revenue (1 predicate)
create or replace view public.customer_revenue with (security_invoker = true) as
 SELECT customer_id,
    company_id,
    total_orders,
    revenue,
    chain_id,
    chain_name
   FROM ( SELECT c.customer_id,
            c.company_id,
            count(DISTINCT o.order_id) AS total_orders,
            COALESCE(sum(od.total_price), 0::numeric) AS revenue,
            cch.chain_id,
            cch.chain_name
           FROM customers c
             JOIN orders o ON o.customer_id = c.customer_id AND o.order_status IS DISTINCT FROM 'Canceled'::text
             JOIN order_details od ON od.order_id = o.order_id
             LEFT JOIN customer_chain cch ON cch.chain_id = c.chain_id AND cch.company_id = c.company_id
          GROUP BY c.customer_id, c.company_id, cch.chain_id, cch.chain_name) v
  WHERE auth_is_team_member();

-- customer_profitability (1 predicate)
create or replace view public.customer_profitability with (security_invoker = true) as
 SELECT customer_id,
    customer_name,
    company_id,
    total_orders,
    revenue,
    cogs,
    gross_profit,
    margin_pct,
    data_warning,
    chain_id,
    chain_name
   FROM ( WITH order_revenue AS (
                 SELECT order_details.order_id,
                    sum(order_details.total_price) AS order_total,
                    sum(order_details.unit_cost_at_sale) AS order_cogs
                   FROM order_details
                  GROUP BY order_details.order_id
                )
         SELECT c.customer_id,
            c.name_company AS customer_name,
            c.company_id,
            count(DISTINCT o.order_id) AS total_orders,
            COALESCE(sum(od.total_price), 0::numeric) AS revenue,
            COALESCE(sum(od.unit_cost_at_sale), 0::numeric) AS cogs,
            COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric) AS gross_profit,
            round((COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric)) / NULLIF(COALESCE(sum(od.total_price), 0::numeric), 0::numeric) * 100::numeric, 1) AS margin_pct,
                CASE
                    WHEN COALESCE(sum(od.unit_cost_at_sale), 0::numeric) = 0::numeric THEN true
                    WHEN round((COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric)) / NULLIF(COALESCE(sum(od.total_price), 0::numeric), 0::numeric) * 100::numeric, 1) < 0::numeric THEN true
                    WHEN round((COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric)) / NULLIF(COALESCE(sum(od.total_price), 0::numeric), 0::numeric) * 100::numeric, 1) > 90::numeric THEN true
                    ELSE false
                END AS data_warning,
            cch.chain_id,
            cch.chain_name
           FROM customers c
             JOIN orders o ON o.customer_id = c.customer_id
             JOIN order_revenue orv ON orv.order_id = o.order_id AND orv.order_total > 0::numeric AND orv.order_cogs > 0::numeric
             JOIN order_details od ON od.order_id = o.order_id
             LEFT JOIN customer_chain cch ON cch.chain_id = c.chain_id AND cch.company_id = c.company_id
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text
          GROUP BY c.customer_id, c.name_company, c.company_id, cch.chain_id, cch.chain_name) v
  WHERE auth_is_team_member();

-- order_profitability (1 predicate)
create or replace view public.order_profitability with (security_invoker = true) as
 SELECT order_id,
    facility_id,
    company_id,
    order_date,
    order_status,
    customer_id,
    revenue,
    cogs,
    gross_profit,
    cogs_pct,
    margin_pct,
    data_warning
   FROM ( SELECT o.order_id,
            o.facility_id,
            o.company_id,
            o.order_date,
            o.order_status,
            o.customer_id,
            COALESCE(sum(od.total_price), 0::numeric) AS revenue,
            COALESCE(sum(od.unit_cost_at_sale), 0::numeric) AS cogs,
            COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric) AS gross_profit,
            round(COALESCE(sum(od.unit_cost_at_sale), 0::numeric) / NULLIF(COALESCE(sum(od.total_price), 0::numeric), 0::numeric) * 100::numeric, 1) AS cogs_pct,
            round((COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric)) / NULLIF(COALESCE(sum(od.total_price), 0::numeric), 0::numeric) * 100::numeric, 1) AS margin_pct,
                CASE
                    WHEN COALESCE(sum(od.unit_cost_at_sale), 0::numeric) = 0::numeric THEN true
                    WHEN round((COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric)) / NULLIF(COALESCE(sum(od.total_price), 0::numeric), 0::numeric) * 100::numeric, 1) < 0::numeric THEN true
                    WHEN round((COALESCE(sum(od.total_price), 0::numeric) - COALESCE(sum(od.unit_cost_at_sale), 0::numeric)) / NULLIF(COALESCE(sum(od.total_price), 0::numeric), 0::numeric) * 100::numeric, 1) > 90::numeric THEN true
                    ELSE false
                END AS data_warning
           FROM orders o
             JOIN order_details od ON od.order_id = o.order_id
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text
          GROUP BY o.order_id, o.facility_id, o.company_id, o.order_date, o.order_status, o.customer_id) v
  WHERE auth_is_team_member();

-- revenue_recognized (2 predicates)
create or replace view public.revenue_recognized with (security_invoker = true) as
 SELECT company_id,
    period,
    accounting_basis,
    invoices,
    revenue,
    tax_collected,
    gross_receipts,
    unrecognized_outstanding
   FROM ( SELECT o.company_id,
            date_trunc('month'::text,
                CASE
                    WHEN COALESCE(b.accounting_basis, 'accrual'::text) = 'cash'::text THEN o.paid_at::date
                    ELSE o.order_date
                END::timestamp with time zone)::date AS period,
            COALESCE(b.accounting_basis, 'accrual'::text) AS accounting_basis,
            count(DISTINCT o.order_id) AS invoices,
            round(sum(o.order_total), 2) AS revenue,
            round(sum(COALESCE(o.tax_amount, 0::numeric)), 2) AS tax_collected,
            round(sum(o.order_total + COALESCE(o.tax_amount, 0::numeric)), 2) AS gross_receipts,
            ( SELECT round(COALESCE(sum(o2.order_total), 0::numeric), 2) AS round
                   FROM orders o2
                  WHERE o2.company_id = o.company_id AND o2.order_status IS DISTINCT FROM 'Canceled'::text AND o2.paid_at IS NULL AND COALESCE(b.accounting_basis, 'accrual'::text) = 'cash'::text) AS unrecognized_outstanding
           FROM orders o
             LEFT JOIN billing_settings b ON b.company_id = o.company_id
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND (COALESCE(b.accounting_basis, 'accrual'::text) <> 'cash'::text OR o.paid_at IS NOT NULL)
          GROUP BY o.company_id, (date_trunc('month'::text,
                CASE
                    WHEN COALESCE(b.accounting_basis, 'accrual'::text) = 'cash'::text THEN o.paid_at::date
                    ELSE o.order_date
                END::timestamp with time zone)::date), (COALESCE(b.accounting_basis, 'accrual'::text)), b.accounting_basis) v
  WHERE auth_is_team_member();

-- tax_liability_by_rate (1 predicate)
create or replace view public.tax_liability_by_rate with (security_invoker = true) as
 SELECT o.company_id,
    date_trunc('month'::text,
        CASE
            WHEN COALESCE(b.accounting_basis, 'accrual'::text) = 'cash'::text THEN o.paid_at::date
            ELSE o.order_date
        END::timestamp with time zone)::date AS period,
    COALESCE(b.accounting_basis, 'accrual'::text) AS accounting_basis,
    t.tax_rate_id,
    t.code,
    t.label,
    t.statutory_rate,
    count(DISTINCT o.order_id) AS invoices,
    round(sum(od.total_price), 2) AS taxable_sales,
    round(sum((od.total_price + COALESCE(od.tax_amount, 0::numeric)) * t.statutory_rate), 2) AS tax_owed,
    round(sum(COALESCE(od.tax_amount, 0::numeric)), 2) AS tax_collected,
    round(sum((od.total_price + COALESCE(od.tax_amount, 0::numeric)) * t.statutory_rate) - sum(COALESCE(od.tax_amount, 0::numeric)), 2) AS tax_absorbed
   FROM orders o
     JOIN order_details od ON od.order_id = o.order_id
     JOIN tax_rate t ON t.tax_rate_id = od.tax_rate_id
     LEFT JOIN billing_settings b ON b.company_id = o.company_id
  WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND (COALESCE(b.accounting_basis, 'accrual'::text) <> 'cash'::text OR o.paid_at IS NOT NULL)
  GROUP BY o.company_id, (date_trunc('month'::text,
        CASE
            WHEN COALESCE(b.accounting_basis, 'accrual'::text) = 'cash'::text THEN o.paid_at::date
            ELSE o.order_date
        END::timestamp with time zone)::date), (COALESCE(b.accounting_basis, 'accrual'::text)), t.tax_rate_id, t.code, t.label, t.statutory_rate;

-- customers_missing_resale_cert (1 predicate)
create or replace view public.customers_missing_resale_cert with (security_invoker = true) as
 WITH combos AS (
         SELECT DISTINCT o.company_id,
            o.facility_id,
            p.channel,
            p.product_type,
            o.customer_id
           FROM orders o
             JOIN order_details od ON od.order_id = o.order_id
             JOIN products p ON p.product_id = od.product_id
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND o.order_date >= (CURRENT_DATE - 365)
        ), charged AS (
         SELECT DISTINCT combos.customer_id,
            combos.company_id,
            resolve_tax_rate(combos.company_id, combos.facility_id, combos.channel, combos.product_type, combos.customer_id, CURRENT_DATE) AS tax_rate_id
           FROM combos
        )
 SELECT c.customer_id,
    c.company_id,
    c.name_company,
    c.email,
    c.resale_number,
    c.resale_cert_expires_on,
    t.tax_rate_id,
    t.label AS tax_rate_label,
        CASE
            WHEN COALESCE(btrim(c.resale_number), ''::text) = ''::text THEN 'never provided'::text
            WHEN c.resale_cert_expires_on < CURRENT_DATE THEN 'expired'::text
            ELSE 'expiring soon'::text
        END AS cert_status
   FROM customers c
     JOIN charged ch ON ch.customer_id = c.customer_id
     JOIN tax_rate t ON t.tax_rate_id = ch.tax_rate_id
  WHERE c.is_active AND t.requires_resale_cert AND (COALESCE(btrim(c.resale_number), ''::text) = ''::text OR c.resale_cert_expires_on IS NULL OR c.resale_cert_expires_on < (CURRENT_DATE + 60));

-- monthly_consumable_usage_by_item (1 predicate)
create or replace view public.monthly_consumable_usage_by_item with (security_invoker = true) as
 SELECT (((od.facility_id || '_'::text) || pc.consumable_id) || '_'::text) || date_trunc('month'::text, o.order_date::timestamp with time zone)::date AS month_item_id,
    date_trunc('month'::text, o.order_date::timestamp with time zone)::date AS month_start,
    pc.consumable_id,
    ci.consumable_inventory_item AS item_name,
    od.facility_id,
    od.company_id,
    round(sum(od.quantity * pc.quantity), 2) AS units_used
   FROM order_details od
     JOIN orders o ON o.order_id = od.order_id
     JOIN product_consumables_effective pc ON pc.product_id = od.product_id
     JOIN consumable_inventory ci ON ci.consumable_inventory_id = pc.consumable_id AND ci.facility_id = od.facility_id
  WHERE o.order_status IS DISTINCT FROM 'Canceled'::text
  GROUP BY (date_trunc('month'::text, o.order_date::timestamp with time zone)), pc.consumable_id, ci.consumable_inventory_item, od.facility_id, od.company_id;

-- weekly_orders_live (1 predicate)
create or replace view public.weekly_orders_live with (security_invoker = true) as
 SELECT week_start,
    facility_id,
    order_count,
    products_sold
   FROM ( SELECT date_trunc('week'::text, od.order_date::timestamp with time zone)::date AS week_start,
            od.facility_id,
            count(DISTINCT od.order_id) AS order_count,
            sum(od.quantity) AS products_sold
           FROM order_details od
             JOIN orders o ON o.order_id = od.order_id
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND od.quantity > 0::numeric
          GROUP BY (date_trunc('week'::text, od.order_date::timestamp with time zone)::date), od.facility_id) v
  WHERE auth_is_team_member();

-- Postcondition. The control for this block is that it WOULD have raised before
-- the statements above ran: all 9 occurrences were present on prod when this
-- migration was written.
do $$
declare v_bad int;
begin
  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'v'
     and c.relname in ('customer_revenue','customer_profitability','order_profitability',
                       'revenue_recognized','tax_liability_by_rate','customers_missing_resale_cert',
                       'monthly_consumable_usage_by_item','weekly_orders_live')
     and pg_get_viewdef(c.oid, true) like '%order_status <> ''Canceled''%';
  if v_bad > 0 then
    raise exception 'null-unsafe order_status predicate still present in % of the 8 views', v_bad;
  end if;

  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'v'
     and c.relname in ('customer_revenue','customer_profitability','order_profitability',
                       'revenue_recognized','tax_liability_by_rate','customers_missing_resale_cert',
                       'monthly_consumable_usage_by_item','weekly_orders_live')
     and coalesce(array_position(c.reloptions, 'security_invoker=true'), 0) = 0;
  if v_bad > 0 then
    raise exception '% of the 8 views lost security_invoker', v_bad;
  end if;
end $$;

commit;
