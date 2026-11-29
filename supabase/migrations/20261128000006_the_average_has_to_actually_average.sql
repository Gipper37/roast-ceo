-- The average has to actually average.
--
-- Owner, 2026-11-28, looking at the bagging plan: *"all these numbers seem
-- high. are these based on what we've been bagging on average"* and then,
-- after I explained the divisor: *"that makes no fucking sense. it should be
-- average and smoothe out the demand"*. And: *"one-offs that are affecting the
-- numbers should annotated"*.
--
-- He is right, and this is my bug from 20261128000001, one day old.
--
-- ── WHAT WAS WRONG ────────────────────────────────────────────────────────
--
-- `weekly_demand_rate(qty, first_seen, week_start)` divided the 42-day window
-- total by **how many of those six weeks the product had existed**, capped at
-- six and floored at one. The intent was "do not understate a new product".
-- The effect is that a product first ordered a fortnight ago has its one-off
-- divided by 2 instead of 6, so a single order reads as triple the weekly
-- demand -- and then the plan tells a bagger to bag it every week.
--
-- On prod this made `100% Maui Red - 12oz - Wholesale` -- 2 orders, ever,
-- both in the last ten days -- the TOP line of MCR's bagging plan at 250
-- bags/week, while `100% Maui Red Bag - 8oz - Wholesale`, the everyday seller
-- with 138 distinct orders since 2025-11-13, sat below it at 93.5.
--
-- 🔴 A WINDOW IN THE NUMERATOR AND THE PRODUCT'S AGE IN THE DENOMINATOR IS
-- NOT AN AVERAGE. It is two different questions divided by each other.
-- [[gotcha_a_windowed_anchor_is_a_reset_not_a_filter]] is the same mistake in
-- the other direction and I made it again a week later.
--
-- ── THE FIX ───────────────────────────────────────────────────────────────
--
-- Divide by the window. Always six weeks. That is what a trailing average is,
-- it smooths, and a one-off decays out of the window on its own.
--
-- 🔴 THIS MOVES THE ROAST SIDE TOO, AND THAT IS ALSO A FIX. `totals.recent_avg_week`
-- shares this function. Before 20261128000001 it was `avg(weekly_sum)` over a
-- GROUP BY week -- which averages only the weeks that HAVE orders, so one
-- 500-bag week read as 500/week and the roast plan was never smoothed either.
-- Dividing by the window is the first time both surfaces answer honestly.
--
-- Established products do not move at all: measured on prod, Kraken 5lbs
-- 83.3 -> 83.3, Maui Red Bag 8oz 66.0 -> 66.0, Monin Macnut 41.0 -> 41.0.
-- The six that move are every product MCR first ordered this month.
--
-- ── AND THE ONE-OFFS GET NAMED ────────────────────────────────────────────
--
-- Correct arithmetic still cannot tell a one-off from a habit: a single
-- 240-bag Costco PO is 40/week for six weeks either way. So the view now
-- carries the evidence and the screen says so -- `window_orders`,
-- `window_weeks` and `first_ordered_on`. Four of MCR's lines are one order in
-- one week; the everyday sellers are 6 weeks of 12-63 orders. The
-- first-order expression is the one this migration takes OUT of the divisor:
-- the same fact, shown to the user instead of silently tripling the number.
--
-- ── AND A BAGGING SESSION CAN BE DELETED ──────────────────────────────────
--
-- Owner: *"you can't delete sessions from that modal. roastery manager and
-- above should be able to do that."*
--
-- 🔴 `pack_run_write` is FOR ALL gated on `pack.run`, so DELETE is already
-- open to every bagger who can record one. Narrowing it needs a RESTRICTIVE
-- policy, because permissive policies are OR'd and would widen it instead.
-- [[gotcha_permissive_rls_policies_are_ord]]

begin;

-- ── 1. A week of demand is the window over the window ─────────────────────

create or replace function public.weekly_demand_rate(p_window_qty numeric)
returns numeric
language sql
immutable
as $$
  select coalesce(p_window_qty, 0::numeric) / 6::numeric;
$$;

comment on function public.weekly_demand_rate(numeric) is
  'A week of demand: the 42-day window total divided by the six weeks of that '
  'window, always. Not by the product''s age -- that divides a windowed '
  'numerator by a different question and turns a new product''s one-off into '
  'triple its real rate. Shared by totals.recent_avg_week and '
  'bagging_demand_by_prep so the two surfaces cannot print different rates.';

grant execute on function public.weekly_demand_rate(numeric) to authenticated;

