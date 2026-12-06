-- The roast plan is a weekly ledger.
--
-- Owner, 2026-12-01 to 12-05, on the plan reading boxed and shipped coffee as
-- still available: "if something is marked packed it has been put in a box
-- for a customer. so it comes out of stock (although if we're referring to the
-- stock that was counted then no, because that is a stamp in time, right?) ...
-- think this through for an industry standard roastery and make sure we have
-- it right", then "sometimes the staff may pack directly from coffee that was
-- just roasted and is in a bin ... how do we make it work accurately without
-- such granular data". Settled with him as:
--
--     left to roast = ordered + buffer - stock at the stamp - roasted since
--     ordered       = every order still open
--                   + every order packed, shipped or delivered since the stamp
--
-- Every term is anchored at the same moment, so packing an order, from shelf
-- bags or straight from a bin, moves it from "open" to "packed since the stamp"
-- and leaves "left to roast" where it was: the coffee in the box was already
-- subtracted once, as counted stock or as a roast. Nobody records where a box
-- was filled from. Only new orders, roasting, a count or the buffer move it.
--
-- WHAT WAS WRONG. Demand was Open orders NOW while the bin stock was frozen at
-- the week's start and debited only Delivered orders. An order Packed and not
-- yet Delivered was in neither, so its coffee read as available; anything
-- packed during the week left demand and stayed in stock. Maui Red planned
-- 0 lbs against ~342 lbs of open orders it could not fill (prod, 2026-12-02).
--
-- THE STAMP is where the plan already restarted "roasted since", now used by
-- every term: the roast week's start, or a bin (blend) count taken this week;
-- for a blend component also an origin or component count taken this week.
-- A bin or component count is a moment, not a day, so roasts earlier on a
-- count's day are not added on top of a count that already saw them.
--
-- EVERY PILE AT ONE MOMENT. A recipe's bin, its shelf bags and (on the
-- component path) its coffee line are each counted at their own moment, and
-- nobody records what moves between them: whether a box was filled from shelf
-- bags or straight from the bin, or how much of a roast went into the bin. So
-- the plan reads the piles at one moment and carries the TOTAL from there,
-- with every roast and every pack in it once and one floor at zero:
--   - A counted bin is read with its shelf at the bin's own count (a shelf
--     counted at another moment is rolled to it: what was packed in between
--     is taken off, or added back for a count taken after), then carried to
--     the stamp with the recipe's roasts and packs since. Carried apart, each
--     with its own floor, a pack after both counts came off the bin AND the
--     shelf: bin 40 and shelf 50 counted Monday, 50 packed Tuesday, read 0
--     after the weekly reset (truth 40).
--   - On the component path the coffee line is added, as the count page says
--     the piles add. When the line was counted after the bin, the bin is
--     first carried to the line's count: packs between the two counts come
--     off it, and a roast between them is taken to be in the line (the pile
--     counted after it) unless the counts prove it went into the bin: as much
--     as the packs needed beyond the bin, or as the line was too small to
--     hold. Packs of a source with no count (a container's other child) are
--     filled from those roasts first. That carried bin is floored on its own,
--     so a bin's shortfall never reduces a line counted after it. From the
--     later count on, bin, line and shelf are one sum.
--   - With no bin count, the line is read with its shelf at the line's count.
--     An estimated bin is still not added: it is a roll-forward of the same
--     roasts the line saw.
-- Each of these was a review finding (2026-12-06): a counted line stood in
-- for the recipe's whole stock and its bags vanished; a bin and a line from
-- last week vanished at the weekly reset (left 100, truth 50); a bin from last
-- week next to this week's line carried its roasts twice (left 20, truth 40),
-- then, summed with the line under one floor, lost every roast and paid every
-- pack since its count (left 80, truth 20); and a pack made after a finished
-- count came off twice once a line was recounted (left 60, truth 10). A
-- finished count (20261206000012) records every line, so each would have hit
-- every post-blend recipe. The shelf at a moment is pack_shelf_counts_at_many,
-- which reads the orders once for every moment a facility needs.
--
-- THE LIMIT. A packed order returns to demand only up to the coffee the plan
-- can see (stock at the stamp + roasted since). Beyond that it was filled
-- from coffee the plan never knew about (a blend's bin with no count in the
-- 28-day window, or shelf bags a count missed), so it is left out of both
-- sides rather than invented as demand.
--
-- WHEN COFFEE LEFT STOCK. orders.allocated_at (new) is the moment an order
-- first left Open for Packed, Shipped or Delivered, stamped by trigger. Before
-- this, the only clock was status_changed_at, the LAST change, so a box packed
-- before a count and delivered after it came off the count twice. No backfill:
-- an order already Packed carries its packing time in status_changed_at, and
-- the trigger copies it across when it moves on. Readers use
-- COALESCE(allocated_at, status_changed_at). pack_shelf_counts (the shelf, the
-- pack queue, recipe_bagged_applied) moves to the same clock, and gains an
-- as-of form, pack_shelf_counts_at, which the plan reads at each stamp.
--
-- Measured on prod before the change (2026-12-05 HST, read-only: the new body
-- run as a plain SELECT beside the live one, allocated_at as empty, which is
-- its state on day one). MCR: 33 recipes move, the larger ones
--     Maui Blend Light, Dark   258.3 -> 772.1 each  (395 lbs each of "stock"
--                                                   was coffee boxed or shipped
--                                                   before Thu; 119 packed since)
--     Mahi Pono - Medium       303.7 -> 673.7
--     Flavor                    50.5 -> 373.0
--     Hoala Blend               52.0 -> 149.0
--     Lokelani Blend             0.0 -> 132.5
--     Espresso                 101.2 -> 172.2
-- Social Hour and Social Hour UK move by under 1 lb; Strata does not move.
-- Warm run time for MCR 378 ms -> 471 ms; the plan is a maintained table
-- recomputed on change, so this is paid per change, not per read.
-- Reading every pile at its stamp (2026-12-06) moves two more MCR recipes,
-- both with a component counted on 12-04: Maui Red Rooster stock 10 -> 58
-- (left 28.2 -> 0) and Mahi Pono stock 165 -> 209 (left unchanged, 673.7).
-- Carrying a counted bin and its shelf as one pile (third review, 2026-12-06)
-- moves nothing on MCR today: every recipe reads as it did before it. The body
-- runs in ~240 ms (+~30 ms planning) against 408 ms for the live function
-- (MCR, warm, read-only, timing off): the shelf is read once for all moments,
-- with the date filter before the grind check.
--
-- NOT CHANGED, and why the numbers are still only as good as the counts:
--   - A blend's bin with no count in the 28-day window is estimated from 28
--     days of roasts and shipments, floored at zero (open list 41). MCR counts
--     its single-origin and component bins (six counts on 2026-12-04) but had
--     no blend bin count since 2026-10-25. A bin left blank was not
--     recorded; from 20261206000012 a finished count records it as empty
--     when the counter confirms it, so this estimate stops being reached.
--     🔴 This is the reset that dropped 1596 bags on 2026-11-26: a count
--     older than the window is not filtered, it VANISHES, and the bin falls
--     back to this estimate. Kept on purpose, not fixed here
--     (gotcha_a_windowed_anchor_is_a_reset_not_a_filter).
--   - Shelf bags are a second pile on top of the bin estimate (41b).
--   - stock_count_status keeps its own copy of the bin estimate; it only
--     decides when to nudge for a count.
--   - What moves between two counts of one recipe is attributed by
--     convention, because nobody records it: a roast lands in the pile
--     counted after it unless the counts prove otherwise, and a pack comes
--     off the bin and shelf together. Exact when nothing moves between the
--     counts; otherwise bounded by what moved in that gap, which can be days:
--       . How much of a roast between a bin count and a later line count went
--         into the bin is the least the counts prove. Bin 20, a 100 lb roast,
--         100 packed, line counted 30: stock 30, or 50 if the whole roast
--         went into the bin. Short by at most what the line could hold.
--       . Bags filled from the bin between a bin count and a shelf count are
--         in both counts or neither (41b).
--       . A container's children are summed at the newest child's moment
--         (rehearsed: left 60, truth 40).
--
-- 🔴 The function and shelf bodies are the LIVE definitions read back with
-- pg_get_functiondef on 2026-12-05 and transformed textually, each edit
-- asserted to match exactly once (twice for an edit made in the view and the
-- function alike). The view is the new function body with its two facility
-- filters removed (item 34). New text: the moments CTE and the final select of
-- pack_shelf_counts_at_many, and the bin, shelf and line sums in recipe_is and
-- component_raw; the rest was not retyped.
-- 🔴 pg_get_viewdef DROPS security_invoker, so it is restated.
-- 🔴 roast_plan is a MAINTAINED TABLE: every facility is marked dirty below.

begin;

-- 🔴 A LOCK TIMEOUT. Adding allocated_at and replacing its trigger take ACCESS
-- EXCLUSIVE on public.orders, and replacing roast_detail_by_blend takes it on
-- the view. A statement that cannot get the lock does not wait politely: it
-- queues, and everything behind it queues too. Five seconds, then fail and
-- roll back -- a red release is cheaper than a locked-out roastery
-- (gotcha_charging_a_roast_holds_locks_for_17_seconds).
set local lock_timeout = '5s';

-- ── When an order's coffee left stock ───────────────────────────────────────
alter table public.orders add column if not exists allocated_at timestamptz;

comment on column public.orders.allocated_at is
  'When this order''s coffee left stock: the moment it first moved from Open to Packed, Shipped or Delivered. Set by trg_orders_stamp_allocated_at; cleared if it goes back to Open or is Canceled. NULL on orders that left Open before 2026-12-05 and on imports: readers fall back to status_changed_at.';

create or replace function public.stamp_order_allocated_at()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $fn$
begin
  if new.order_status = any (array['Packed', 'Delivered', 'Shipped']) then
    if tg_op = 'UPDATE' and old.order_status is distinct from new.order_status then
      if old.order_status = any (array['Packed', 'Delivered', 'Shipped']) then
        -- Moving between allocated states (Packed -> Delivered): it left stock
        -- when it was first allocated. An order packed before this trigger
        -- existed has that moment only in its old status_changed_at.
        new.allocated_at := coalesce(old.allocated_at, old.status_changed_at);
      else
        new.allocated_at := now();
      end if;
    end if;
    -- An INSERT already allocated (an import) keeps what it was given: the
    -- moment is unknown, and readers fall back to status_changed_at.
  else
    new.allocated_at := null;
  end if;
  return new;
end
$fn$;

comment on function public.stamp_order_allocated_at() is
  'Trigger: stamps orders.allocated_at when an order first leaves Open for Packed, Shipped or Delivered, carries it across moves between those, clears it on Open or Canceled.';

drop trigger if exists trg_orders_stamp_allocated_at on public.orders;
create trigger trg_orders_stamp_allocated_at
  before insert or update of order_status on public.orders
  for each row execute function public.stamp_order_allocated_at();

-- ── The shelf, as of a moment ───────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.pack_shelf_counts_at_many(p_facility_id text, p_ats timestamp with time zone[])
 RETURNS TABLE(at_moment timestamp with time zone, product_id text, coffee_prep text, counted_bags numeric, system_bags numeric, variance numeric, counted_at timestamp with time zone, bags_still_there numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
  ),
  -- The moments asked for. A NULL moment is now.
  m as (
    select distinct x.at from unnest(p_ats) as x(at)
  ),
  -- 🔴 EVERY UNIT THAT LEFT A COUNTED SHELF, READ ONCE for all the moments,
  -- not once per moment: the plan asks for a shelf at each bin's own count,
  -- and one read per moment cost ~40 ms each at MCR. MATERIALIZED so the
  -- date filter runs before the grind check: grind_matches costs a function
  -- call per line, and MCR has ~7,900 packed lines on counted products but
  -- ~160 in the window (295 ms -> 31 ms for four moments, same figures).
  left_raw as materialized (
    select l.product_id, l.coffee_prep, odp.quantity, a.left_at,
           odp.coffee_prep as order_prep, op.company_id
      from latest l
      join order_details odp on odp.product_id = l.product_id
      join orders op on op.order_id = odp.order_id
      cross join w
      -- When the coffee left stock: allocated_at, else the last
      -- status change, else (an order created already packed,
      -- or an import) its order date's local midnight. That is
      -- the moment the plan's demand gives the same order, so
      -- the shelf and the demand agree on which side of a count
      -- or a stamp it fell. (Review 2026-12-06: comparing days
      -- here and a midnight there read an undated order on the
      -- stamp's day as still on the shelf AND not packed since.)
      -- Its own count's day still does not count: midnight is
      -- before the operator walked the shelf.
      cross join lateral (select coalesce(op.allocated_at, op.status_changed_at,
                                          (op.order_date::timestamp at time zone w.timezone)) as left_at) a
     where op.facility_id = p_facility_id
       and op.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text])
       -- A unit that left before both the count and every moment moves no figure.
       and a.left_at >= least(l.counted_at, (select min(x.at) from unnest(p_ats) as x(at)))
  ),
  left_units as (
    select r.product_id, r.coffee_prep, r.quantity, r.left_at
      from left_raw r
     -- 🔴 A SPLIT COUNT ONLY PAYS FOR ITS OWN GRIND. A ground
     -- count must not be reduced by whole-bean orders; they
     -- came off the other row. An unsplit count still pays for
     -- everything, because it counted everything.
     -- 🔴 ONE HELPER, because the rule has four cases and
     -- getting any of them wrong silently mis-deducts a shelf.
     -- See public.grind_matches: a null shelf row counted
     -- everything; a legacy class-only row still compares by
     -- class; a blank order prep IS whole bean; otherwise the
     -- grinds compare by name.
     where public.grind_matches(r.order_prep, r.coffee_prep, r.company_id)
  )
  select m.at,
         l.product_id,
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
         -- The bags that are STILL THERE at the moment: counted, less what
         -- has left since the count.
         greatest(0::numeric, l.counted_bags - coalesce(sum(u.quantity * case
                          -- Left between the count and the moment: no longer there.
                          -- 🔴 A TIMESTAMP, NOT A DATE. Comparing calendar days
                          -- subtracted every qualifying order that shipped on
                          -- the count's OWN day, including the ones that left
                          -- hours BEFORE the operator walked the shelf -- bags
                          -- the count never saw, deducted a second time.
                          when u.left_at >= l.counted_at
                           and (m.at is null or u.left_at < m.at)
                            then 1
                          -- 🔴 A COUNT TAKEN AFTER THE MOMENT IS ROLLED BACK TO IT.
                          -- What left between the moment and the count was still on
                          -- the shelf at the moment. Taking the later count as it is
                          -- read those bags as gone at the moment while the plan kept
                          -- their orders in "packed since the stamp" demand
                          -- (review 2026-12-06: bin counted 9:00, 10 bags packed
                          -- 9:30, shelf counted empty 9:40 -> 10 lbs short).
                          when m.at is not null and m.at < l.counted_at
                           and u.left_at >= m.at
                           and u.left_at < l.counted_at
                            then -1
                          else 0 end)::numeric, 0::numeric)) as bags_still_there
    from latest l
    cross join m
    left join left_units u
      on u.product_id = l.product_id
     and u.coffee_prep is not distinct from l.coffee_prep
   group by m.at, l.product_id, l.coffee_prep, l.counted_bags, l.system_bags, l.variance, l.counted_at;
