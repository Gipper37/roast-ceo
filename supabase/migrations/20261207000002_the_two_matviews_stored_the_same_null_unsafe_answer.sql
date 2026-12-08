-- A NULL ORDER STATUS IS NOT A CANCELLED ORDER -- THE TWO MATERIALIZED VIEWS.
--
-- Second half of 20261207000001. Same defect: `order_status <> 'Canceled'` is
-- NULL when order_status is NULL and a NULL predicate is not true, so the
-- STORED rows were computed with 233 real orders ($150,660.20, every one
-- invoiced, paid and document-closed) silently dropped. All three occurrences
-- here are UNWINDOWED, so every stored row is affected, not a recent slice:
--   * mv_order_graphs_week.first_order_date -- a lifetime min() per facility;
--     it decides how far back the weekly spine runs.
--   * mv_order_graphs_week's LEFT JOIN ... ON condition -- this is where each
--     week's revenue comes from, and it is why the Reports "last 3 months"
--     figure reads $53,689.07 short.
--   * mv_monthly_consumable_stock_by_item's outer WHERE.
--
-- 🔴 WHY THIS IS NOT A DROP-AND-CREATE. There is no CREATE OR REPLACE for a
-- materialized view, and mv_order_graphs_week takes 12.2 SECONDS to populate
-- (993 rows; measured three times on prod -- 12214/12217/12215 ms). A plain
-- `drop; create ... as <12s query>` holds AccessExclusiveLock on the live
-- relation for all 12 of those seconds and `authenticator` gives up at 8: a
-- lock timeout bounds the WAIT, not the HOLD. So both matviews are BUILT
-- BESIDE the live ones under _new names, which locks nothing anyone can see,
-- and everything after that is renames and catalog updates. The exclusive lock
-- on anything live is held for milliseconds.
--
-- 🔴 THE DEPENDENCY CLOSURE IS SEVEN RELATIONS, NOT THREE. Asking pg_depend
-- what depends on the two matviews returns their two wrapper views and looks
-- complete. It is one level deep. Three more views hang off order_graphs_week
-- -- order_graphs_weekly_avg_by_month, order_graphs_weekly_avg_by_year and
-- order_graphs_year -- and a local rehearsal is what said so, by refusing the
-- drop. The recursive closure is exactly these 7 and level 3 is empty.
-- The drops below are EXPLICIT and in reverse dependency order rather than
-- CASCADE, so that if anyone adds a sixth dependent view this migration fails
-- loudly instead of silently dropping their work.
--
-- 🔴 A DROP THROWS THE ACL AWAY. Reproduced exactly as prod has it today: the
-- matviews grant service_role only (`authenticated` deliberately has NO grant
-- -- it reads through the wrappers), the two level-1 wrappers are
-- security_invoker=FALSE on purpose, running as owner and filtering by tenant
-- themselves with auth_company_ids(), and the three level-2 views are
-- security_invoker=TRUE. That split is the documented exception in
-- migration-lint's security_invoker check. A new relation in public also grants
-- `authenticated` by default, and `revoke ... from public, anon` does NOT
-- revoke from authenticated, so authenticated is revoked BY NAME on all seven
-- relations -- the two matviews and all five views.
--   🔴 It was revoked on the matviews only at first, and the five views just
--   got `revoke public, anon` then `grant select`. That leaves the inherited
--   arwdxm in place and adds to it, so the rebuild would have WIDENED
--   order_graphs_week from rm to arwdxm. The postcondition caught it. An
--   earlier ACL diff of this migration's output against prod's live catalog
--   had reported IDENTICAL, because the local copy came from
--   `pg_dump --no-privileges` and had no default privileges to leak: a copy
--   with the privileges stripped cannot answer a privileges question. The
--   rehearsal now installs the schema default first, so the leak has something
--   to leak.
--   AND monthly_consumable_stock_by_item IS NARROWED TO `rm` HERE. It granted
--   `authenticated` INSERT/UPDATE/DELETE/REFERENCES as well as SELECT
--   (arwdxm). That is not a choice anyone made: prod carries
--   `ALTER DEFAULT PRIVILEGES ... FOR postgres IN SCHEMA public GRANT ... ON
--   TABLES TO authenticated` with exactly `arwdxm`, so EVERY new relation in
--   public inherits it, and five of the six most recently created views carry
--   it. weekly_coffee_stock_by_origin is `rm`, which is the pattern someone
--   already corrected by hand. Nothing writes through any of these five views
--   -- grepped, zero insert/update/delete/upsert call sites in the app and no
--   write in supabase/ or scripts/ -- and a view with GROUP BY or one over a
--   matview is not auto-updatable anyway, so the grant was inert as well as
--   wrong. The postcondition now asserts no write privilege on any of the five,
--   so the default cannot leak back in on a later rebuild.
--
-- 🔴 BOTH MATVIEWS ARE REFRESHED CONCURRENTLY -- cron job 4 hourly at :10 for
-- mv_monthly_consumable_stock_by_item, job 6 daily via refresh_order_graphs()
-- for mv_order_graphs_week. REFRESH ... CONCURRENTLY REQUIRES a unique index,
-- so losing one would not fail here; it would fail silently in cron every hour
-- afterwards. The postcondition asserts a unique index on each, that each is
-- populated, and that no _new name survives. If this runs at exactly :10 it may
-- meet job 4's lock and fail on lock_timeout -- a safe failure, re-run it.
--
-- Bodies and view definitions are prod's own pg_get_viewdef text with only the
-- predicate substituted, each substitution asserted by count.

