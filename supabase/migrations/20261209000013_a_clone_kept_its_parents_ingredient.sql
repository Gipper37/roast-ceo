-- A clone kept its parent's ingredient.
--
-- Owner, 2026-11-25, asked how a bill-of-materials line ended up pointing at
-- another facility's bag, then answered it himself: "yes we copied waikapu to
-- create uk so that needs to be fixed so there's no more leaking".
--
-- ── What the copy actually left behind ──────────────────────────────────────
-- Swept from the catalog rather than from a hand-written list of tables: every
-- single-column foreign key in public where BOTH sides carry company_id, 363
-- pairs. Four of them cross a tenant boundary, and they are two separate
-- events, not one:
--
--   the Waikapu -> UK copy, 2026-04-08
--     product_consumables.consumable_id   1 row      <- THIS MIGRATION
--     order_details.recipe_id             1,285 rows <- deliberately not here
--
--   the demo seed, 2026-02-03 .. 2026-03-12 (older, unrelated)
--     consumable_inventory.supplier_id    51 rows
--     shipment_received.supplier_id       43 rows
--     coffee_inventory.supplier_id        13 rows
--
-- Everything else is clean. The copy is also finished: every crossing order
-- line is dated on or before 2026-04-08 and every UK line since 2026-04-10
-- points at a UK recipe, so no live code path is still writing these. This is
-- residue, not a leak that is still running.
--
-- ── The one line, and what it did ───────────────────────────────────────────
-- Product uk-CSO12WBWS (Nova, 227g, retail) carried THREE lines: Nova Label,
-- the UK's own Retail White Bag, and Waikapu's Retail Black Bag. The white bag
-- was already there and already correct -- 331 order lines, 912 bags, and its
-- cached in_stock of 3,249 agrees exactly with a fresh recompute. So the black
-- bag is a duplicate the copy left, not a bag this product needs. Its SKU says
-- so too: WB.
--
-- It never moved stock. calculate_current_stock_consumables filters
-- `o.facility_id = p_facility_id` in its usage term, and update_consumable_stock
-- ends `AND facility_id = v_facility_id`, so a line whose consumable is stocked
-- at another facility matches nothing in either writer. Both bags' caches agree
-- with their recomputes today, and they still will tomorrow.
--
-- What it DID do is cost. propagate_consumable_bom_to_product touches the
-- parent product on any BOM change, which fires trg_update_product_cogs, so the
-- phantom bag has been priced into uk-CSO12WBWS's total_unit_cogs since April.
-- Deleting the line re-derives it through that same path -- this migration does
-- not compute a cost itself, it removes the input and lets the existing trigger
-- restate it.
--
-- ── Why the guard is not a new restriction ──────────────────────────────────
-- Both stock writers ALREADY require the consumable to be stocked at the
-- facility the order was taken at. A line that crosses facilities does not
-- deduct half, or deduct from the wrong shelf; it deducts nothing, silently,
-- while the recipe screen shows an ingredient that looks tracked. The guard
-- adds no rule. It makes a rule that already exists fail loudly at the point
-- someone writes it, instead of quietly months later when a count comes up
-- wrong.
--
-- That is also the cafe's protection, which is why it lands now: a cafe is a
-- separate facility, so the first person to pick a roastery ingredient for a
-- latte would otherwise build a recipe that never deducts anything.
--
-- ── What this migration deliberately leaves alone ───────────────────────────
-- The 1,285 order_details.recipe_id rows are real UK orders for UK customers
-- -- 649 documents, all Delivered, none invoiced, none paid -- with only the
-- pointer wrong. 1,053 of them remap by exact recipe name (Nova 531, Vinyl
-- 434, Hendrix 87, Fruit 1), one-to-one in both directions. The other 232 do
-- not: Waikapu's "Decaf" (221) and "Sol Do Brasil" (11) have no UK namesake,
-- and choosing "Sunset Decaf" or "Brazil" for them is the owner's call about
-- his own history, not a mapping a migration may invent. So that repair ships
-- whole, in its own migration, once he has answered -- and its guard with it,
-- since 232 rows would violate one written today.
--
-- Nothing here touches the demo tenant's 107 supplier pointers either. Those
-- predate the UK copy, and supplier SELECT is company-scoped, so they surface
-- as a supplier that reads as blank on a demo screen rather than as another
-- tenant's name. A display repair, on its own ticket.

