-- A LABEL IS RESOLVED ONCE PER COMPANY, NOT ONCE PER ORDER LINE
--
-- `bagging_demand_by_prep` is 78% of the roast page's database time: 2,462ms
-- of it measured as an authenticated MCR user, and 2,127ms of THAT is one
-- call -- `resolve_grind_label(od.coffee_prep, o.company_id)`, evaluated once
-- per row of order_details (42,134 rows) in both the select list and the
-- GROUP BY.
--
-- Why that one call is expensive, when `prep_class` beside it is not:
--   * `prep_class` is SECURITY DEFINER, so its read of `prep_type` skips RLS.
--   * `resolve_grind_label` is NOT (prosecdef = false). Its whole-bean branch
--     reads `prep_type`, whose two permissive policies are OR'd --
--     `company_id IS NULL` OR `company_id IN (SELECT auth_company_ids())` --
--     and `auth_company_ids()` scans `team`. That ran per row.
--   * It carries `SET search_path`, a non-empty proconfig, so Postgres cannot
--     inline a LANGUAGE sql body: it stays a real function call per row.
--   * 94% of order lines (39,594 of 42,134) are NULL or 'Whole Bean', which is
--     exactly the branch that reads `prep_type`. Almost nothing took the cheap
--     path.
--
-- The answer depends only on (company_id, coffee_prep), and on this database
-- there are 40 such pairs against 42,134 rows. So `resolved_prep` resolves
-- each pair once and the main query joins to it. NEITHER FUNCTION CHANGES --
-- both stay the single source of truth for what a label means, and
-- `grind_matches`, `open_pack_run` and `record_pack_run` keep calling them
-- directly, untouched.
--
-- 🔴 `AS MATERIALIZED` IS LOAD-BEARING. Inlined, a single-reference CTE can be
-- re-executed on the inner side of a nested loop, which would be 40x WORSE
-- than today. Materialized, the plan shows it built once (loops=1).
--
-- 🔴 THE COALESCE FALLBACKS ARE NOT DECORATION, AND THEY ARE WHAT MAKES THE
-- JOIN KEY SAFE. If the LEFT JOIN misses for any reason, the row falls back to
-- calling the function directly, so a miss costs speed and never correctness.
-- Neither function can return NULL for any input, so a NULL from the join
-- unambiguously means "no match", and COALESCE does not evaluate its later
-- arguments when an earlier one is non-null.
--
-- 🔴 WHICH IS WHY THE COMPANY KEY JOINS ON `=` AND THE LABEL ON
-- `IS NOT DISTINCT FROM`. `coffee_prep` is NULL on 28% of order lines, so its
-- key must be NULL-safe. `orders.company_id` is nullable but has no NULLs, and
-- a NULL there would simply miss the join and fall through to the fallback --
-- which computes exactly what the old view computed for that row. Using `=`
-- for it is therefore correctness-neutral AND lets the planner hash:
--   IS NOT DISTINCT FROM on both keys -> Nested Loop Left Join,
--     1,627,041 join-filter rows, 447/444 ms
--   `=` on company_id               -> Hash Left Join,
--     292,033 join-filter rows,     260/256 ms
-- with 0 differing rows in BOTH directions against the other shape and
-- against the deployed view. A nested loop here is outer_rows x pairs, and
-- pairs is companies x labels, so on the admin path -- service_role has
-- rolbypassrls, so it always sees every tenant -- BOTH factors grow with
-- tenant count and the cost is QUADRATIC in tenants, not linear. The hash
-- join removes that. (An earlier draft of this header claimed "linear in
-- tenants"; that was wrong.) Under RLS a tenant sees one company, so the
-- tenant-facing path was never the quadratic one.
--
-- Measured on prod, as an authenticated MCR company_admin, both shapes in one
-- transaction so CURRENT_TIMESTAMP is fixed:
--   current view  2,428 / 2,515 / 2,427 ms
--   this view       212 /   214 /   215 ms      (11.5x, 506 rows either way)
-- and at full scale with RLS off, all 5 companies and all 8 labels: 1,041
-- rows, 0 differing rows in BOTH directions, while a deliberately broken
-- variant differed on all 1,041 -- so the comparison can actually fail.
--
-- 🔴 THE COMPARISON RUNS BEFORE THE DDL, ON PURPOSE. `create or replace view`
-- takes AccessExclusiveLock and holds it to COMMIT, and `set local
-- lock_timeout` bounds how long a statement WAITS for a lock, never how long
-- it HOLDS one. An earlier draft did the row-for-row comparison after the
-- replace: six full evaluations of a 42,134-row view, measured at 8,248 ms, all
-- of it inside that lock. PostgREST's `authenticator` role runs with
-- `lock_timeout=8s` (and SET ROLE does NOT apply the impersonated role's
-- GUCs, so `authenticated`'s own 60s never takes effect), and
-- app/app/(app)/roast/page.tsx:1963 reads this view as `data ?? []` -- so a
-- reader that queued behind the replace would have come back 55P03 and
-- rendered a bagging plan with NO GRINDS rather than an error. Building the
-- candidate as a temp view costs no lock on the live one, and the replace
-- below is then a single catalog statement.
--
-- No new permission key, role grant or plan gate: the view, its grants and its
-- comment all already exist and this migration asserts it kept every one.

begin;

-- A migration waits a bounded time for its locks, and bounds its own
-- statements too, so neither the wait nor the work can park indefinitely.
set local lock_timeout = '5s';
set local statement_timeout = '120s';
set local search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- 1. Build the candidate as a TEMP view. This takes no lock on the live view,
--    and it is the ONLY place the new body appears -- the replace below is
--    generated from this object, so the thing that lands cannot drift from the
--    thing that was compared.
-- ---------------------------------------------------------------------------
create temp view bdp_after as
 WITH facility_params AS (
         SELECT f.facility_id,
            f.company_id,
            COALESCE(NULLIF(f.time_zone, ''::text), 'Pacific/Honolulu'::text) AS timezone,
            COALESCE(( SELECT cp.value_number::integer AS value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'orders_reset_day'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount::integer AS amount
                   FROM standard_parameters sp
                  WHERE sp.parameters_id = 'orders_reset_day'::text
                 LIMIT 1), 6) AS orders_reset_day
           FROM facilities f
        ), calc AS (
         SELECT fp.facility_id,
            fp.company_id,
            fp.timezone,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date - (EXTRACT(dow FROM (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date)::integer - fp.orders_reset_day + 7) % 7 AS orders_week_start,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date AS today_local
           FROM facility_params fp
        ), prep_labels AS (
         SELECT DISTINCT od2.coffee_prep
           FROM order_details od2
        ), prep_companies AS (
         SELECT DISTINCT o2.company_id
           FROM orders o2
        ), resolved_prep AS MATERIALIZED (
         SELECT cy.company_id,
            pl.coffee_prep,
            public.prep_class(pl.coffee_prep, cy.company_id) AS prep_class,
            public.resolve_grind_label(pl.coffee_prep, cy.company_id) AS coffee_prep_label
           FROM prep_labels pl
             CROSS JOIN prep_companies cy
        )
 SELECT o.facility_id,
    o.company_id,
    od.product_id,
    COALESCE(rp.prep_class, public.prep_class(od.coffee_prep, o.company_id)) AS prep_class,
    weekly_demand_rate(sum(od.quantity) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o.production_date, o.order_date) < c.orders_week_start)) AS avg_weekly_qty,
    COALESCE(sum(od.quantity) FILTER (WHERE od.item_status = 'Open'::text AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))), 0::numeric) AS left_to_pack,
    COALESCE(sum(od.quantity) FILTER (WHERE od.item_status = 'Open'::text AND COALESCE(o.production_date, o.requested_delivery_date, o.order_date) < c.orders_week_start AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))), 0::numeric) AS open_backlog,
    count(DISTINCT o.order_id) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o.production_date, o.order_date) < c.orders_week_start) AS window_orders,
    count(DISTINCT date_trunc('week'::text, COALESCE(o.production_date, o.order_date)::timestamp with time zone)) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o.production_date, o.order_date) < c.orders_week_start) AS window_weeks,
    min(min(COALESCE(o.production_date, o.order_date))) OVER (PARTITION BY o.facility_id, od.product_id) AS first_ordered_on,
    COALESCE(rp.coffee_prep_label, public.resolve_grind_label(od.coffee_prep, o.company_id)) AS coffee_prep
   FROM order_details od
     JOIN orders o ON o.order_id = od.order_id
     JOIN calc c ON c.facility_id = o.facility_id
     LEFT JOIN resolved_prep rp ON rp.company_id = o.company_id AND rp.coffee_prep IS NOT DISTINCT FROM od.coffee_prep
  WHERE o.order_status <> 'Canceled'::text
  GROUP BY o.facility_id, o.company_id, od.product_id, (COALESCE(rp.prep_class, public.prep_class(od.coffee_prep, o.company_id))), (COALESCE(rp.coffee_prep_label, public.resolve_grind_label(od.coffee_prep, o.company_id)));