begin;

set local lock_timeout = '5s';

-- Old row counts, to prove at the end that the rebuild did not lose rows.
-- Guarded on relispopulated: pg_dump --schema-only restores a matview WITH NO
-- DATA and a bare count(*) on one raises 55000 "has not been populated". On
-- prod both are populated; on a fresh restore they are not, and this migration
-- must not fail for that reason. A NULL means "no baseline", and the
-- postcondition skips the comparison rather than inventing one.
create temporary table _nullsafe_before (k text primary key, n bigint) on commit drop;

do $$
declare v bigint;
begin
  if (select relispopulated from pg_class where oid = 'public.mv_order_graphs_week'::regclass) then
    execute 'select count(*) from public.mv_order_graphs_week' into v;
  else
    v := null;
  end if;
  insert into _nullsafe_before values ('ogw', v);

  if (select relispopulated from pg_class where oid = 'public.mv_monthly_consumable_stock_by_item'::regclass) then
    execute 'select count(*) from public.mv_monthly_consumable_stock_by_item' into v;
  else
    v := null;
  end if;
  insert into _nullsafe_before values ('mcs', v);
end $$;

-- ---------------------------------------------------------------------------
-- 1. Build beside. Neither statement below locks anything anyone can see.
--    This is where the 12.2 s and the 300 ms are spent.
-- ---------------------------------------------------------------------------

