-- Bagging gets a plan of its own, and the weekly rate gets one definition.
--
-- Owner, 2026-11-28: *"we need to Build LFP/par set up for bagging with
-- Ground/WB par/lfp"*, and on what that means: *"load from projected/queu.
-- what we already have for the roast side. it should model that. and that
-- engine is already based on demand so it should be based on that probably.
-- what you roast you then need to bag. only difference is we also need to
-- account for prep (whole bean/groun type"*.
--
-- ── WHAT WAS MISSING ──────────────────────────────────────────────────────
--
-- Roasting has a plan: six-week rolling demand, plus the backstock buffer,
-- less what is on the shelf. Bagging has nothing of the kind. The only target
-- a bagger has ever been shown lives in the bagging modal itself
-- (components/pack/RecordPackRunModal.tsx) and is `owed x (1 + buffer%)` --
-- open order lines and nothing else. Its own comment claims the bagger "bags
-- to the same cushion the roaster roasted to", and that is not true: the
-- roaster's cushion is a multiple of AVERAGE WEEKLY DEMAND, the bagger's is a
-- multiple of WHAT HAPPENS TO BE ORDERED RIGHT NOW. When nothing is ordered
-- the bagger's target is zero, so there is no such thing as bagging to a
-- shelf level. This file is the demand half of the missing plan.
--
-- ── AND IT HAS TO KNOW THE GRIND ──────────────────────────────────────────
--
-- A product is a VARIANT: size x channel. Grind is not on it, and not on the
-- group either -- it is recorded per ORDER LINE (`order_details.coffee_prep`)
-- and per BAGGING RUN (`pack_run.coffee_prep`). Measured on prod, MCR, the
-- last 180 days: 159 of 209 coffee products were ordered BOTH whole bean and
-- ground. So a per-product bagging target cannot answer "what do I bag",
-- because half the answer is which grinder to switch on.
--
-- ── THE TWO VOCABULARIES, AND WHY THE MAPPING IS A COLUMN ─────────────────
--
--   order_details.coffee_prep   the `prep_type` LABEL -- 7 active today
--                               (Whole Bean, Drip Ground, Cold Brew Ground,
--                               Espresso Ground, Cafetiere, Turkish Grind,
--                               Other Ground)
--   pack_run.coffee_prep        exactly two slugs, 'whole_bean' | 'ground',
--                               a TypeScript union with no DB constraint
--
-- Nothing has ever mapped the first onto the second. 🔴 AND A NAME MATCH
-- CANNOT DO IT: `Cafetiere` and `Turkish Grind` are both ground coffee and
-- contain neither the word "ground" nor the word "bean". Any rule built by
-- reading today's seven labels would also be wrong the moment a tenant adds
-- their own, which `prep_type.company_id` being nullable expressly allows --
-- all 12 rows are global today, but that is this week's data, not the schema.
--
-- So the tenant's own prep types declare their side, in a column, and the
-- default decides the new ones: `is_whole_bean` defaults FALSE, so a prep type
-- somebody adds later is ground until they say otherwise. "Whole Bean" is one
-- name and every grind is a different one, so the exception is the thing
-- worth typing.
--
-- ── A BLANK GRIND IS WHOLE BEAN, BECAUSE THAT IS WHAT WE WRITE ────────────
--
-- 6,224 coffee lines on prod carry no grind at all. They are not a third
-- category: `prepForProduct` (lib/orders/coffeePrep.ts) has always DEFAULTED a
-- coffee line to 'Whole Bean' on write, so reading a blank as whole bean here
-- makes the read agree with the write instead of inventing a bucket nobody
-- sells. It is still a choice, and it is made in one place -- prep_class() --
-- rather than in each screen that needs it.
--
-- ── ONE DEFINITION OF "A WEEK'S DEMAND", BECAUSE THERE WERE ABOUT TO BE TWO ─
--
-- 🔴 `totals.recent_avg_week` divided by the weeks that HAVE ROWS in the
-- 42-day window, not by six: `avg()` over a GROUP BY week. For a product that
-- sells every week those are the same number. Split by grind they are not --
-- a grind selling fortnightly has rows in three weeks of six and reads about
-- TWICE the rate it needs -- so a shelf target built on it would be twice too
-- high, and the Bagging tab and the Totals tab would have printed two
-- different "per week" figures for the same coffee on the same page.
--
-- Dividing by a flat six instead fixes the sparse case and breaks a different
-- one: a product first ordered a fortnight ago would read at a third of its
-- real rate, and the roastery would under-bag something that is selling.
--
-- So the divisor is neither. `weekly_demand_rate()` divides by HOW MANY WEEKS
-- OF THE WINDOW THE PRODUCT HAS EXISTED FOR, capped at six and floored at
-- one: six for anything established, two for something first ordered a
-- fortnight ago, and no credit for weeks before the product existed. That is
-- the shape `calculate_par()` already uses for green coffee
-- (`LEAST(3.0, GREATEST(months_since_first_roast, 0.5))`), so this is the
-- codebase's own answer applied to a second place rather than a new idea.
--
-- 🔴 BOTH VIEWS DIVIDE BY THE PRODUCT'S WEEKS, NOT THE GRIND'S. Using each
-- grind's own first-seen date would be defensible on its own, but then a
-- product's grind rows would not SUM to its product figure, and the two tabs
-- would disagree again by a different route. The parts have to add up to the
-- whole; the verify block asserts that they do.
--
-- `recent_avg_week` is read in exactly two places, both of them the Tools
-- page (WeeklyTotals.tsx and ProductFilter.tsx, the "Avg/wk" column). The
-- dashboard and OrdersDashboard select `totals` but not that column, and the
-- bagging modal's owed figure comes from elsewhere. So this changes one
-- number on two tabs, downward, for sparse products -- which is the point.
--
-- ── WHAT THIS FILE DELIBERATELY DOES NOT DO ───────────────────────────────
--
-- It does not touch `pack_stock_count`. Splitting the bag COUNT by grind is
-- the other half, and it is a six-site change: the rule "newest count per
-- product, never a sum" is written out longhand in `pack_counted_remaining`,
-- `recipe_bagged_applied`, and TWICE each in both the function and the view
-- named `roast_detail_by_blend` -- the roast plan's core. Adding a grind to
-- that table without touching all six would make a product counted in two
-- grinds report only one of them, silently halving the roast plan's bagged
-- figure. It gets its own migration, with its own before/after measurement.
--
-- ── NO NEW PERMISSION KEY ─────────────────────────────────────────────────
--
-- Nothing here is a new thing a user can DO. The plan is read on surfaces that
-- already have their own gates (Orders -> Tools, and the bagging modal behind
-- `pack.run`), and `prep_type` is edited wherever it was edited before. A key
-- gating a READ of demand those screens already show would deny silently and
-- buy nobody anything.
--
-- ── GRANTS ────────────────────────────────────────────────────────────────
--
-- `prep_type`'s privileges for `authenticated` are TABLE level, not column
-- level, so the new column inherits them and needs no
-- `grant update (is_whole_bean)`. Asserted below rather than assumed: on
-- `customers` the same assumption was wrong and shipped a dead field.
-- See [[gotcha_a_new_column_inherits_no_column_privilege]].

begin;

-- ── 1. Which prep types are whole bean ────────────────────────────────────

alter table public.prep_type
  add column if not exists is_whole_bean boolean not null default false;

comment on column public.prep_type.is_whole_bean is
  'True when this prep type is whole bean rather than a grind. Drives the '
  'Ground/Whole Bean split on the bagging plan and the bag count. Defaults '
  'false so a prep type added later is treated as a grind until somebody '
  'says otherwise -- "Whole Bean" is one name, every grind is another.';

-- Seeded by exact label. Both rows are hit: the active global one and the
-- 2026-04-09 inactive one, which still labels historical order lines.
update public.prep_type
   set is_whole_bean = true, updated_at = now()
 where btrim(prep_type) = 'Whole Bean';

-- ── 2. One definition of which side a grind falls on ──────────────────────
--
-- A single-SELECT SQL function so the planner can inline it: this is called
-- once per order line in the view below, and a non-inlinable function there
-- would be a per-row call over every line in the facility.
--
-- 🔴 EXISTS, NOT A JOIN. There are two 'Whole Bean' rows in prep_type (the
-- live one and a retired one), and a join on the label would return the same
-- order line twice and double its quantity.

create or replace function public.prep_class(p_label text, p_company_id text)
returns text
language sql
stable
set search_path to 'public', 'pg_temp'
as $$
  select case
    when p_label is null or btrim(p_label) = '' then 'whole_bean'
    when exists (
      select 1 from public.prep_type pt
       where btrim(pt.prep_type) = btrim(p_label)
         and (pt.company_id is null or pt.company_id = p_company_id)
         and pt.is_whole_bean
    ) then 'whole_bean'
    else 'ground'
  end;
$$;

comment on function public.prep_class(text, text) is
  'Maps an order lines coffee_prep label onto the two-value bagging '
  'vocabulary (whole_bean | ground) that pack_run already uses. A blank is '
  'whole bean, matching what prepForProduct writes. An unrecognised label is '
  'ground, matching prep_type.is_whole_bean''s default.';

grant execute on function public.prep_class(text, text) to authenticated;

-- ── 3. One definition of a week's demand ──────────────────────────────────
--
-- Pure arithmetic over its arguments, so IMMUTABLE and inlinable. The window
-- is the six weeks before the orders-week start; the divisor is how many of
-- those weeks the product has existed for.

create or replace function public.weekly_demand_rate(
  p_window_qty numeric,
  p_first_seen date,
  p_week_start date
) returns numeric
language sql
immutable
as $$
  select coalesce(p_window_qty, 0::numeric)
       / greatest(1::numeric, least(6::numeric,
           ceil((p_week_start
                 - greatest(coalesce(p_first_seen, p_week_start - 42),
                            p_week_start - 42))::numeric / 7.0)));
$$;

comment on function public.weekly_demand_rate(numeric, date, date) is
  'A week of demand: the 42-day window total over the number of those six '
  'weeks the product has existed for, capped at six and floored at one. Six '
  'for anything established; two for something first ordered a fortnight '
  'ago. Shared by totals.recent_avg_week and bagging_demand_by_prep so the '
  'Tools tabs cannot print two different weekly rates for one coffee.';

grant execute on function public.weekly_demand_rate(numeric, date, date) to authenticated;

-- ── 4. totals, moved onto the shared rate ─────────────────────────────────
--
-- Everything else in this view is untouched: the body below is
-- pg_get_viewdef's own text with the recent_avg_week expression swapped, so
-- no other column can drift while this one changes.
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
         -- 🔴 ONE PASS, NOT ONE PER PRODUCT. As a correlated subquery this
         -- was the only term in the view with no date bound -- every other
         -- one stops at the 42-day window -- so it re-scanned all of order
         -- history once per product and cost more than the other six put
         -- together. Measured on a local copy of 400 days of prod orders:
         -- 3.33s correlated, 2.16s as this CTE, against 2.23s before the
         -- column existed at all.
         SELECT o4.facility_id,
            od4.product_id,
            min(COALESCE(o4.production_date, o4.order_date))::date AS first_order_date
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
    public.weekly_demand_rate(
        ( SELECT sum(od2.quantity)
            FROM order_details od2
              JOIN orders o2 ON od2.order_id = o2.order_id
           WHERE od2.product_id = pf.product_id
             AND COALESCE(o2.production_date, o2.order_date) >= (c.orders_week_start - '42 days'::interval)
             AND COALESCE(o2.production_date, o2.order_date) < c.orders_week_start
             AND o2.facility_id = pf.facility_id
             AND o2.order_status <> 'Canceled'::text ),
        fs.first_order_date,
        c.orders_week_start
      ) AS recent_avg_week
   FROM product_facility pf
     JOIN calc c ON c.facility_id = pf.facility_id
     LEFT JOIN first_seen fs ON fs.facility_id = pf.facility_id AND fs.product_id = pf.product_id;

-- ── 5. The bagging plan's demand, per product and grind ───────────────────
--
-- Shaped on `pack_totals_by_prep` (which already groups order lines by
-- product x raw prep label for the pack queue) and on `totals` (which already
-- computes the 42-day window off the facility's own orders-reset day). This
-- is those two questions asked once, at the grain the bagger works in.
--
-- avg_weekly_qty  the shelf rate, on the shared definition above.
-- left_to_pack    owed on OPEN lines due within the next 7 days -- the same
--                 definition pack_totals_by_prep uses, so the bagging plan
--                 and the pack queue cannot disagree about what is owed.
-- open_backlog    the part of left_to_pack already past its week.
--
-- 🔴 THE FIRST-SEEN DATE IS THE PRODUCT'S, NOT THE GRIND'S -- a window
-- function over the grouped rows -- so a product's grind rows sum exactly to
-- its row in `totals`. See the header.

create or replace view public.bagging_demand_by_prep
with (security_invoker = true) as
with facility_params as (
  select f.facility_id,
         f.company_id,
         coalesce(nullif(f.time_zone, ''), 'Pacific/Honolulu') as timezone,
         coalesce(
           (select cp.value_number::integer from company_parameters cp
             where cp.parameter_id = 'orders_reset_day'
               and cp.facility_id = f.facility_id limit 1),
           (select sp.amount::integer from standard_parameters sp
             where sp.parameters_id = 'orders_reset_day' limit 1),
           6) as orders_reset_day
    from facilities f
), calc as (
  select fp.facility_id,
         fp.company_id,
         fp.timezone,
         (current_timestamp at time zone fp.timezone)::date
           - ((extract(dow from (current_timestamp at time zone fp.timezone)::date)::integer
               - fp.orders_reset_day + 7) % 7) as orders_week_start,
         (current_timestamp at time zone fp.timezone)::date as today_local
    from facility_params fp
)
select o.facility_id,
       o.company_id,
       od.product_id,
       public.prep_class(od.coffee_prep, o.company_id) as prep_class,
       public.weekly_demand_rate(
         sum(od.quantity) filter (
           where coalesce(o.production_date, o.order_date) >= (c.orders_week_start - interval '42 days')
             and coalesce(o.production_date, o.order_date) <  c.orders_week_start),
         min(min(coalesce(o.production_date, o.order_date))::date)
           over (partition by o.facility_id, od.product_id),
         min(c.orders_week_start)
       ) as avg_weekly_qty,
       coalesce(sum(od.quantity) filter (
          where od.item_status = 'Open'
            and (coalesce(o.production_date, o.requested_delivery_date) is null
                 or coalesce(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))
        ), 0::numeric) as left_to_pack,
       coalesce(sum(od.quantity) filter (
          where od.item_status = 'Open'
            and coalesce(o.production_date, o.requested_delivery_date, o.order_date) < c.orders_week_start
            and (coalesce(o.production_date, o.requested_delivery_date) is null
                 or coalesce(o.production_date, o.requested_delivery_date) <= (c.today_local + 7))
        ), 0::numeric) as open_backlog
  from order_details od
  join orders o on o.order_id = od.order_id
  join calc c on c.facility_id = o.facility_id
 where o.order_status <> 'Canceled'
 group by o.facility_id, o.company_id, od.product_id,
          public.prep_class(od.coffee_prep, o.company_id);

comment on view public.bagging_demand_by_prep is
  'Demand for the bagging plan, per facility x product x grind. '
  'avg_weekly_qty shares weekly_demand_rate() with totals.recent_avg_week, '
  'and divides by the PRODUCT''s active weeks so the grind rows sum to the '
  'product row. left_to_pack matches pack_totals_by_prep.';

revoke all on public.bagging_demand_by_prep from public, anon;
grant select on public.bagging_demand_by_prep to authenticated;

-- ── 6. Verify ─────────────────────────────────────────────────────────────
--
-- 🔴 Asserting the things a body-and-column check CANNOT see: the privilege,
-- the arithmetic, and the agreement between the two views. A migration that
-- applies, lints and records cleanly is not the same as a feature that works.

do $$
declare
  v_wb       integer;
  v_labelled integer;
  v_class text;
  v_rows  integer;
  v_bad   integer;
begin
  -- 🔴 A ROW COUNT IS ONE DATABASE'S HISTORY, NOT AN INVARIANT. This asserted
  -- exactly 2, because prod carries a retired 2026-04-09 'Whole Bean' row
  -- beside the live one -- 12 prep_type rows in all. Staging has 7 rows and
  -- ONE 'Whole Bean', so the first push failed on a true fact about a
  -- different database. It failed closed, which is the only mercy here: db
  -- push rolled the file back and stopped, so main briefly carried a
  -- migration that no database could take.
  -- [[feedback_mcr_is_the_test_case_not_the_spec]]
  --
  -- What the seed actually promises is that it hit EVERY row carrying the
  -- label and no other row. That is true on staging's one, on prod's two, and
  -- on the third a tenant adds -- which `prep_type.company_id` being nullable
  -- expressly allows. Paired with the check below it pins both directions:
  -- nothing labelled 'Whole Bean' was missed, and nothing else was marked.
  select count(*) into v_wb       from public.prep_type where is_whole_bean;
  select count(*) into v_labelled from public.prep_type
   where btrim(prep_type) = 'Whole Bean';
  if v_wb <> v_labelled then
    raise exception
      'is_whole_bean is set on % prep types but % carry the Whole Bean label',
      v_wb, v_labelled;
  end if;
  if exists (select 1 from public.prep_type
              where is_whole_bean and btrim(prep_type) <> 'Whole Bean') then
    raise exception 'is_whole_bean set on a prep type that is not Whole Bean';
  end if;

  -- The classifier, including the two cases a name match gets wrong.
  if public.prep_class('Whole Bean', null) <> 'whole_bean' then
    raise exception 'prep_class: Whole Bean did not classify as whole_bean';
  end if;
  if public.prep_class(null, null) <> 'whole_bean' then
    raise exception 'prep_class: a blank grind did not classify as whole_bean';
  end if;
  foreach v_class in array array['Cafetiere', 'Turkish Grind', 'Drip Ground',
                                 'Espresso Ground', 'Cold Brew Ground',
                                 'Other Ground', 'Moka Pot'] loop
    if public.prep_class(v_class, null) <> 'ground' then
      raise exception 'prep_class: % did not classify as ground', v_class;
    end if;
  end loop;

  -- The divisor, at each end of its range.
  if public.weekly_demand_rate(60, '2020-01-01'::date, '2026-11-28'::date) <> 10 then
    raise exception 'weekly_demand_rate: an established product did not divide by 6';
  end if;
  if public.weekly_demand_rate(60, '2026-11-14'::date, '2026-11-28'::date) <> 30 then
    raise exception 'weekly_demand_rate: a product 2 weeks old did not divide by 2';
  end if;
  if public.weekly_demand_rate(60, '2026-11-28'::date, '2026-11-28'::date) <> 60 then
    raise exception 'weekly_demand_rate: a brand-new product did not divide by 1';
  end if;
  if public.weekly_demand_rate(null, null, '2026-11-28'::date) <> 0 then
    raise exception 'weekly_demand_rate: no demand did not give 0';
  end if;

  -- 🔴 THE GRANTS. Neither is visible to a check on pg_attribute.
  if not has_column_privilege('authenticated', 'public.prep_type',
                              'is_whole_bean', 'UPDATE') then
    raise exception 'authenticated cannot UPDATE prep_type.is_whole_bean';
  end if;
  if not has_table_privilege('authenticated', 'public.bagging_demand_by_prep',
                             'SELECT') then
    raise exception 'authenticated cannot SELECT bagging_demand_by_prep';
  end if;
  if has_table_privilege('anon', 'public.bagging_demand_by_prep', 'SELECT') then
    raise exception 'anon can SELECT bagging_demand_by_prep';
  end if;
  -- totals kept its security_invoker through the CREATE OR REPLACE.
  if not exists (
    select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relname = 'totals'
       and c.reloptions @> array['security_invoker=true']
  ) then
    raise exception 'totals lost security_invoker';
  end if;

  -- The grain holds: no product/grind pair may appear twice.
  select count(*) into v_rows from public.bagging_demand_by_prep;
  if exists (
    select 1 from public.bagging_demand_by_prep
     group by facility_id, product_id, prep_class having count(*) > 1
  ) then
    raise exception 'bagging_demand_by_prep has a duplicate product/grind row';
  end if;

  -- 🔴 AND THE TWO VIEWS AGREE. The whole reason both divide by the
  -- product's weeks: a product's grind rows must sum to its totals row.
  -- 🔴 MATERIALIZED, AND NOT BOUNDED BY A LIMIT. The obvious tightening --
  -- compare only the busiest 500 products -- made this SLOWER, not faster:
  -- it turned ONE scan of `totals` into 500 nested-loop probes of a view
  -- built from correlated subqueries, and the verify block went from a few
  -- seconds to 2m7s on a local copy of 400 days of prod orders. Bounding the
  -- OUTER side of a join does not bound the inner side's work.
  -- [[gotcha_a_dedup_is_not_a_speedup]]: price what REMAINS.
  -- Scanning each side exactly once is both complete and cheap.
  with t as materialized (
    select facility_id, product_id, recent_avg_week from public.totals
  ), b as materialized (
    select facility_id, product_id, sum(avg_weekly_qty) as parts
      from public.bagging_demand_by_prep group by 1, 2
  )
  select count(*) into v_bad
    from b join t on t.facility_id = b.facility_id and t.product_id = b.product_id
   where abs(b.parts - t.recent_avg_week) > 0.0001;
  if v_bad > 0 then
    raise exception
      'bagging_demand_by_prep does not sum to totals.recent_avg_week for % products', v_bad;
  end if;

  raise notice 'bagging_demand_by_prep: % rows, reconciled to totals', v_rows;
end $$;

commit;
