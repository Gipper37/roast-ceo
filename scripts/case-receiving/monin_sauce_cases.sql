-- Monin 64oz sauces: a case of four, said out loud on both sides.
--
-- NOT a migration. Tenant data, applied by hand after review: the case is MCR's
-- purchasing fact, not a schema fact. Every statement is scoped by primary key so no
-- text matcher can widen it (a loose matcher deleted a real roast in July).
--
-- WHAT IS TRUE TODAY. These four are bought by the case AND sold by the case, and the
-- two sides already agree -- a 64oz bottle does not retail at 89.81, a case of four does:
--   Caramel        cost 57.19 -> price  89.81   64%
--   Dark Chocolate cost 57.03 -> price  89.81   64%
--   White Choc     cost 61.61 -> price  95.16   65%
--   SF Dark Choc   cost 66.21 -> price 100.00   66%
-- Nothing was wrong with the arithmetic. What was missing was any way to SAY "case of
-- four", and saying it with units_per_case alone multiplied the cost by four, because
-- the cost it multiplies was already a case cost. Caramel is the one that got said:
-- its COGS is 235.23 against an 89.81 price, 262%, and its stock reads a clamped zero.
--
-- The stock counts are in CASES, which is not a guess -- three of the four reconcile to
-- the stored in_stock exactly in case units:
--   Dark Choc    47 + 40 - 46 = 41 = in_stock
--   White Choc   47 + 50 - 59 = 38 = in_stock
--   SF Dark Choc 32 +  6 -  2 = 36 = in_stock
--   Caramel       0 + 110 - 280 = -170 -> clamped to 0   (already broken)
-- So the counts are converted below as well. Leave them and stock lands 4x low.
--
-- NOTHING HERE TOUCHES HISTORY. order_details.unit_cost_at_sale is stamped at sale time
-- and is what order_profitability, customer_profitability and gross_margin_report read.
-- The only path that could restamp it, trg_propagate_consumable_purchase_cost_to_orders,
-- is declared AFTER INSERT OR UPDATE **OF cost_unit**, and its body returns early when
-- cost_unit is not distinct. cost_unit is not written anywhere below, on either gate.
--
-- ORDER MATTERS, AND IT IS NOT THE ORDER YOU WOULD WRITE THIS IN.
-- trg_update_consumable_ordering fires BEFORE UPDATE OF ... inventory_count_units_per_case,
-- ..., updated_at and runs update_consumable_metrics, which recomputes in_stock as
--   count * count_units_per_case + received * units_per_case - used - resold
-- and takes `resold` from order_details JOIN products LEFT JOIN size, multiplied by the
-- PRODUCT's size.units_per_case. So the moment the consumable row is written, the four
-- variants must ALREADY carry the case size -- otherwise stock is counted in bottles
-- while the sales that depleted it are counted in cases, and in_stock lands high:
-- writing the consumable row first gave Dark Choc 302 where 164 is right, White Choc 329
-- for 152, SF Dark Choc 150 for 144. The sale side therefore runs BEFORE the count side,
-- and the consumable write is what triggers the one correct recompute.
--
-- EXPECTED AFTER, and the point of the whole change -- every figure lands on exactly
-- what it is today, re-expressed in bottles, except Caramel, which is repaired:
--   cost per base unit   57.19 -> 14.30 a bottle;  case COGS 4 x 14.30 = 57.19, unchanged
--   Caramel      case COGS 235.23 -> 58.81,  in_stock 0 -> 160 bottles (40 cases)
--   Dark Choc    in_stock 41 cases -> 164 bottles (41 cases), from a count still reading 47
--   White Choc   in_stock 38 cases -> 152 bottles (38 cases)
--   SF Dark Choc 36 cases -> 144 bottles (36 cases)
-- And a single bottle or a six-pack can now be costed from the same 14.30.
--
-- The three lines of open PO-2026-008 (Caramel 104, Dark Choc 84, White Choc 132, sent
-- 2026-12-03) are deliberately LEFT AT 1. They carry no cost_unit and no date_received,
-- so get_consumable_cost_on_date and calculate_current_stock_consumables both exclude
-- them; whether those quantities are cases is a purchasing fact, not something to derive
-- from the shape of the number.
--   ANSWERED 2026-12-22, owner: *"they were ordered as cases"*. Set by
--   `monin_po_2026_008_cases.sql`, which is a separate file rather than an edit here
--   because this script had already run against prod on 2026-12-18 and the record of what
--   it did should stay what it did. En Route had gone to prod that morning and was
--   reading those three as bottles, four times low.

begin;