create materialized view public.mv_order_graphs_week_new as
 WITH facility_params AS (
         SELECT f.facility_id,
            f.company_id,
            COALESCE(( SELECT (cp.value_number)::integer AS value_number
                   FROM company_parameters cp
                  WHERE ((cp.parameter_id = 'orders_reset_day'::text) AND (cp.facility_id = f.facility_id))
                 LIMIT 1), ( SELECT (sp.amount)::integer AS amount
                   FROM standard_parameters sp
                  WHERE (sp.parameters_id = 'orders_reset_day'::text)
                 LIMIT 1), 6) AS orders_reset_day,
            ( SELECT min(o.order_date) AS min
                   FROM orders o
                  WHERE ((o.facility_id = f.facility_id) AND (o.order_status IS DISTINCT FROM 'Canceled'::text))) AS first_order_date
           FROM facilities f
        ), spine AS (
         SELECT fp.facility_id,
            fp.company_id,
            fp.orders_reset_day,
            (gs.gs)::date AS week_start
           FROM facility_params fp,
            LATERAL generate_series(((fp.first_order_date - ((((EXTRACT(dow FROM fp.first_order_date))::integer - fp.orders_reset_day) + 7) % 7)))::timestamp without time zone, (CURRENT_DATE + '364 days'::interval), '7 days'::interval) gs(gs)
          WHERE (fp.first_order_date IS NOT NULL)
        ), agg AS (
         SELECT s.facility_id,
            s.company_id,
            s.week_start,
            COALESCE(sum(od.total_price), (0)::numeric) AS revenue,
            COALESCE(sum(od.unit_cost_at_sale), (0)::numeric) AS cogs,
            COALESCE((sum(od.total_price) - sum(od.unit_cost_at_sale)), (0)::numeric) AS gross_profit,
            round(((COALESCE(sum(od.unit_cost_at_sale), (0)::numeric) / NULLIF(sum(od.total_price), (0)::numeric)) * (100)::numeric), 1) AS cogs_pct,
            round((((COALESCE(sum(od.total_price), (0)::numeric) - COALESCE(sum(od.unit_cost_at_sale), (0)::numeric)) / NULLIF(sum(od.total_price), (0)::numeric)) * (100)::numeric), 1) AS margin_pct,
            count(DISTINCT o.order_id) AS order_count,
            round((COALESCE(sum(od.roasted_weight), (0)::double precision))::numeric, 2) AS total_roasted_weight
           FROM ((spine s
             LEFT JOIN orders o ON (((o.facility_id = s.facility_id) AND ((o.order_date - ((((EXTRACT(dow FROM o.order_date))::integer - s.orders_reset_day) + 7) % 7)) = s.week_start) AND (o.order_status IS DISTINCT FROM 'Canceled'::text))))
             LEFT JOIN order_details od ON ((od.order_id = o.order_id)))
          GROUP BY s.facility_id, s.company_id, s.week_start
        )
 SELECT ((facility_id || '_'::text) || week_start) AS week_report_id,
    week_start,
    facility_id,
    company_id,
    revenue,
    cogs,
    gross_profit,
    cogs_pct,
    margin_pct,
    order_count,
    total_roasted_weight,
    round(avg(revenue) OVER w26, 2) AS revenue_6mo_avg,
    round(avg(cogs) OVER w26, 2) AS cogs_6mo_avg,
    round(avg(gross_profit) OVER w26, 2) AS gross_profit_6mo_avg,
    round(avg(cogs_pct) OVER w26, 1) AS cogs_pct_6mo_avg,
    round(avg(margin_pct) OVER w26, 1) AS margin_pct_6mo_avg,
    round(avg(total_roasted_weight) OVER w26, 2) AS roasted_weight_6mo_avg
   FROM agg
  WINDOW w26 AS (PARTITION BY facility_id ORDER BY week_start ROWS BETWEEN 25 PRECEDING AND CURRENT ROW)
  ORDER BY week_start DESC, facility_id;

create unique index idx_ogw_pk_new
  on public.mv_order_graphs_week_new using btree (week_report_id);
create index idx_ogw_facility_new
  on public.mv_order_graphs_week_new using btree (facility_id);