$function$
;

revoke all on function public.pack_shelf_counts_at_many(text, timestamp with time zone[]) from public;
grant execute on function public.pack_shelf_counts_at_many(text, timestamp with time zone[]) to authenticated, service_role;

comment on function public.pack_shelf_counts_at_many(text, timestamp with time zone[]) is
  'Counted shelf bags still there as of each moment in p_ats, one row per moment, product and grind: the newest count, less units Packed, Shipped or Delivered between the count and the moment (when the coffee left stock: allocated_at, else status_changed_at, else the order date''s local midnight, as the plan''s demand reads it). A NULL moment is now. A count taken after the moment is rolled back to it: units that left between the moment and the count are added back. Reads the orders once for all the moments.';

-- The shelf as of one moment: the same rule, one moment.
CREATE OR REPLACE FUNCTION public.pack_shelf_counts_at(p_facility_id text, p_at timestamp with time zone)
 RETURNS TABLE(product_id text, coffee_prep text, counted_bags numeric, system_bags numeric, variance numeric, counted_at timestamp with time zone, bags_still_there numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select s.product_id, s.coffee_prep, s.counted_bags, s.system_bags, s.variance, s.counted_at, s.bags_still_there
    from public.pack_shelf_counts_at_many(p_facility_id, array[p_at]) s;
$function$
;

revoke all on function public.pack_shelf_counts_at(text, timestamp with time zone) from public;
grant execute on function public.pack_shelf_counts_at(text, timestamp with time zone) to authenticated, service_role;

comment on function public.pack_shelf_counts_at(text, timestamp with time zone) is
  'Counted shelf bags still there as of p_at (NULL = now): pack_shelf_counts_at_many for one moment.';

-- One definition: the live shelf is the as-of shelf at "now".
CREATE OR REPLACE FUNCTION public.pack_shelf_counts(p_facility_id text)
 RETURNS TABLE(product_id text, coffee_prep text, counted_bags numeric, system_bags numeric, variance numeric, counted_at timestamp with time zone, bags_still_there numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select * from public.pack_shelf_counts_at(p_facility_id, null);
$function$;

-- ── The view ────────────────────────────────────────────────────────────────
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
            anchor.anchor_at,
            anchor.in_current_week,
            anchor.counted_sources,
                CASE
                    WHEN anchor.in_current_week THEN anchor.anchor_at
                    ELSE c.roast_week_start::timestamp without time zone
                END AS stamp_at
           FROM recipe_facility rf
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(x.lbs_in_stock * ds.share) AS anchor_stock,
                    max(x.counted_on) AS anchor_date,
                    max(x.counted_at) AS anchor_at,
                    bool_or(x.counted_on >= c.roast_week_start) AS in_current_week,
                    array_agg(ds.source_recipe_id) AS counted_sources
                   FROM recipe_demand_source ds
                     JOIN LATERAL ( SELECT rsl.lbs_in_stock,
                            (rsl.created_at AT TIME ZONE c.timezone)::date AS counted_on,
                            (rsl.created_at AT TIME ZONE c.timezone) AS counted_at
                           FROM roast_stock_log rsl
                          WHERE rsl.stock_type = 'blend'::text AND rsl.blend_id = ds.source_recipe_id AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                          ORDER BY rsl.created_at DESC
                         LIMIT 1) x ON true
                  WHERE ds.recipe_id = rf.recipe_id AND ds.share > 0::numeric) anchor ON true
        ), component_stamp AS (
         -- The component path's stamp, the same expression component_raw
         -- uses, lifted out so the shelf can be read at it.
         SELECT rf.recipe_id,
            rf.facility_id,
            rc.coffee_item AS origin_id,
            cst.t,
            ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'component'::text AND s.blend_id = rf.recipe_id AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval) ORDER BY s.created_at DESC LIMIT 1) AS cc_at
           FROM recipe_facility rf
             JOIN recipe_components rc ON rc.recipe_id = rf.recipe_id
             JOIN calc c ON c.facility_id = rf.facility_id
             CROSS JOIN LATERAL ( SELECT GREATEST(c.roast_week_start, ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'blend'::text AND s.blend_id IN (SELECT ds2.source_recipe_id FROM recipe_demand_source ds2 WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric) AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'origin'::text AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'component'::text AND s.blend_id = rf.recipe_id AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1)) AS t) cst
          WHERE rf.roast_type IS DISTINCT FROM 'Pre-Blend'::text AND (EXISTS ( SELECT 1
                   FROM recipe_components rc2
                  WHERE rc2.recipe_id = rf.recipe_id))
        ), shelf_stamp AS (
         SELECT recipe_anchor.facility_id, recipe_anchor.stamp_at
           FROM recipe_anchor
        UNION
         SELECT recipe_anchor.facility_id, recipe_anchor.anchor_at
           FROM recipe_anchor
          WHERE recipe_anchor.anchor_at IS NOT NULL
        UNION
         SELECT component_stamp.facility_id, component_stamp.t
           FROM component_stamp
        UNION
         SELECT cs.facility_id, cs.cc_at
           FROM component_stamp cs
             JOIN recipe_anchor ra ON ra.recipe_id = cs.recipe_id AND ra.facility_id = cs.facility_id
          WHERE cs.cc_at IS NOT NULL AND ra.anchor_at IS NULL
        ), shelf_counts AS MATERIALIZED (
         -- 🔴 THE SHELF AT EACH MOMENT A PILE IS READ AT, not once at the
         -- week's start: each stamp, each counted bin's own count, and a
         -- coffee line's count when its recipe's bin has none. Bags have
         -- to be read at the same moment as the pile they sit beside, or
         -- the bags packed in between are on the shelf and out of the
         -- other pile, or off both. One read of the orders per facility,
         -- for every moment at once.
         SELECT s.facility_id,
            s.stamp_at,
            sc.product_id,
            sc.coffee_prep,
            sc.counted_bags,
            sc.counted_at,
            sc.bags_still_there
           FROM shelf_stamp s
             JOIN calc c ON c.facility_id = s.facility_id
             JOIN ( SELECT fm.facility_id,
                    m.at_moment,
                    m.product_id,
                    m.coffee_prep,
                    m.counted_bags,
                    m.counted_at,
                    m.bags_still_there
                   FROM ( SELECT s2.facility_id,
                            array_agg(DISTINCT (s2.stamp_at AT TIME ZONE c2.timezone)) AS ats
                           FROM shelf_stamp s2
                             JOIN calc c2 ON c2.facility_id = s2.facility_id
                          GROUP BY s2.facility_id) fm
                     CROSS JOIN LATERAL public.pack_shelf_counts_at_many(fm.facility_id, fm.ats) m(at_moment, product_id, coffee_prep, counted_bags, system_bags, variance, counted_at, bags_still_there)) sc ON sc.facility_id = s.facility_id AND sc.at_moment = (s.stamp_at AT TIME ZONE c.timezone)
        ), recipe_is AS (
         -- 🔴 A COUNTED BIN AND ITS SHELF ARE ONE PILE, read at the bin's
         -- count and carried to the stamp with every roast and every pack
         -- under ONE floor. Nobody records whether a box was filled from
         -- shelf bags or straight from the bin, so a pack comes off the
         -- two together, once. Carried apart, each with its own floor, a
         -- count from last week took every pack since off the bin AND off
         -- the shelf: bin 40 and shelf 50 counted Monday, 50 packed
         -- Tuesday, read 0 after the weekly reset (truth 40). A bin with
         -- no count in the window is still estimated, and its shelf read
         -- at the stamp (41, 41b). OFFSET 0 keeps bin_net computed once:
         -- pulled up, its roast and pack sums ran once per reference.
         SELECT x.recipe_id,
            x.facility_id,
                CASE
                    WHEN x.anchor_at IS NOT NULL THEN GREATEST(0::numeric, x.bin_net + x.shelf_at_anchor)
                    ELSE GREATEST(0::numeric, x.bin_net) + x.in_stock_shelf
                END AS in_stock_roasted,
            GREATEST(0::numeric, x.bin_net) AS in_stock_bin,
            x.shelf_at_anchor,
            x.stamp_at
           FROM ( SELECT ra.recipe_id,
            ra.facility_id,
            ra.anchor_at,
                COALESCE(ra.anchor_stock, 0::numeric) + COALESCE(( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS sum
                       FROM roast_log rl
                         JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                      WHERE rlr.recipe_id = ra.recipe_id AND rl.facility_id = ra.facility_id AND rl."charged?" = true AND rl.roast_date >= COALESCE(ra.anchor_at, ra.roast_week_start - '28 days'::interval) AND rl.roast_date < ra.stamp_at), 0::numeric) - COALESCE(( SELECT sum(od.roasted_weight * (SELECT dsd.share FROM recipe_demand_source dsd WHERE dsd.recipe_id = ra.recipe_id AND dsd.source_recipe_id = p.recipe_id))::numeric AS sum
                       FROM order_details od
                         JOIN orders o ON od.order_id = o.order_id
                         JOIN products p ON od.product_id = p.product_id
                      WHERE p.recipe_id IN (SELECT dsd2.source_recipe_id FROM recipe_demand_source dsd2 WHERE dsd2.recipe_id = ra.recipe_id AND dsd2.share > 0::numeric) AND o.facility_id = ra.facility_id AND o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text]) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE ra.timezone), o.order_date::timestamp without time zone) >= COALESCE(ra.anchor_at, ra.roast_week_start - '28 days'::interval) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE ra.timezone), o.order_date::timestamp without time zone) < ra.stamp_at), 0::numeric) AS bin_net,
                COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id AND b.stamp_at = ra.stamp_at), 0::numeric)
                AS in_stock_shelf,
                COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id AND b.stamp_at = ra.anchor_at), 0::numeric)
                AS shelf_at_anchor,
            ra.stamp_at
           FROM recipe_anchor ra
         OFFSET 0) x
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
            COALESCE(ovr.target_lbs::double precision, COALESCE(ordered.total_open, 0::double precision) + LEAST(COALESCE(ordered.total_left_since, 0::double precision), (COALESCE(ris.in_stock_roasted, 0::numeric) + COALESCE(roasted.total_roasted, 0::numeric))::double precision)) AS total_ordered,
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
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status = 'Open'::text) AS total_open, sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status <> 'Open'::text) AS total_left_since
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND (o.order_status = 'Open'::text OR (o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text]) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE c.timezone), o.order_date::timestamp without time zone) >= COALESCE(ris.stamp_at, c.roast_week_start::timestamp without time zone)))) ordered ON true
             LEFT JOIN LATERAL ( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS total_roasted
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl."charged?" = true AND rl.roast_date >= COALESCE(ris.stamp_at, c.roast_week_start::timestamp without time zone) AND rl.facility_id = rf.facility_id) roasted ON true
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
            COALESCE(ovr.target_lbs, ordered.total_open::numeric, 0::numeric) AS recipe_demand,
            CASE WHEN ovr.target_lbs IS NULL THEN COALESCE(ordered.total_left_since::numeric, 0::numeric) ELSE 0::numeric END AS recipe_left_since,
                CASE
                    WHEN ran.anchor_at IS NOT NULL THEN GREATEST(0::numeric, COALESCE(rc.percentage, 0::numeric) * (COALESCE(ran.anchor_stock, 0::numeric) + COALESCE(ris.shelf_at_anchor, 0::numeric)) + pile_roasts.since_bin - COALESCE(rc.percentage, 0::numeric) * pile_packs.since_bin)
                    ELSE (COALESCE(ris.in_stock_bin, 0::numeric) + COALESCE(comp_shelf.lbs, 0::numeric)) * COALESCE(rc.percentage, 0::numeric)
                END AS this_week_stock,
            COALESCE(component_roasted.lbs, 0::numeric) AS component_roasted,
            COALESCE(charge_w.avg_w, recipe_charge_w.avg_w, origin_charge_w.avg_w, c.charge_weight, 25::numeric) AS component_charge_weight,
            COALESCE(avg_lbs.avg_weekly_lbs, 0::numeric) AS recipe_avg_weekly_lbs,
            ovr.target_lbs AS weekly_target_override,
            ran.anchor_date AS blend_anchor_date,
            COALESCE(op.pool_lbs, 0::numeric) AS origin_pool_lbs,
            comp_count.cc_date,
                CASE
                    WHEN comp_count.cc_date IS NULL THEN NULL::numeric
                    ELSE GREATEST(0::numeric, COALESCE(comp_count.cc_stock, 0::numeric) + pile.bin_carried + pile_roasts.since_both - COALESCE(rc.percentage, 0::numeric) * pile_packs.since_both)
                END AS counted_component_stock,
            comp_count.cc_date IS NOT NULL AND (ran.anchor_date IS NULL OR comp_count.cc_date >= ran.anchor_date
                 OR (comp_count.cc_in_current_week AND COALESCE(ran.in_current_week, false))) AS use_component_count
           FROM recipe_facility rf
             JOIN recipe_components rc ON rc.recipe_id = rf.recipe_id
             JOIN calc c ON c.facility_id = rf.facility_id
             CROSS JOIN LATERAL ( SELECT GREATEST(c.roast_week_start, ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'blend'::text AND s.blend_id IN (SELECT ds2.source_recipe_id FROM recipe_demand_source ds2 WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric) AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'origin'::text AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'component'::text AND s.blend_id = rf.recipe_id AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1)) AS t) cst
             LEFT JOIN recipe_is ris ON ris.recipe_id = rf.recipe_id AND ris.facility_id = rf.facility_id
             LEFT JOIN recipe_override ovr ON ovr.recipe_id = rf.recipe_id AND ovr.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status = 'Open'::text) AS total_open, sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status <> 'Open'::text) AS total_left_since
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND (o.order_status = 'Open'::text OR (o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text]) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE c.timezone), o.order_date::timestamp without time zone) >= cst.t))) ordered ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))), 0::numeric) AS lbs
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.roast_date >= cst.t AND rl.facility_id = rf.facility_id) component_roasted ON true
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
             LEFT JOIN LATERAL ( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS lbs
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = rf.facility_id AND b.stamp_at = cst.t) comp_shelf ON true
             LEFT JOIN LATERAL ( SELECT rsl.lbs_in_stock AS cc_stock,
                    (rsl.created_at AT TIME ZONE c.timezone)::date AS cc_date,
                    (rsl.created_at AT TIME ZONE c.timezone) AS cc_at,
                    (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start AS cc_in_current_week
                   FROM roast_stock_log rsl
                  WHERE rsl.stock_type = 'component'::text AND rsl.blend_id = rf.recipe_id AND rsl.origin_id = rc.coffee_item AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                  ORDER BY rsl.created_at DESC
                 LIMIT 1) comp_count ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(q.lbs) FILTER (WHERE q.roast_date >= ran.anchor_at AND q.roast_date < comp_count.cc_at), 0::numeric) AS between_counts,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.roast_date >= GREATEST(comp_count.cc_at, ran.anchor_at)), 0::numeric) AS since_both,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.roast_date >= ran.anchor_at), 0::numeric) AS since_bin
                   FROM ( SELECT rl.roast_date,
                            rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric)) AS lbs
                           FROM roast_log rl
                             JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                          WHERE (ran.anchor_at IS NOT NULL OR comp_count.cc_at IS NOT NULL) AND rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.facility_id = rf.facility_id AND rl.roast_date >= LEAST(ran.anchor_at, comp_count.cc_at) AND rl.roast_date < cst.t) q) pile_roasts ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= ran.anchor_at AND q.left_at < comp_count.cc_at AND q.source_recipe_id = ANY (ran.counted_sources)), 0::numeric) AS between_counted,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= ran.anchor_at AND q.left_at < comp_count.cc_at AND NOT q.source_recipe_id = ANY (ran.counted_sources)), 0::numeric) AS between_uncounted,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= GREATEST(comp_count.cc_at, ran.anchor_at)), 0::numeric) AS since_both,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= ran.anchor_at), 0::numeric) AS since_bin
                   FROM ( SELECT COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE c.timezone), o.order_date::timestamp without time zone) AS left_at,
                            p.recipe_id AS source_recipe_id,
                            (od.roasted_weight * (SELECT dsc.share FROM recipe_demand_source dsc WHERE dsc.recipe_id = rf.recipe_id AND dsc.source_recipe_id = p.recipe_id))::numeric AS lbs
                           FROM order_details od
                             JOIN orders o ON od.order_id = o.order_id
                             JOIN products p ON od.product_id = p.product_id
                          WHERE (ran.anchor_at IS NOT NULL OR comp_count.cc_at IS NOT NULL) AND p.recipe_id IN (SELECT dsc2.source_recipe_id FROM recipe_demand_source dsc2 WHERE dsc2.recipe_id = rf.recipe_id AND dsc2.share > 0::numeric) AND o.facility_id = rf.facility_id AND o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text])) q
                  WHERE q.left_at >= LEAST(ran.anchor_at, comp_count.cc_at) AND q.left_at < cst.t) pile_packs ON true
             LEFT JOIN LATERAL ( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS lbs
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                      WHERE ran.anchor_at IS NULL AND ds.share > 0::numeric AND b.facility_id = rf.facility_id AND b.stamp_at = comp_count.cc_at) comp_shelf_cc ON true
             CROSS JOIN LATERAL ( SELECT b.bin_at_count,
                    b.packs_between,
                    b.roasts_between,
                    GREATEST(0::numeric, b.bin_at_count + LEAST(b.roasts_between, GREATEST(0::numeric, b.packs_between - b.bin_at_count, b.roasts_between - COALESCE(comp_count.cc_stock, 0::numeric))) - b.packs_between) AS bin_carried
                   FROM ( SELECT
                                CASE
                                    WHEN ran.anchor_at IS NOT NULL THEN COALESCE(rc.percentage, 0::numeric) * (COALESCE(ran.anchor_stock, 0::numeric) + COALESCE(ris.shelf_at_anchor, 0::numeric))
                                    ELSE COALESCE(rc.percentage, 0::numeric) * COALESCE(comp_shelf_cc.lbs, 0::numeric)
                                END AS bin_at_count,
                            COALESCE(rc.percentage, 0::numeric) * pile_packs.between_counted AS packs_between,
                            pile_roasts.between_counts - LEAST(pile_roasts.between_counts, COALESCE(rc.percentage, 0::numeric) * pile_packs.between_uncounted) AS roasts_between) b) pile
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
            cr.recipe_demand + COALESCE(LEAST(cr.recipe_left_since, ((CASE WHEN cr.use_component_count THEN cr.counted_component_stock ELSE cr.this_week_stock END) + cr.component_roasted) / NULLIF(cr.percentage, 0::numeric)), 0::numeric) AS recipe_demand,
            cr.this_week_stock,
            cr.component_roasted,
            cr.component_charge_weight,
            cr.recipe_avg_weekly_lbs,
            cr.weekly_target_override,
            cr.origin_pool_lbs,
            cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric AS recipe_buffer_target,
            cr.percentage * (cr.recipe_demand + cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric) + LEAST(cr.percentage * cr.recipe_left_since, (CASE WHEN cr.use_component_count THEN cr.counted_component_stock ELSE cr.this_week_stock END) + cr.component_roasted) AS component_demand_buf,
            cr.percentage * cr.recipe_demand + LEAST(cr.percentage * cr.recipe_left_since, (CASE WHEN cr.use_component_count THEN cr.counted_component_stock ELSE cr.this_week_stock END) + cr.component_roasted) AS component_demand_orders,
                CASE
                    WHEN cr.use_component_count THEN cr.counted_component_stock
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

