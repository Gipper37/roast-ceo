-- a month on the revenue chart is the calendar month
--
-- WHAT WAS WRONG
--  Reports > Revenue (Monthly and Yearly) and Cost Center > COGs Reports > Monthly read
--  order_graphs_weekly_avg_by_month and order_graphs_year. Both added up WHOLE WEEKS and
--  filed each week under the month, or year, its first day falls in. So a month held up to
--  six days of the next one and lost up to six of its own. Prod, read-only, 2026-12-25, Maui
--  Coffee Roasters: January 2026 read $221,863.38 and 317 orders; the orders dated in January
--  are $165,718.37 and 257. December 2025 read $193,379.96 against $235,836.79. The year moves
--  less, for the same reason: 2025 read $1,367,079.03 against $1,364,552.66.
--  The week rows come from a materialized view refreshed once a day, so a corrected order
--  also took up to a day to show, and it still counts an order whose invoice was voided
--  (20261223000002 left it out on purpose).
--
-- WHAT THIS DOES
--  order_graphs_weekly_avg_by_month: revenue, cost, profit, percentages and orders are now
--  summed straight from the orders dated in that calendar month. Not counted: a Canceled
--  order or one whose invoice is void, the same two NULL-safe tests the money views use. One
--  row per month from a location's first order to this month, with no gaps, because the
--  12-month average counts rows. The average weekly roasted weight, its 12-month average and
--  weeks_in_month are still made of weeks (they are averages of weeks) and do not change.
--  Two columns are added at the end: products_sold (units on lines above zero, as
--  weekly_orders_live counts them) and total_roasted_weight.
--  order_graphs_year: the sum of those months, so twelve months add up to their year.
--  Names, column order, types, grants and security_invoker stay as they are. The app on prod
--  today keeps working on the new bodies.
--
-- NOT HERE, ON PURPOSE
--  * order_graphs_week and its materialized view: a week is a week. The voided-invoice test
--    there is a build-beside-and-swap (see 20261207000002) and is not this file.
--  * order_graphs_weekly_avg_by_year: nothing in the app reads it.
--
-- HOW IT IS PROVED
--  Read as the caller, live: on prod the same sums for the largest location take about 50 ms.
--  The preconditions pin both live bodies by md5 (prod and staging agreed, 2026-12-25). The
--  verify block compares every month with the orders' own order_total, a figure this view does
--  not read, and every year with its months.
--  Run 2026-12-25 on a throwaway local database holding the two old views (same md5) and a
--  few orders: the file applied, the verify block passed, and a second run was refused by the
--  precondition. The new month query, run read-only on prod: every month of every location
--  matches its orders, and no month's average weekly roasted weight changed. Maui's first row
--  moves from May to June 2025: its first order is June 1, in the week that began May 31.
--
-- ROLLBACK (no down file; never edit this once applied): the two old bodies are in
--  20261207000002. The added columns mean order_graphs_year and then
--  order_graphs_weekly_avg_by_month must be dropped and created again, with their grants.

begin;

set local lock_timeout = '5s';

-- Preconditions: both views are the bodies this was written against.
do $pre$
declare
  r record;
  v_md5 text;
begin
  for r in select * from (values
      ('order_graphs_weekly_avg_by_month', '47b18be9f5f351577a1beb04011f2d57'),
      ('order_graphs_year',                'ec3de339533bb26dec1b2dbaebf8ed41')) as t(name, md5)
  loop
    v_md5 := md5(pg_get_viewdef(('public.' || r.name)::regclass));
    if v_md5 <> r.md5 then
      raise exception '%: the live body is not the one this was written against (md5 %)', r.name, v_md5;
    end if;
  end loop;
end
$pre$;