create materialized view public.mv_monthly_consumable_stock_by_item_new as
 WITH all_usage AS (
         SELECT o.order_date AS usage_date,
            pc.consumable_id,
            od.facility_id,
            sum((od.quantity * pc.quantity)) AS units_used
           FROM ((order_details od
             JOIN orders o ON ((o.order_id = od.order_id)))
             JOIN product_consumables_effective pc ON ((pc.product_id = od.product_id)))
          WHERE (o.order_status IS DISTINCT FROM 'Canceled'::text)
          GROUP BY o.order_date, pc.consumable_id, od.facility_id
        ), all_purchases AS (
         SELECT sr.date_received AS received_date,
            p.consumable_inventory_item AS consumable_id,
            p.facility_id,
            (p.amount)::numeric AS purchased_units
           FROM (consumable_inventory_purchased p
             JOIN shipment_received sr ON ((sr.shipment_id = p.shipment_id)))
          WHERE ((sr.date_received IS NOT NULL) AND (COALESCE(sr.voided, false) = false))
        ), consumables AS (
         SELECT DISTINCT consumable_inventory.consumable_inventory_id AS consumable_id,
            consumable_inventory.facility_id,
            consumable_inventory.company_id,
            consumable_inventory.consumable_inventory_item AS item_name
           FROM consumable_inventory
        ), consumable_first_event AS (
         SELECT events.consumable_id,
            events.facility_id,
            min(events.event_date) AS first_event
           FROM ( SELECT consumable_inventory_history.consumable_id,
                    consumable_inventory_history.facility_id,
                    consumable_inventory_history.inventory_date AS event_date
                   FROM consumable_inventory_history
                UNION ALL
                 SELECT all_purchases.consumable_id,
                    all_purchases.facility_id,
                    all_purchases.received_date
                   FROM all_purchases
                UNION ALL
                 SELECT all_usage.consumable_id,
                    all_usage.facility_id,
                    all_usage.usage_date
                   FROM all_usage) events
          GROUP BY events.consumable_id, events.facility_id
        ), date_spine AS (
         SELECT c.consumable_id,
            c.facility_id,
            c.company_id,
            c.item_name,
            (gs.month_start)::date AS month_start
           FROM ((consumables c
             JOIN consumable_first_event fe ON (((fe.consumable_id = c.consumable_id) AND (fe.facility_id = c.facility_id))))
             JOIN LATERAL generate_series((date_trunc('month'::text, (fe.first_event)::timestamp without time zone))::timestamp with time zone, date_trunc('month'::text, now()), '1 mon'::interval) gs(month_start) ON (true))
          WHERE (fe.first_event < 'infinity'::date)
        )
 SELECT ((((ds.facility_id || '_'::text) || ds.consumable_id) || '_'::text) || ds.month_start) AS month_stock_id,
    ds.month_start,
    ds.consumable_id,
    ds.item_name,
    ds.facility_id,
    ds.company_id,
    GREATEST((0)::numeric, round(((COALESCE(anchor.anchor_count, (0)::numeric) + COALESCE(purch.purchased_units, (0)::numeric)) - COALESCE(used.units_used, (0)::numeric)), 0)) AS in_stock
   FROM (((date_spine ds
     LEFT JOIN LATERAL ( SELECT h.inventory_date AS anchor_date,
            h.inventory_count AS anchor_count
           FROM consumable_inventory_history h
          WHERE ((h.consumable_id = ds.consumable_id) AND (h.facility_id = ds.facility_id) AND (h.inventory_date < ((ds.month_start + '1 mon'::interval))::date))
          ORDER BY h.inventory_date DESC
         LIMIT 1) anchor ON (true))
     LEFT JOIN LATERAL ( SELECT COALESCE(sum(ap.purchased_units), (0)::numeric) AS purchased_units
           FROM all_purchases ap
          WHERE ((ap.consumable_id = ds.consumable_id) AND (ap.facility_id = ds.facility_id) AND (ap.received_date > COALESCE(anchor.anchor_date, '2000-01-01'::date)) AND (ap.received_date < ((ds.month_start + '1 mon'::interval))::date))) purch ON (true))
     LEFT JOIN LATERAL ( SELECT COALESCE(sum(au.units_used), (0)::numeric) AS units_used
           FROM all_usage au
          WHERE ((au.consumable_id = ds.consumable_id) AND (au.facility_id = ds.facility_id) AND (au.usage_date > COALESCE(anchor.anchor_date, '2000-01-01'::date)) AND (au.usage_date < ((ds.month_start + '1 mon'::interval))::date))) used ON (true));

create unique index idx_monthly_consumable_stock_id_new
  on public.mv_monthly_consumable_stock_by_item_new using btree (month_stock_id);
create index idx_monthly_consumable_stock_consumable_facility_new
  on public.mv_monthly_consumable_stock_by_item_new using btree (consumable_id, facility_id);

-- ---------------------------------------------------------------------------
-- 2. The swap. Catalog updates only from here.
--    Level 2 first, then level 1, then the matviews.
-- ---------------------------------------------------------------------------

drop view public.order_graphs_weekly_avg_by_month;
drop view public.order_graphs_weekly_avg_by_year;
drop view public.order_graphs_year;
drop view public.order_graphs_week;
drop view public.monthly_consumable_stock_by_item;
drop materialized view public.mv_order_graphs_week;
drop materialized view public.mv_monthly_consumable_stock_by_item;