-- ── 2. The two callers, repointed ─────────────────────────────────────────
--
-- 🔴 Both bodies below are pg_get_viewdef's own text with ONLY the
-- weekly_demand_rate call rewritten (args 2 and 3 dropped) and, for
-- bagging_demand_by_prep, three evidence columns added. Generated, not
-- retyped, so no other column can drift while this one changes.
-- 🔴 THE THREE NEW COLUMNS GO AT THE END OF THE SELECT LIST. CREATE OR
-- REPLACE VIEW may only APPEND columns -- putting them next to
-- avg_weekly_qty, where they belong on screen, fails with "cannot change
-- name of view column". Column ORDER is the screen's business, not the
-- view's.
-- [[gotcha_never_retype_a_function_body]]
-- 🔴 security_invoker is restated because CREATE OR REPLACE VIEW drops it.

create or replace view public.totals
with (security_invoker = true) as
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
        ), product_facility AS (
         SELECT p.product_id,
            f.facility_id,
            f.company_id
           FROM products p
             JOIN facilities f ON p.company_id = f.company_id AND (p.facility_id IS NULL OR p.facility_id = f.facility_id)
        ), first_seen AS (
         SELECT o4.facility_id,
            od4.product_id,
            min(COALESCE(o4.production_date, o4.order_date)) AS first_order_date
           FROM order_details od4
             JOIN orders o4 ON od4.order_id = o4.order_id
          WHERE o4.order_status <> 'Canceled'::text
          GROUP BY o4.facility_id, od4.product_id
        )
 SELECT (pf.product_id || '-'::text) || pf.facility_id AS totals_id,
    pf.product_id,
    pf.facility_id,
    pf.company_id,
    COALESCE(( SELECT sum(od.quantity) AS sum
           FROM order_details od
             JOIN orders o ON od.order_id = o.order_id
          WHERE od.product_id = pf.product_id AND COALESCE(o.production_date, o.order_date) >= c.orders_week_start AND COALESCE(o.production_date, o.order_date) < (c.orders_week_start + '7 days'::interval) AND o.facility_id = pf.facility_id AND o.order_status <> 'Canceled'::text), 0::numeric) AS total,
    COALESCE(( SELECT sum(od.quantity) AS sum
           FROM order_details od
             JOIN orders o ON od.order_id = o.order_id
          WHERE od.product_id = pf.product_id AND od.item_status = 'Open'::text AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7)) AND o.facility_id = pf.facility_id AND o.order_status <> 'Canceled'::text), 0::numeric) AS left_to_pack,
    COALESCE(( SELECT sum(od.quantity) AS sum
           FROM order_details od
             JOIN orders o ON od.order_id = o.order_id
          WHERE od.product_id = pf.product_id AND od.item_status = 'Open'::text AND COALESCE(o.production_date, o.requested_delivery_date, o.order_date) < c.orders_week_start AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7)) AND o.facility_id = pf.facility_id AND o.order_status <> 'Canceled'::text), 0::numeric) AS open_backlog,
    COALESCE(( SELECT sum(od.quantity) AS sum
           FROM order_details od
             JOIN orders o ON od.order_id = o.order_id
          WHERE od.product_id = pf.product_id AND od.item_status = 'Packed'::text AND COALESCE(o.production_date, o.order_date) >= c.orders_week_start AND o.facility_id = pf.facility_id AND o.order_status <> 'Canceled'::text AND o.order_status <> 'Delivered'::text), 0::numeric) AS packed_qty,
    COALESCE(( SELECT sum(od.quantity) AS sum
           FROM order_details od
             JOIN orders o ON od.order_id = o.order_id
          WHERE od.product_id = pf.product_id AND o.order_status = 'Delivered'::text AND COALESCE(o.production_date, o.order_date) >= c.orders_week_start AND o.facility_id = pf.facility_id), 0::numeric) AS delivered_qty,
    weekly_demand_rate(( SELECT sum(od2.quantity) AS sum
           FROM order_details od2
             JOIN orders o2 ON od2.order_id = o2.order_id
          WHERE od2.product_id = pf.product_id AND COALESCE(o2.production_date, o2.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o2.production_date, o2.order_date) < c.orders_week_start AND o2.facility_id = pf.facility_id AND o2.order_status <> 'Canceled'::text)) AS recent_avg_week
   FROM product_facility pf
     JOIN calc c ON c.facility_id = pf.facility_id
     LEFT JOIN first_seen fs ON fs.facility_id = pf.facility_id AND fs.product_id = pf.product_id
;