-- ---------------------------------------------------------------------------
-- 2. Compare, both directions, BEFORE touching the live view. A one-way check
--    passes on a rewrite that drops rows.
-- ---------------------------------------------------------------------------
do $compare$
declare
  v_reachable bigint;
  v_before    bigint;
  v_after     bigint;
  v_a         bigint;
  v_b         bigint;
begin
  -- 🔴 NOT `count(*) from order_details`. The view also drops Canceled orders
  -- and inner-joins facilities, and `order_status <> 'Canceled'` is NULL --
  -- so false -- for a NULL status. Both of those columns are nullable here, so
  -- an empty view is a legitimate answer for several schema-legal databases,
  -- and grading it against the raw table would abort a correct release on a
  -- near-empty staging. This counts what can actually reach the view.
  select count(*) into v_reachable
    from public.order_details od
    join public.orders o     on o.order_id = od.order_id
    join public.facilities f on f.facility_id = o.facility_id
   where o.order_status <> 'Canceled';

  select count(*) into v_before from public.bagging_demand_by_prep;
  select count(*) into v_after  from pg_temp.bdp_after;

  if v_reachable > 0 and v_before = 0 then
    raise exception '% order lines reach the view but it returned no rows, so '
      'the comparison would prove nothing', v_reachable;
  end if;

  select count(*) into v_a from (
    (select * from public.bagging_demand_by_prep)
    except all
    (select * from pg_temp.bdp_after)) d;
  select count(*) into v_b from (
    (select * from pg_temp.bdp_after)
    except all
    (select * from public.bagging_demand_by_prep)) d;

  if v_a <> 0 or v_b <> 0 then
    raise exception 'the rewrite changes the answer: % rows only in the live '
      'view, % rows only in the candidate (% vs % rows total)',
      v_a, v_b, v_before, v_after;
  end if;

  raise notice 'bagging_demand_by_prep: % rows, identical both directions '
    '(% order lines reach it)', v_after, v_reachable;