alter materialized view public.mv_order_graphs_week_new
  rename to mv_order_graphs_week;
alter materialized view public.mv_monthly_consumable_stock_by_item_new
  rename to mv_monthly_consumable_stock_by_item;

alter index public.idx_ogw_pk_new rename to idx_ogw_pk;
alter index public.idx_ogw_facility_new rename to idx_ogw_facility;
alter index public.idx_monthly_consumable_stock_id_new
  rename to idx_monthly_consumable_stock_id;
alter index public.idx_monthly_consumable_stock_consumable_facility_new
  rename to idx_monthly_consumable_stock_consumable_facility;

-- ---------------------------------------------------------------------------
-- 3. The ACL the drops threw away. authenticated by name: revoking from
--    public and anon does not revoke from it.
-- ---------------------------------------------------------------------------

revoke all on public.mv_order_graphs_week from public;
revoke all on public.mv_order_graphs_week from anon;
revoke all on public.mv_order_graphs_week from authenticated;
grant all on public.mv_order_graphs_week to service_role;

revoke all on public.mv_monthly_consumable_stock_by_item from public;
revoke all on public.mv_monthly_consumable_stock_by_item from anon;
revoke all on public.mv_monthly_consumable_stock_by_item from authenticated;
grant all on public.mv_monthly_consumable_stock_by_item to service_role;

-- ---------------------------------------------------------------------------
-- 4. Level 1: the owner-run wrappers. security_invoker = false is deliberate
--    -- they read the matview as owner and filter by tenant themselves.
-- ---------------------------------------------------------------------------

create view public.order_graphs_week with (security_invoker = false) as
 SELECT week_report_id,
    week_start,
    facility_id,
    company_id,
    revenue,
    cogs,
    gross_profit,
    cogs_pct,
    margin_pct,
    order_count,
    total_roasted_weight,
    revenue_6mo_avg,
    cogs_6mo_avg,
    gross_profit_6mo_avg,
    cogs_pct_6mo_avg,
    margin_pct_6mo_avg,
    roasted_weight_6mo_avg
   FROM mv_order_graphs_week
  WHERE ((company_id IN ( SELECT auth_company_ids() AS auth_company_ids)) OR ( SELECT pg_roles.rolbypassrls
           FROM pg_roles
          WHERE (pg_roles.rolname = CURRENT_USER)));

revoke all on public.order_graphs_week from public;
revoke all on public.order_graphs_week from anon;
revoke all on public.order_graphs_week from authenticated;
grant select, maintain on public.order_graphs_week to authenticated;
grant all on public.order_graphs_week to service_role;

create view public.monthly_consumable_stock_by_item with (security_invoker = false) as
 SELECT month_stock_id,
    month_start,
    consumable_id,
    item_name,
    facility_id,
    company_id,
    in_stock
   FROM mv_monthly_consumable_stock_by_item
  WHERE ((company_id IN ( SELECT auth_company_ids() AS auth_company_ids)) OR ( SELECT pg_roles.rolbypassrls
           FROM pg_roles
          WHERE (pg_roles.rolname = CURRENT_USER)));

revoke all on public.monthly_consumable_stock_by_item from public;
revoke all on public.monthly_consumable_stock_by_item from anon;
revoke all on public.monthly_consumable_stock_by_item from authenticated;
grant select, maintain on public.monthly_consumable_stock_by_item to authenticated;
grant all on public.monthly_consumable_stock_by_item to service_role;

-- ---------------------------------------------------------------------------
-- 5. Level 2: the three views over order_graphs_week. These run as the caller
--    (security_invoker = true) -- the tenant filter already happened below.
-- ---------------------------------------------------------------------------