;

-- ── The function (roast_plan is built from this) ────────────────────────────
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
            anchor.anchor_at,
            anchor.in_current_week,
            anchor.counted_sources,
                CASE
                    WHEN anchor.in_current_week THEN anchor.anchor_at
                    ELSE c.roast_week_start::timestamp without time zone
                END AS stamp_at
           FROM recipe_facility rf
             JOIN calc c ON c.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(x.lbs_in_stock * ds.share) AS anchor_stock,
                    max(x.counted_on) AS anchor_date,
                    max(x.counted_at) AS anchor_at,
                    bool_or(x.counted_on >= c.roast_week_start) AS in_current_week,
                    array_agg(ds.source_recipe_id) AS counted_sources
                   FROM recipe_demand_source ds
                     JOIN LATERAL ( SELECT rsl.lbs_in_stock,
                            (rsl.created_at AT TIME ZONE c.timezone)::date AS counted_on,
                            (rsl.created_at AT TIME ZONE c.timezone) AS counted_at
                           FROM roast_stock_log rsl
                          WHERE rsl.stock_type = 'blend'::text AND rsl.blend_id = ds.source_recipe_id AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                          ORDER BY rsl.created_at DESC
                         LIMIT 1) x ON true
                  WHERE ds.recipe_id = rf.recipe_id AND ds.share > 0::numeric) anchor ON true
        ), component_stamp AS (
         -- The component path's stamp, the same expression component_raw
         -- uses, lifted out so the shelf can be read at it.
         SELECT rf.recipe_id,
            rf.facility_id,
            rc.coffee_item AS origin_id,
            cst.t,
            ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'component'::text AND s.blend_id = rf.recipe_id AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval) ORDER BY s.created_at DESC LIMIT 1) AS cc_at
           FROM recipe_facility rf
             JOIN recipe_components rc ON rc.recipe_id = rf.recipe_id
             JOIN calc c ON c.facility_id = rf.facility_id
             CROSS JOIN LATERAL ( SELECT GREATEST(c.roast_week_start, ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'blend'::text AND s.blend_id IN (SELECT ds2.source_recipe_id FROM recipe_demand_source ds2 WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric) AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'origin'::text AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'component'::text AND s.blend_id = rf.recipe_id AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1)) AS t) cst
          WHERE rf.roast_type IS DISTINCT FROM 'Pre-Blend'::text AND (EXISTS ( SELECT 1
                   FROM recipe_components rc2
                  WHERE rc2.recipe_id = rf.recipe_id))
        ), shelf_stamp AS (
         SELECT recipe_anchor.facility_id, recipe_anchor.stamp_at
           FROM recipe_anchor
        UNION
         SELECT recipe_anchor.facility_id, recipe_anchor.anchor_at
           FROM recipe_anchor
          WHERE recipe_anchor.anchor_at IS NOT NULL
        UNION
         SELECT component_stamp.facility_id, component_stamp.t
           FROM component_stamp
        UNION
         SELECT cs.facility_id, cs.cc_at
           FROM component_stamp cs
             JOIN recipe_anchor ra ON ra.recipe_id = cs.recipe_id AND ra.facility_id = cs.facility_id
          WHERE cs.cc_at IS NOT NULL AND ra.anchor_at IS NULL
        ), shelf_counts AS MATERIALIZED (
         -- 🔴 THE SHELF AT EACH MOMENT A PILE IS READ AT, not once at the
         -- week's start: each stamp, each counted bin's own count, and a
         -- coffee line's count when its recipe's bin has none. Bags have
         -- to be read at the same moment as the pile they sit beside, or
         -- the bags packed in between are on the shelf and out of the
         -- other pile, or off both. One read of the orders per facility,
         -- for every moment at once.
         SELECT s.facility_id,
            s.stamp_at,
            sc.product_id,
            sc.coffee_prep,
            sc.counted_bags,
            sc.counted_at,
            sc.bags_still_there
           FROM shelf_stamp s
             JOIN calc c ON c.facility_id = s.facility_id
             JOIN ( SELECT fm.facility_id,
                    m.at_moment,
                    m.product_id,
                    m.coffee_prep,
                    m.counted_bags,
                    m.counted_at,
                    m.bags_still_there
                   FROM ( SELECT s2.facility_id,
                            array_agg(DISTINCT (s2.stamp_at AT TIME ZONE c2.timezone)) AS ats
                           FROM shelf_stamp s2
                             JOIN calc c2 ON c2.facility_id = s2.facility_id
                          GROUP BY s2.facility_id) fm
                     CROSS JOIN LATERAL public.pack_shelf_counts_at_many(fm.facility_id, fm.ats) m(at_moment, product_id, coffee_prep, counted_bags, system_bags, variance, counted_at, bags_still_there)) sc ON sc.facility_id = s.facility_id AND sc.at_moment = (s.stamp_at AT TIME ZONE c.timezone)
        ), recipe_is AS (
         -- 🔴 A COUNTED BIN AND ITS SHELF ARE ONE PILE, read at the bin's
         -- count and carried to the stamp with every roast and every pack
         -- under ONE floor. Nobody records whether a box was filled from
         -- shelf bags or straight from the bin, so a pack comes off the
         -- two together, once. Carried apart, each with its own floor, a
         -- count from last week took every pack since off the bin AND off
         -- the shelf: bin 40 and shelf 50 counted Monday, 50 packed
         -- Tuesday, read 0 after the weekly reset (truth 40). A bin with
         -- no count in the window is still estimated, and its shelf read
         -- at the stamp (41, 41b). OFFSET 0 keeps bin_net computed once:
         -- pulled up, its roast and pack sums ran once per reference.
         SELECT x.recipe_id,
            x.facility_id,
                CASE
                    WHEN x.anchor_at IS NOT NULL THEN GREATEST(0::numeric, x.bin_net + x.shelf_at_anchor)
                    ELSE GREATEST(0::numeric, x.bin_net) + x.in_stock_shelf
                END AS in_stock_roasted,
            GREATEST(0::numeric, x.bin_net) AS in_stock_bin,
            x.shelf_at_anchor,
            x.stamp_at
           FROM ( SELECT ra.recipe_id,
            ra.facility_id,
            ra.anchor_at,
                COALESCE(ra.anchor_stock, 0::numeric) + COALESCE(( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS sum
                       FROM roast_log rl
                         JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                      WHERE rlr.recipe_id = ra.recipe_id AND rl.facility_id = ra.facility_id AND rl."charged?" = true AND rl.roast_date >= COALESCE(ra.anchor_at, ra.roast_week_start - '28 days'::interval) AND rl.roast_date < ra.stamp_at), 0::numeric) - COALESCE(( SELECT sum(od.roasted_weight * (SELECT dsd.share FROM recipe_demand_source dsd WHERE dsd.recipe_id = ra.recipe_id AND dsd.source_recipe_id = p.recipe_id))::numeric AS sum
                       FROM order_details od
                         JOIN orders o ON od.order_id = o.order_id
                         JOIN products p ON od.product_id = p.product_id
                      WHERE p.recipe_id IN (SELECT dsd2.source_recipe_id FROM recipe_demand_source dsd2 WHERE dsd2.recipe_id = ra.recipe_id AND dsd2.share > 0::numeric) AND o.facility_id = ra.facility_id AND o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text]) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE ra.timezone), o.order_date::timestamp without time zone) >= COALESCE(ra.anchor_at, ra.roast_week_start - '28 days'::interval) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE ra.timezone), o.order_date::timestamp without time zone) < ra.stamp_at), 0::numeric) AS bin_net,
                COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id AND b.stamp_at = ra.stamp_at), 0::numeric)
                AS in_stock_shelf,
                COALESCE(( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS sum
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = ra.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = ra.facility_id AND b.stamp_at = ra.anchor_at), 0::numeric)
                AS shelf_at_anchor,
            ra.stamp_at
           FROM recipe_anchor ra
         OFFSET 0) x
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
            COALESCE(ovr.target_lbs::double precision, COALESCE(ordered.total_open, 0::double precision) + LEAST(COALESCE(ordered.total_left_since, 0::double precision), (COALESCE(ris.in_stock_roasted, 0::numeric) + COALESCE(roasted.total_roasted, 0::numeric))::double precision)) AS total_ordered,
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
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status = 'Open'::text) AS total_open, sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status <> 'Open'::text) AS total_left_since
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND (o.order_status = 'Open'::text OR (o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text]) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE c.timezone), o.order_date::timestamp without time zone) >= COALESCE(ris.stamp_at, c.roast_week_start::timestamp without time zone)))) ordered ON true
             LEFT JOIN LATERAL ( SELECT sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))) AS total_roasted
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl."charged?" = true AND rl.roast_date >= COALESCE(ris.stamp_at, c.roast_week_start::timestamp without time zone) AND rl.facility_id = rf.facility_id) roasted ON true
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
            COALESCE(ovr.target_lbs, ordered.total_open::numeric, 0::numeric) AS recipe_demand,
            CASE WHEN ovr.target_lbs IS NULL THEN COALESCE(ordered.total_left_since::numeric, 0::numeric) ELSE 0::numeric END AS recipe_left_since,
                CASE
                    WHEN ran.anchor_at IS NOT NULL THEN GREATEST(0::numeric, COALESCE(rc.percentage, 0::numeric) * (COALESCE(ran.anchor_stock, 0::numeric) + COALESCE(ris.shelf_at_anchor, 0::numeric)) + pile_roasts.since_bin - COALESCE(rc.percentage, 0::numeric) * pile_packs.since_bin)
                    ELSE (COALESCE(ris.in_stock_bin, 0::numeric) + COALESCE(comp_shelf.lbs, 0::numeric)) * COALESCE(rc.percentage, 0::numeric)
                END AS this_week_stock,
            COALESCE(component_roasted.lbs, 0::numeric) AS component_roasted,
            COALESCE(charge_w.avg_w, recipe_charge_w.avg_w, origin_charge_w.avg_w, c.charge_weight, 25::numeric) AS component_charge_weight,
            COALESCE(avg_lbs.avg_weekly_lbs, 0::numeric) AS recipe_avg_weekly_lbs,
            ovr.target_lbs AS weekly_target_override,
            ran.anchor_date AS blend_anchor_date,
            COALESCE(op.pool_lbs, 0::numeric) AS origin_pool_lbs,
            comp_count.cc_date,
                CASE
                    WHEN comp_count.cc_date IS NULL THEN NULL::numeric
                    ELSE GREATEST(0::numeric, COALESCE(comp_count.cc_stock, 0::numeric) + pile.bin_carried + pile_roasts.since_both - COALESCE(rc.percentage, 0::numeric) * pile_packs.since_both)
                END AS counted_component_stock,
            comp_count.cc_date IS NOT NULL AND (ran.anchor_date IS NULL OR comp_count.cc_date >= ran.anchor_date
                 OR (comp_count.cc_in_current_week AND COALESCE(ran.in_current_week, false))) AS use_component_count
           FROM recipe_facility rf
             JOIN recipe_components rc ON rc.recipe_id = rf.recipe_id
             JOIN calc c ON c.facility_id = rf.facility_id
             CROSS JOIN LATERAL ( SELECT GREATEST(c.roast_week_start, ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'blend'::text AND s.blend_id IN (SELECT ds2.source_recipe_id FROM recipe_demand_source ds2 WHERE ds2.recipe_id = rf.recipe_id AND ds2.share > 0::numeric) AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'origin'::text AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND (s.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1), ( SELECT (s.created_at AT TIME ZONE c.timezone) FROM roast_stock_log s WHERE s.stock_type = 'component'::text AND s.blend_id = rf.recipe_id AND s.origin_id = rc.coffee_item AND s.facility_id = rf.facility_id AND ((s.created_at AT TIME ZONE c.timezone))::date >= c.roast_week_start ORDER BY s.created_at DESC LIMIT 1)) AS t) cst
             LEFT JOIN recipe_is ris ON ris.recipe_id = rf.recipe_id AND ris.facility_id = rf.facility_id
             LEFT JOIN recipe_override ovr ON ovr.recipe_id = rf.recipe_id AND ovr.facility_id = rf.facility_id
             LEFT JOIN LATERAL ( SELECT sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status = 'Open'::text) AS total_open, sum(od.roasted_weight * ds.share) FILTER (WHERE o.order_status <> 'Open'::text) AS total_left_since
                   FROM order_details od
                     JOIN orders o ON od.order_id = o.order_id
                     JOIN products p ON od.product_id = p.product_id
                     JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                  WHERE o.facility_id = rf.facility_id AND (o.order_status = 'Open'::text OR (o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text]) AND COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE c.timezone), o.order_date::timestamp without time zone) >= cst.t))) ordered ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric))), 0::numeric) AS lbs
                   FROM roast_log rl
                     JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                  WHERE rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.roast_date >= cst.t AND rl.facility_id = rf.facility_id) component_roasted ON true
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
             LEFT JOIN LATERAL ( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS lbs
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                      WHERE ds.share > 0::numeric AND b.facility_id = rf.facility_id AND b.stamp_at = cst.t) comp_shelf ON true
             LEFT JOIN LATERAL ( SELECT rsl.lbs_in_stock AS cc_stock,
                    (rsl.created_at AT TIME ZONE c.timezone)::date AS cc_date,
                    (rsl.created_at AT TIME ZONE c.timezone) AS cc_at,
                    (rsl.created_at AT TIME ZONE c.timezone)::date >= c.roast_week_start AS cc_in_current_week
                   FROM roast_stock_log rsl
                  WHERE rsl.stock_type = 'component'::text AND rsl.blend_id = rf.recipe_id AND rsl.origin_id = rc.coffee_item AND rsl.facility_id = rf.facility_id AND (rsl.created_at AT TIME ZONE c.timezone)::date >= (c.roast_week_start - '28 days'::interval)
                  ORDER BY rsl.created_at DESC
                 LIMIT 1) comp_count ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(q.lbs) FILTER (WHERE q.roast_date >= ran.anchor_at AND q.roast_date < comp_count.cc_at), 0::numeric) AS between_counts,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.roast_date >= GREATEST(comp_count.cc_at, ran.anchor_at)), 0::numeric) AS since_both,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.roast_date >= ran.anchor_at), 0::numeric) AS since_bin
                   FROM ( SELECT rl.roast_date,
                            rl.roasted_weight * (rlr.lbs_allocated / NULLIF(rl.charge_weight_lbs, 0::numeric)) AS lbs
                           FROM roast_log rl
                             JOIN roast_log_recipes rlr ON rlr.roast_log_id = rl.roast_log_id
                          WHERE (ran.anchor_at IS NOT NULL OR comp_count.cc_at IS NOT NULL) AND rlr.recipe_id = rf.recipe_id AND rl.origin_id = rc.coffee_item AND rl."charged?" = true AND rl.facility_id = rf.facility_id AND rl.roast_date >= LEAST(ran.anchor_at, comp_count.cc_at) AND rl.roast_date < cst.t) q) pile_roasts ON true
             LEFT JOIN LATERAL ( SELECT COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= ran.anchor_at AND q.left_at < comp_count.cc_at AND q.source_recipe_id = ANY (ran.counted_sources)), 0::numeric) AS between_counted,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= ran.anchor_at AND q.left_at < comp_count.cc_at AND NOT q.source_recipe_id = ANY (ran.counted_sources)), 0::numeric) AS between_uncounted,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= GREATEST(comp_count.cc_at, ran.anchor_at)), 0::numeric) AS since_both,
                    COALESCE(sum(q.lbs) FILTER (WHERE q.left_at >= ran.anchor_at), 0::numeric) AS since_bin
                   FROM ( SELECT COALESCE((COALESCE(o.allocated_at, o.status_changed_at) AT TIME ZONE c.timezone), o.order_date::timestamp without time zone) AS left_at,
                            p.recipe_id AS source_recipe_id,
                            (od.roasted_weight * (SELECT dsc.share FROM recipe_demand_source dsc WHERE dsc.recipe_id = rf.recipe_id AND dsc.source_recipe_id = p.recipe_id))::numeric AS lbs
                           FROM order_details od
                             JOIN orders o ON od.order_id = o.order_id
                             JOIN products p ON od.product_id = p.product_id
                          WHERE (ran.anchor_at IS NOT NULL OR comp_count.cc_at IS NOT NULL) AND p.recipe_id IN (SELECT dsc2.source_recipe_id FROM recipe_demand_source dsc2 WHERE dsc2.recipe_id = rf.recipe_id AND dsc2.share > 0::numeric) AND o.facility_id = rf.facility_id AND o.order_status = ANY (ARRAY['Packed'::text, 'Delivered'::text, 'Shipped'::text])) q
                  WHERE q.left_at >= LEAST(ran.anchor_at, comp_count.cc_at) AND q.left_at < cst.t) pile_packs ON true
             LEFT JOIN LATERAL ( SELECT sum(b.bags_still_there * (COALESCE(p.weight_lbs, 0::numeric) / COALESCE(NULLIF(( SELECT sz.units_per_case
                               FROM size sz
                              WHERE sz.size_id = p.size), 0), 1)::numeric) * ds.share) AS lbs
                       FROM shelf_counts b
                         JOIN products p ON p.product_id = b.product_id
                         JOIN recipe_demand_source ds ON ds.source_recipe_id = p.recipe_id AND ds.recipe_id = rf.recipe_id
                      WHERE ran.anchor_at IS NULL AND ds.share > 0::numeric AND b.facility_id = rf.facility_id AND b.stamp_at = comp_count.cc_at) comp_shelf_cc ON true
             CROSS JOIN LATERAL ( SELECT b.bin_at_count,
                    b.packs_between,
                    b.roasts_between,
                    GREATEST(0::numeric, b.bin_at_count + LEAST(b.roasts_between, GREATEST(0::numeric, b.packs_between - b.bin_at_count, b.roasts_between - COALESCE(comp_count.cc_stock, 0::numeric))) - b.packs_between) AS bin_carried
                   FROM ( SELECT
                                CASE
                                    WHEN ran.anchor_at IS NOT NULL THEN COALESCE(rc.percentage, 0::numeric) * (COALESCE(ran.anchor_stock, 0::numeric) + COALESCE(ris.shelf_at_anchor, 0::numeric))
                                    ELSE COALESCE(rc.percentage, 0::numeric) * COALESCE(comp_shelf_cc.lbs, 0::numeric)
                                END AS bin_at_count,
                            COALESCE(rc.percentage, 0::numeric) * pile_packs.between_counted AS packs_between,
                            pile_roasts.between_counts - LEAST(pile_roasts.between_counts, COALESCE(rc.percentage, 0::numeric) * pile_packs.between_uncounted) AS roasts_between) b) pile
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
            cr.recipe_demand + COALESCE(LEAST(cr.recipe_left_since, ((CASE WHEN cr.use_component_count THEN cr.counted_component_stock ELSE cr.this_week_stock END) + cr.component_roasted) / NULLIF(cr.percentage, 0::numeric)), 0::numeric) AS recipe_demand,
            cr.this_week_stock,
            cr.component_roasted,
            cr.component_charge_weight,
            cr.recipe_avg_weekly_lbs,
            cr.weekly_target_override,
            cr.origin_pool_lbs,
            cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric AS recipe_buffer_target,
            cr.percentage * (cr.recipe_demand + cr.recipe_avg_weekly_lbs * cr.backstock_buffer_pct / 100::numeric) + LEAST(cr.percentage * cr.recipe_left_since, (CASE WHEN cr.use_component_count THEN cr.counted_component_stock ELSE cr.this_week_stock END) + cr.component_roasted) AS component_demand_buf,
            cr.percentage * cr.recipe_demand + LEAST(cr.percentage * cr.recipe_left_since, (CASE WHEN cr.use_component_count THEN cr.counted_component_stock ELSE cr.this_week_stock END) + cr.component_roasted) AS component_demand_orders,
                CASE
                    WHEN cr.use_component_count THEN cr.counted_component_stock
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
$function$
;


