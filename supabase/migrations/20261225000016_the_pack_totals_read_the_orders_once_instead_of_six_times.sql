-- the pack totals read the orders once instead of six times
--
-- WHAT WAS WRONG
--  public.totals gives the pack totals on every Orders page, the dashboard Packing card and
--  Orders > Tools. For every product it ran six separate sub-queries, one per figure, each
--  going back through that product's order lines and looking up every order one at a time. A
--  seventh pass (first_seen) worked out a first order date that no column has used since
--  20261128000006. Prod, read-only, 2026-12-25, the largest location: 180 ms and 97,841 pages
--  read for 149 products. On staging, signed in as a member, it can run past the time limit,
--  and Orders > Tools then says "Totals could not be loaded".
--
-- WHAT THIS DOES
--  Reads the location's order lines once, adds up all six figures in that one pass, and joins
--  the result to the products. Same location on prod: 31 ms and 3,221 pages. first_seen goes.
--  Nothing a person sees changes: same rows, same ten columns, names, order and types, same
--  tests on status and dates, same grants, still read as the caller. No app change is needed,
--  and the app on prod today keeps working.
--  calc is MATERIALIZED on purpose: each location's week start is worked out once. Without the
--  word, the planner may put that sum back inside the test on every order line.
--  An order with no status (233 on prod) is left out by every figure, as before.
--
-- HOW IT IS PROVED
--  Run read-only on prod, 2026-12-25, against the live view in one statement: 1,130 rows on
--  both sides and no row different, compared as text. All six figures had non-zero rows (194,
--  64, 14, 61, 121 and 388 of them), so none of them matched only by being empty.
--  The precondition pins the live body by md5 (prod and staging agreed, 2026-12-25). The verify
--  block keeps the old body as a temporary view and compares the two again on the database this
--  runs on, in one statement, so an order saved meanwhile cannot make them differ.
--  Also run 2026-12-25 on a throwaway local database holding the old view (same md5) and 3,000
--  made-up orders, some with no status, date or quantity: the file applied, a signed-in member
--  read the same rows before and after and none of another company's, a second run was refused
--  by the precondition, and a deliberately wrong body was refused by the verify block.
--
-- ROLLBACK (no down file; never edit this once applied): the old body is in 20261128000006.
--  Create or replace public.totals with it, with (security_invoker = true).

begin;

set local lock_timeout = '5s';
-- The comparison below runs the old, slow body once for every location.
set local statement_timeout = '5min';

-- Precondition: the view is the body this was written against. Keep it to compare with.
do $pre$
declare
  v_md5 text := md5(pg_get_viewdef('public.totals'::regclass));
begin
  if v_md5 <> '3f7a1aed0039f750badf465dc0b87e9b' then
    raise exception 'totals: the live body is not the one this was written against (md5 %)', v_md5;
  end if;
  execute 'create temporary view cc491_totals_before as ' || pg_get_viewdef('public.totals'::regclass);
  execute 'create temporary table cc491_totals_acl as select relacl::text as acl from pg_class where oid = ''public.totals''::regclass';
end
$pre$;