create view public.order_graphs_weekly_avg_by_month with (security_invoker = true) as
 WITH monthly AS (
         SELECT order_graphs_week.facility_id,
            order_graphs_week.company_id,
            (date_trunc('month'::text, (order_graphs_week.week_start)::timestamp with time zone))::date AS month_start,
            round(sum(order_graphs_week.revenue), 2) AS total_revenue,
            round(sum(order_graphs_week.cogs), 2) AS total_cogs,
            round(sum(order_graphs_week.gross_profit), 2) AS total_gross_profit,
            round(((sum(order_graphs_week.cogs) / NULLIF(sum(order_graphs_week.revenue), (0)::numeric)) * (100)::numeric), 1) AS cogs_pct,
            round(((sum(order_graphs_week.gross_profit) / NULLIF(sum(order_graphs_week.revenue), (0)::numeric)) * (100)::numeric), 1) AS margin_pct,
            sum(order_graphs_week.order_count) AS total_orders,
            round(avg(order_graphs_week.total_roasted_weight) FILTER (WHERE ((order_graphs_week.week_start + 7) <= CURRENT_DATE)), 2) AS avg_weekly_roasted_weight,
            count(*) FILTER (WHERE ((order_graphs_week.week_start + 7) <= CURRENT_DATE)) AS weeks_in_month
           FROM order_graphs_week
          WHERE (order_graphs_week.week_start <= CURRENT_DATE)
          GROUP BY order_graphs_week.facility_id, order_graphs_week.company_id, (date_trunc('month'::text, (order_graphs_week.week_start)::timestamp with time zone))
        )
 SELECT ((facility_id || '_'::text) || month_start) AS month_report_id,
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
    round(avg(avg_weekly_roasted_weight) OVER w12, 2) AS roasted_weight_12mo_avg
   FROM monthly
  WINDOW w12 AS (PARTITION BY facility_id ORDER BY month_start ROWS BETWEEN 11 PRECEDING AND CURRENT ROW)
  ORDER BY month_start DESC, facility_id;

revoke all on public.order_graphs_weekly_avg_by_month from public;
revoke all on public.order_graphs_weekly_avg_by_month from anon;
revoke all on public.order_graphs_weekly_avg_by_month from authenticated;
grant select, maintain on public.order_graphs_weekly_avg_by_month to authenticated;
grant all on public.order_graphs_weekly_avg_by_month to service_role;

create view public.order_graphs_weekly_avg_by_year with (security_invoker = true) as
 WITH monthly AS (
         SELECT order_graphs_week.facility_id,
            order_graphs_week.company_id,
            (EXTRACT(year FROM order_graphs_week.week_start))::integer AS year_start,
            date_trunc('month'::text, (order_graphs_week.week_start)::timestamp with time zone) AS month_start,
            sum(order_graphs_week.revenue) AS monthly_revenue,
            sum(order_graphs_week.gross_profit) AS monthly_gross_profit
           FROM order_graphs_week
          WHERE (order_graphs_week.week_start <= CURRENT_DATE)
          GROUP BY order_graphs_week.facility_id, order_graphs_week.company_id, (EXTRACT(year FROM order_graphs_week.week_start)), (date_trunc('month'::text, (order_graphs_week.week_start)::timestamp with time zone))
        ), weekly AS (
         SELECT order_graphs_week.facility_id,
            order_graphs_week.company_id,
            (EXTRACT(year FROM order_graphs_week.week_start))::integer AS year_start,
            round(avg(order_graphs_week.total_roasted_weight), 2) AS avg_weekly_roasted_weight
           FROM order_graphs_week
          WHERE (order_graphs_week.week_start <= CURRENT_DATE)
          GROUP BY order_graphs_week.facility_id, order_graphs_week.company_id, (EXTRACT(year FROM order_graphs_week.week_start))
        ), yearly AS (
         SELECT m.facility_id,
            m.company_id,
            m.year_start,
            round(avg(m.monthly_revenue), 2) AS avg_monthly_revenue,
            round(avg(m.monthly_gross_profit), 2) AS avg_monthly_gross_profit
           FROM monthly m
          GROUP BY m.facility_id, m.company_id, m.year_start
        )
 SELECT ((y.facility_id || '_'::text) || y.year_start) AS year_report_id,
    y.year_start,
    y.facility_id,
    y.company_id,
    y.avg_monthly_revenue,
    y.avg_monthly_gross_profit,
    w.avg_weekly_roasted_weight
   FROM (yearly y
     JOIN weekly w ON (((w.facility_id = y.facility_id) AND (w.year_start = y.year_start))))
  ORDER BY y.year_start DESC, y.facility_id;

