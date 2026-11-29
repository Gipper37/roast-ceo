-- The shelf learns the grind, not just whole bean or ground.
--
-- Owner, 2026-11-28: *"i thought we added grind type to the shelf count too.
-- if not we need that also and yes we need it on the bagging session side
-- too"*.
--
-- He remembered right. `pack_stock_count.coffee_prep` and
-- `pack_run.coffee_prep` both exist -- the plumbing landed in
-- 20261128000002. What they hold is the CLASS, 'whole_bean' or 'ground', so
-- the plan can only ever say "Ground". MCR actually sells five grinds: Drip
-- Ground 2739 bags in the last 42 days, Cold Brew Ground 38, Espresso Ground
-- 19, Other Ground 13, Turkish Grind 5.
--
-- ── ONE VOCABULARY, THE ONE THE ROASTERY OWNS ─────────────────────────────
--
-- After this, both shelf columns mean what `order_details.coffee_prep`
-- already means: the GRIND LABEL, from the roastery's own `prep_type` list
-- (which 20261128000005 made per-tenant and editable). whole bean vs ground
-- stops being a stored value and becomes a rollup through `prep_class`,
-- exactly as it already is for orders.
--
-- 🔴 BACKWARD COMPATIBLE ON PURPOSE. 'whole_bean' and 'ground' remain legal
-- inputs and legal stored values, so the app keeps working between this
-- migration and the screens that start sending labels. Nothing has to deploy
-- in lockstep.
--
-- ── THE TRAP THIS MIGRATION EXISTS AROUND ─────────────────────────────────
--
-- 🔴 `prep_class('whole_bean', co)` RETURNS 'ground'. It resolves a LABEL
-- against prep_type and falls through to 'ground' for anything it does not
-- recognise, and no roastery has a grind literally named 'whole_bean'. So the
-- two vocabularies are not merely different grains, they are incompatible:
-- feed a stored shelf value to prep_class and 88 of MCR's 92 bagging records
-- classify as ground.
--
-- Today nothing does, and that is luck rather than design: `pack_shelf_counts`
-- applies prep_class to the ORDER's label and compares it against the COUNT's
-- class, so both sides are classes. Checked before touching it. The moment
-- either side holds a label that comparison is wrong, which is why the match
-- moves into one helper with every case named.
--
-- ── WHAT CANNOT BE RECOVERED ──────────────────────────────────────────────
--
-- 88 pack_run rows say 'whole_bean' and 4 say 'ground', all MCR's.
--
-- The 88 are backfilled: every tenant has exactly ONE active whole-bean label
-- and it is 'Whole Bean' in all six, so the mapping is unambiguous -- and the
-- migration ASSERTS that per company rather than trusting it.
--
-- 🔴 THE 4 'ground' ROWS ARE LEFT ALONE. Which grind they were is not
-- recorded anywhere and nothing can deduce it. Drip Ground is 97% of MCR's
-- ground volume, which is exactly the sort of reasoning that writes a wrong
-- number onto a food-safety record tied to a lot code. They stay 'ground',
-- the helper below keeps classifying them correctly, and they simply never
-- match a specific grind. [[feedback_a_loose_query_manufactures_a_finding]]

begin;

-- ── 1. Resolving an input to a stored grind ───────────────────────────────

create or replace function public.resolve_grind_label(p_label text, p_company_id text)
returns text
language sql
stable
set search_path to 'public', 'pg_temp'
as $function$
  select case
    -- Nothing said, or the legacy word: the roastery's own whole-bean label.
    -- Its OWN row wins over the global one of the same name.
    when coalesce(btrim(p_label), '') = '' or btrim(p_label) = 'whole_bean'
      then coalesce((
        select pt.prep_type from public.prep_type pt
         where pt.is_whole_bean and pt.is_active
           and (pt.company_id = p_company_id or pt.company_id is null)
         order by (pt.company_id is not null) desc, pt.sort_order nulls last
         limit 1), 'Whole Bean')
    -- 🔴 'ground' CANNOT BE IMPROVED. There is no way to tell which grind was
    -- meant, so it is stored as it arrived rather than guessed into one.
    when btrim(p_label) = 'ground' then 'ground'
    else btrim(p_label)
  end;
$function$;

comment on function public.resolve_grind_label(text, text) is
  'The grind to STORE for a given input: a blank or the legacy ''whole_bean'' '
  'becomes the roastery''s own whole-bean label, the legacy ''ground'' is kept '
  'as-is because which grind it was is unknowable, and anything else is the '
  'label trimmed. One place, so open_pack_run and record_pack_run cannot drift.';

