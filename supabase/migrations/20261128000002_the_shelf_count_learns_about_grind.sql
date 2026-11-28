-- The shelf count learns about grind.
--
-- `pack_stock_count` has one row per PRODUCT, and a product's shelf holds both
-- whole bean and ground bags of the same variant. So "47 bags of Dark Roast
-- 12oz Retail" has never said how many of those 47 are ground, and a bagging
-- plan that cannot see the split cannot tell a bagger to grind anything.
--
-- 63 of the 103 products MCR has ever counted sell both grinds, so this is not
-- an edge case to default away -- it is the normal shape of a count.
--
-- 🔴 AND THE RULE THAT READS THE COUNT IS WRITTEN SIX TIMES. `distinct on
-- (product_id) ... order by counted_at desc` -- newest per product, never a
-- sum -- appears in `pack_counted_remaining`, in `recipe_bagged_applied`, and
-- TWICE each in the function and the view named `roast_detail_by_blend`.
-- Adding a grind to the table changes the grain of every one of them, and a
-- copy left at the product grain would pick one grind's count and silently
-- throw the other away: the roast plan's bagged figure, halved, with nothing
-- on screen to say so.
--
-- The six copies had already drifted. `pack_counted_remaining` and
-- `recipe_bagged_applied` deduct orders that shipped since the count with a
-- TIMESTAMP comparison; `roast_detail_by_blend` still compares calendar DATES,
-- which double-deducts every order that left the building earlier on the day
-- the operator walked the shelf. On prod right now that is 43 order lines and
-- 300 bags the roast plan believes are gone when they are on the shelf -- so
-- the roast target is inflated by that much coffee.
--
-- So the grind goes on the table and the rule collapses into one function.
-- Six copies cannot be kept in step; that is the whole lesson of the 300 bags.

begin;

-- ---------------------------------------------------------------------------
-- 1. The column
-- ---------------------------------------------------------------------------

alter table public.pack_stock_count
  add column if not exists coffee_prep text;

alter table public.pack_stock_count
  drop constraint if exists pack_stock_count_coffee_prep_known;
alter table public.pack_stock_count
  add constraint pack_stock_count_coffee_prep_known
  check (coffee_prep is null or coffee_prep in ('whole_bean', 'ground'));

comment on column public.pack_stock_count.coffee_prep is
  'Which grind this count row is for: whole_bean, ground, or NULL. '
  'NULL means the operator counted the product''s shelf as one number and did '
  'not split it -- which is every one of the 168 rows that existed before this '
  'column, and still what a count of a product that only sells one grind '
  'honestly looks like. It is NOT a default or an unknown to be guessed at: '
  'the readers treat it as a count at the product grain, and 63 of the 103 '
  'products ever counted sell both grinds, so picking one would be wrong more '
  'often than right. Same vocabulary as pack_run.coffee_prep, so a count and a '
  'bagging run compare without translation.';

-- No column-level ACLs exist on this table (checked: 0 rows in pg_attribute
-- with attacl), so the table-level grants cover the new column. The verify
-- block asserts it rather than trusting that.

-- ---------------------------------------------------------------------------
-- 2. One definition of what is on the shelf
-- ---------------------------------------------------------------------------

create or replace function public.pack_shelf_counts(p_facility_id text)
returns table (
  product_id       text,
  coffee_prep      text,
  counted_bags     numeric,
  system_bags      numeric,
  variance         numeric,
  counted_at       timestamp with time zone,
  bags_still_there numeric
)
language sql
stable
set search_path to 'public', 'pg_temp'
as $function$
  with w as (
    select ws.roast_week_start,
           coalesce(nullif(f.time_zone, ''::text), 'Pacific/Honolulu'::text) as timezone,
           f.company_id
      from facilities f
      cross join lateral public.facility_week_starts(f.facility_id) ws
     where f.facility_id = p_facility_id
  ),
  -- 🔴 THE NEWEST COUNT DECIDES THE GRAIN, and rows of the other grain are
  -- history. Once an operator has counted whole bean and ground separately,
  -- the older unsplit row is not a sibling to be added -- it is the same bags,
  -- counted less precisely. And if they go back to counting the shelf as one
  -- number, the split rows are the stale ones. Without this, a legacy row and
  -- a new split row for one product would both survive the filter below and be
  -- summed, which reads as the shelf doubling the first time anyone splits a
  -- count.
  grain as (
    select distinct on (psc.product_id)
           psc.product_id,
           (psc.coffee_prep is not null) as split
      from pack_stock_count psc
      cross join w
     where psc.facility_id = p_facility_id
       and (psc.counted_at at time zone w.timezone)::date >= (w.roast_week_start - interval '28 days')
     order by psc.product_id, psc.counted_at desc
  ),
  -- 🔴 NEWEST PER PRODUCT AND GRIND, NEVER A SUM. pack_stock_count is
  -- append-only, so the older rows are history; adding them would double
  -- count. The window moves on the ROAST WEEK, not on today, so the cutoff
  -- jumps a week at a time on the facility's own reset day -- which is why a
  -- count can stop counting without anybody touching it.
  latest as (
    select distinct on (psc.product_id, psc.coffee_prep)
           psc.product_id, psc.coffee_prep, psc.counted_bags,
           psc.system_bags, psc.variance, psc.counted_at
      from pack_stock_count psc
      cross join w
      join grain g on g.product_id = psc.product_id
     where psc.facility_id = p_facility_id
       and (psc.counted_at at time zone w.timezone)::date >= (w.roast_week_start - interval '28 days')
       and (psc.coffee_prep is not null) = g.split
     order by psc.product_id, psc.coffee_prep, psc.counted_at desc
  )
  select l.product_id,
         l.coffee_prep,
         l.counted_bags,
         -- Carried so the roast page can stop keeping its own copy of the
         -- newest-per-product rule: it was reading pack_stock_count raw and
         -- taking the first row per product, which once a count is split
         -- means ONE grind's bags reported as the product's -- and that figure
         -- feeds the roast plan's bagged lbs.
         l.system_bags,
         l.variance,
         l.counted_at,
         -- The bags that are STILL THERE: counted, less what has shipped since
         -- the count.
         greatest(0::numeric, l.counted_bags - coalesce((
                 select sum(odp.quantity)::numeric
                   from order_details odp
                   join orders op on op.order_id = odp.order_id
                  where odp.product_id = l.product_id
                    and op.facility_id = p_facility_id
                    and op.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text])
                    -- 🔴 A SPLIT COUNT ONLY PAYS FOR ITS OWN GRIND. A ground
                    -- count must not be reduced by whole-bean orders; they
                    -- came off the other row. An unsplit count still pays for
                    -- everything, because it counted everything.
                    and (l.coffee_prep is null
                         or public.prep_class(odp.coffee_prep, op.company_id) = l.coffee_prep)
                    -- 🔴 A TIMESTAMP, NOT A DATE. Comparing calendar days
                    -- subtracted every qualifying order that shipped on the
                    -- count's OWN day, including the ones that left hours
                    -- BEFORE the operator walked the shelf -- bags the count
                    -- never saw, deducted a second time.
                    and case
                          when op.status_changed_at is not null
                            then op.status_changed_at >= l.counted_at
                          -- No timestamp: a whole day is all that compares, so
                          -- a LATER day counts and the count's own day does
                          -- not. Erring the other way invents a shortage, and
                          -- the operator has just measured the shelf.
                          else op.order_date > (l.counted_at at time zone w.timezone)::date
                        end), 0::numeric)) as bags_still_there
    from latest l
    cross join w;
$function$;

comment on function public.pack_shelf_counts(text) is
  'What is on the bagged shelf at a facility, per product and grind: the '
  'newest count inside the roast-week window, less what has shipped since it. '
  'THE one definition -- it replaced six copy-pasted versions that had already '
  'drifted apart by 300 bags. Every reader of pack_stock_count goes through '
  'here; none of them should write the rule again.';

revoke all on function public.pack_shelf_counts(text) from public, anon;
grant execute on function public.pack_shelf_counts(text) to authenticated;


-- ---------------------------------------------------------------------------
-- 3. The roast plan reads it through that one definition
-- ---------------------------------------------------------------------------