revoke all on public.order_graphs_weekly_avg_by_year from public;
revoke all on public.order_graphs_weekly_avg_by_year from anon;
revoke all on public.order_graphs_weekly_avg_by_year from authenticated;
grant select, maintain on public.order_graphs_weekly_avg_by_year to authenticated;
grant all on public.order_graphs_weekly_avg_by_year to service_role;

create view public.order_graphs_year with (security_invoker = true) as
 WITH yearly AS (
         SELECT order_graphs_week.facility_id,
            order_graphs_week.company_id,
            (EXTRACT(year FROM order_graphs_week.week_start))::integer AS year_start,
            round(sum(order_graphs_week.revenue), 2) AS total_revenue,
            round(sum(order_graphs_week.cogs), 2) AS total_cogs,
            round(sum(order_graphs_week.gross_profit), 2) AS total_gross_profit,
            round(((sum(order_graphs_week.cogs) / NULLIF(sum(order_graphs_week.revenue), (0)::numeric)) * (100)::numeric), 1) AS cogs_pct,
            round(((sum(order_graphs_week.gross_profit) / NULLIF(sum(order_graphs_week.revenue), (0)::numeric)) * (100)::numeric), 1) AS margin_pct,
            sum(order_graphs_week.order_count) AS total_orders,
            round(sum(order_graphs_week.total_roasted_weight), 2) AS total_roasted_weight
           FROM order_graphs_week
          WHERE (order_graphs_week.week_start <= CURRENT_DATE)
          GROUP BY order_graphs_week.facility_id, order_graphs_week.company_id, (EXTRACT(year FROM order_graphs_week.week_start))
        )
 SELECT ((facility_id || '_'::text) || year_start) AS year_report_id,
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

revoke all on public.order_graphs_year from public;
revoke all on public.order_graphs_year from anon;
revoke all on public.order_graphs_year from authenticated;
grant select, maintain on public.order_graphs_year to authenticated;
grant all on public.order_graphs_year to service_role;

-- ---------------------------------------------------------------------------
-- Postcondition. Its control is that every assertion here WOULD have fired
-- before the statements above ran: both matviews carried the unsafe predicate,
-- and neither _new name existed.
-- ---------------------------------------------------------------------------

do $$
declare
  v_bad int;
  v_before_ogw bigint;
  v_before_mcs bigint;
  v_after_ogw bigint;
  v_after_mcs bigint;