end
$compare$;

-- ---------------------------------------------------------------------------
-- 3. The replace, generated from the candidate's OWN stored definition. This
--    is the only statement that holds AccessExclusiveLock on the live view,
--    and it is a catalog write, not a scan.
-- ---------------------------------------------------------------------------
do $replace$
declare
  v_def text;
begin
  v_def := pg_get_viewdef('pg_temp.bdp_after'::regclass, true);
  if v_def is null or position('resolved_prep' in v_def) = 0 then
    raise exception 'could not read the candidate definition back (% chars)',
      coalesce(length(v_def), -1);
  end if;
  execute 'create or replace view public.bagging_demand_by_prep'
       || ' with (security_invoker = true) as ' || v_def;
end
$replace$;

-- ---------------------------------------------------------------------------
-- 4. Verify. Catalog reads only -- nothing here evaluates the view, so none of
--    it extends the lock above. Every branch can raise.
-- ---------------------------------------------------------------------------
do $verify$
declare
  v_opts text[];
  v_cols text[];
  v_def  text;
  v_cand text;
  v_cmt  text;
begin
  -- it still reads as the caller
  select c.reloptions into v_opts
    from pg_class c where c.oid = 'public.bagging_demand_by_prep'::regclass;
  if v_opts is null or not ('security_invoker=true' = any (v_opts)) then
    raise exception 'security_invoker was lost; reloptions = %', v_opts;
  end if;

  -- authenticated can still read it. A view the app cannot select from is a
  -- blank bagging plan, and nothing else would say so.
  if not has_table_privilege('authenticated',
         'public.bagging_demand_by_prep', 'SELECT') then
    raise exception 'authenticated lost SELECT on bagging_demand_by_prep';
  end if;

  -- the output contract: same names, same order. Three app read sites name
  -- these columns explicitly.
  select array_agg(a.attname order by a.attnum) into v_cols
    from pg_attribute a
   where a.attrelid = 'public.bagging_demand_by_prep'::regclass
     and a.attnum > 0 and not a.attisdropped;
  if v_cols is distinct from array['facility_id','company_id','product_id',
        'prep_class','avg_weekly_qty','left_to_pack','open_backlog',
        'window_orders','window_weeks','first_ordered_on','coffee_prep']::text[]
  then
    raise exception 'the view''s columns changed: %', v_cols;
  end if;

  v_def  := pg_get_viewdef('public.bagging_demand_by_prep'::regclass, true);
  v_cand := pg_get_viewdef('pg_temp.bdp_after'::regclass, true);

  -- what landed IS what was compared, byte for byte
  if v_def is distinct from v_cand then
    raise exception 'the view that landed is not the candidate that was '
      'compared (% vs % chars)', length(v_def), length(v_cand);
  end if;

  -- 🔴 ANCHOR ON `resolved_prep AS MATERIALIZED`, AND REJECT `NOT
  -- MATERIALIZED` EXPLICITLY. A bare position('MATERIALIZED' in ...) test
  -- PASSES on `AS NOT MATERIALIZED`, because that string contains this one --
  -- so it would wave through the exact edit it exists to catch. Verified: for
  -- `with x as not materialized (...)`, pg_get_viewdef emits
  -- ' WITH x AS NOT MATERIALIZED (' and position('MATERIALIZED') = 16.
  if position('RESOLVED_PREP AS MATERIALIZED' in upper(v_def)) = 0 then
    raise exception 'resolved_prep is not AS MATERIALIZED; inlined, it can be '
      're-executed per outer row, which is worse than the code it replaced';
  end if;
  if v_def ~* 'NOT MATERIALIZED' then
    raise exception 'the view contains a NOT MATERIALIZED CTE, which defeats '
      'the whole point of resolving each pair once';
  end if;

  -- the comment survived the replace
  v_cmt := obj_description('public.bagging_demand_by_prep'::regclass, 'pg_class');
  if v_cmt is null or length(v_cmt) < 50 then
    raise exception 'the view lost its comment';
  end if;

  -- 🔴 THERE IS DELIBERATELY NO "are the resolver pairs unique" CHECK HERE.
  -- An earlier draft had one, and it could not fire: a CROSS JOIN of two
  -- single-column DISTINCT sets contains every pair exactly once, for every
  -- possible database, so the raise was unreachable. Worse, it re-derived the
  -- pairs by hand instead of reading the view's own CTE, so it would have gone
  -- on returning 0 even if `resolved_prep` were later re-sourced. Row
  -- multiplication is caught where it is actually observable: by the
  -- row-for-row comparison in step 2, which sees every FILTER'd sum.
end
$verify$;

drop view pg_temp.bdp_after;

commit;