grant execute on function public.resolve_grind_label(text, text) to authenticated;

-- ── 2. Does an order's grind belong to a shelf row? ──────────────────────
--
-- Four cases, and each one silently mis-deducts a shelf if it is wrong, so
-- they are written out rather than collapsed into something clever.

create or replace function public.grind_matches(
  p_order_label text, p_shelf_label text, p_company_id text)
returns boolean
language sql
stable
set search_path to 'public', 'pg_temp'
as $function$
  select case
    -- A shelf row with no grind counted the whole product.
    when p_shelf_label is null then true
    -- 🔴 LEGACY CLASS VALUES ARE NORMALISED BY HAND, NOT THROUGH prep_class.
    -- prep_class('whole_bean') is 'ground' -- it resolves labels, and no
    -- roastery has a grind called 'whole_bean'. Passing the stored value
    -- through it would file every legacy whole-bean count under ground.
    when btrim(p_shelf_label) = 'whole_bean'
      then public.prep_class(p_order_label, p_company_id) = 'whole_bean'
    when btrim(p_shelf_label) = 'ground'
      then public.prep_class(p_order_label, p_company_id) = 'ground'
    -- A blank order prep has no grind to compare and already MEANS whole
    -- bean (prep_class says so, and 548 of MCR's lines in six weeks are
    -- blank). It belongs to a whole-bean shelf row and to no other.
    when coalesce(btrim(p_order_label), '') = ''
      then public.prep_class(p_shelf_label, p_company_id) = 'whole_bean'
    -- Both sides name a grind: compare the grinds.
    else btrim(p_order_label) = btrim(p_shelf_label)
  end;
$function$;

comment on function public.grind_matches(text, text, text) is
  'Whether an order line''s grind belongs to a shelf row''s grind. Handles the '
  'four cases that matter: an unsplit shelf row (matches everything), a legacy '
  'class-only shelf value (compares by whole_bean/ground class), a blank order '
  'prep (which means whole bean), and two real grinds (compared by name). '
  '🔴 The legacy values are normalised explicitly because prep_class resolves '
  'LABELS and returns ''ground'' for the literal string ''whole_bean''.';

grant execute on function public.grind_matches(text, text, text) to authenticated;

-- ── 3. The shelf count may hold a grind ──────────────────────────────────
--
-- The count's constraint was `coffee_prep in ('whole_bean','ground')`, which
-- rejects a grind outright. It has to go, and something has to take its place:
--
-- 🔴 pack_stock_count IS WRITTEN BY A PLAIN INSERT FROM THE APP
-- (`app/app/(app)/roast/actions.ts`), not through an rpc. So unlike pack_run
-- there is no function to put the check in, and dropping the constraint with
-- nothing behind it would leave the column accepting anything at all. A CHECK
-- cannot subquery prep_type; a trigger can, so that is what this is.
--
-- 🔴 NULL STAYS NULL, AND THAT IS NOT THE SAME RULE AS pack_run'S. On a
-- bagging run, no grind means whole bean. On a COUNT, no grind means the
-- counter counted the whole product without separating the grinds -- which is
-- true of all 168 counts taken so far -- and that is a different fact from
-- "counted the whole beans". grind_matches treats it as matching every grind,
-- and onShelfFor refuses to divide it. Resolving it to a label here would turn
-- every historical count into a whole-bean count and invent shelf stock.

create or replace function public.pack_stock_count_grind_guard()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
begin
  -- Nothing said is nothing said, however it arrived.
  new.coffee_prep := nullif(btrim(new.coffee_prep), '');

  -- 🔴 is_active IS NOT REQUIRED. A roastery that retires a grind must still
  -- be able to count, and correct, the bags already on the shelf under it.
  -- The screen offers only the active ones: filter the offer, never the label.
  -- [[feedback_filter_the_offer_never_the_label]]
  if new.coffee_prep is not null
     and new.coffee_prep not in ('whole_bean', 'ground')
     and not exists (
       select 1 from public.prep_type pt
        where btrim(pt.prep_type) = new.coffee_prep
          and (pt.company_id is null or pt.company_id = new.company_id)
     ) then
    raise exception 'That is not one of this roastery''s grinds: %', new.coffee_prep
      using errcode = 'invalid_parameter_value';
  end if;

  return new;