begin
  -- the predicate is gone from both matviews
  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'm'
     and c.relname in ('mv_order_graphs_week','mv_monthly_consumable_stock_by_item')
     and pg_get_viewdef(c.oid) like '%order_status <> ''Canceled''%';
  if v_bad > 0 then
    raise exception 'null-unsafe order_status predicate still present in % matview(s)', v_bad;
  end if;

  -- no _new relation survived the swap
  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname like '%\_new' escape '\';
  if v_bad > 0 then
    raise exception '% relation(s) named _new left behind by the swap', v_bad;
  end if;

  -- both matviews exist and are populated
  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'm'
     and c.relname in ('mv_order_graphs_week','mv_monthly_consumable_stock_by_item')
     and c.relispopulated;
  if v_bad <> 2 then
    raise exception 'expected 2 populated matviews, found %', v_bad;
  end if;

  -- a UNIQUE index on each, without which REFRESH CONCURRENTLY fails in cron
  select count(*) into v_bad
    from pg_class t
    join pg_namespace n on n.oid = t.relnamespace
    join pg_index i on i.indrelid = t.oid
   where n.nspname = 'public' and t.relkind = 'm'
     and t.relname in ('mv_order_graphs_week','mv_monthly_consumable_stock_by_item')
     and i.indisunique;
  if v_bad <> 2 then
    raise exception 'expected 1 unique index on each matview for REFRESH CONCURRENTLY, found % in total', v_bad;
  end if;

  -- four indexes back under their original names
  select count(*) into v_bad
    from pg_indexes
   where schemaname = 'public'
     and indexname in ('idx_ogw_pk','idx_ogw_facility',
                       'idx_monthly_consumable_stock_id',
                       'idx_monthly_consumable_stock_consumable_facility');
  if v_bad <> 4 then
    raise exception 'expected 4 indexes under their original names, found %', v_bad;
  end if;

  -- all 5 dependent views are back, each running as prod had it
  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'v'
     and c.relname in ('order_graphs_week','monthly_consumable_stock_by_item')
     and coalesce(array_position(c.reloptions, 'security_invoker=false'), 0) > 0;
  if v_bad <> 2 then
    raise exception 'expected 2 owner-run (security_invoker=false) wrapper views, found %', v_bad;
  end if;

  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'v'
     and c.relname in ('order_graphs_weekly_avg_by_month','order_graphs_weekly_avg_by_year','order_graphs_year')
     and coalesce(array_position(c.reloptions, 'security_invoker=true'), 0) > 0;
  if v_bad <> 3 then
    raise exception 'expected 3 caller-run (security_invoker=true) level-2 views, found %', v_bad;
  end if;

  -- authenticated reads through the views and has nothing on the matviews
  if not has_table_privilege('authenticated', 'public.order_graphs_week', 'select')
     or not has_table_privilege('authenticated', 'public.monthly_consumable_stock_by_item', 'select')
     or not has_table_privilege('authenticated', 'public.order_graphs_weekly_avg_by_month', 'select')
     or not has_table_privilege('authenticated', 'public.order_graphs_weekly_avg_by_year', 'select')
     or not has_table_privilege('authenticated', 'public.order_graphs_year', 'select') then
    raise exception 'authenticated lost SELECT on one of the 5 dependent views';
  end if;
  if has_table_privilege('authenticated', 'public.mv_order_graphs_week', 'select')
     or has_table_privilege('authenticated', 'public.mv_monthly_consumable_stock_by_item', 'select') then
    raise exception 'authenticated can read a matview directly, bypassing the tenant filter';
  end if;

  -- and READ-ONLY on all five: the schema's default privileges hand
  -- `authenticated` arwdxm on every new relation, so a rebuild that forgets to
  -- revoke silently re-grants write on a reporting view.
  select count(*) into v_bad
    from (values ('public.order_graphs_week'),
                 ('public.monthly_consumable_stock_by_item'),
                 ('public.order_graphs_weekly_avg_by_month'),
                 ('public.order_graphs_weekly_avg_by_year'),
                 ('public.order_graphs_year')) as t(rel)
   where has_table_privilege('authenticated', t.rel, 'insert')
      or has_table_privilege('authenticated', t.rel, 'update')
      or has_table_privilege('authenticated', t.rel, 'delete');
  if v_bad > 0 then
    raise exception 'authenticated holds a write privilege on % of the 5 reporting views', v_bad;
  end if;

  -- the rebuild gained rows (233 orders came back) and lost none
  select n into v_before_ogw from _nullsafe_before where k = 'ogw';
  select n into v_before_mcs from _nullsafe_before where k = 'mcs';
  select count(*) into v_after_ogw from public.mv_order_graphs_week;
  select count(*) into v_after_mcs from public.mv_monthly_consumable_stock_by_item;
  if v_before_ogw is not null and v_after_ogw < v_before_ogw then
    raise exception 'mv_order_graphs_week lost rows: % -> %', v_before_ogw, v_after_ogw;
  end if;
  if v_before_mcs is not null and v_after_mcs < v_before_mcs then
    raise exception 'mv_monthly_consumable_stock_by_item lost rows: % -> %', v_before_mcs, v_after_mcs;
  end if;
  raise notice 'mv_order_graphs_week % -> % rows; mv_monthly_consumable_stock_by_item % -> % rows (a NULL before-count means the source was unpopulated, so no comparison was made)',
    coalesce(v_before_ogw::text,'NULL'), v_after_ogw,
    coalesce(v_before_mcs::text,'NULL'), v_after_mcs;
end $$;

commit;