-- ── Make the maintained table recompute ─────────────────────────────────────
do $$
declare n integer;
begin
  insert into public.roast_plan_dirty (facility_id, reason)
  select f.facility_id, 'the roast plan is a weekly ledger'
    from public.facilities f;
  get diagnostics n = row_count;
  raise notice 'roast_plan marked dirty for % facilities', n;
end $$;

-- ── Verify what this migration did, in both bodies ──────────────────────────
-- Can only pass or only raise: it asserts what was just written.
do $$
declare
  v_view  text := pg_get_viewdef('public.roast_detail_by_blend'::regclass, true);
  v_fn    text := pg_get_functiondef('public.roast_detail_by_blend(text)'::regprocedure);
  v_shelf text := pg_get_functiondef('public.pack_shelf_counts(text)'::regprocedure);
  v_at    text := pg_get_functiondef('public.pack_shelf_counts_at(text, timestamp with time zone)'::regprocedure);
  v_many  text := pg_get_functiondef('public.pack_shelf_counts_at_many(text, timestamp with time zone[])'::regprocedure);
  v       text;
  n       integer;
begin
  foreach v in array array[v_view, v_fn] loop
    if position('order_status = ''Delivered''::text' in v) > 0 then
      raise exception 'a stock debit still takes Delivered orders only';
    end if;
    select count(*) into n from regexp_matches(v, '''Packed''::text, ''Delivered''::text, ''Shipped''::text', 'g');
    if n <> 4 then
      raise exception 'expected the allocated set 4 times (recipe debit, both demands, component debit), found %', n;
    end if;
    if position('ra.in_current_week THEN' in v) > 0 or position('cc_in_current_week THEN' in v) > 0 then
      raise exception 'a this-week stock branch survived: the stock is no longer frozen at one stamp';
    end if;
    select count(*) into n from regexp_matches(v, 'total_left_since', 'g');
    if n < 4 then
      raise exception 'packed-since-the-stamp demand is missing or unlimited (found % references)', n;
    end if;
    if position('pack_shelf_counts_at_many(' in v) = 0 then
      raise exception 'the plan does not read the shelf as of its moments in one pass';
    end if;
    if position('b.stamp_at = ra.stamp_at' in v) = 0 or position('b.stamp_at = cst.t' in v) = 0
       or position('b.stamp_at = ra.anchor_at' in v) = 0 or position('b.stamp_at = comp_count.cc_at' in v) = 0 then
      raise exception 'a pile is read beside a shelf taken at another moment';
    end if;
    if position('use_component_count' in v) = 0 or position('comp_shelf.lbs' in v) = 0 then
      raise exception 'a counted component still stands in for the recipe''s whole stock';
    end if;
    if position('GREATEST(0::numeric, x.bin_net + x.shelf_at_anchor)' in v) = 0
       or position('x.in_stock_bin + x.in_stock_shelf' in v) > 0 then
      raise exception 'a counted bin and its shelf are still carried apart, each with its own floor';
    end if;
    if position('(COALESCE(ris.in_stock_bin, 0::numeric) + COALESCE(comp_shelf.lbs, 0::numeric))' in v) = 0 then
      raise exception 'an uncounted bin on the component path lost its shelf at the row''s stamp';
    end if;
    if position('COALESCE(rc.percentage, 0::numeric) * (COALESCE(ran.anchor_stock, 0::numeric) + COALESCE(ris.shelf_at_anchor, 0::numeric))' in v) = 0 then
      raise exception 'a counted recipe bin is not read with its shelf at its own count';
    end if;
    if position('GREATEST(comp_count.cc_at, ran.anchor_at)' in v) = 0
       or position('LEAST(ran.anchor_at, comp_count.cc_at)' in v) = 0
       or position('pile.bin_carried' in v) = 0 or position('between_uncounted' in v) = 0 then
      raise exception 'a roast or a pack between the bin count and the component count is in both piles, or in neither';
    end if;
    if position('cc_delivered' in v) > 0 or position('cc_roasted' in v) > 0 then
      raise exception 'the bin and the coffee line are still one sum with one floor across their counts';
    end if;
    if position('ris.stamp_at) THEN GREATEST' in v) > 0 then
      raise exception 'the bin is still added by its stamp, not by its count';
    end if;
    if position('cr.cc_date IS NOT NULL AND (cr.blend_anchor_date IS NULL' in v) > 0 then
      raise exception 'the old either-or stock choice survived';
    end if;
    if position('allocated_at' in v) = 0 then
      raise exception 'the plan does not read when coffee left stock';
    end if;
  end loop;

  if position('pack_shelf_counts_at(p_facility_id, null)' in v_shelf) = 0 then
    raise exception 'pack_shelf_counts is not the as-of shelf at now';
  end if;
  if position('pack_shelf_counts_at_many(p_facility_id, array[p_at])' in v_at) = 0 then
    raise exception 'pack_shelf_counts_at is not the many-moment shelf at one moment';
  end if;
  if position('m.at < l.counted_at' in v_many) = 0 then
    raise exception 'a shelf count taken after the moment is not rolled back to it';
  end if;
  if position('allocated_at' in v_many) = 0 or position('p_ats' in v_many) = 0 then
    raise exception 'pack_shelf_counts_at_many lost its clock or its moments';
  end if;
  if position('(op.order_date::timestamp at time zone w.timezone)' in v_many) = 0
     or position('at time zone w.timezone)::date end' in v_many) > 0 then
    raise exception 'an undated order is compared by day on the shelf and by midnight in demand';
  end if;

  if has_function_privilege('anon', 'public.pack_shelf_counts_at(text, timestamp with time zone)', 'EXECUTE')
     or has_function_privilege('anon', 'public.pack_shelf_counts_at_many(text, timestamp with time zone[])', 'EXECUTE') then
    raise exception 'a shelf-as-of function is executable by anon';
  end if;
  if not has_function_privilege('authenticated', 'public.pack_shelf_counts_at(text, timestamp with time zone)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'public.pack_shelf_counts_at_many(text, timestamp with time zone[])', 'EXECUTE') then
    raise exception 'a shelf-as-of function is not executable by signed-in users';
  end if;

  if not exists (select 1 from pg_trigger
                  where tgrelid = 'public.orders'::regclass and tgname = 'trg_orders_stamp_allocated_at'
                    and not tgisinternal and tgenabled = 'O') then
    raise exception 'the allocated_at trigger is missing or disabled';
  end if;

  if (select c.reloptions from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
       where ns.nspname = 'public' and c.relname = 'roast_detail_by_blend') is distinct from ARRAY['security_invoker=true'] then
    raise exception 'the view lost security_invoker';
  end if;

  raise notice 'verified: one stamp per term, packed since the stamp is demand (limited), a counted bin read with its shelf at its count and carried under one floor, the coffee line beside it, allocated_at read and stamped, grants and security_invoker intact';
end $$;

commit;