begin;

-- ── The orphan ──────────────────────────────────────────────────────────────
-- Scoped by the condition, not by an id typed from a console. If a peer's push
-- adds another crossing line between the write and the apply, this removes
-- that one too rather than silently fixing one of two -- and the count below
-- is what proves which it did.
do $$
declare
  v_before integer;
  v_after  integer;
  v_gone   integer;
begin
  select count(*) into v_before
    from public.product_consumables pc
    join public.consumable_inventory ci on ci.consumable_inventory_id = pc.consumable_id
   where pc.company_id is distinct from ci.company_id;

  if v_before = 0 then
    raise notice 'No cross-tenant bill-of-materials line to remove; the guard below is all this migration adds.';
  end if;

  -- Only ever safe for a line the product does not need: the product must
  -- already carry a line for an equivalent ingredient of its OWN. For
  -- uk-CSO12WBWS that is the Retail White Bag. A crossing line WITHOUT a
  -- same-company stand-in is a different problem -- a product left with no bag
  -- at all -- and must not be silently deleted, so it is left for the guard to
  -- refuse on the next edit and for a person to look at.
  with doomed as (
    select pc.product_consumable_id
      from public.product_consumables pc
      join public.consumable_inventory ci on ci.consumable_inventory_id = pc.consumable_id
      join public.products p on p.product_id = pc.product_id
     where pc.company_id is distinct from ci.company_id
       and exists (
         select 1
           from public.product_consumables keep
           join public.consumable_inventory kci
             on kci.consumable_inventory_id = keep.consumable_id
          where keep.product_id = pc.product_id
            and keep.product_consumable_id <> pc.product_consumable_id
            and kci.company_id = p.company_id)
  )
  delete from public.product_consumables pc
   using doomed d
   where pc.product_consumable_id = d.product_consumable_id;

  get diagnostics v_gone = row_count;

  select count(*) into v_after
    from public.product_consumables pc
    join public.consumable_inventory ci on ci.consumable_inventory_id = pc.consumable_id
   where pc.company_id is distinct from ci.company_id;

  raise notice 'Cross-tenant bill-of-materials lines: % before, % removed, % left.',
    v_before, v_gone, v_after;

  -- Left behind means a product whose only line for that ingredient came from
  -- another tenant. The guard below would be invalid against it, and guessing
  -- a replacement is exactly what created this row, so stop and say so.
  if v_after > 0 then
    raise exception
      '% bill-of-materials line(s) still point at another company''s ingredient and have no same-company stand-in. These need a person to choose the right ingredient; the guard cannot be added over them.',
      v_after;
  end if;
end;
$$;

-- ── The guard ───────────────────────────────────────────────────────────────
create or replace function public.assert_bom_ingredient_is_stocked_here()
returns trigger
language plpgsql
as $$
declare
  v_product_company  text;
  v_product_facility text;
  v_item_company     text;
  v_item_facility    text;
  v_item_name        text;
  v_here             text;
  v_there            text;
begin
  select p.company_id, p.facility_id
    into v_product_company, v_product_facility
    from public.products p
   where p.product_id = new.product_id;

  select ci.company_id, ci.facility_id, ci.consumable_inventory_item
    into v_item_company, v_item_facility, v_item_name
    from public.consumable_inventory ci
   where ci.consumable_inventory_id = new.consumable_id;

  -- Another tenant's shelf. Never legitimate, and never worth naming their
  -- item in the message.
  if v_item_company is distinct from v_product_company then
    raise exception
      'That ingredient belongs to a different company and cannot be used in this recipe.'
      using errcode = 'check_violation';
  end if;

  if new.company_id is distinct from v_product_company then
    raise exception
      'This recipe line is filed under a different company than the product it belongs to.'
      using errcode = 'check_violation';
  end if;

  -- Same tenant, different building. Legible, because the person CAN fix it:
  -- one product in prod has no facility set, so a null on either side is not
  -- treated as a mismatch.
  if v_product_facility is not null
     and v_item_facility is not null
     and v_product_facility is distinct from v_item_facility then
    select f.facility_name into v_here  from public.facilities f where f.facility_id = v_product_facility;
    select f.facility_name into v_there from public.facilities f where f.facility_id = v_item_facility;
    raise exception
      '% is stocked at %, but this product is made at %. Stock it at % too, or pick an ingredient that is — a recipe pointing at another location''s stock never comes off the shelf.',
      coalesce(v_item_name, 'That ingredient'),
      coalesce(v_there, 'another location'),
      coalesce(v_here, 'another location'),
      coalesce(v_here, 'this location')
      using errcode = 'check_violation';
  end if;

  return new;