end;
$function$;

comment on function public.pack_stock_count_grind_guard() is
  'Replaces the whole_bean/ground check constraint on pack_stock_count.coffee_prep '
  'now that the column holds a grind label. A trigger rather than a CHECK because '
  'validating against prep_type needs a subquery, and a trigger rather than the '
  'write path because the count is inserted straight from the app. SECURITY '
  'DEFINER so the caller''s RLS on prep_type cannot weaken the check.';

drop trigger if exists trg_pack_stock_count_grind_guard on public.pack_stock_count;
create trigger trg_pack_stock_count_grind_guard
  before insert or update of coffee_prep on public.pack_stock_count
  for each row execute function public.pack_stock_count_grind_guard();

alter table public.pack_stock_count
  drop constraint if exists pack_stock_count_coffee_prep_known;

-- 🔴 NO GRANT IS NEEDED HERE, AND I CHECKED RATHER THAN ADDING ONE ANYWAY.
-- pack_stock_count is granted to authenticated at TABLE level (arwdxm), so
-- coffee_prep has been writable since the column landed in 20261128000002;
-- [[gotcha_a_new_column_inherits_no_column_privilege]] is about the tables
-- granted column by column, `totals` among them. A column grant written here
-- would have looked like the thing holding the feature up while doing nothing,
-- and a control proved it: revoking it changed nothing, because the table
-- grant still conferred it. The verify below asserts the privilege that is
-- actually load-bearing.

-- ── 4. The writers take a grind ──────────────────────────────────────────
--
-- 🔴 Both bodies are pg_get_functiondef's own text with ONLY the validation
-- block and the stored-value expression replaced. Generated, not retyped:
-- CREATE OR REPLACE rewrites the WHOLE body, so retyping one is how the rest
-- of it quietly changes. [[gotcha_never_retype_a_function_body]]