-- 🔴 BODY LIFTED FROM pg_get_viewdef, NOT RETYPED. Four hundred and seventy
-- lines of roast planning, and the only edits are scripted: the two
-- copy-pasted count subqueries replaced by a join to a materialised
-- `shelf_counts` CTE, asserted at two sites each.
--
-- 🔴 security_invoker IS ON THE SAME STATEMENT. `create or replace view` drops
-- it silently, and this view reads every facility's stock.
create or replace view public.roast_detail_by_blend
  with (security_invoker = true) as
 WITH facility_params AS (
         SELECT f.facility_id,
            f.company_id,
            COALESCE(NULLIF(f.time_zone, ''::text), 'Pacific/Honolulu'::text) AS timezone,
            COALESCE(( SELECT cp.value_number::integer AS value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'RF1iFWjOh7'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), 4) AS roast_reset_day,
            COALESCE(( SELECT cp.value_number::integer AS value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'orders_reset_day'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount::integer AS amount
                   FROM standard_parameters sp
                  WHERE sp.parameters_id = 'orders_reset_day'::text
                 LIMIT 1), 6) AS orders_reset_day,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = '761fd894'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), 25::numeric) AS charge_weight,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = '1de271df'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount
                   FROM standard_parameters sp
                  WHERE sp.parameters_id = '1de271df'::text
                 LIMIT 1), 0.82) AS retention_rate,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'backstock_buffer_pct'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount
                   FROM standard_parameters sp
                  WHERE sp.parameters_id = 'backstock_buffer_pct'::text
                 LIMIT 1), 0::numeric) AS backstock_buffer_pct
           FROM facilities f
        ), calc AS (
         SELECT fp.facility_id,
            fp.company_id,
            fp.timezone,
            fp.roast_reset_day,
            fp.orders_reset_day,
            fp.charge_weight,
            fp.retention_rate,
            fp.backstock_buffer_pct,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date - (EXTRACT(dow FROM (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date)::integer - fp.roast_reset_day + 7) % 7 AS roast_week_start,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date - (EXTRACT(dow FROM (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date)::integer - fp.orders_reset_day + 7) % 7 AS orders_week_start
           FROM facility_params fp
        ), shelf_counts AS MATERIALIZED (
         -- 🔴 ONE DEFINITION OF WHAT IS ON THE SHELF, materialised so it is
         -- read once. `pack_shelf_counts` holds the window, the newest-wins
         -- rule and the shipped-since deduction; this used to be two
         -- copy-pasted subqueries here and two more in the function and
         -- `pack_counted_remaining`, and they had already drifted apart.
         SELECT c.facility_id,
            sc.product_id,
            sc.coffee_prep,
            sc.counted_bags,
            sc.counted_at,
            sc.bags_still_there
           FROM calc c
             CROSS JOIN LATERAL public.pack_shelf_counts(c.facility_id) sc
        ), origin_pool AS (
         SELECT DISTINCT ON (rsl.facility_id, rsl.origin_id) rsl.facility_id,
            rsl.origin_id,
            GREATEST(0::numeric, rsl.lbs_in_stock) AS pool_lbs
           FROM roast_stock_log rsl
             JOIN calc c ON c.facility_id = rsl.facility_id
          WHERE rsl.stock_type = 'origin'::text AND rsl.origin_id IS NOT NULL AND (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start
          ORDER BY rsl.facility_id, rsl.origin_id, rsl.created_at DESC
        ), recipe_facility AS (
         SELECT rr.recipe_id,
            rr.roast_type,
            rr.retention_factor,
            f.facility_id,
            f.company_id
           FROM roast_recipes rr
             JOIN facilities f ON f.company_id = rr.company_id AND (rr.facility_id IS NULL OR rr.facility_id = f.facility_id)
        ), recipe_anchor AS (
         SELECT rf.recipe_id,
            rf.facility_id,
            c.roast_week_start,
            c.orders_week_start,
            c.timezone,
            anchor.anchor_stock,
            anchor.anchor_date,
            anchor.in_current_week
           FROM recipe_facility rf
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(x.lbs_in_stock * ds.share) AS anchor_stock,
                    max(x.counted_on) AS anchor_date,
                    bool_or(x.counted_on >= c.roast_week_start) AS in_current_week
                   FROM recipe_demand_source ds
                     JOIN LATERAL ( SELECT rsl.lbs_in_stock,
                            (rsl.created_at AT TIME ZONE c.timezone)::date AS counted_on
                           FROM roast_stock_log rsl
                          WHERE rsl.stock_type = 'blend'::text AND rsl.blend_id = ds.source_recipe_id AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                          ORDER BY rsl.created_at DESC
                         LIMIT 1) x ON true
                  WHERE ds.recipe_id = rf.recipe_id AND ds.share > 0::numeric) anchor ON true
        ), recipe_is AS (
         SELECT ra.recipe_id,
            ra.facility_id,
                CASE
                    WHEN ra.in_current_week THEN GREATEST(0::numeric, ra.anchor_stock) + COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id), 0::numeric)
                    ELSE GREATEST(0::numeric, COALESCE(ra.anchor_stock, 0::numeric) + COALESCE(( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS sum
                       FROM roast_log rl
                         JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                      WHERE rlr.recipe_id = ra.recipe_id AND rl.facility_id = ra.facility_id AND rl."charged?" = true AND rl.roast_date >= COALESCE(ra.anchor_date::timestamp without time zone, ra.roast_week_start - '28 days'::interval) AND rl.roast_date < ra.roast_week_start), 0::numeric) - COALESCE(( SELECT sum(od.roasted_weight * (( SELECT dsd.share
                               FROM recipe_demand_source dsd
                              WHERE dsd.recipe_id = ra.recipe_id AND dsd.source_recipe_id = p.recipe_id))::double precision)::numeric AS sum
                       FROM order_details od
                         JOIN orders o ON od.order_id = o.order_id
                         JOIN products p ON od.product_id = p.product_id
                      WHERE (p.recipe_id IN ( SELECT dsd2.source_recipe_id
                               FROM recipe_demand_source dsd2
                              WHERE dsd2.recipe_id = ra.recipe_id AND dsd2.share > 0::numeric)) AND o.facility_id = ra.facility_id AND o.order_status = 'Delivered'::text AND COALESCE((o.status_changed_at AT TIME ZONE ra.timezone)::date, o.order_date) >= COALESCE(ra.anchor_date::timestamp without time zone, ra.roast_week_start - '28 days'::interval) AND COALESCE((o.status_changed_at AT TIME ZONE ra.timezone)::date, o.order_date) < ra.roast_week_start), 0::numeric)) + COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id), 0::numeric)
                END AS in_stock_roasted
           FROM recipe_anchor ra
        ), recipe_override AS (
         SELECT dsw.recipe_id,
            dsw.facility_id,
            sum(rwt.target_lbs * dsw.share) AS target_lbs,
            min(rwt.notes) AS notes
           FROM recipe_weekly_targets rwt
             JOIN calc c ON c.facility_id = rwt.facility_id
             JOIN recipe_demand_source dsw ON dsw.source_recipe_id = rwt.recipe_id AND dsw.facility_id = rwt.facility_id AND dsw.share > 0::numeric
          WHERE rwt.week_start = c.roast_week_start
          GROUP BY dsw.recipe_id, dsw.facility_id
        ), recipe_level AS (
         SELECT rf.recipe_id,
            rf.facility_id,
            rf.company_id,
            c.backstock_buffer_pct,
            COALESCE(ris.in_stock_roasted, 0::numeric) AS in_stock_roasted,
            COALESCE(ovr.target_lbs::double precision, ordered.total_ordered, 0::double precision) AS total_ordered,
            COALESCE(roasted.total_roasted, 0::numeric) AS total_roasted,
            COALESCE(NULLIF(rf.retention_factor, 0::numeric), c.retention_rate) AS retention_rate,
            COALESCE(( SELECT avg(rl.charge_weight_lbs) AS avg
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.recipe_id = rf.recipe_id AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) rl), c.charge_weight, 25::numeric) AS effective_charge_weight,
            COALESCE(avg_lbs.avg_weekly_lbs, 0::numeric) AS avg_weekly_lbs,
            ovr.target_lbs AS weekly_target_override
           FROM recipe_facility rf
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN recipe_is ris ON ris.recipe_id = rf.recipe_id AND ris.facility_id = rf.facility_id
             LEFT JOIN recipe_override ovr ON ovr.recipe_id = rf.recipe_id AND ovr.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share::double precision) AS total_ordered
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND o.order_status = 'Open'::text) ordered ON true
             LEFT JOIN LATERAL ( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS total_roasted
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl."charged?" = true AND rl.roast_date >= GREATEST(c.roast_week_start::timestamp without time zone, ( SELECT (s.created_at AT TIME ZONE c.timezone) AS timezone
                           FROM roast_stock_log s
                          WHERE s.stock_type = 'blend'::text AND (s.blend_id IN ( SELECT ds2.source_recipe_id
                                   FROM recipe_demand_source ds2
                                  WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric)) AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start
                          ORDER BY s.created_at DESC
                         LIMIT 1)) AND rl.facility_id = rf.facility_id) roasted ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(weekly.lbs), 0::numeric) / 6::numeric AS avg_weekly_lbs
                   FROM ( SELECT date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone) AS wk,
                            sum(od2.quantity * COALESCE(p2.weight_lbs, 0::numeric) * ds2.share) AS lbs
                           FROM order_details od2
                             JOIN orders o2 ON od2.order_id = o2.order_id
                             JOIN products p2 ON od2.product_id = p2.product_id
                             JOIN recipe_demand_source ds2 ON ds2.source_recipe_id = p2.recipe_id AND ds2.recipe_id = rf.recipe_id
                          WHERE o2.facility_id = rf.facility_id AND o2.order_status <> 'Canceled'::text AND COALESCE(o2.production_date, o2.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o2.production_date, o2.order_date) < c.orders_week_start
                          GROUP BY (date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone))) weekly) avg_lbs ON true
          WHERE rf.roast_type = 'Pre-Blend'::text OR NOT (EXISTS ( SELECT 1
                   FROM recipe_components rc
                  WHERE rc.recipe_id = rf.recipe_id))
        ), component_raw AS (
         SELECT rf.recipe_id,
            rf.facility_id,
            rf.company_id,
            rc.coffee_item AS origin_id,
            COALESCE(rc.percentage, 0::numeric) AS percentage,
            c.backstock_buffer_pct,
            COALESCE(NULLIF(rf.retention_factor, 0::numeric), c.retention_rate) AS retention_rate,
            c.charge_weight AS facility_charge_weight,
            COALESCE(ovr.target_lbs, ordered.total_ordered::numeric, 0::numeric) AS recipe_demand,
            COALESCE(ris.in_stock_roasted, 0::numeric) * COALESCE(rc.percentage, 0::numeric) AS this_week_stock,
            COALESCE(component_roasted.lbs, 0::numeric) AS component_roasted,
            COALESCE(charge_w.avg_w, recipe_charge_w.avg_w, origin_charge_w.avg_w, c.charge_weight, 25::numeric) AS component_charge_weight,
            COALESCE(avg_lbs.avg_weekly_lbs, 0::numeric) AS recipe_avg_weekly_lbs,
            ovr.target_lbs AS weekly_target_override,
            ran.anchor_date AS blend_anchor_date,
            COALESCE(op.pool_lbs, 0::numeric) AS origin_pool_lbs,
            comp_count.cc_date,
                CASE
                    WHEN comp_count.cc_date IS NULL THEN NULL::numeric
                    WHEN comp_count.cc_in_current_week THEN GREATEST(0::numeric, comp_count.cc_stock)
                    ELSE GREATEST(0::numeric, COALESCE(comp_count.cc_stock, 0::numeric) + COALESCE(cc_roasted.lbs, 0::numeric) - COALESCE(cc_delivered.lbs, 0::numeric) * COALESCE(rc.percentage, 0::numeric))
                END AS counted_component_stock
           FROM recipe_facility rf
             JOIN recipe_components rc ON rc.recipe_id = rf.recipe_id
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN recipe_is ris ON ris.recipe_id = rf.recipe_id AND ris.facility_id = rf.facility_id
             LEFT JOIN recipe_override ovr ON ovr.recipe_id = rf.recipe_id AND ovr.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share::double precision) AS total_ordered
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND o.order_status = 'Open'::text) ordered ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))), 0::numeric) AS lbs
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.roast_date >= GREATEST(c.roast_week_start::timestamp without time zone, ( SELECT (s.created_at AT TIME ZONE c.timezone) AS timezone
                           FROM roast_stock_log s
                          WHERE s.stock_type = 'blend'::text AND (s.blend_id IN ( SELECT ds2.source_recipe_id
                                   FROM recipe_demand_source ds2
                                  WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric)) AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start
                          ORDER BY s.created_at DESC
                         LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) AS timezone
                           FROM roast_stock_log s
                          WHERE s.stock_type = 'origin'::text AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start
                          ORDER BY s.created_at DESC
                         LIMIT 1)) AND rl.facility_id = rf.facility_id) component_roasted ON true
             LEFT JOIN LATERAL ( SELECT avg(sub.charge_weight_lbs) AS avg_w
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.recipe_id = rf.recipe_id AND roast_log.origin_id = rc.coffee_item AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) sub) charge_w ON true
             LEFT JOIN LATERAL ( SELECT avg(sub.charge_weight_lbs) AS avg_w
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.recipe_id = rf.recipe_id AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) sub) recipe_charge_w ON true
             LEFT JOIN LATERAL ( SELECT avg(sub.charge_weight_lbs) AS avg_w
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.origin_id = rc.coffee_item AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) sub) origin_charge_w ON true
             LEFT JOIN recipe_anchor ran ON ran.recipe_id = rf.recipe_id AND ran.facility_id = rf.facility_id
             LEFT JOIN origin_pool op ON op.facility_id = rf.facility_id AND op.origin_id = rc.coffee_item
             LEFT JOIN LATERAL ( SELECT rsl.lbs_in_stock AS cc_stock,
                    (rsl.created_at AT TIME ZONE c.timezone)::date AS cc_date,
                    (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start AS cc_in_current_week
                   FROM roast_stock_log rsl
                  WHERE rsl.stock_type = 'component'::text AND rsl.blend_id = rf.recipe_id AND rsl.origin_id = rc.coffee_item AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                  ORDER BY rsl.created_at DESC
                 LIMIT 1) comp_count ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))), 0::numeric) AS lbs
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE comp_count.cc_date IS NOT NULL AND rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.facility_id = rf.facility_id AND rl.roast_date >= comp_count.cc_date::timestamp without time zone AND rl.roast_date < c.roast_week_start) cc_roasted ON true
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * (( SELECT dsc.share
                           FROM recipe_demand_source dsc
                          WHERE dsc.recipe_id = rf.recipe_id AND dsc.source_recipe_id = p.recipe_id))::double precision)::numeric AS lbs
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                  WHERE comp_count.cc_date IS NOT NULL AND (p.recipe_id IN ( SELECT dsc2.source_recipe_id
                           FROM recipe_demand_source dsc2
                          WHERE dsc2.recipe_id = rf.recipe_id AND dsc2.share > 0::numeric)) AND o.facility_id = rf.facility_id AND o.order_status = 'Delivered'::text AND COALESCE((o.status_changed_at AT TIME ZONE c.timezone)::date, o.order_date) >= comp_count.cc_date AND COALESCE((o.status_changed_at AT TIME ZONE c.timezone)::date, o.order_date) < c.roast_week_start) cc_delivered ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(weekly.lbs), 0::numeric) / 6::numeric AS avg_weekly_lbs
                   FROM ( SELECT date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone) AS wk,
                            sum(od2.quantity * COALESCE(p2.weight_lbs, 0::numeric) * ds2.share) AS lbs
                           FROM order_details od2
                             JOIN orders o2 ON od2.order_id = o2.order_id
                             JOIN products p2 ON od2.product_id = p2.product_id
                             JOIN recipe_demand_source ds2 ON ds2.source_recipe_id = p2.recipe_id AND ds2.recipe_id = rf.recipe_id
                          WHERE o2.facility_id = rf.facility_id AND o2.order_status <> 'Canceled'::text AND COALESCE(o2.production_date, o2.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o2.production_date, o2.order_date) < c.orders_week_start
                          GROUP BY (date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone))) weekly) avg_lbs ON true
          WHERE rf.roast_type IS DISTINCT FROM 'Pre-Blend'::text AND (EXISTS ( SELECT 1
                   FROM recipe_components rc2
                  WHERE rc2.recipe_id = rf.recipe_id))
        ), component_alloc AS (
         SELECT cr.recipe_id,
            cr.facility_id,
            cr.company_id,
            cr.origin_id,
            cr.percentage,
            cr.backstock_buffer_pct,
            cr.retention_rate,
            cr.facility_charge_weight,
            cr.recipe_demand,
            cr.this_week_stock,
            cr.component_roasted,
            cr.component_charge_weight,
            cr.recipe_avg_weekly_lbs,
            cr.weekly_target_override,
            cr.origin_pool_lbs,
            cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric AS recipe_buffer_target,
            cr.percentage * (cr.recipe_demand + cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric) AS component_demand_buf,
            cr.percentage * cr.recipe_demand AS component_demand_orders,
                CASE
                    WHEN cr.cc_date IS NOT NULL AND (cr.blend_anchor_date IS NULL OR cr.cc_date >= cr.blend_anchor_date) THEN cr.counted_component_stock
                    ELSE cr.this_week_stock
                END AS effective_stock
           FROM component_raw cr
        ), component_pool AS (
         SELECT ca.recipe_id,
            ca.facility_id,
            ca.company_id,
            ca.origin_id,
            ca.percentage,
            ca.backstock_buffer_pct,
            ca.retention_rate,
            ca.facility_charge_weight,
            ca.recipe_demand,
            ca.this_week_stock,
            ca.component_roasted,
            ca.component_charge_weight,
            ca.recipe_avg_weekly_lbs,
            ca.weekly_target_override,
            ca.origin_pool_lbs,
            ca.recipe_buffer_target,
            ca.component_demand_buf,
            ca.component_demand_orders,
            ca.effective_stock,
            GREATEST(0::numeric, ca.component_demand_buf - ca.effective_stock) AS pool_residual,
            sum(GREATEST(0::numeric, ca.component_demand_buf - ca.effective_stock)) OVER (PARTITION BY ca.company_id, ca.facility_id, ca.origin_id) AS pool_residual_total
           FROM component_alloc ca
        ), component_grant AS (
         SELECT cp.recipe_id,
            cp.facility_id,
            cp.company_id,
            cp.origin_id,
            cp.percentage,
            cp.backstock_buffer_pct,
            cp.retention_rate,
            cp.facility_charge_weight,
            cp.recipe_demand,
            cp.this_week_stock,
            cp.component_roasted,
            cp.component_charge_weight,
            cp.recipe_avg_weekly_lbs,
            cp.weekly_target_override,
            cp.origin_pool_lbs,
            cp.recipe_buffer_target,
            cp.component_demand_buf,
            cp.component_demand_orders,
            cp.effective_stock,
            cp.pool_residual,
            LEAST(cp.pool_residual, COALESCE(cp.origin_pool_lbs * cp.pool_residual / NULLIF(cp.pool_residual_total, 0::numeric), 0::numeric)) AS origin_applied
           FROM component_pool cp
        ), component_split AS (
         SELECT ca.recipe_id,
            ca.facility_id,
            ca.company_id,
            ca.origin_id,
            ca.percentage,
            ca.backstock_buffer_pct,
            ca.retention_rate,
            ca.facility_charge_weight,
            ca.recipe_demand,
            ca.this_week_stock,
            ca.component_roasted,
            ca.component_charge_weight,
            ca.recipe_avg_weekly_lbs,
            ca.weekly_target_override,
            ca.recipe_buffer_target,
            ca.component_demand_buf,
            ca.component_demand_orders,
            ca.effective_stock,
            ca.origin_applied,
            ca.effective_stock + ca.origin_applied AS applied_stock,
            GREATEST(0::numeric, ca.component_demand_buf - ca.effective_stock - ca.origin_applied) AS demand_after_stock
           FROM component_grant ca
        ), component_final AS (
         SELECT cs.recipe_id,
            cs.facility_id,
            cs.company_id,
            cs.origin_id,
            cs.percentage,
            cs.backstock_buffer_pct,
            cs.retention_rate,
            cs.facility_charge_weight,
            cs.recipe_demand,
            cs.this_week_stock,
            cs.component_roasted,
            cs.component_charge_weight,
            cs.recipe_avg_weekly_lbs,
            cs.weekly_target_override,
            cs.recipe_buffer_target,
            cs.component_demand_buf,
            cs.component_demand_orders,
            cs.effective_stock,
            cs.origin_applied,
            cs.applied_stock,
            cs.demand_after_stock,
            LEAST(cs.demand_after_stock, cs.component_roasted) AS applied_roasted,
            GREATEST(0::numeric, cs.demand_after_stock - cs.component_roasted) AS component_remaining,
            GREATEST(0::numeric, cs.component_demand_orders - cs.effective_stock - cs.origin_applied - cs.component_roasted) AS component_remaining_orders_only
           FROM component_split cs
        ), post_blend_recipe AS (
         SELECT cf.recipe_id,
            cf.facility_id,
            cf.company_id,
            max(cf.retention_rate) AS retention_rate,
            max(cf.recipe_demand)::double precision AS total_ordered,
            sum(cf.applied_stock) AS in_stock_roasted,
            sum(cf.applied_roasted) AS total_roasted,
            sum(cf.component_remaining)::double precision AS roasted_left,
            sum(ceil(cf.component_remaining / NULLIF(cf.retention_rate, 0::numeric) / NULLIF(cf.component_charge_weight, 0::numeric)))::double precision AS roasts_remaining,
            max(cf.recipe_avg_weekly_lbs) AS avg_weekly_lbs,
            max(cf.backstock_buffer_pct) AS backstock_buffer_pct,
            max(cf.recipe_buffer_target) AS buffer_target,
            LEAST(max(cf.recipe_buffer_target)::double precision, GREATEST(0::numeric, sum(cf.component_remaining) - sum(cf.component_remaining_orders_only))::double precision) AS buffer_left_calc,
            max(cf.weekly_target_override) AS weekly_target_override
           FROM component_final cf
          GROUP BY cf.recipe_id, cf.facility_id, cf.company_id
        ), unioned AS (
         SELECT rl.recipe_id,
            rl.facility_id,
            rl.company_id,
            rl.in_stock_roasted,
            rl.total_ordered,
            rl.total_roasted,
            GREATEST(0::double precision, rl.total_ordered + (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision - rl.in_stock_roasted::double precision - rl.total_roasted::double precision) AS roasted_left,
            GREATEST(0::double precision, rl.total_ordered + (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision - rl.in_stock_roasted::double precision - rl.total_roasted::double precision) / NULLIF(rl.retention_rate, 0::numeric)::double precision / NULLIF(rl.effective_charge_weight, 0::numeric)::double precision AS roasts_remaining,
            rl.avg_weekly_lbs,
            rl.backstock_buffer_pct,
            rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric AS buffer_target,
            LEAST(GREATEST(0::double precision, rl.total_ordered + (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision - rl.in_stock_roasted::double precision - rl.total_roasted::double precision), (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision) AS buffer_left,
            rl.weekly_target_override
           FROM recipe_level rl
        UNION ALL
         SELECT pbr.recipe_id,
            pbr.facility_id,
            pbr.company_id,
            pbr.in_stock_roasted,
            pbr.total_ordered,
            pbr.total_roasted,
            pbr.roasted_left,
            pbr.roasts_remaining,
            pbr.avg_weekly_lbs,
            pbr.backstock_buffer_pct,
            pbr.buffer_target,
            pbr.buffer_left_calc AS buffer_left,
            pbr.weekly_target_override
           FROM post_blend_recipe pbr
        )
 SELECT (recipe_id || '-'::text) || facility_id AS roast_blend_id,
    recipe_id,
    facility_id,
    company_id,
    in_stock_roasted,
    total_ordered,
    total_roasted,
    roasted_left,
    roasts_remaining,
    avg_weekly_lbs,
    backstock_buffer_pct,
    buffer_target,
    total_ordered + buffer_target::double precision AS effective_target,
    buffer_left,
    weekly_target_override
   FROM unioned;

-- The function returns SETOF the view's rowtype, so it has to be replaced in
-- step or it carries the old arithmetic while the view carries the new.
CREATE OR REPLACE FUNCTION public.roast_detail_by_blend(p_facility_id text)
 RETURNS SETOF roast_detail_by_blend
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
WITH facility_params AS (
         SELECT f.facility_id,
            f.company_id,
            COALESCE(NULLIF(f.time_zone, ''::text), 'Pacific/Honolulu'::text) AS timezone,
            COALESCE(( SELECT cp.value_number::integer AS value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'RF1iFWjOh7'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), 4) AS roast_reset_day,
            COALESCE(( SELECT cp.value_number::integer AS value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'orders_reset_day'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount::integer AS amount
                   FROM standard_parameters sp
                  WHERE sp.parameters_id = 'orders_reset_day'::text
                 LIMIT 1), 6) AS orders_reset_day,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = '761fd894'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), 25::numeric) AS charge_weight,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = '1de271df'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount
                   FROM standard_parameters sp
                  WHERE sp.parameters_id = '1de271df'::text
                 LIMIT 1), 0.82) AS retention_rate,
            COALESCE(( SELECT cp.value_number
                   FROM company_parameters cp
                  WHERE cp.parameter_id = 'backstock_buffer_pct'::text AND cp.facility_id = f.facility_id
                 LIMIT 1), ( SELECT sp.amount
                   FROM standard_parameters sp
                  WHERE sp.parameters_id = 'backstock_buffer_pct'::text
                 LIMIT 1), 0::numeric) AS backstock_buffer_pct
           FROM facilities f
          WHERE f.facility_id = p_facility_id
        ), calc AS (
         SELECT fp.facility_id,
            fp.company_id,
            fp.timezone,
            fp.roast_reset_day,
            fp.orders_reset_day,
            fp.charge_weight,
            fp.retention_rate,
            fp.backstock_buffer_pct,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date - (EXTRACT(dow FROM (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date)::integer - fp.roast_reset_day + 7) % 7 AS roast_week_start,
            (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date - (EXTRACT(dow FROM (CURRENT_TIMESTAMP AT TIME ZONE fp.timezone)::date)::integer - fp.orders_reset_day + 7) % 7 AS orders_week_start
           FROM facility_params fp
        ), shelf_counts AS MATERIALIZED (
         -- 🔴 ONE DEFINITION OF WHAT IS ON THE SHELF, materialised so it is
         -- read once. `pack_shelf_counts` holds the window, the newest-wins
         -- rule and the shipped-since deduction; this used to be two
         -- copy-pasted subqueries here and two more in the function and
         -- `pack_counted_remaining`, and they had already drifted apart.
         SELECT c.facility_id,
            sc.product_id,
            sc.coffee_prep,
            sc.counted_bags,
            sc.counted_at,
            sc.bags_still_there
           FROM calc c
             CROSS JOIN LATERAL public.pack_shelf_counts(c.facility_id) sc
        ), origin_pool AS (
         SELECT DISTINCT ON (rsl.facility_id, rsl.origin_id) rsl.facility_id,
            rsl.origin_id,
            GREATEST(0::numeric, rsl.lbs_in_stock) AS pool_lbs
           FROM roast_stock_log rsl
             JOIN calc c ON c.facility_id = rsl.facility_id
          WHERE rsl.stock_type = 'origin'::text AND rsl.origin_id IS NOT NULL AND (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start
          ORDER BY rsl.facility_id, rsl.origin_id, rsl.created_at DESC
        ), recipe_facility AS (
         SELECT rr.recipe_id,
            rr.roast_type,
            rr.retention_factor,
            f.facility_id,
            f.company_id
           FROM roast_recipes rr
             JOIN facilities f ON f.company_id = rr.company_id AND (rr.facility_id IS NULL OR rr.facility_id = f.facility_id)
          WHERE f.facility_id = p_facility_id
        ), recipe_anchor AS (
         SELECT rf.recipe_id,
            rf.facility_id,
            c.roast_week_start,
            c.orders_week_start,
            c.timezone,
            anchor.anchor_stock,
            anchor.anchor_date,
            anchor.in_current_week
           FROM recipe_facility rf
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(x.lbs_in_stock * ds.share) AS anchor_stock,
                    max(x.counted_on) AS anchor_date,
                    bool_or(x.counted_on >= c.roast_week_start) AS in_current_week
                   FROM recipe_demand_source ds
                     JOIN LATERAL ( SELECT rsl.lbs_in_stock,
                            (rsl.created_at AT TIME ZONE c.timezone)::date AS counted_on
                           FROM roast_stock_log rsl
                          WHERE rsl.stock_type = 'blend'::text AND rsl.blend_id = ds.source_recipe_id AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                          ORDER BY rsl.created_at DESC
                         LIMIT 1) x ON true
                  WHERE ds.recipe_id = rf.recipe_id AND ds.share > 0::numeric) anchor ON true
        ), recipe_is AS (
         SELECT ra.recipe_id,
            ra.facility_id,
                CASE
                    WHEN ra.in_current_week THEN GREATEST(0::numeric, ra.anchor_stock) + COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id), 0::numeric)
                    ELSE GREATEST(0::numeric, COALESCE(ra.anchor_stock, 0::numeric) + COALESCE(( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS sum
                       FROM roast_log rl
                         JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                      WHERE rlr.recipe_id = ra.recipe_id AND rl.facility_id = ra.facility_id AND rl."charged?" = true AND rl.roast_date >= COALESCE(ra.anchor_date::timestamp without time zone, ra.roast_week_start - '28 days'::interval) AND rl.roast_date < ra.roast_week_start), 0::numeric) - COALESCE(( SELECT sum(od.roasted_weight * (SELECT dsd.share FROM recipe_demand_source dsd WHERE dsd.recipe_id = ra.recipe_id AND dsd.source_recipe_id = p.recipe_id))::numeric AS sum
                       FROM order_details od
                         JOIN orders o ON od.order_id = o.order_id
                         JOIN products p ON od.product_id = p.product_id
                      WHERE p.recipe_id IN (SELECT dsd2.source_recipe_id FROM recipe_demand_source dsd2 WHERE dsd2.recipe_id = ra.recipe_id AND dsd2.share > 0::numeric) AND o.facility_id = ra.facility_id AND o.order_status = 'Delivered'::text AND COALESCE((o.status_changed_at AT TIME ZONE ra.timezone)::date, o.order_date) >= COALESCE(ra.anchor_date::timestamp without time zone, ra.roast_week_start - '28 days'::interval) AND COALESCE((o.status_changed_at AT TIME ZONE ra.timezone)::date, o.order_date) < ra.roast_week_start), 0::numeric)) + COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id), 0::numeric)
                END AS in_stock_roasted
           FROM recipe_anchor ra
        ), recipe_override AS (
         SELECT dsw.recipe_id,
            dsw.facility_id,
            sum(rwt.target_lbs * dsw.share) AS target_lbs,
            min(rwt.notes) AS notes
           FROM recipe_weekly_targets rwt
             JOIN calc c ON c.facility_id = rwt.facility_id
             JOIN recipe_demand_source dsw ON dsw.source_recipe_id = rwt.recipe_id AND dsw.facility_id = rwt.facility_id AND dsw.share > 0::numeric
          WHERE rwt.week_start = c.roast_week_start
          GROUP BY dsw.recipe_id, dsw.facility_id
        ), recipe_level AS (
         SELECT rf.recipe_id,
            rf.facility_id,
            rf.company_id,
            c.backstock_buffer_pct,
            COALESCE(ris.in_stock_roasted, 0::numeric) AS in_stock_roasted,
            COALESCE(ovr.target_lbs::double precision, ordered.total_ordered, 0::double precision) AS total_ordered,
            COALESCE(roasted.total_roasted, 0::numeric) AS total_roasted,
            COALESCE(NULLIF(rf.retention_factor, 0::numeric), c.retention_rate) AS retention_rate,
            COALESCE(( SELECT avg(rl.charge_weight_lbs) AS avg
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.recipe_id = rf.recipe_id AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) rl), c.charge_weight, 25::numeric) AS effective_charge_weight,
            COALESCE(avg_lbs.avg_weekly_lbs, 0::numeric) AS avg_weekly_lbs,
            ovr.target_lbs AS weekly_target_override
           FROM recipe_facility rf
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN recipe_is ris ON ris.recipe_id = rf.recipe_id AND ris.facility_id = rf.facility_id
             LEFT JOIN recipe_override ovr ON ovr.recipe_id = rf.recipe_id AND ovr.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share) AS total_ordered
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND o.order_status = 'Open'::text) ordered ON true
             LEFT JOIN LATERAL ( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS total_roasted
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl."charged?" = true AND rl.roast_date >= GREATEST(c.roast_week_start, ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'blend'::text AND s.blend_id IN (SELECT ds2.source_recipe_id FROM recipe_demand_source ds2 WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric) AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1)) AND rl.facility_id = rf.facility_id) roasted ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(weekly.lbs), 0::numeric) / 6::numeric AS avg_weekly_lbs
                   FROM ( SELECT date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone) AS wk,
                            sum(od2.quantity * COALESCE(p2.weight_lbs, 0::numeric) * ds2.share) AS lbs
                           FROM order_details od2
                             JOIN orders o2 ON od2.order_id = o2.order_id
                             JOIN products p2 ON od2.product_id = p2.product_id
                             JOIN recipe_demand_source ds2 ON ds2.source_recipe_id = p2.recipe_id AND ds2.recipe_id = rf.recipe_id
                          WHERE o2.facility_id = rf.facility_id AND o2.order_status <> 'Canceled'::text AND COALESCE(o2.production_date, o2.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o2.production_date, o2.order_date) < c.orders_week_start
                          GROUP BY (date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone))) weekly) avg_lbs ON true
          WHERE rf.roast_type = 'Pre-Blend'::text OR NOT (EXISTS ( SELECT 1
                   FROM recipe_components rc
                  WHERE rc.recipe_id = rf.recipe_id))
        ), component_raw AS (
         SELECT rf.recipe_id,
            rf.facility_id,
            rf.company_id,
            rc.coffee_item AS origin_id,
            COALESCE(rc.percentage, 0::numeric) AS percentage,
            c.backstock_buffer_pct,
            COALESCE(NULLIF(rf.retention_factor, 0::numeric), c.retention_rate) AS retention_rate,
            c.charge_weight AS facility_charge_weight,
            COALESCE(ovr.target_lbs, ordered.total_ordered::numeric, 0::numeric) AS recipe_demand,
            COALESCE(ris.in_stock_roasted, 0::numeric) * COALESCE(rc.percentage, 0::numeric) AS this_week_stock,
            COALESCE(component_roasted.lbs, 0::numeric) AS component_roasted,
            COALESCE(charge_w.avg_w, recipe_charge_w.avg_w, origin_charge_w.avg_w, c.charge_weight, 25::numeric) AS component_charge_weight,
            COALESCE(avg_lbs.avg_weekly_lbs, 0::numeric) AS recipe_avg_weekly_lbs,
            ovr.target_lbs AS weekly_target_override,
            ran.anchor_date AS blend_anchor_date,
            COALESCE(op.pool_lbs, 0::numeric) AS origin_pool_lbs,
            comp_count.cc_date,
                CASE
                    WHEN comp_count.cc_date IS NULL THEN NULL::numeric
                    WHEN comp_count.cc_in_current_week THEN GREATEST(0::numeric, comp_count.cc_stock)
                    ELSE GREATEST(0::numeric, COALESCE(comp_count.cc_stock, 0::numeric) + COALESCE(cc_roasted.lbs, 0::numeric) - COALESCE(cc_delivered.lbs, 0::numeric) * COALESCE(rc.percentage, 0::numeric))
                END AS counted_component_stock
           FROM recipe_facility rf
             JOIN recipe_components rc ON rc.recipe_id = rf.recipe_id
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN recipe_is ris ON ris.recipe_id = rf.recipe_id AND ris.facility_id = rf.facility_id
             LEFT JOIN recipe_override ovr ON ovr.recipe_id = rf.recipe_id AND ovr.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share) AS total_ordered
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND o.order_status = 'Open'::text) ordered ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))), 0::numeric) AS lbs
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.roast_date >= GREATEST(c.roast_week_start, ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'blend'::text AND s.blend_id IN (SELECT ds2.source_recipe_id FROM recipe_demand_source ds2 WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric) AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'origin'::text AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1)) AND rl.facility_id = rf.facility_id) component_roasted ON true
             LEFT JOIN LATERAL ( SELECT avg(sub.charge_weight_lbs) AS avg_w
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.recipe_id = rf.recipe_id AND roast_log.origin_id = rc.coffee_item AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) sub) charge_w ON true
             LEFT JOIN LATERAL ( SELECT avg(sub.charge_weight_lbs) AS avg_w
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.recipe_id = rf.recipe_id AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) sub) recipe_charge_w ON true
             LEFT JOIN LATERAL ( SELECT avg(sub.charge_weight_lbs) AS avg_w
                   FROM ( SELECT roast_log.charge_weight_lbs
                           FROM roast_log
                          WHERE roast_log.origin_id = rc.coffee_item AND roast_log.facility_id = rf.facility_id AND roast_log.charge_weight_lbs > 0::numeric
                          ORDER BY roast_log.roast_date DESC
                         LIMIT 5) sub) origin_charge_w ON true
             LEFT JOIN recipe_anchor ran ON ran.recipe_id = rf.recipe_id AND ran.facility_id = rf.facility_id
             LEFT JOIN origin_pool op ON op.facility_id = rf.facility_id AND op.origin_id = rc.coffee_item
             LEFT JOIN LATERAL ( SELECT rsl.lbs_in_stock AS cc_stock,
                    (rsl.created_at AT TIME ZONE c.timezone)::date AS cc_date,
                    (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start AS cc_in_current_week
                   FROM roast_stock_log rsl
                  WHERE rsl.stock_type = 'component'::text AND rsl.blend_id = rf.recipe_id AND rsl.origin_id = rc.coffee_item AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                  ORDER BY rsl.created_at DESC
                 LIMIT 1) comp_count ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))), 0::numeric) AS lbs
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE comp_count.cc_date IS NOT NULL AND rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.facility_id = rf.facility_id AND rl.roast_date >= comp_count.cc_date::timestamp without time zone AND rl.roast_date < c.roast_week_start) cc_roasted ON true
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * (SELECT dsc.share FROM recipe_demand_source dsc WHERE dsc.recipe_id = rf.recipe_id AND dsc.source_recipe_id = p.recipe_id))::numeric AS lbs
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                  WHERE comp_count.cc_date IS NOT NULL AND p.recipe_id IN (SELECT dsc2.source_recipe_id FROM recipe_demand_source dsc2 WHERE dsc2.recipe_id = rf.recipe_id AND dsc2.share > 0::numeric) AND o.facility_id = rf.facility_id AND o.order_status = 'Delivered'::text AND COALESCE((o.status_changed_at AT TIME ZONE c.timezone)::date, o.order_date) >= comp_count.cc_date AND COALESCE((o.status_changed_at AT TIME ZONE c.timezone)::date, o.order_date) < c.roast_week_start) cc_delivered ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(weekly.lbs), 0::numeric) / 6::numeric AS avg_weekly_lbs
                   FROM ( SELECT date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone) AS wk,
                            sum(od2.quantity * COALESCE(p2.weight_lbs, 0::numeric) * ds2.share) AS lbs
                           FROM order_details od2
                             JOIN orders o2 ON od2.order_id = o2.order_id
                             JOIN products p2 ON od2.product_id = p2.product_id
                             JOIN recipe_demand_source ds2 ON ds2.source_recipe_id = p2.recipe_id AND ds2.recipe_id = rf.recipe_id
                          WHERE o2.facility_id = rf.facility_id AND o2.order_status <> 'Canceled'::text AND COALESCE(o2.production_date, o2.order_date) >= (c.orders_week_start - '42 days'::interval) AND COALESCE(o2.production_date, o2.order_date) < c.orders_week_start
                          GROUP BY (date_trunc('week'::text, COALESCE(o2.production_date, o2.order_date)::timestamp with time zone))) weekly) avg_lbs ON true
          WHERE rf.roast_type IS DISTINCT FROM 'Pre-Blend'::text AND (EXISTS ( SELECT 1
                   FROM recipe_components rc2
                  WHERE rc2.recipe_id = rf.recipe_id))
        ), component_alloc AS (
         SELECT cr.recipe_id,
            cr.facility_id,
            cr.company_id,
            cr.origin_id,
            cr.percentage,
            cr.backstock_buffer_pct,
            cr.retention_rate,
            cr.facility_charge_weight,
            cr.recipe_demand,
            cr.this_week_stock,
            cr.component_roasted,
            cr.component_charge_weight,
            cr.recipe_avg_weekly_lbs,
            cr.weekly_target_override,
            cr.origin_pool_lbs,
            cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric AS recipe_buffer_target,
            cr.percentage * (cr.recipe_demand + cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric) AS component_demand_buf,
            cr.percentage * cr.recipe_demand AS component_demand_orders,
                CASE
                    WHEN cr.cc_date IS NOT NULL AND (cr.blend_anchor_date IS NULL OR cr.cc_date >= cr.blend_anchor_date) THEN cr.counted_component_stock
                    ELSE cr.this_week_stock
                END AS effective_stock
           FROM component_raw cr
        ), component_pool AS (
         SELECT ca.recipe_id,
            ca.facility_id,
            ca.company_id,
            ca.origin_id,
            ca.percentage,
            ca.backstock_buffer_pct,
            ca.retention_rate,
            ca.facility_charge_weight,
            ca.recipe_demand,
            ca.this_week_stock,
            ca.component_roasted,
            ca.component_charge_weight,
            ca.recipe_avg_weekly_lbs,
            ca.weekly_target_override,
            ca.origin_pool_lbs,
            ca.recipe_buffer_target,
            ca.component_demand_buf,
            ca.component_demand_orders,
            ca.effective_stock,
            GREATEST(0::numeric, ca.component_demand_buf - ca.effective_stock) AS pool_residual,
            sum(GREATEST(0::numeric, ca.component_demand_buf - ca.effective_stock)) OVER (PARTITION BY ca.company_id, ca.facility_id, ca.origin_id) AS pool_residual_total
           FROM component_alloc ca
        ), component_grant AS (
         SELECT cp.recipe_id,
            cp.facility_id,
            cp.company_id,
            cp.origin_id,
            cp.percentage,
            cp.backstock_buffer_pct,
            cp.retention_rate,
            cp.facility_charge_weight,
            cp.recipe_demand,
            cp.this_week_stock,
            cp.component_roasted,
            cp.component_charge_weight,
            cp.recipe_avg_weekly_lbs,
            cp.weekly_target_override,
            cp.origin_pool_lbs,
            cp.recipe_buffer_target,
            cp.component_demand_buf,
            cp.component_demand_orders,
            cp.effective_stock,
            cp.pool_residual,
            LEAST(cp.pool_residual, COALESCE(cp.origin_pool_lbs * cp.pool_residual / NULLIF(cp.pool_residual_total, 0::numeric), 0::numeric)) AS origin_applied
           FROM component_pool cp
        ), component_split AS (
         SELECT ca.recipe_id,
            ca.facility_id,
            ca.company_id,
            ca.origin_id,
            ca.percentage,
            ca.backstock_buffer_pct,
            ca.retention_rate,
            ca.facility_charge_weight,
            ca.recipe_demand,
            ca.this_week_stock,
            ca.component_roasted,
            ca.component_charge_weight,
            ca.recipe_avg_weekly_lbs,
            ca.weekly_target_override,
            ca.recipe_buffer_target,
            ca.component_demand_buf,
            ca.component_demand_orders,
            ca.effective_stock,
            ca.origin_applied,
            ca.effective_stock + ca.origin_applied AS applied_stock,
            GREATEST(0::numeric, ca.component_demand_buf - ca.effective_stock - ca.origin_applied) AS demand_after_stock
           FROM component_grant ca
        ), component_final AS (
         SELECT cs.recipe_id,
            cs.facility_id,
            cs.company_id,
            cs.origin_id,
            cs.percentage,
            cs.backstock_buffer_pct,
            cs.retention_rate,
            cs.facility_charge_weight,
            cs.recipe_demand,
            cs.this_week_stock,
            cs.component_roasted,
            cs.component_charge_weight,
            cs.recipe_avg_weekly_lbs,
            cs.weekly_target_override,
            cs.recipe_buffer_target,
            cs.component_demand_buf,
            cs.component_demand_orders,
            cs.effective_stock,
            cs.origin_applied,
            cs.applied_stock,
            cs.demand_after_stock,
            LEAST(cs.demand_after_stock, cs.component_roasted) AS applied_roasted,
            GREATEST(0::numeric, cs.demand_after_stock - cs.component_roasted) AS component_remaining,
            GREATEST(0::numeric, cs.component_demand_orders - cs.effective_stock - cs.origin_applied - cs.component_roasted) AS component_remaining_orders_only
           FROM component_split cs
        ), post_blend_recipe AS (
         SELECT cf.recipe_id,
            cf.facility_id,
            cf.company_id,
            max(cf.retention_rate) AS retention_rate,
            max(cf.recipe_demand)::double precision AS total_ordered,
            sum(cf.applied_stock) AS in_stock_roasted,
            sum(cf.applied_roasted) AS total_roasted,
            sum(cf.component_remaining)::double precision AS roasted_left,
            sum(ceil(cf.component_remaining / NULLIF(cf.retention_rate, 0::numeric) / NULLIF(cf.component_charge_weight, 0::numeric)))::double precision AS roasts_remaining,
            max(cf.recipe_avg_weekly_lbs) AS avg_weekly_lbs,
            max(cf.backstock_buffer_pct) AS backstock_buffer_pct,
            max(cf.recipe_buffer_target) AS buffer_target,
            LEAST(max(cf.recipe_buffer_target)::double precision, GREATEST(0::numeric, sum(cf.component_remaining) - sum(cf.component_remaining_orders_only))::double precision) AS buffer_left_calc,
            max(cf.weekly_target_override) AS weekly_target_override
           FROM component_final cf
          GROUP BY cf.recipe_id, cf.facility_id, cf.company_id
        ), unioned AS (
         SELECT rl.recipe_id,
            rl.facility_id,
            rl.company_id,
            rl.in_stock_roasted,
            rl.total_ordered,
            rl.total_roasted,
            GREATEST(0::double precision, rl.total_ordered + (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision - rl.in_stock_roasted::double precision - rl.total_roasted::double precision) AS roasted_left,
            GREATEST(0::double precision, rl.total_ordered + (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision - rl.in_stock_roasted::double precision - rl.total_roasted::double precision) / NULLIF(rl.retention_rate, 0::numeric)::double precision / NULLIF(rl.effective_charge_weight, 0::numeric)::double precision AS roasts_remaining,
            rl.avg_weekly_lbs,
            rl.backstock_buffer_pct,
            rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric AS buffer_target,
            LEAST(GREATEST(0::double precision, rl.total_ordered + (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision - rl.in_stock_roasted::double precision - rl.total_roasted::double precision), (rl.avg_weekly_lbs * rl.backstock_buffer_pct / 100::numeric)::double precision) AS buffer_left,
            rl.weekly_target_override
           FROM recipe_level rl
        UNION ALL
         SELECT pbr.recipe_id,
            pbr.facility_id,
            pbr.company_id,
            pbr.in_stock_roasted,
            pbr.total_ordered,
            pbr.total_roasted,
            pbr.roasted_left,
            pbr.roasts_remaining,
            pbr.avg_weekly_lbs,
            pbr.backstock_buffer_pct,
            pbr.buffer_target,
            pbr.buffer_left_calc AS buffer_left,
            pbr.weekly_target_override
           FROM post_blend_recipe pbr
        )
 SELECT (recipe_id || '-'::text) || facility_id AS roast_blend_id,
    recipe_id,
    facility_id,
    company_id,
    in_stock_roasted,
    total_ordered,
    total_roasted,
    roasted_left,
    roasts_remaining,
    avg_weekly_lbs,
    backstock_buffer_pct,
    buffer_target,
    total_ordered + buffer_target::double precision AS effective_target,
    buffer_left,
    weekly_target_override
   FROM unioned
$function$;

-- ---------------------------------------------------------------------------
-- 4. The two small readers become wrappers
-- ---------------------------------------------------------------------------

-- 🔴 DROPPED, NOT REPLACED: the return type gains coffee_prep, and Postgres
-- will not change a RETURNS TABLE in place. The grant goes with it, so it is
-- re-issued below. Nothing in the database depends on this function -- only
-- the roast page, by RPC name.
drop function if exists public.pack_counted_remaining(text);

create function public.pack_counted_remaining(p_facility_id text)
returns table (
  product_id       text,
  coffee_prep      text,
  counted_at       timestamp with time zone,
  counted_bags     numeric,
  system_bags      numeric,
  variance         numeric,
  bags_still_there numeric
)
language sql
stable
set search_path to 'public', 'pg_temp'
as $function$
  -- The per-product form the roast page reads. One row per product and grind
  -- now, so a caller keying by product alone will take an arbitrary grind --
  -- which is why the page builds its map on (product_id, coffee_prep).
  select sc.product_id, sc.coffee_prep, sc.counted_at, sc.counted_bags,
         sc.system_bags, sc.variance, sc.bags_still_there
    from public.pack_shelf_counts(p_facility_id) sc;
$function$;

comment on function public.pack_counted_remaining(text) is
  'Per-product-and-grind shelf count for the roast page. A thin front on '
  'pack_shelf_counts, which holds the rule.';

revoke all on function public.pack_counted_remaining(text) from public, anon;
grant execute on function public.pack_counted_remaining(text) to authenticated;

create or replace function public.recipe_bagged_applied(p_facility_id text)
returns table (recipe_id text, applied_lbs numeric)
language sql
stable
set search_path to 'public', 'pg_temp'
as $function$
  -- Bagged lbs per recipe. Sums ACROSS grind on purpose: a whole-bean bag and
  -- a ground bag of the same variant are both finished coffee off the same
  -- roasted stock, and the recipe only cares about the weight.
  --
  -- NOT capped at this variant's own demand -- a bag with no matching order is
  -- still finished coffee on a shelf, which is exactly what the backstock
  -- buffer is made of. See 20261029000006 for the arithmetic that settles it.
  select ds.recipe_id,
         sum(sc.bags_still_there
             * (coalesce(p.weight_lbs, 0::numeric)
                / coalesce(nullif((select sz.units_per_case from size sz where sz.size_id = p.size), 0), 1))
             * ds.share) as applied_lbs
    from public.pack_shelf_counts(p_facility_id) sc
    join products p on p.product_id = sc.product_id
    join recipe_demand_source ds on ds.source_recipe_id = p.recipe_id
   where ds.share > 0::numeric
   group by ds.recipe_id;
$function$;

comment on function public.recipe_bagged_applied(text) is
  'Bagged lbs per recipe, from pack_shelf_counts. Sums across grind: the '
  'recipe cares about weight, not how the bag was ground.';

-- ---------------------------------------------------------------------------
-- 5. The key, because an unknown key is denied silently
-- ---------------------------------------------------------------------------

insert into public.permissions
  (permission_id, category, label, description, default_deny_message, is_plan_gated, sort_order, feature_key)
values
  ('pack.plan', 'Inventory', 'See what needs bagging',
   'See the bagging plan: what each product sells per week, what is on the shelf, and how much to bag to cover orders and top the shelf up to the backstock buffer. Read-only -- recording a bagging run is pack.run.',
   'You don''t have permission to do that. Contact your administrator if you need access.',
   true, 49, null)
on conflict (permission_id) do nothing;

-- 🔴 MIRRORED FROM pack.count, NOT HAND-LISTED. The rule is "if you can count
-- the shelf, you can see what the shelf needs", and writing the roles out by
-- hand is how a key and its policy come to admit different sets -- which fails
-- silently in both directions.
insert into public.role_permissions (role_id, permission_id, granted, deny_message)
select rp.role_id, 'pack.plan', rp.granted, rp.deny_message
  from public.role_permissions rp
 where rp.permission_id = 'pack.count'
on conflict (role_id, permission_id) do nothing;

insert into public.plan_permissions (plan_id, permission_id, granted, updated_reason)
select pp.plan_id, 'pack.plan', pp.granted,
       'Mirrors pack.count: the bagging plan is shelf information, same plans as counting the shelf.'
  from public.plan_permissions pp
 where pp.permission_id = 'pack.count'
on conflict (plan_id, permission_id) do nothing;

-- ---------------------------------------------------------------------------
-- 6. Verify
-- ---------------------------------------------------------------------------

do $$
declare
  n          integer;
  txt        text;
  bad        text;
  fac        text;
begin
  -- ---- the column -------------------------------------------------------
  select count(*) into n
    from information_schema.columns
   where table_schema = 'public' and table_name = 'pack_stock_count'
     and column_name = 'coffee_prep' and is_nullable = 'YES' and data_type = 'text';
  if n <> 1 then
    raise exception 'pack_stock_count.coffee_prep is not a nullable text column (found %)', n;
  end if;

  select pg_get_constraintdef(oid) into txt
    from pg_constraint
   where conrelid = 'public.pack_stock_count'::regclass
     and conname = 'pack_stock_count_coffee_prep_known';
  if txt is null or txt not like '%whole_bean%' or txt not like '%ground%' then
    raise exception 'the coffee_prep CHECK is missing or does not name both grinds: %', coalesce(txt, '<none>');
  end if;

  -- A new column inherits the TABLE grant but not a column-level one. There
  -- are no column ACLs here, so this should pass -- it is asserted because the
  -- failure mode is a write that is refused only in production.
  if not (has_column_privilege('authenticated', 'public.pack_stock_count', 'coffee_prep', 'SELECT')
      and has_column_privilege('authenticated', 'public.pack_stock_count', 'coffee_prep', 'INSERT')
      and has_column_privilege('authenticated', 'public.pack_stock_count', 'coffee_prep', 'UPDATE')) then
    raise exception 'authenticated cannot read/write pack_stock_count.coffee_prep';
  end if;

  -- ---- the six copies are gone -----------------------------------------
  -- Every reader goes through pack_shelf_counts now. stock_count_status is
  -- deliberately NOT in this list: it only asks "was anything counted since
  -- <date>", never the newest-per-product rule, so a grind cannot change it.
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into bad
    from pg_proc p
    join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public'
     and p.proname in ('pack_counted_remaining', 'recipe_bagged_applied', 'roast_detail_by_blend')
     and p.prosrc like '%pack_stock_count%';
  if bad is not null then
    raise exception 'these still read pack_stock_count directly instead of pack_shelf_counts: %', bad;
  end if;

  if pg_get_viewdef('public.roast_detail_by_blend'::regclass) like '%pack_stock_count%' then
    raise exception 'the roast_detail_by_blend VIEW still reads pack_stock_count directly';
  end if;

  select count(*) into n
    from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
   where ns.nspname = 'public' and p.proname = 'pack_shelf_counts';
  if n <> 1 then
    raise exception 'expected exactly one pack_shelf_counts, found %', n;
  end if;

  -- ---- the view still runs as the invoker -------------------------------
  -- 🔴 `create or replace view` SILENTLY DROPS security_invoker, and this view
  -- reads every facility's stock. Without it the view runs as its owner, which
  -- is BYPASSRLS, and one tenant sees every other tenant's shelf.
  select count(*) into n
    from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
   where ns.nspname = 'public' and c.relname = 'roast_detail_by_blend'
     and c.reloptions @> array['security_invoker=true'];
  if n <> 1 then
    raise exception 'roast_detail_by_blend lost security_invoker';
  end if;

  -- ---- the grain invariant, on real rows --------------------------------
  -- A product must never come back both unsplit and split. If it does, the
  -- newest-count-decides-the-grain filter is broken and the shelf has just
  -- doubled.
  select string_agg(distinct x.product_id, ', ') into bad
    from (
      select f.facility_id, sc.product_id
        from public.facilities f
        cross join lateral public.pack_shelf_counts(f.facility_id) sc
       group by f.facility_id, sc.product_id
      having count(*) filter (where sc.coffee_prep is null) > 0
         and count(*) filter (where sc.coffee_prep is not null) > 0
    ) x;
  if bad is not null then
    raise exception 'these products return both an unsplit and a split count: %', bad;
  end if;

  -- And no duplicate (product, grind) row, which would mean the distinct on
  -- is not doing its job and a count is being summed with its own history.
  select count(*) into n
    from (
      select f.facility_id, sc.product_id, sc.coffee_prep
        from public.facilities f
        cross join lateral public.pack_shelf_counts(f.facility_id) sc
       group by f.facility_id, sc.product_id, sc.coffee_prep
      having count(*) > 1
    ) x;
  if n > 0 then
    raise exception '% product/grind pairs come back more than once from pack_shelf_counts', n;
  end if;

  -- ---- every rewritten object actually executes -------------------------
  -- The function returns SETOF the view's rowtype, so this also proves the
  -- view's column list did not move.
  select f.facility_id into fac
    from public.facilities f
    join public.pack_stock_count psc on psc.facility_id = f.facility_id
   group by f.facility_id
   order by count(*) desc
   limit 1;
  if fac is null then
    select facility_id into fac from public.facilities order by facility_id limit 1;
  end if;

  -- The roast page reads system_bags and variance off this function now
  -- instead of keeping its own copy of the newest-per-product rule, so their
  -- absence would be a silent fallback to nulls on the count sheet.
  -- 🔴 pg_get_function_result, NOT information_schema.columns. A function's
  -- RETURNS TABLE columns are not table columns and do not appear there, so
  -- that query returns 0 for a perfectly correct function and the assertion
  -- would fail every release.
  txt := pg_get_function_result('public.pack_counted_remaining(text)'::regprocedure);
  select count(*) into n
    from unnest(array['coffee_prep', 'system_bags', 'variance', 'bags_still_there']) as c(name)
   where txt like '%' || c.name || '%';
  if n <> 4 then
    raise exception 'pack_counted_remaining is missing output columns the roast page reads (found % of 4 in %)', n, txt;
  end if;

  perform count(*) from public.pack_counted_remaining(fac);
  perform count(*) from public.recipe_bagged_applied(fac);
  perform count(*) from public.roast_detail_by_blend(fac);
  perform count(*) from public.roast_detail_by_blend;

  -- ---- the key admits exactly what pack.count admits --------------------
  if not exists (select 1 from public.permissions where permission_id = 'pack.plan') then
    raise exception 'pack.plan was not created';
  end if;

  -- 🔴 PARENTHESISED. `A except B union all C except D` parses left to right
  -- as `((A except B) union all C) except D`, which is not a symmetric
  -- difference and would have reported agreement whichever way they differed.
  select string_agg(d.role_id, ', ' order by d.role_id) into bad
    from (
      (select role_id from public.role_permissions where permission_id = 'pack.plan' and granted
       except
       select role_id from public.role_permissions where permission_id = 'pack.count' and granted)
      union all
      (select role_id from public.role_permissions where permission_id = 'pack.count' and granted
       except
       select role_id from public.role_permissions where permission_id = 'pack.plan' and granted)
    ) d(role_id);
  if bad is not null then
    raise exception 'pack.plan and pack.count do not admit the same roles; differ on: %', bad;
  end if;

  -- 🔴 PARENTHESISED. `A except B union all C except D` parses left to right
  -- as `((A except B) union all C) except D`, which is not a symmetric
  -- difference and would have reported agreement whichever way they differed.
  select string_agg(d.plan_id, ', ' order by d.plan_id) into bad
    from (
      (select plan_id from public.plan_permissions where permission_id = 'pack.plan' and granted
       except
       select plan_id from public.plan_permissions where permission_id = 'pack.count' and granted)
      union all
      (select plan_id from public.plan_permissions where permission_id = 'pack.count' and granted
       except
       select plan_id from public.plan_permissions where permission_id = 'pack.plan' and granted)
    ) d(plan_id);
  if bad is not null then
    raise exception 'pack.plan and pack.count do not admit the same plans; differ on: %', bad;
  end if;

  select count(*) into n from public.role_permissions where permission_id = 'pack.plan' and granted;
  raise notice 'pack_shelf_counts is the only reader of pack_stock_count; pack.plan granted to % roles; grain invariant holds', n;
end $$;

commit;