create or replace view public.order_graphs_weekly_avg_by_month with (security_invoker = true) as
 WITH sales AS (
         SELECT o.facility_id,
            date_trunc('month', o.order_date::timestamp)::date AS month_start,
            COALESCE(sum(od.total_price), 0::numeric) AS revenue,
            COALESCE(sum(od.unit_cost_at_sale), 0::numeric) AS cogs,
            count(DISTINCT o.order_id)::numeric AS order_count,
            COALESCE(sum(od.quantity) FILTER (WHERE od.quantity > 0::numeric), 0::numeric) AS products_sold,
            COALESCE(sum(od.roasted_weight), 0::double precision)::numeric AS roasted_weight
           FROM public.orders o
             LEFT JOIN public.order_details od ON od.order_id = o.order_id
          WHERE o.order_status IS DISTINCT FROM 'Canceled'::text AND o.invoice_state IS DISTINCT FROM 'void'::text
          GROUP BY o.facility_id, (date_trunc('month', o.order_date::timestamp)::date)
        ), spine AS (
         SELECT f.facility_id,
            f.company_id,
            gs.gs::date AS month_start
           FROM public.facilities f
             CROSS JOIN LATERAL ( SELECT min(o.order_date) AS first_order_date
                   FROM public.orders o
                  WHERE o.facility_id = f.facility_id AND o.order_status IS DISTINCT FROM 'Canceled'::text AND o.invoice_state IS DISTINCT FROM 'void'::text) b
             CROSS JOIN LATERAL generate_series(date_trunc('month', b.first_order_date::timestamp), date_trunc('month', CURRENT_DATE::timestamp), '1 mon'::interval) gs(gs)
        ), roast_weeks AS (
         SELECT w.facility_id,
            date_trunc('month', w.week_start::timestamp)::date AS month_start,
            round(avg(w.total_roasted_weight), 2) AS avg_weekly_roasted_weight,
            count(*) AS weeks_in_month
           FROM public.order_graphs_week w
          WHERE (w.week_start + 7) <= CURRENT_DATE
          GROUP BY w.facility_id, (date_trunc('month', w.week_start::timestamp)::date)
        ), monthly AS (
         SELECT sp.facility_id,
            sp.company_id,
            sp.month_start,
            round(COALESCE(s.revenue, 0::numeric), 2) AS total_revenue,
            round(COALESCE(s.cogs, 0::numeric), 2) AS total_cogs,
            round(COALESCE(s.revenue - s.cogs, 0::numeric), 2) AS total_gross_profit,
            round(s.cogs / NULLIF(s.revenue, 0::numeric) * 100::numeric, 1) AS cogs_pct,
            round((s.revenue - s.cogs) / NULLIF(s.revenue, 0::numeric) * 100::numeric, 1) AS margin_pct,
            COALESCE(s.order_count, 0::numeric) AS total_orders,
            r.avg_weekly_roasted_weight,
            COALESCE(r.weeks_in_month, 0::bigint) AS weeks_in_month,
            COALESCE(s.products_sold, 0::numeric) AS products_sold,
            round(COALESCE(s.roasted_weight, 0::numeric), 2) AS total_roasted_weight
           FROM spine sp
             LEFT JOIN sales s ON s.facility_id = sp.facility_id AND s.month_start = sp.month_start
             LEFT JOIN roast_weeks r ON r.facility_id = sp.facility_id AND r.month_start = sp.month_start
        )
 SELECT (facility_id || '_'::text) || month_start AS month_report_id,
    month_start,
    facility_id,
    company_id,
    total_revenue,
    total_cogs,
    total_gross_profit,
    cogs_pct,
    margin_pct,
    total_orders,
    avg_weekly_roasted_weight,
    weeks_in_month,
    round(avg(total_revenue) OVER w12, 2) AS revenue_12mo_avg,
    round(avg(total_cogs) OVER w12, 2) AS cogs_12mo_avg,
    round(avg(total_gross_profit) OVER w12, 2) AS gross_profit_12mo_avg,
    round(avg(cogs_pct) OVER w12, 1) AS cogs_pct_12mo_avg,
    round(avg(margin_pct) OVER w12, 1) AS margin_pct_12mo_avg,
    round(avg(avg_weekly_roasted_weight) OVER w12, 2) AS roasted_weight_12mo_avg,
    products_sold,
    total_roasted_weight
   FROM monthly
  WINDOW w12 AS (PARTITION BY facility_id ORDER BY month_start ROWS BETWEEN 11 PRECEDING AND CURRENT ROW)
  ORDER BY month_start DESC, facility_id;