-- 1. THE PURCHASE SIDE. The ten lines that price a case of four.
update public.consumable_inventory_purchased
   set units_per_case = 4
 where consumable_purchase_id in (
   '6e31d905-deaf-456a-ab2e-d8fe6cbb357a',  -- Caramel      2026-09-08  60 @ 57.19
   '27255ffb-0874-4ddb-aa3a-b07ba4c30ae0',  -- Caramel      2026-11-02  50 @ 57.19
   '3235fd77-3335-49f9-a7ee-afce409249ba',  -- Dark Choc    2026-09-08  60 @ 57.03
   'e10219c5-17fa-492f-98dc-3217a3e8fa16',  -- Dark Choc    2026-11-02  40 @ 57.03
   '4b9dbe44-56b2-4960-9341-2c155c634235',  -- White Choc   2026-09-08  65 @ 61.61
   '7130c9c9-fd19-4df4-bf2a-3b591e5e3663',  -- White Choc   2026-11-02  50 @ 61.61
   '4dd5617d-fad5-42c1-b0cd-40ca9bad96c6',  -- SF Dark Choc 2026-09-08  32 @ 66.21
   '552cf07c-e896-451d-a5d0-bfa4daca627d',  -- SF Dark Choc 2026-11-02   6 @ 66.21
   '319ce08f-8b3f-443d-8def-1e00702a2eab',  -- Dark Choc    2026-09-02   3 @ 102.148
   'd57eedda-a0f8-4267-acac-983f4f8b0ac7'   -- White Choc   2026-09-02   3 @  95.178
 );

-- 2. THE SALE SIDE, FIRST -- see ORDER MATTERS above. A case of four 64oz bottles, named
--    the way every other case here is named -- "<unit> (Case of N)" over a real base
--    size. The size Caramel carries today, "Each (Case of 4)", hangs off
--    size_mcr_tintie_each, so the catalogue currently holds that a case of Monin sauce
--    is four TIN TIES.
insert into public.size (size_id, size_name, company_id)
values ('size_mcr_64oz', '64oz', '9ShiyDAXhV')
on conflict (size_id) do nothing;

insert into public.size (size_id, size_name, company_id, base_size_id, units_per_case)
values ('size_mcr_64oz_case4', '64oz (Case of 4)', '9ShiyDAXhV', 'size_mcr_64oz', 4)
on conflict (size_id) do nothing;

-- 3. Point all four variants at it, Caramel off the tin-tie size and the other three
--    off nothing at all, so each one finally shows as a case being sold -- and so the
--    recompute in step 4 reads a case when it counts what was sold.
update public.products
   set size = 'size_mcr_64oz_case4', updated_at = now()
 where product_id in (
   '0b00382e-92b0-46c9-902c-285e3262b1db',  -- Monin Caramel Sauce           (was Each (Case of 4))
   'c9dddfe9-5fd6-4c47-ac2a-13c8eb4b88c3',  -- Monin Dark Chocolate          (was no size)
   '0f74cf23-ac40-445e-bb4c-0c826138b47f',  -- Monin White Chocolate Sauce   (was no size)
   '07ff1fcd-b68d-4a3c-af42-43c766aa09c1'   -- Monin SF Dark Chocolate Sauce (was no size)
 );

-- 4. THE COUNTS, LAST. Say they were taken in CASES; do not rewrite the number counted.
--    guard_consumable_inventory_baseline raises on any direct write to
--    inventory_count ("Insert into consumable_inventory_history instead"), so
--    multiplying the stored counts was never available anyway -- and keeping 47
--    next to "cases" is the honest record of what the person actually counted.
--    This write is also what fires the one recompute of in_stock that counts, now that
--    the variants above carry the case size.
update public.consumable_inventory
   set inventory_count_units_per_case = 4,
       purchase_units_per_case        = 4,
       updated_at                = now()
 where facility_id = '5cc581b9-2803-42c2-98de-0ba16ae42f8e'
   and consumable_inventory_item in (
     'Monin Caramel Sauce', 'Monin Dark Chocolate',
     'Monin White Chocolate Sauce', 'Monin SF Dark Chocolate Sauce');

-- 5. Retire the mis-based size now that nothing uses it.
update public.size set is_active = false, updated_at = now()
 where size_id = '2a3f0684-c4e4-47cd-8ccb-3017001f4f82'
   and not exists (select 1 from public.products p
                   where p.size = '2a3f0684-c4e4-47cd-8ccb-3017001f4f82');

-- Monin ships these in fours only, confirmed by the owner, so the two 2026-09-02
-- lines (102.148 and 95.178, amount 3) are fours as well. They price a bottle at
-- 25.54 and 23.79, well above the 14.30 the later lines give, which makes them a
-- freight-loaded or spot purchase rather than a different pack. They can only ever
-- price orders dated 2026-09-02 to 2026-09-07, and those are stamped already.

commit;
