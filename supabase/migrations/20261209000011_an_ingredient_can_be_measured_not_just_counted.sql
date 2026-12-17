-- An ingredient can be measured, not just counted.
--
-- The owner's ask, in his words: "we need to manage inventory, dry goods and
-- food ingredients. build recipes where when an item is sold it will take
-- stock away from that food/consumable item."
--
-- The second half of that already works. product_consumables is a bill of
-- materials and selling an order line already deducts what it draws -- 1,516
-- live lines across 374 consumables on prod today. What it cannot say is
-- "18 grams", because there is no unit anywhere in this system. A consumable's
-- unit_size is FREE TEXT ('750ml', '50ct'), in_stock is a count of whole
-- purchased items, and a bill-of-materials quantity is a count of those items.
-- So a cafe can record "one cup, one lid" and cannot record a latte.
--
-- Asked which way to go, he chose: real measure units for FOOD, whole items
-- for PACKAGING. That is the cheap half of the choice and the reason to prefer
-- it -- cups and lids keep working through the per_case path that already
-- serves them, and nothing has to revisit those 1,516 lines.
--
-- ── Shape ───────────────────────────────────────────────────────────────────
--   unit_of_measure                  the unit catalog. GLOBAL, not per tenant:
--                                    a gram is a gram. Contrast consumable_type
--                                    and size, which are business choices and
--                                    so are company-scoped.
--   consumable_inventory
--     .measure_unit                  what one PURCHASED ITEM holds...
--     .measure_per_item              ...and how much of it. A 5 lb bag of
--                                    beans is ('g', 2267.96); a 750 ml bottle
--                                    of syrup is ('ml', 750).
--   product_consumables
--     .quantity_unit                 when set, `quantity` is in THIS unit
--                                    rather than in whole items.
--
-- ── What does NOT change, deliberately ──────────────────────────────────────
-- in_stock stays a count of whole purchased items. It is not re-meant, and
-- that is the whole point: re-meaning a live column re-means every reader of
-- it, which is how six functions silently went account-wide once before. The
-- measured quantity is DERIVED (in_stock x measure_per_item), never stored.
--
-- Every existing row has quantity_unit NULL, so product_consumables_effective
-- takes its first branch, whose text is unchanged from the current view. The
-- verify block at the bottom proves that over every live row rather than
-- asserting it. (What that proof canNOT catch: it grades values only, so it
-- would not notice a dimension mix-up on a row that does not exist yet. The
-- two triggers below are what stop those.)
--
-- ── No new permission key, and that is checked, not assumed ─────────────────
-- Setting a measure on a consumable is editing an inventory row, which is
-- already `inventory.edit`. Setting a unit on a bill-of-materials line is
-- already `product.edit` (inventory/actions.ts linkConsumableToProduct gates on
-- it). Neither table carries column-level grants -- both are uniform
-- table-level grants to authenticated, 26 of 26 columns and 11 of 11 -- so the
-- new columns inherit SELECT/INSERT/UPDATE and need no GRANT of their own.
--
-- ── One thing left measured, not guessed ────────────────────────────────────
-- The effective-quantity view is read inside the consumable usage sums, which
-- already re-scan every order line since an item's last physical count. This
-- adds three primary-key joins on small tables (374 consumables, 14 units) to
-- that path. Cheap per row, and the order_details scan dominates -- but the
-- recompute itself is the thing to price before cafe volume lands on it, and
-- pricing it is a separate job from this migration. Noted, not pre-optimised.

begin;

-- ── The unit catalog ────────────────────────────────────────────────────────
-- to_base converts into the dimension's base unit: mass -> g, volume -> ml,
-- count -> each. Two units may only be converted between when they share a
-- dimension, which is what makes "18 g of a bottle measured in ml" refusable.
create table public.unit_of_measure (
  unit_code  text primary key,
  label      text    not null,
  plural     text    not null,
  dimension  text    not null check (dimension in ('mass', 'volume', 'count')),
  to_base    numeric not null check (to_base > 0),
  sort_order integer not null default 0,
  is_active  boolean not null default true
);

comment on table public.unit_of_measure is
  'Units a recipe or an inventory item may be measured in. Global, not per tenant: these are physical constants, not business choices. to_base is the factor into the dimension base unit (mass=g, volume=ml, count=each); conversion is only ever valid within one dimension.';
comment on column public.unit_of_measure.to_base is
  'Multiply by this to reach the dimension base unit. mass base = g, volume base = ml, count base = each.';

alter table public.unit_of_measure enable row level security;

-- Same shape as the other global catalogs (permissions, user_roles): readable
-- by anyone signed in, written only by a migration or the dev portal.
create policy catalog_read on public.unit_of_measure
  for select to authenticated using (true);

grant select on public.unit_of_measure to authenticated;