create or replace view public.order_graphs_year with (security_invoker = true) as
 WITH yearly AS (
         SELECT m.facility_id,
            m.company_id,
            EXTRACT(year FROM m.month_start)::integer AS year_start,
            round(sum(m.total_revenue), 2) AS total_revenue,
            round(sum(m.total_cogs), 2) AS total_cogs,
            round(sum(m.total_gross_profit), 2) AS total_gross_profit,
            round(sum(m.total_cogs) / NULLIF(sum(m.total_revenue), 0::numeric) * 100::numeric, 1) AS cogs_pct,
            round(sum(m.total_gross_profit) / NULLIF(sum(m.total_revenue), 0::numeric) * 100::numeric, 1) AS margin_pct,
            sum(m.total_orders) AS total_orders,
            round(sum(m.total_roasted_weight), 2) AS total_roasted_weight
           FROM public.order_graphs_weekly_avg_by_month m
          GROUP BY m.facility_id, m.company_id, (EXTRACT(year FROM m.month_start))
        )
 SELECT (facility_id || '_'::text) || year_start AS year_report_id,
    year_start,
    facility_id,
    company_id,
    total_revenue,
    total_cogs,
    total_gross_profit,
    cogs_pct,
    margin_pct,
    total_orders,
    total_roasted_weight,
    round(avg(total_revenue) OVER w3, 2) AS revenue_3yr_avg,
    round(avg(margin_pct) OVER w3, 1) AS margin_pct_3yr_avg
   FROM yearly
  WINDOW w3 AS (PARTITION BY facility_id ORDER BY year_start ROWS BETWEEN 2 PRECEDING AND CURRENT ROW)
  ORDER BY year_start DESC, facility_id;

-- Postcondition.
do $post$
declare
  r record;
  v_n int;
  v_opts text[];
begin
  -- Every month equals its orders' own totals and order count.
  with want as (
    select o.facility_id, date_trunc('month', o.order_date::timestamp)::date as month_start,
           round(sum(coalesce(o.order_total, 0)), 2) as revenue, count(*) as orders
      from public.orders o
      join public.facilities f on f.facility_id = o.facility_id
     where o.order_status is distinct from 'Canceled' and o.invoice_state is distinct from 'void'
       and o.order_date < date_trunc('month', current_date::timestamp) + interval '1 month'
     group by 1, 2)
  select count(*) into v_n
    from want w
    left join public.order_graphs_weekly_avg_by_month m
      on m.facility_id = w.facility_id and m.month_start = w.month_start
   where m.month_start is null
      or abs(m.total_revenue - w.revenue) > 0.01
      or m.total_orders <> w.orders;
  if v_n <> 0 then
    raise exception '% month(s) do not match the orders dated in them', v_n;
  end if;

  -- One row per month, none missing between a location's first month and this one.
  select count(*) into v_n
    from (select facility_id, count(*) as n, count(distinct month_start) as d,
                 (extract(year from age(max(month_start), min(month_start))) * 12
                  + extract(month from age(max(month_start), min(month_start))) + 1)::int as span
            from public.order_graphs_weekly_avg_by_month group by facility_id) t
   where t.n <> t.d or t.n <> t.span;
  if v_n <> 0 then
    raise exception '% location(s) have a missing or repeated month', v_n;
  end if;

  -- Every year is the sum of its months.
  select count(*) into v_n
    from public.order_graphs_year y
    join (select facility_id, extract(year from month_start)::int as yr,
                 sum(total_revenue) as revenue, sum(total_orders) as orders
            from public.order_graphs_weekly_avg_by_month group by 1, 2) m
      on m.facility_id = y.facility_id and m.yr = y.year_start
   where y.total_revenue <> m.revenue or y.total_orders <> m.orders;
  if v_n <> 0 then
    raise exception '% year(s) are not the sum of their months', v_n;
  end if;

  -- Still answered as the caller, still read-only for a signed-in person.
  for r in select * from (values ('order_graphs_weekly_avg_by_month'), ('order_graphs_year')) as t(name)
  loop
    select c.reloptions into v_opts from pg_class c where c.oid = ('public.' || r.name)::regclass;
    if not ('security_invoker=true' = any (coalesce(v_opts, '{}'))) then
      raise exception '%: security_invoker is not true', r.name;
    end if;
    if not has_table_privilege('authenticated', 'public.' || r.name, 'select')
       or has_table_privilege('authenticated', 'public.' || r.name, 'insert, update, delete')
       or has_table_privilege('anon', 'public.' || r.name, 'select') then
      raise exception '%: the grants changed', r.name;
    end if;
  end loop;
end
$post$;

notify pgrst, 'reload schema';

commit;