create or replace view public.bagging_demand_by_prep
with (security_invoker = true) as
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
        )
 SELECT o.facility_id,
    o.company_id,
    od.product_id,
    prep_class(od.coffee_prep, o.company_id) AS prep_class,
    weekly_demand_rate(sum(od.quantity) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o.production_date, o.order_date) < c.orders_week_start)) AS avg_weekly_qty,
    COALESCE(sum(od.quantity) FILTER (WHERE od.item_status = 'Open'::text AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))), 0::numeric) AS left_to_pack,
    COALESCE(sum(od.quantity) FILTER (WHERE od.item_status = 'Open'::text AND COALESCE(o.production_date, o.requested_delivery_date, o.order_date) < c.orders_week_start AND (COALESCE(o.production_date, o.requested_delivery_date) IS NULL OR COALESCE(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))), 0::numeric) AS open_backlog,
    count(DISTINCT o.order_id) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o.production_date, o.order_date) < c.orders_week_start) AS window_orders,
    count(DISTINCT date_trunc('week'::text, COALESCE(o.production_date, o.order_date)::timestamp with time zone)) FILTER (WHERE COALESCE(o.production_date, o.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o.production_date, o.order_date) < c.orders_week_start) AS window_weeks,
    (min(min(COALESCE(o.production_date, o.order_date))) OVER (PARTITION BY o.facility_id, od.product_id))::date AS first_ordered_on
   FROM order_details od
     JOIN orders o ON o.order_id = od.order_id
     JOIN calc c ON c.facility_id = o.facility_id
  WHERE o.order_status <> 'Canceled'::text
  GROUP BY o.facility_id, o.company_id, od.product_id, (prep_class(od.coffee_prep, o.company_id));

-- 🔴 A NEW COLUMN INHERITS NO COLUMN PRIVILEGE, and `authenticated` holds
-- COLUMN-level grants here (10 named columns of 40 on totals). The three new
-- columns on bagging_demand_by_prep would read as "column does not exist" to
-- every signed-in user without this.
-- [[gotcha_a_new_column_inherits_no_column_privilege]]
grant select on public.bagging_demand_by_prep to authenticated;

-- ── 3. The old three-argument rate goes, so it cannot be called again ─────
--
-- Safe only because the two views above are its only callers and both now
-- call the one-argument form. Checked with pg_get_viewdef across every view
-- and pg_proc.prosrc across every function before writing this.

drop function if exists public.weekly_demand_rate(numeric, date, date);

-- ── 4. Deleting a bagging session ─────────────────────────────────────────

insert into public.permissions
  (permission_id, category, label, description, is_plan_gated, sort_order,
   default_deny_message)
select 'pack.session_delete', m.category, 'Delete a bagging session',
       'Remove an abandoned bagging session that was opened by mistake. A '
       'session that has already been closed with bags on it is voided, never '
       'deleted, so the lot stays traceable.',
       m.is_plan_gated, m.sort_order, m.default_deny_message
  from public.permissions m
 where m.permission_id = 'pack.plan'
on conflict (permission_id) do nothing;

-- 🔴 EXPLICIT ROLES, not a mirror of pack.plan: he named the cut. Roastery
-- Manager and above is sort_order <= 4 in user_roles -- company_admin,
-- facility_admin, manager, roastery_manager. A bagger may open and close a
-- session; only these four may delete one.
insert into public.role_permissions (role_id, permission_id, granted, deny_message)
select r.role_id, 'pack.session_delete', true, null
  from public.user_roles r
 where r.sort_order is not null and r.sort_order <= 4
on conflict (role_id, permission_id) do nothing;

insert into public.plan_permissions (plan_id, permission_id, granted, updated_reason)
select pp.plan_id, 'pack.session_delete', pp.granted,
       'Mirrors pack.plan: a plan that can see what needs bagging can tidy up '
       'a session opened by mistake.'
  from public.plan_permissions pp
 where pp.permission_id = 'pack.plan'
on conflict (plan_id, permission_id) do nothing;

-- RESTRICTIVE, so it ANDs with pack_run_write instead of widening it. Nothing
-- in the app or the database deletes a pack_run today (checked: no
-- `.delete()` on pack_run anywhere, no function whose body deletes from it),
-- so this policy is the whole delete gate rather than a narrowing of one.
--
-- 🔴 OWN SESSION *OR* THE KEY. Owner, 2026-11-28: *"there should be a trash
-- icon on the row in the first modal if its your session or if you are
-- roaster manager or above"*. A key-only test would have stopped a bagger
-- throwing away the session they opened by mistake thirty seconds earlier,
-- which is the common case and needs no manager.
--
-- 🔴 `in (select ...)`, NOT `= (select ... limit 1)`. One auth user can hold
-- SEVERAL team rows -- per-device terminal sessions -- and picking row 1 of 2
-- has already overwritten prod data once.
-- [[gotcha_per_device_sessions_left_six_functions_account_wide]]
--
-- 🔴 AND ONLY WHILE IT IS STILL OPEN. A closed run has bags, a lot code and
-- a place in the recall trail; it is voided, never deleted. Putting that in
-- the policy means no screen, action or stray API call can get round it.
drop policy if exists pack_run_delete_needs_the_key on public.pack_run;
create policy pack_run_delete_needs_the_key on public.pack_run
  as restrictive for delete to authenticated
  using (
    closed_at is null
    and voided_at is null
    and (
      public.auth_has_permission('pack.session_delete'::text, company_id)
      or opened_by_team_member in (
        select t.team_member_id
          from public.team t
         where t.auth_user_id = auth.uid()
           and coalesce(t.is_active, true)
      )
    )
  );