-- oz is MASS and fl_oz is VOLUME. They are different quantities that share a
-- name in speech, and conflating them is the obvious way to mis-cost a syrup.
insert into public.unit_of_measure (unit_code, label, plural, dimension, to_base, sort_order) values
  ('g',     'gram',           'grams',           'mass',   1,              10),
  ('kg',    'kilogram',       'kilograms',       'mass',   1000,           20),
  ('oz',    'ounce',          'ounces',          'mass',   28.349523125,   30),
  ('lb',    'pound',          'pounds',          'mass',   453.59237,      40),
  ('ml',    'millilitre',     'millilitres',     'volume', 1,             110),
  ('l',     'litre',          'litres',          'volume', 1000,          120),
  ('fl_oz', 'fluid ounce',    'fluid ounces',    'volume', 29.5735295625, 130),
  ('cup',   'cup',            'cups',            'volume', 236.5882365,   140),
  ('qt',    'quart',          'quarts',          'volume', 946.352946,    150),
  ('gal',   'gallon',         'gallons',         'volume', 3785.411784,   160),
  ('each',  'each',           'each',            'count',  1,             210),
  ('dozen', 'dozen',          'dozen',           'count',  12,            220),
  ('case',  'case',           'cases',           'count',  1,             230),
  ('sleeve','sleeve',         'sleeves',         'count',  1,             240);

-- ── What one purchased item holds ───────────────────────────────────────────
alter table public.consumable_inventory
  add column measure_unit     text    references public.unit_of_measure(unit_code),
  add column measure_per_item numeric check (measure_per_item is null or measure_per_item > 0);

comment on column public.consumable_inventory.measure_unit is
  'The unit this item is CONSUMED in, when it is consumed by measure rather than whole. NULL means whole items, which is how every row read before this migration and still does.';
comment on column public.consumable_inventory.measure_per_item is
  'How much measure_unit one PURCHASED ITEM holds. A 5 lb bag of beans: 2267.96 with measure_unit g. in_stock remains a count of purchased items; the measured figure is in_stock x this, derived and never stored.';

-- Both or neither. Half of this pair is a silently wrong answer, not a partial
-- one: a unit with no size cannot be converted and a size with no unit has no
-- dimension to check against. NOT VALID because no existing row sets either.
alter table public.consumable_inventory
  add constraint consumable_measure_is_complete
  check ((measure_unit is null) = (measure_per_item is null)) not valid;

-- ── A bill-of-materials line may state a measure ────────────────────────────
alter table public.product_consumables
  add column quantity_unit text references public.unit_of_measure(unit_code);

comment on column public.product_consumables.quantity_unit is
  'When set, `quantity` is an amount in THIS unit (18, with quantity_unit g). When NULL, `quantity` is a count of whole purchased items -- the original meaning, which every pre-existing line keeps. per_case still applies either way: it says how OFTEN the line is drawn, not what the amount is measured in.';

-- ── The guards, both directions ─────────────────────────────────────────────
-- A measured line is only meaningful if the item it draws from is also
-- measured, in a compatible dimension. That can be broken from either side, so
-- it is checked from both. Without the second trigger someone could clear a
-- consumable's measure and leave live lines dividing by NULL -- which a SUM
-- would then drop silently, understating usage instead of failing.
create function public.assert_bom_measure_agrees()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_item_unit text;
  v_item_per  numeric;
  v_line_dim  text;
  v_item_dim  text;
begin
  if new.quantity_unit is null then
    return new;
  end if;

  select ci.measure_unit, ci.measure_per_item
    into v_item_unit, v_item_per
    from public.consumable_inventory ci
   where ci.consumable_inventory_id = new.consumable_id;

  if v_item_unit is null or v_item_per is null then
    raise exception 'This ingredient is counted in whole items, so a recipe cannot ask for a measured amount of it. Set what one purchased item holds first.'
      using errcode = 'check_violation';
  end if;

  select ul.dimension, ui.dimension
    into v_line_dim, v_item_dim
    from public.unit_of_measure ul, public.unit_of_measure ui
   where ul.unit_code = new.quantity_unit
     and ui.unit_code = v_item_unit;

  if v_line_dim is distinct from v_item_dim then
    raise exception 'A recipe cannot ask for % of something measured in %. Those measure different things.',
      new.quantity_unit, v_item_unit
      using errcode = 'check_violation';
  end if;

  return new;
end;
$$;

comment on function public.assert_bom_measure_agrees() is
  'A measured bill-of-materials line must draw from a measured item, in the same dimension. Refuses mass-from-volume rather than converting it.';

create trigger trg_assert_bom_measure_agrees
  before insert or update of quantity_unit, consumable_id on public.product_consumables
  for each row execute function public.assert_bom_measure_agrees();

