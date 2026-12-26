-- a supply made with a typed in cost shows that cost before its first delivery (f9)
--
-- WHAT WAS WRONG
--  A supply's cost on the screen is consumable_inventory.last_cost_unit. It is derived: the
--  last received delivery, or, when nothing has been delivered, the cost the roaster typed
--  in (fallback_unit_cost). Both triggers that copy the typed cost across
--  (trg_derive_cost_from_stated_fallback, trg_refresh_consumable_cost_from_fallback) fire on
--  an UPDATE of the typed cost only. The Add form types it in the INSERT, so a new supply
--  kept the column's default, 0, until its first delivery or until somebody edited the cost.
--  The item read 0, and so did the cost of any product sold as it or packed with it.
--  Prod, read-only, 2026-12-25: one item, Pump Pot Stem Assembely, typed 4.60, shown 0. It
--  has no delivery, one product is sold as it, and that product has no order lines, so no
--  past order was costed at 0 because of it.
--
-- WHAT THIS DOES
--  1. A BEFORE INSERT trigger starts last_cost_unit at the typed cost when the insert
--     carries no cost of its own (null or 0). An insert that names a cost keeps it. A new
--     item cannot have a delivery yet, so there is no delivery price to prefer.
--     The first delivery still takes over, through the triggers that do so today.
--  2. Puts right the items already stuck at 0, by the existing rule: it calls
--     refresh_last_consumable_cost for each, which prefers a received delivery. The products
--     that use the item follow through trg_propagate_consumable_cost.
--  Saved order lines are not touched: they keep the cost recorded when they were sold.
--
-- LEFT ALONE, on purpose
--  Three prod items are the other way round (Crema Label 0.01; Plain Labels 0.1665, twice,
--  once in the demo): an old cost shows, with no delivery and no typed cost behind it.
--  Clearing it would lose the only figure there is, and calling it the typed cost would put
--  words in the roaster's mouth. Typing a cost on the item settles each one.
--
-- ORDER. Database only; no app change. It can go out in any release.
--
-- HOW IT IS PROVED
--  V1 raises unless the trigger is there, enabled, BEFORE INSERT, FOR EACH ROW.
--  V2 raises if any item with a typed cost still shows no cost.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's text of the three
--  cost functions over stub tables. Before: a supply made with 5 typed in read 0. After: it
--  reads 5; one made with no cost, or a typed 0, still reads 0; one made with a cost of its
--  own (7) keeps it. Three stuck items were put right: two took their typed cost, and one
--  with a received delivery took the delivery's price, not the typed one. A delivery then
--  took over from the typed cost, and typing a new cost did not displace it. A second run
--  repaired 0. Controls: V1 raised with the trigger dropped and with it disabled, V2 with an
--  item set back to 0. The products that follow the item were not in the rehearsal.
--  Not run on staging.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop trigger trg_start_cost_at_stated_cost on public.consumable_inventory;
--  drop function public.start_cost_at_stated_cost();
--  The repaired costs are right either way and stay.

begin;
set local lock_timeout = '5s';

-- 1. A new item starts at the cost typed for it.
create or replace function public.start_cost_at_stated_cost()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(new.last_cost_unit, 0) = 0 and new.fallback_unit_cost > 0 then
    new.last_cost_unit := new.fallback_unit_cost;
  end if;
  return new;
end;
$$;

comment on function public.start_cost_at_stated_cost() is
  'A new consumable starts last_cost_unit at the stated cost (fallback_unit_cost) when the insert names no cost. Later edits and deliveries go through refresh_last_consumable_cost.';

drop trigger if exists trg_start_cost_at_stated_cost on public.consumable_inventory;
create trigger trg_start_cost_at_stated_cost
  before insert on public.consumable_inventory
  for each row execute function public.start_cost_at_stated_cost();

-- 2. Items already stuck at no cost take it now, by the existing rule.
do $repair$
declare
  r   record;
  v_n integer := 0;
begin
  for r in
    select ci.consumable_inventory_id, ci.facility_id
      from public.consumable_inventory ci
     where coalesce(ci.last_cost_unit, 0) = 0
       and ci.fallback_unit_cost > 0
       and ci.facility_id is not null
     order by ci.consumable_inventory_id
  loop
    perform public.refresh_last_consumable_cost(r.consumable_inventory_id, r.facility_id);
    v_n := v_n + 1;
  end loop;
  raise notice '% item(s) with a typed cost were showing none and were put right', v_n;
end
$repair$;

-- V1 and V2.
do $verify$
declare
  v_type smallint;
  v_on   "char";
  v_n    integer;
begin
  select t.tgtype, t.tgenabled into v_type, v_on
    from pg_trigger t
   where t.tgrelid = 'public.consumable_inventory'::regclass
     and t.tgname = 'trg_start_cost_at_stated_cost'
     and t.tgfoid = 'public.start_cost_at_stated_cost()'::regprocedure;
  -- tgtype 7 is row (1) + before (2) + insert (4).
  if v_type is distinct from 7 or v_on is distinct from 'O' then
    raise exception 'V1: trg_start_cost_at_stated_cost is missing or wrong (type %, enabled %)', v_type, v_on;
  end if;

  select count(*) into v_n
    from public.consumable_inventory ci
   where coalesce(ci.last_cost_unit, 0) = 0
     and ci.fallback_unit_cost > 0
     and ci.facility_id is not null;
  if v_n > 0 then
    raise exception 'V2: % item(s) with a typed cost still show no cost', v_n;
  end if;
end
$verify$;

commit;
