-- PO-2026-008: its three Monin sauce lines were ordered as CASES.
--
-- NOT a migration. Tenant data, and the purchasing fact `monin_sauce_cases.sql`
-- deliberately refused to guess: that script set units_per_case = 4 on the ten RECEIVED
-- lines and left these three at 1, because they carry no cost_unit and no date_received,
-- so neither get_consumable_cost_on_date nor calculate_current_stock_consumables can see
-- them, and nothing was wrong until something read them. Owner, 2026-12-22, asked
-- directly: *"they were ordered as cases"*.
--
-- WHAT READS THEM, AND WHY IT MATTERS NOW. `lib/inventory/enRoute.ts` went to prod on
-- 2026-12-22 and its `unitsOf` multiplies a line by its case count, so with these at 1 the
-- En Route column reads the ORDER quantity as bottles:
--
--   Monin Caramel Sauce           104  ->  416 bottles
--   Monin Dark Chocolate           84  ->  336 bottles
--   Monin White Chocolate Sauce   132  ->  528 bottles
--
-- Four times low on a screen the roaster uses to decide what to order next, which is the
-- whole reason the column exists.
--
-- WHAT MUST NOT MOVE, and the dry run is what proves it rather than this comment:
--   * cost. cp.cost_unit is null on all three and get_consumable_cost_on_date requires
--     `cost_unit is not null and cost_unit > 0`, on both its dated branches.
--   * stock. update_consumable_metrics sums `cp.amount * units_per_case` only
--     `where sr.date_received > v_last_inventory_date and sr.date_received is not null`.
--     Null date, so the line is not in v_received at all.
--   * history. order_details.unit_cost_at_sale is stamped at sale time and nothing here
--     writes cost_unit, which is the only column
--     trg_propagate_consumable_purchase_cost_to_orders fires on.
--
-- NO REORDERING NEEDED HERE, unlike monin_sauce_cases.sql. That script had to say the SALE
-- side before the COUNT side, because the consumable write fires
-- trg_update_consumable_ordering and its recompute reads the product's case size. This
-- script never writes consumable_inventory, so there is no recompute to get wrong --
-- trg_consumable_purchase_add carries no column list and will recompute stock off this
-- write, which is exactly why the dry run below reads in_stock back.
-- See [[gotcha_a_recompute_reads_the_state_at_its_own_moment]].
--
-- When this PO is received, the receiving screen now asks for the case count per line
-- (shipped 2026-12-22, `28adceba`), so this is the last line of its kind that has to be
-- set by hand.

begin;

update public.consumable_inventory_purchased
   set units_per_case = 4
 where consumable_purchase_id in (
   '2e9bae8f-226a-4ea0-92ca-81081e10ac99',  -- Monin Caramel Sauce         104, PO-2026-008
   '6df3767b-8ef4-45b3-9f82-1ae906199b6d',  -- Monin Dark Chocolate         84, PO-2026-008
   '9840a48e-9329-4463-813e-9f9fa5ab7e21'   -- Monin White Chocolate Sauce 132, PO-2026-008
 );

commit;