-- ── 5. Verify ─────────────────────────────────────────────────────────────

do $$
declare n integer; bad text; r numeric;
begin
  -- The rate is the window, and nothing else.
  select public.weekly_demand_rate(600::numeric) into r;
  if r <> 100 then raise exception 'weekly_demand_rate(600) = %, expected 100', r; end if;
  select public.weekly_demand_rate(null) into r;
  if r <> 0 then raise exception 'weekly_demand_rate(null) = %, expected 0', r; end if;

  -- 🔴 The three-arg form is GONE, not shadowed. Counted by pronargs, NOT by
  -- matching pg_get_function_identity_arguments against 'numeric, date, date'
  -- -- that text carries the PARAMETER NAMES ('p_window_qty numeric, ...'),
  -- so the comparison never matches and the check could only ever pass. It
  -- was written that way first and the rehearsal caught it.
  -- [[gotcha_a_verify_block_that_can_only_raise]]
  select count(*) into n from pg_proc p join pg_namespace ns on ns.oid=p.pronamespace
   where ns.nspname='public' and p.proname='weekly_demand_rate';
  if n <> 1 then
    raise exception 'expected exactly one weekly_demand_rate, found %', n;
  end if;
  if exists (select 1 from pg_proc p join pg_namespace ns on ns.oid=p.pronamespace
              where ns.nspname='public' and p.proname='weekly_demand_rate'
                and p.pronargs <> 1) then
    raise exception 'a weekly_demand_rate with the wrong arity survived';
  end if;

  -- Both views still resolve, still run as the invoker, and carry the new columns.
  foreach bad in array array['totals','bagging_demand_by_prep'] loop
    if not exists (select 1 from pg_class c join pg_namespace ns on ns.oid=c.relnamespace
                    where ns.nspname='public' and c.relname=bad
                      and c.reloptions @> array['security_invoker=true']) then
      raise exception 'view % lost security_invoker', bad;
    end if;
  end loop;

  select count(*) into n from information_schema.columns
   where table_schema='public' and table_name='bagging_demand_by_prep'
     and column_name in ('window_orders','window_weeks','first_ordered_on');
  if n <> 3 then raise exception 'expected 3 evidence columns, found %', n; end if;

  -- 🔴 And authenticated can actually READ them.
  select string_agg(c.column_name, ', ') into bad
    from information_schema.columns c
   where c.table_schema='public' and c.table_name='bagging_demand_by_prep'
     and c.column_name in ('window_orders','window_weeks','first_ordered_on')
     and not has_column_privilege('authenticated', 'public.bagging_demand_by_prep',
                                  c.column_name, 'SELECT');
  if bad is not null then
    raise exception 'authenticated cannot read the new columns: %', bad;
  end if;

  -- The key exists and admits exactly the four roles he named.
  select string_agg(role_id, ', ' order by role_id) into bad
    from public.role_permissions
   where permission_id='pack.session_delete' and granted;
  if bad is distinct from 'company_admin, facility_admin, manager, roastery_manager' then
    raise exception 'pack.session_delete admits "%", expected the four roles', bad;
  end if;

  if not exists (select 1 from public.plan_permissions where permission_id='pack.session_delete') then
    raise exception 'pack.session_delete reached no plan';
  end if;

  -- The delete gate is RESTRICTIVE. A permissive one would have widened DELETE.
  if not exists (select 1 from pg_policy
                  where polrelid='public.pack_run'::regclass
                    and polname='pack_run_delete_needs_the_key'
                    and not polpermissive and polcmd='d') then
    raise exception 'the pack_run delete gate is missing or not restrictive';
  end if;

  raise notice 'weekly_demand_rate now divides by the window; bagging_demand_by_prep carries window_orders/window_weeks/first_ordered_on; pack.session_delete is live for 4 roles';
end $$;

commit;