create or replace view public.totals with (security_invoker = true) as
 WITH facility_params AS (
         SELECT f.facility_id,
            COALESCE(NULLIF(f.time_zone, ''::text), 'Pacific/Honolulu'::text) AS timezone,
            COALESCE(( SELECT cp.value_number::integer AS value_number
                   FROM public.company_parameters cp
                  WHERE cp.parameter_id = 'orders_reset_day'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount::integer AS amount
                   FROM public.standard_parameters sp
                  WHERE sp.parameters_id = 'orders_reset_day'::text
                 LIMIT 1), 6) AS orders_reset_day
           FROM public.facilities f
        ), calc AS MATERIALIZED (
         SELECT fp.facility_id,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date - (EXTRACT(dow FROM (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date)::integer - fp.orders_reset_day + 7) % 7 AS orders_week_start,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date AS today_local
           FROM facility_params fp
        ), line_sums AS (
         SELECT c.facility_id,
            od.product_id,
            sum(od.quantity) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= c.orders_week_start AND COALESCE(o.production_date, o.order_date) < (c.orders_week_start + '7 days'::interval)) AS total,
            sum(od.quantity) FILTER (WHERE od.item_status = 'Open'::text AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))) AS left_to_pack,
            sum(od.quantity) FILTER (WHERE od.item_status = 'Open'::text AND COALESCE(o.production_date, o.requested_delivery_date, o.order_date) < c.orders_week_start AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))) AS open_backlog,
            sum(od.quantity) FILTER (WHERE od.item_status = 'Packed'::text AND o.order_status <> 'Delivered'::text AND COALESCE(o.production_date, o.order_date) >= c.orders_week_start) AS packed_qty,
            sum(od.quantity) FILTER (WHERE o.order_status = 'Delivered'::text AND COALESCE(o.production_date, o.order_date) >= c.orders_week_start) AS delivered_qty,
            sum(od.quantity) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o.production_date, o.order_date) < c.orders_week_start) AS window_qty
           FROM calc c
             JOIN public.orders o ON o.facility_id = c.facility_id
             JOIN public.order_details od ON od.order_id = o.order_id
          WHERE o.order_status <> 'Canceled'::text
          GROUP BY c.facility_id, od.product_id
        )
 SELECT (p.product_id || '-'::text) || f.facility_id AS totals_id,
    p.product_id,
    f.facility_id,
    f.company_id,
    COALESCE(s.total, 0::numeric) AS total,
    COALESCE(s.left_to_pack, 0::numeric) AS left_to_pack,
    COALESCE(s.open_backlog, 0::numeric) AS open_backlog,
    COALESCE(s.packed_qty, 0::numeric) AS packed_qty,
    COALESCE(s.delivered_qty, 0::numeric) AS delivered_qty,
    public.weekly_demand_rate(s.window_qty) AS recent_avg_week
   FROM public.products p
     JOIN public.facilities f ON p.company_id = f.company_id AND (p.facility_id IS NULL OR p.facility_id = f.facility_id)
     LEFT JOIN line_sums s ON s.facility_id = f.facility_id AND s.product_id = p.product_id;

do $post$
declare
  v_old  bigint;
  v_new  bigint;
  v_gone bigint;
  v_came bigint;
  v_cols text;
begin
  -- Same rows, same figures. One statement, so both sides see the same orders.
  with old_rows as materialized (select t::text as x from pg_temp.cc491_totals_before t),
       new_rows as materialized (select t::text as x from public.totals t)
  select (select count(*) from old_rows),
         (select count(*) from new_rows),
         (select count(*) from (select x from old_rows except all select x from new_rows) a),
         (select count(*) from (select x from new_rows except all select x from old_rows) b)
    into v_old, v_new, v_gone, v_came;
  if v_gone <> 0 or v_came <> 0 then
    raise exception 'totals: % row(s) before and % now; % old row(s) are missing or changed and % are new', v_old, v_new, v_gone, v_came;
  end if;

  -- Same columns, in the same order, of the same types.
  select string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' order by a.attnum)
    into v_cols
    from pg_attribute a
   where a.attrelid = 'public.totals'::regclass and a.attnum > 0 and not a.attisdropped;
  if v_cols is distinct from 'totals_id text, product_id text, facility_id text, company_id text, total numeric, left_to_pack numeric, open_backlog numeric, packed_qty numeric, delivered_qty numeric, recent_avg_week numeric' then
    raise exception 'totals: the columns changed (%)', v_cols;
  end if;

  -- Still read as the caller, with the grants it had.
  if not exists (select 1 from pg_class c
                  where c.oid = 'public.totals'::regclass
                    and 'security_invoker=true' = any (coalesce(c.reloptions, '{}'))) then
    raise exception 'totals: security_invoker is not true, so one roastery could read another''s totals';
  end if;
  if (select relacl::text from pg_class where oid = 'public.totals'::regclass)
     is distinct from (select acl from pg_temp.cc491_totals_acl)
     or not has_table_privilege('authenticated', 'public.totals', 'select') then
    raise exception 'totals: the grants changed';
  end if;

  raise notice 'totals: % rows, all the same as before', v_new;
end
$post$;

drop view pg_temp.cc491_totals_before;
drop table pg_temp.cc491_totals_acl;

notify pgrst, 'reload schema';

commit;