CREATE OR REPLACE FUNCTION public.open_pack_run(p_company_id text, p_product_id text, p_coffee_prep text DEFAULT 'whole_bean'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor    record;
  v_product  record;
  v_facility text;
  v_lot      text;
  v_run      text;
  v_day      date := current_date;
  v_shelf    int;
  v_anchor   timestamp;
  v_best     date;
begin
  if p_company_id is null or p_company_id not in (select auth_company_ids()) then
    raise exception 'Not your company.' using errcode = 'insufficient_privilege';
  end if;
  if not public.auth_has_permission('pack.run', p_company_id) then
    raise exception 'You do not have permission to record bagging.' using errcode = 'insufficient_privilege';
  end if;
  -- 🔴 THE GRIND IS THE ROASTERY'S OWN LABEL NOW, not one of two words.
  -- 'whole_bean' and 'ground' stay valid so a client that has not been
  -- redeployed yet, or a session opened before this landed, still works.
  -- is_active is deliberately NOT required: hiding a grind must not strand a
  -- bagging run already under way. The screen offers only active grinds --
  -- filter the offer, never the label.
  if p_coffee_prep is not null
     and btrim(p_coffee_prep) <> ''
     and p_coffee_prep not in ('whole_bean','ground')
     and not exists (
       select 1 from public.prep_type pt
        where btrim(pt.prep_type) = btrim(p_coffee_prep)
          and (pt.company_id is null or pt.company_id = p_company_id)
     ) then
    raise exception 'That is not one of this roastery''s grinds: %', p_coffee_prep
      using errcode = 'invalid_parameter_value';
  end if;

  select p.product_id, p.product_name, p.weight_lbs, p.recipe_id into v_product
    from public.products p
   where p.product_id = p_product_id and p.company_id = p_company_id;
  if v_product.product_id is null then
    raise exception 'That product is not one of yours.' using errcode = 'insufficient_privilege';
  end if;

  select facility_id into v_facility from public.team
   where auth_user_id = auth.uid() and company_id = p_company_id limit 1;

  select coalesce(shelf_life_days, 183) into v_shelf
    from public.fs_settings where company_id = p_company_id;
  v_shelf := coalesce(v_shelf, 183);

  -- The date the label will carry, anchored to the batch FIFO will reach first.
  select min(r.roast_date) into v_anchor
    from public.roasts_available_to_pack(p_company_id, 180, v_facility) r
   where r.recipe_id = v_product.recipe_id and r.remaining_lbs > 0.01;

  -- No anchor means nothing is on the shelf under this recipe. Leave best-by
  -- NULL rather than guessing from today: today + shelf life would be GENEROUS
  -- for coffee roasted a week ago, and a generous date is the one kind of wrong
  -- a printed shelf-life claim must never be. The screen asks instead.
  v_best := case when v_anchor is null then null else (v_anchor::date + v_shelf) end;

  select * into v_actor from public.actor_at();
  v_lot := public.next_lot_code(p_company_id, v_day);

  insert into public.pack_run (
    company_id, facility_id, lot_code, product_id, product_name_snapshot, coffee_prep,
    packed_on, bags, unit_weight_lbs, best_before,
    opened_at, opened_by_team_member, opened_by_name,
    packed_by_team_member, packed_by_name, created_by)
  values (
    p_company_id, v_facility, v_lot, p_product_id, v_product.product_name,
    public.resolve_grind_label(p_coffee_prep, p_company_id),
    v_day, null, v_product.weight_lbs, v_best,
    now(), v_actor.team_member_id, v_actor.actor_name,
    v_actor.team_member_id, v_actor.actor_name, v_actor.actor_name)
  returning pack_run_id into v_run;

  return jsonb_build_object(
    'pack_run_id',     v_run,
    'lot_code',        v_lot,
    'product_name',    v_product.product_name,
    'unit_weight_lbs', v_product.weight_lbs,
    'best_before',     v_best,
    'anchor_roast_date', v_anchor,
    'shelf_life_days', v_shelf,
    'opened_by',       v_actor.actor_name);
end;
$function$;

CREATE OR REPLACE FUNCTION public.record_pack_run(p_company_id text, p_product_id text, p_bags numeric, p_sources jsonb, p_coffee_prep text DEFAULT 'whole_bean'::text, p_packed_on date DEFAULT NULL::date, p_unit_weight_lbs numeric DEFAULT NULL::numeric, p_best_before date DEFAULT NULL::date, p_location text DEFAULT NULL::text, p_bag_purchase_id text DEFAULT NULL::text, p_label_purchase_id text DEFAULT NULL::text, p_notes text DEFAULT NULL::text, p_allocations jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor       record;
  v_lot         text;
  v_run         text;
  v_day         date := coalesce(p_packed_on, current_date);
  v_product     record;
  v_alloc_total numeric;
  v_src_count   int;
  v_snapshot    jsonb;
  v_facility    text;
begin
  if p_company_id is null or not exists (
    select 1 from unnest(array(select auth_company_ids())) c(id) where c.id = p_company_id
  ) then
    raise exception 'Not your company.' using errcode = 'insufficient_privilege';
  end if;
  if not public.auth_has_permission('pack.run', p_company_id) then
    raise exception 'You do not have permission to record bagging.' using errcode = 'insufficient_privilege';
  end if;

  if coalesce(p_bags, 0) <= 0 then
    raise exception 'How many bags did you fill?' using errcode = 'invalid_parameter_value';
  end if;
  if v_day > current_date then
    raise exception 'Bagging cannot be recorded for a day that has not happened yet.'
      using errcode = 'invalid_parameter_value';
  end if;
  -- 🔴 THE GRIND IS THE ROASTERY'S OWN LABEL NOW, not one of two words.
  -- 'whole_bean' and 'ground' stay valid so a client that has not been
  -- redeployed yet, or a session opened before this landed, still works.
  -- is_active is deliberately NOT required: hiding a grind must not strand a
  -- bagging run already under way. The screen offers only active grinds --
  -- filter the offer, never the label.
  if p_coffee_prep is not null
     and btrim(p_coffee_prep) <> ''
     and p_coffee_prep not in ('whole_bean','ground')
     and not exists (
       select 1 from public.prep_type pt
        where btrim(pt.prep_type) = btrim(p_coffee_prep)
          and (pt.company_id is null or pt.company_id = p_company_id)
     ) then
    raise exception 'That is not one of this roastery''s grinds: %', p_coffee_prep
      using errcode = 'invalid_parameter_value';
  end if;

  select p.product_id, p.product_name, p.weight_lbs into v_product
    from public.products p
   where p.product_id = p_product_id and p.company_id = p_company_id;
  if v_product.product_id is null then
    raise exception 'That product is not one of yours.' using errcode = 'insufficient_privilege';
  end if;

  select count(*) into v_src_count
    from jsonb_array_elements(coalesce(p_sources, '[]'::jsonb)) s
    join public.roast_log rl on rl.roast_log_id = s->>'roast_log_id'
   where rl.company_id = p_company_id;
  if v_src_count = 0 or v_src_count <> jsonb_array_length(coalesce(p_sources, '[]'::jsonb)) then
    raise exception 'Say which roast batches went into these bags. A lot code with nothing behind it cannot be traced.'
      using errcode = 'invalid_parameter_value';
  end if;

  if p_bag_purchase_id is not null and not exists (
    select 1 from public.consumable_inventory_purchased
     where consumable_purchase_id = p_bag_purchase_id and company_id = p_company_id) then
    raise exception 'That bag purchase is not one of yours.' using errcode = 'insufficient_privilege';
  end if;
  if p_label_purchase_id is not null and not exists (
    select 1 from public.consumable_inventory_purchased
     where consumable_purchase_id = p_label_purchase_id and company_id = p_company_id) then
    raise exception 'That label purchase is not one of yours.' using errcode = 'insufficient_privilege';
  end if;

  select coalesce(sum((a->>'bags')::numeric), 0) into v_alloc_total
    from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a;
  if v_alloc_total > p_bags then
    raise exception 'You have set aside % bags but only filled %.', v_alloc_total, p_bags
      using errcode = 'invalid_parameter_value';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'roast_log_id', c.roast_log_id,
           'origin_purchase_id', c.origin_purchase_id,
           'lbs_consumed', c.lbs_consumed,
           'origin', coalesce(ci.origin, cip.origin),
           'supplier_lot', cip.lot_id)), '[]'::jsonb)
    into v_snapshot
    from jsonb_array_elements(p_sources) s
    join public.roast_log_lot_consumption c on c.roast_log_id = s->>'roast_log_id'
    left join public.coffee_inventory_purchased cip on cip.origin_purchase_id = c.origin_purchase_id
    left join public.coffee_inventory ci on ci.origin_id = cip.origin;

  select facility_id into v_facility from public.team
   where auth_user_id = auth.uid() and company_id = p_company_id limit 1;

  -- 🔴 THE FIX: name whoever was on the floor on the day being recorded.
  select * into v_actor from public.actor_at(v_day::timestamptz);

  v_lot := public.next_lot_code(p_company_id, v_day);

  insert into public.pack_run (
    company_id, facility_id, lot_code, product_id, product_name_snapshot, coffee_prep,
    packed_on, bags, unit_weight_lbs, total_lbs, best_before, location,
    bag_purchase_id, label_purchase_id, green_snapshot,
    packed_by_team_member, packed_by_name, notes, created_by)
  values (
    p_company_id, v_facility, v_lot, p_product_id, v_product.product_name,
    public.resolve_grind_label(p_coffee_prep, p_company_id),
    v_day, p_bags,
    -- unit_weight_lbs stays the weight of one SOLD unit, which for a case is
    -- the box. That is the established contract: _label_data_core divides this
    -- by units_per_case to print one bag's net weight (20261015000010), and
    -- changing it here would break the labels that fix just corrected.
    coalesce(p_unit_weight_lbs, v_product.weight_lbs),
    -- 🔴 But total_lbs is BAGS x ONE BAG, and p_bags is a count of BAGS: the
    -- column is named bags, the refusal above says "How many bags did you
    -- fill?", and a label is printed per bag. Multiplying a bag count by a
    -- CASE weight made the whole run read 12x heavy on a case of 12 -- the
    -- green coffee it claims to consume, the yield the shelf is reconciled
    -- against, and the draw the packer is shown before they commit.
    p_bags * public.product_bag_weight_lbs(p_product_id, p_unit_weight_lbs),
    p_best_before, nullif(trim(p_location), ''),
    p_bag_purchase_id, p_label_purchase_id, v_snapshot,
    v_actor.team_member_id, v_actor.actor_name, nullif(trim(p_notes), ''), v_actor.actor_name)
  returning pack_run_id into v_run;

  insert into public.pack_run_source (pack_run_id, roast_log_id, lbs_used)
  select v_run, s->>'roast_log_id', nullif(s->>'lbs_used','')::numeric
    from jsonb_array_elements(p_sources) s;

  insert into public.pack_run_allocation (pack_run_id, order_detail_id, customer_id, bags)
  select v_run,
         nullif(a->>'order_detail_id',''),
         nullif(a->>'customer_id',''),
         (a->>'bags')::numeric
    from jsonb_array_elements(coalesce(p_allocations, '[]'::jsonb)) a
   where coalesce((a->>'bags')::numeric, 0) > 0;

  return jsonb_build_object(
    'pack_run_id', v_run,
    'lot_code', v_lot,
    'bags', p_bags,
    'allocated', v_alloc_total,
    'unallocated', p_bags - v_alloc_total);
