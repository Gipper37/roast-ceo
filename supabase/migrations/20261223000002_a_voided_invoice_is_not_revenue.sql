-- A VOIDED INVOICE IS NOT REVENUE.
--
-- WHAT WAS WRONG
-- Every money view drops an order only when its status is Canceled. An order whose
-- invoice was voided but whose status is anything else still counted as revenue,
-- COGS, profit, recognized revenue and tax owed. Prod, read-only, 2026-12-23: 9 orders
-- carry invoice_state 'void'; 7 are Canceled and 2 are not, both at Maui Coffee
-- Roasters:
--   order 4471, Delivered, invoice 104795 void, $407.50, order date 2026-11-03
--   order 4492, Delivered, invoice 104819 void, $850.00, order date 2026-11-05
-- Their replacements (4914, $382.50, and 4507, $850.00) are live, so $1,257.50 was
-- counted twice. 4471 got here by being reopened after its cancel (the cancel trigger
-- keeps the void on a reopen, by design); 4492 was packed and delivered after its
-- invoice was voided.
--
-- WHAT THIS DOES
-- The five views that report money also drop an order whose invoice_state is 'void':
--   order_profitability     (Dashboard margin, Cost Center COGS reports)
--   customer_revenue        (Customers table Revenue, customer detail, chains)
--   customer_profitability  (customer COGS and margin)
--   revenue_recognized      (recognized revenue, and its unrecognized_outstanding)
--   tax_liability_by_rate   (tax filing report)
-- 'written_off' still counts: a write-off is an expense against revenue that was
-- billed, not a cancelled bill. A NULL invoice_state still counts: 16,158 orders on
-- prod have none, most of every tenant that does not invoice from STRATA. The test is
-- IS DISTINCT FROM, which is NULL-safe, for the same reason 20261208000001 made the
-- status test NULL-safe.
--
-- NOT HERE, ON PURPOSE
--  * The weekly-graph matview (mv_order_graphs_week and its five views: Reports
--    charts, Cost Center monthly averages). It is a build-beside-and-swap rebuild
--    (see 20261207000002) and gets its own migration. Until then it still holds the
--    two orders; setting them back to Canceled removes them from it too.
--  * The physical views (packing, roast demand, consumable usage). A voided order
--    whose coffee really went out is still coffee that went out. Stopping a voided
--    order being reopened, packed or delivered is the fix on that side.
--
-- Bodies are prod's own pg_get_viewdef (read 2026-12-23), with the new condition put
-- beside each status test by an exact-count replacement. security_invoker is stated
-- again on all five because pg_get_viewdef drops it; all five read true on prod.
-- tax_liability_by_rate has no auth_is_team_member() wrapper on prod and is left
-- without one: this file changes one predicate and nothing else.
--
-- ROLLBACK (no down file; never edit this once applied): re-create the five views
-- from this file with " AND o.invoice_state IS DISTINCT FROM 'void'::text" (and the
-- o2 one) removed.

begin;

set local lock_timeout = '5s';

-- Preconditions: each view has the status test this sits beside, the expected number
-- of times, and does not test invoice_state yet.
do $pre$
declare
  r record;
  v_def text;
  v_n int;
begin
  for r in select * from (values
      ('order_profitability', 1), ('customer_revenue', 1), ('customer_profitability', 1),
      ('revenue_recognized', 2), ('tax_liability_by_rate', 1)) as t(name, n)
  loop
    v_def := pg_get_viewdef(('public.' || r.name)::regclass, true);
    v_n := (length(v_def) - length(replace(v_def, 'order_status IS DISTINCT FROM ''Canceled''::text', '')))
           / length('order_status IS DISTINCT FROM ''Canceled''::text');
    if v_n <> r.n then
      raise exception '%: expected % status test(s), found %', r.name, r.n, v_n;
    end if;
    if v_def like '%invoice_state%' then
      raise exception '%: already tests invoice_state', r.name;
    end if;
  end loop;
end
$pre$;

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
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND o.invoice_state IS DISTINCT FROM 'void'::text
          GROUP BY o.order_id, o.facility_id, o.company_id, o.order_date, o.order_status, o.customer_id) v
  WHERE auth_is_team_member();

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
             JOIN orders o ON o.customer_id = c.customer_id AND o.order_status IS DISTINCT FROM 'Canceled'::text AND o.invoice_state IS DISTINCT FROM 'void'::text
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
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND o.invoice_state IS DISTINCT FROM 'void'::text
          GROUP BY c.customer_id, c.name_company, c.company_id, cch.chain_id, cch.chain_name) v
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
                  WHERE o2.company_id = o.company_id AND o2.order_status IS DISTINCT FROM 'Canceled'::text AND o2.invoice_state IS DISTINCT FROM 'void'::text AND o2.paid_at IS NULL AND COALESCE(b.accounting_basis, 'accrual'::text) = 'cash'::text) AS unrecognized_outstanding
           FROM orders o
             LEFT JOIN billing_settings b ON b.company_id = o.company_id
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND o.invoice_state IS DISTINCT FROM 'void'::text AND (COALESCE(b.accounting_basis, 'accrual'::text) <> 'cash'::text OR o.paid_at IS NOT NULL)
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
  WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND o.invoice_state IS DISTINCT FROM 'void'::text AND (COALESCE(b.accounting_basis, 'accrual'::text) <> 'cash'::text OR o.paid_at IS NOT NULL)
  GROUP BY o.company_id, (date_trunc('month'::text,
        CASE
            WHEN COALESCE(b.accounting_basis, 'accrual'::text) = 'cash'::text THEN o.paid_at::date
            ELSE o.order_date
        END::timestamp with time zone)::date), (COALESCE(b.accounting_basis, 'accrual'::text)), t.tax_rate_id, t.code, t.label, t.statutory_rate;

-- Postcondition: every status test now has the void test beside it, the views still
-- answer as the caller, and no status test was left without it.
do $post$
declare
  r record;
  v_def text;
  v_n int;
  v_opts text[];
begin
  for r in select * from (values
      ('order_profitability', 1), ('customer_revenue', 1), ('customer_profitability', 1),
      ('revenue_recognized', 2), ('tax_liability_by_rate', 1)) as t(name, n)
  loop
    v_def := pg_get_viewdef(('public.' || r.name)::regclass, true);
    v_n := (length(v_def) - length(replace(v_def, 'invoice_state IS DISTINCT FROM ''void''::text', '')))
           / length('invoice_state IS DISTINCT FROM ''void''::text');
    if v_n <> r.n then
      raise exception '%: expected % void test(s), found %', r.name, r.n, v_n;
    end if;
    v_n := (length(v_def) - length(replace(v_def, '''Canceled''::text AND o.invoice_state IS DISTINCT FROM ''void''::text', '')))
           / length('''Canceled''::text AND o.invoice_state IS DISTINCT FROM ''void''::text')
         + (length(v_def) - length(replace(v_def, '''Canceled''::text AND o2.invoice_state IS DISTINCT FROM ''void''::text', '')))
           / length('''Canceled''::text AND o2.invoice_state IS DISTINCT FROM ''void''::text');
    if v_n <> r.n then
      raise exception '%: a status test lost its void test', r.name;
    end if;
    select c.reloptions into v_opts from pg_class c where c.oid = ('public.' || r.name)::regclass;
    if not ('security_invoker=true' = any (coalesce(v_opts, '{}'))) then
      raise exception '%: security_invoker is not true', r.name;
    end if;
  end loop;
end
$post$;

notify pgrst, 'reload schema';

commit;