end;
$$;

comment on function public.assert_bom_ingredient_is_stocked_here() is
  'A recipe line may only draw on an ingredient its own product could actually deduct. Both stock writers already filter on facility, so a crossing line deducts nothing at all -- this makes that failure loud at write time instead of silent at count time.';

drop trigger if exists trg_bom_ingredient_is_stocked_here on public.product_consumables;
create trigger trg_bom_ingredient_is_stocked_here
  before insert or update of product_id, consumable_id, company_id, facility_id
  on public.product_consumables
  for each row
  execute function public.assert_bom_ingredient_is_stocked_here();

-- ── Verify ──────────────────────────────────────────────────────────────────
-- The first two assert what this migration just did, so they can only pass;
-- they are here because a half-landed repair looks exactly like a clean
-- database. The third is the one that could genuinely fail: it proves the
-- guard refuses what it exists to refuse, using a real crossing pair from the
-- data rather than a fixture, inside a savepoint that is always rolled back.
do $$
declare
  v_cross    integer;
  v_trigger  integer;
  v_product  text;
  v_item     text;
  v_refused  boolean := false;
begin
  select count(*) into v_cross
    from public.product_consumables pc
    join public.consumable_inventory ci on ci.consumable_inventory_id = pc.consumable_id
   where pc.company_id is distinct from ci.company_id;
  if v_cross <> 0 then
    raise exception 'Expected 0 cross-tenant bill-of-materials lines, found %.', v_cross;
  end if;

  select count(*) into v_trigger from pg_trigger
   where tgrelid = 'public.product_consumables'::regclass
     and tgname  = 'trg_bom_ingredient_is_stocked_here'
     and not tgisinternal;
  if v_trigger <> 1 then
    raise exception 'The guard trigger is not installed.';
  end if;

  -- A product and an ingredient owned by two different tenants. If prod ever
  -- holds only one tenant there is nothing to test with, and saying so is
  -- better than a check that quietly passes because it found nothing.
  select p.product_id, ci.consumable_inventory_id
    into v_product, v_item
    from public.products p
    cross join lateral (
      select ci.consumable_inventory_id
        from public.consumable_inventory ci
       where ci.company_id <> p.company_id
       limit 1) ci
   where p.is_active
   limit 1;

  if v_product is null then
    raise notice 'Only one tenant present; the guard could not be exercised here.';
  else
    begin
      insert into public.product_consumables (product_id, consumable_id, company_id, facility_id, quantity, per_case)
      select v_product, v_item, p.company_id, p.facility_id, 1, false
        from public.products p where p.product_id = v_product;
      -- Reached only if the guard let it through.
      raise exception 'GUARD DID NOT FIRE: a cross-tenant bill-of-materials line was accepted.';
    exception
      when check_violation then
        -- A refusal is not a pass until it is a refusal for the RIGHT reason.
        -- product_consumables carries other CHECK constraints, and one of
        -- those firing would otherwise read as the guard working.
        if sqlerrm not like '%different company%' then
          raise exception 'Guard test errored for the wrong reason: %', sqlerrm;
        end if;
        v_refused := true;
    end;

    if not v_refused then
      raise exception 'GUARD DID NOT FIRE.';
    end if;
    raise notice 'Guard refused a cross-tenant line, and for the stated reason.';
  end if;

  raise notice 'Cross-tenant bill-of-materials residue cleared; guard live on product_consumables.';
end;
$$;

commit;