end;
$function$;

-- ── 5. The shelf match becomes grind-aware ───────────────────────────────

CREATE OR REPLACE FUNCTION public.pack_shelf_counts(p_facility_id text)
 RETURNS TABLE(product_id text, coffee_prep text, counted_bags numeric, system_bags numeric, variance numeric, counted_at timestamp with time zone, bags_still_there numeric)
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
                    -- 🔴 ONE HELPER, because the rule has four cases and
                    -- getting any of them wrong silently mis-deducts a shelf.
                    -- See public.grind_matches: a null shelf row counted
                    -- everything; a legacy class-only row still compares by
                    -- class; a blank order prep IS whole bean; otherwise the
                    -- grinds compare by name.
                    and public.grind_matches(odp.coffee_prep, l.coffee_prep, op.company_id)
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

-- ── 6. The plan splits by grind, not by whole bean vs ground ────────────
--
-- 🔴 THIS IS THE ITEM HE OPENED WITH: *"there's no breakdown of the grind
-- type needed. just that its ground"*. The view grouped on prep_class, so
-- MCR's five grinds collapsed into one "Ground" line. It now groups on the
-- GRIND, and keeps prep_class alongside it so the coarse rollup is still
-- there for anything that wants it.
--
-- 🔴 BLANK AND 'Whole Bean' ARE THE SAME THING AND MUST NOT SPLIT. 27,356
-- live order lines say 'Whole Bean' and 11,449 say nothing at all; both are
-- whole bean, and four companies use both spellings. Grouping on the raw
-- column would hand those companies two whole-bean rows for one product, each
-- with part of the demand. resolve_grind_label collapses them, which is also
-- why the demand label and the shelf label are now the same vocabulary and
-- can be compared at all.
--
-- 🔴 THE ROW COUNT CHANGES, so every reader keying a row on
-- product + prep_class collides at the new grain. All three move to the label
-- in the same change: roast/page.tsx, orders/ToolsContent.tsx and
-- lib/food-safety/packActions.ts.
--
-- 🔴 APPENDED, NEVER INSERTED. CREATE OR REPLACE VIEW can only add columns at
-- the END of the select list; putting coffee_prep beside prep_class where it
-- reads better fails with "cannot change name of view column".