create function public.assert_consumable_measure_still_used()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_lines integer;
begin
  -- Only the removing or re-dimensioning case needs checking. Setting a
  -- measure on an item that had none cannot invalidate anything.
  if new.measure_unit is not null
     and old.measure_unit is not distinct from new.measure_unit then
    return new;
  end if;

  select count(*)
    into v_lines
    from public.product_consumables pc
   where pc.consumable_id = new.consumable_inventory_id
     and pc.quantity_unit is not null;

  if v_lines > 0 and new.measure_unit is null then
    raise exception '% recipe line(s) ask for a measured amount of this item, so it cannot go back to being counted in whole items. Change those recipes first.', v_lines
      using errcode = 'check_violation';
  end if;

  if v_lines > 0 and new.measure_unit is not null
     and exists (
       select 1
         from public.product_consumables pc
         join public.unit_of_measure ul on ul.unit_code = pc.quantity_unit
         join public.unit_of_measure ui on ui.unit_code = new.measure_unit
        where pc.consumable_id = new.consumable_inventory_id
          and pc.quantity_unit is not null
          and ul.dimension is distinct from ui.dimension) then
    raise exception 'Recipe lines for this item are measured in a different kind of unit, so it cannot be changed to %. Change those recipes first.', new.measure_unit
      using errcode = 'check_violation';
  end if;

  return new;
end;
$$;

comment on function public.assert_consumable_measure_still_used() is
  'An item cannot stop being measured, or change dimension, while measured recipe lines draw from it. Stops a live line from dividing by NULL, which a SUM would drop silently.';

create trigger trg_assert_consumable_measure_still_used
  before update of measure_unit, measure_per_item on public.consumable_inventory
  for each row execute function public.assert_consumable_measure_still_used();

-- ── The one definition of an effective quantity ─────────────────────────────
-- Nine call sites read this view and never product_consumables.quantity. The
-- first branch is the existing expression, unchanged. The second converts a
-- measured amount into the item's own unit, then into whole purchased items,
-- and applies the same per_case basis as before.
--
-- 🔴 `with (security_invoker = true)` is restated here ON PURPOSE.
-- pg_get_viewdef does not emit it, so anyone who rebuilds this view from a
-- dump of its definition silently turns it into a definer view that reads
-- across tenants.
create or replace view public.product_consumables_effective
with (security_invoker = true) as
  select
    pc.product_consumable_id,
    pc.product_id,
    pc.consumable_id,
    pc.company_id,
    pc.facility_id,
    pc.per_case,
    pc.quantity as stated_quantity,
    case
      when pc.quantity_unit is null then
        pc.quantity * case when pc.per_case then 1 else coalesce(s.units_per_case, 1) end::numeric
      else
        pc.quantity
          * (ul.to_base / ui.to_base)
          / ci.measure_per_item
          * case when pc.per_case then 1 else coalesce(s.units_per_case, 1) end::numeric
    end as quantity,
    pc.quantity_unit,
    ci.measure_unit,
    ci.measure_per_item
  from public.product_consumables pc
  join public.products p on p.product_id = pc.product_id
  left join public.size s on s.size_id = p.size
  left join public.consumable_inventory ci on ci.consumable_inventory_id = pc.consumable_id
  left join public.unit_of_measure ul on ul.unit_code = pc.quantity_unit
  left join public.unit_of_measure ui on ui.unit_code = ci.measure_unit;

comment on view public.product_consumables_effective is
  'Read this, never product_consumables.quantity, anywhere a cost or a depletion is computed. `quantity` is always in WHOLE PURCHASED ITEMS, whatever unit the line was written in, so every existing reader keeps its meaning. stated_quantity is what the user typed, in quantity_unit.';

-- ── Verify ──────────────────────────────────────────────────────────────────
-- Every row alive today has quantity_unit NULL, so every row must still report
-- exactly what the pre-migration expression gave. This can only pass: it is a
-- check that the first branch was not fat-fingered, not an assertion about a
-- state the design forbids.
do $$
declare
  v_bad integer;
  v_rows integer;
begin
  select count(*) into v_rows from public.product_consumables_effective;

  select count(*)
    into v_bad
    from public.product_consumables pc
    join public.products p on p.product_id = pc.product_id
    left join public.size s on s.size_id = p.size
    join public.product_consumables_effective e
      on e.product_consumable_id = pc.product_consumable_id
   where e.quantity is distinct from
         (pc.quantity * case when pc.per_case then 1 else coalesce(s.units_per_case, 1) end::numeric);

  if v_bad > 0 then
    raise exception 'The effective-quantity view changed the answer for % of % existing lines. It must not.', v_bad, v_rows;
  end if;

  raise notice 'unit_of_measure seeded; % existing bill-of-materials lines unchanged.', v_rows;
end;
$$;

commit;