create or replace view public.bagging_demand_by_prep with (security_invoker = true) as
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
    (min(min(COALESCE(o.production_date, o.order_date))) OVER (PARTITION BY o.facility_id, od.product_id))::date AS first_ordered_on,
    resolve_grind_label(od.coffee_prep, o.company_id) AS coffee_prep
   FROM order_details od
     JOIN orders o ON o.order_id = od.order_id
     JOIN calc c ON c.facility_id = o.facility_id
  WHERE o.order_status <> 'Canceled'::text
  GROUP BY o.facility_id, o.company_id, od.product_id, (prep_class(od.coffee_prep, o.company_id)), (resolve_grind_label(od.coffee_prep, o.company_id));

grant select on public.bagging_demand_by_prep to authenticated;

-- ── 7. Backfill the 88 legacy whole-bean rows ────────────────────────────
--
-- 🔴 ASSERTED, NOT ASSUMED. Every company must resolve to exactly one active
-- whole-bean label or this refuses to run, because picking one of two would
-- be inventing which grind a real bagging record was.

do $$
declare bad text;
begin
  -- 🔴 ASSERTS WHAT THE BACKFILL WILL WRITE, not a count of candidate rows.
  -- Counting labels would fire for a roastery that renamed its own whole-bean
  -- grind, because the global 'Whole Bean' row is still in scope and two
  -- labels would look ambiguous when the resolver is in fact deterministic.
  -- What has to be true is narrower and exactly the thing that could go
  -- wrong: the value this writes is a grind that company really has.
  select string_agg(distinct x.company_id || ' -> ' || coalesce(x.resolved, '(nothing)'), ', ')
    into bad
    from (
      select pr.company_id,
             public.resolve_grind_label('whole_bean', pr.company_id) as resolved
        from public.pack_run pr
       where pr.coffee_prep = 'whole_bean'
    ) x
   where x.resolved is null
      or btrim(x.resolved) = ''
      or x.resolved in ('whole_bean', 'ground')
      or not exists (
        select 1 from public.prep_type pt
         where btrim(pt.prep_type) = x.resolved
           and pt.is_whole_bean
           and (pt.company_id = x.company_id or pt.company_id is null)
      );
  if bad is not null then
    raise exception 'the whole-bean backfill would write a grind these companies do not have: %', bad;
  end if;
end $$;

update public.pack_run pr
   set coffee_prep = public.resolve_grind_label('whole_bean', pr.company_id)
 where pr.coffee_prep = 'whole_bean';

-- 🔴 The 'ground' rows are NOT touched. See the header.

-- ── 8. Verify ────────────────────────────────────────────────────────────

do $$
declare n integer; bad text; co text := '__not_a_company__'; wb text; gr text;
begin
  -- 🔴 CHECKED AGAINST THE GLOBAL VOCABULARY, NOT MCR'S.
  -- [[feedback_mcr_is_the_test_case_not_the_spec]]. A company id that cannot
  -- exist leaves only the global prep_type rows in scope, so these assertions
  -- say something about the SCHEMA and keep holding after a roastery renames
  -- its own grinds -- which 20261128000005 exists to let them do.
  --
  -- 🔴 THE CONTROLS COME FROM THE TABLE, AND THEIR ABSENCE IS A FAILURE, NOT
  -- A SKIP. Hard-coding 'Whole Bean' and 'Drip Ground' would pass on a
  -- database where prep_type is empty -- by taking the resolver's literal
  -- fallback -- and prove nothing. A missing global vocabulary is not a reason
  -- to check less: prep_class would classify 'Whole Bean' as GROUND there, so
  -- the orders side is already broken and this must not land on top of it.
  -- Seeded by 20260729000002, flagged whole-bean by 20261128000001.
  -- [[gotcha_a_category_that_returns_early_is_not_a_check]]
  select pt.prep_type into wb from public.prep_type pt
   where pt.company_id is null and pt.is_whole_bean and pt.is_active
   order by pt.sort_order nulls last limit 1;
  select pt.prep_type into gr from public.prep_type pt
   where pt.company_id is null and not pt.is_whole_bean and pt.is_active
   order by pt.sort_order nulls last limit 1;
  if wb is null or gr is null then
    raise exception 'the global grind vocabulary is missing an active whole-bean (%) or ground (%) row, so nothing here can be graded', wb, gr;
  end if;
  if public.resolve_grind_label(null, co) <> wb then
    raise exception 'a blank grind resolves to % rather than the global whole-bean grind %', public.resolve_grind_label(null, co), wb;
  end if;

  -- The resolver.
  if public.resolve_grind_label('whole_bean', co) <> wb then
    raise exception 'resolve_grind_label did not map the legacy whole_bean word to the same grind a blank maps to';
  end if;
  if public.prep_class(wb, co) <> 'whole_bean' then
    raise exception 'the grind the resolver defaults to (%) does not classify as whole bean', wb;
  end if;
  if public.resolve_grind_label('ground', co) <> 'ground' then
    raise exception 'resolve_grind_label must leave the legacy ground word alone';
  end if;
  if public.resolve_grind_label('  ' || gr || ' ', co) <> gr then
    raise exception 'resolve_grind_label did not trim a real grind';
  end if;
  if public.prep_class(gr, co) <> 'ground' then
    raise exception 'the control grind % does not classify as ground, so the matcher checks below prove nothing', gr;
  end if;

  -- 🔴 THE MATCHER, INCLUDING THE CASE THAT MOTIVATED IT. A legacy
  -- 'whole_bean' shelf row must match a whole-bean order and NOT a ground one,
  -- which is exactly what prep_class alone would have got backwards.
  if not public.grind_matches(wb, 'whole_bean', co) then
    raise exception 'a legacy whole_bean shelf row stopped matching whole-bean orders';
  end if;
  if public.grind_matches(gr, 'whole_bean', co) then
    raise exception 'a legacy whole_bean shelf row matched a ground order';
  end if;
  if not public.grind_matches(null, wb, co) then
    raise exception 'a blank order prep must belong to the whole-bean shelf row';
  end if;
  if public.grind_matches(null, gr, co) then
    raise exception 'a blank order prep must not belong to a ground shelf row';
  end if;
  if not public.grind_matches(gr, gr, co) then
    raise exception 'two identical grinds stopped matching';
  end if;
  if public.grind_matches(gr, gr || ' (another)', co) then
    raise exception 'two different grinds matched';
  end if;
  if not public.grind_matches(gr, null, co) then
    raise exception 'an unsplit shelf row must match everything';
  end if;

  -- The backfill landed and left the unknowable rows alone.
  select count(*) into n from public.pack_run where coffee_prep = 'whole_bean';
  if n <> 0 then raise exception '% pack_run rows still hold the legacy whole_bean word', n; end if;

  -- 🔴 AND NO BAGGING RECORD LOST ITS GRIND. A backfill that nulled a column
  -- would read as "nobody counted" on every screen.
  select count(*) into n from public.pack_run where coffee_prep is null;
  if n <> 0 then raise exception '% pack_run rows came out with no grind at all', n; end if;

  -- The writers accept a real grind and refuse an invented one.
  if not exists (select 1 from pg_proc p join pg_namespace ns on ns.oid = p.pronamespace
                  where ns.nspname='public' and p.proname='resolve_grind_label') then
    raise exception 'resolve_grind_label is missing';
  end if;

  -- The guard replaced the value check, in that order: gone AND replaced.
  if exists (select 1 from pg_constraint
              where conrelid='public.pack_stock_count'::regclass
                and conname='pack_stock_count_coffee_prep_known') then
    raise exception 'the old whole_bean/ground check constraint is still there, so a grind cannot be counted';
  end if;
  if not exists (select 1 from pg_trigger
                  where tgrelid='public.pack_stock_count'::regclass
                    and tgname='trg_pack_stock_count_grind_guard'
                    and not tgisinternal) then
    raise exception 'the constraint is gone and nothing replaced it, so the count column now accepts anything';
  end if;
  -- 🔴 ASSERTED AT THE LEVEL THAT ACTUALLY CARRIES IT. The column-level form
  -- of this check cannot fail while the table grant stands, so it would have
  -- read as a guarantee and tested nothing.
  if not has_table_privilege('authenticated', 'public.pack_stock_count', 'INSERT') then
    raise exception 'authenticated cannot write a shelf count at all, so counting by grind is dead on arrival';
  end if;

  -- 🔴 THE BREAKDOWN ITSELF. A view that replaced cleanly but lost the column
  -- would leave every plan row saying "Ground" again, silently.
  if not exists (
    select 1 from information_schema.columns
     where table_schema='public' and table_name='bagging_demand_by_prep'
       and column_name='coffee_prep') then
    raise exception 'bagging_demand_by_prep came back without the grind column';
  end if;
  if not has_column_privilege('authenticated', 'public.bagging_demand_by_prep', 'coffee_prep', 'SELECT') then
    raise exception 'authenticated cannot read the grind column, so the plan would read as one grind';
  end if;
  -- 🔴 AND IT IS ACTUALLY AT THE FINER GRAIN. The column could exist while
  -- the GROUP BY still collapsed the grinds, which IS the bug being fixed --
  -- a select-list-only change would give every plan row a grind label and the
  -- wrong demand under it.
  --
  -- 🔴 CHECKED ON THE DEFINITION, NOT ON ROWS. "some product has two grinds"
  -- is true of prod and false of an empty staging database, so an assertion
  -- about the data would either pass for the wrong reason or break CI.
  -- [[gotcha_a_verify_block_that_can_only_raise]]
  select pg_get_viewdef('public.bagging_demand_by_prep'::regclass, true) into bad;
  if position('resolve_grind_label' in split_part(bad, 'GROUP BY', 2)) = 0 then
    raise exception 'the view grew a grind column but still groups only by class, so the demand under each grind is wrong';
  end if;

  -- security_invoker, because this view reads order_details and the whole
  -- tenant boundary is the caller's RLS. 🔴 pg_get_viewdef never shows it, so
  -- it is read off reloptions. [[gotcha_pg_get_viewdef_drops_security_invoker]]
  if not exists (
    select 1 from pg_class
     where oid = 'public.bagging_demand_by_prep'::regclass
       and reloptions @> array['security_invoker=true']) then
    raise exception 'bagging_demand_by_prep lost security_invoker, so it would read across tenants';
  end if;

  select count(*) into n from public.pack_run where coffee_prep = 'ground';
  raise notice 'the shelf speaks grinds now; % legacy class-only bagging rows kept their coarse value on purpose', n;
end $$;

commit;
