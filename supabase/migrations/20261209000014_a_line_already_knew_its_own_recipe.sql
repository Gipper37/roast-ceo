-- A line already knew its own recipe.
--
-- The second half of the Waikapu→UK clone residue. The first (20261125000004)
-- removed one bill-of-materials line; this one repairs 1,274 order lines whose
-- recipe_id points at Waikapu's recipe instead of the UK's.
--
-- ── Why there is no mapping here ────────────────────────────────────────────
-- Owner, 2026-11-25: "why are you mapping from usa to uk. aren't they just
-- separate?" They are, and he was right to stop it. I had been about to pair
-- Waikapu's "Sol Do Brasil" with the UK's "Brazil" because the names looked
-- close. The product those lines actually sit on says Golden Hour Kenya. A
-- name resemblance across two businesses is not evidence of anything.
--
-- There is no need to consult the other tenant at all. Every one of these
-- lines already carries the answer inside its own tenant: the product it is a
-- line FOR has its own recipe_id, UK-owned. So the repair is
-- `od.recipe_id := p.recipe_id` and Waikapu is never read.
--
-- ── This is the app's own rule, not a rule invented here ────────────────────
-- Of the UK lines written since the clone, 1,270 of 1,270 already satisfy
-- `od.recipe_id = p.recipe_id` -- no exceptions. Across the whole database
-- 2,129 lines differ from their product's recipe, and once these 1,285 are
-- set aside every remaining one (844) has `p.updated_at > o.order_date`: a
-- product re-recipe'd AFTER the order, which is honest drift and must not be
-- touched. So the identity holds at insert everywhere, and these rows are the
-- only ones that break it for a wrong reason.
--
-- There is no audit trail for products.recipe_id -- products_price_log covers
-- price only -- so the product's current recipe is the best available answer,
-- and it is strictly better than another company's. Said plainly rather than
-- implied: if a UK product has been re-recipe'd since the April load, these
-- back-dated lines inherit today's recipe rather than the one roasted at the
-- time. That is unknowable from this database, and it is still right to
-- prefer a UK recipe over a Waikapu one.
--
-- ── What the broken pointer was costing ─────────────────────────────────────
-- Nothing crossed tenants. All ten readers are scoped: seven functions are
-- invoker so RLS applies, both roast_detail views are security_invoker, and
-- recall_report -- the one SECURITY DEFINER -- binds v_company from
-- auth_company_ids() and filters every branch on it. The effect is subtraction,
-- not contamination: these lines read blank and drop out of the UK's roast
-- ledger, recall traceability and cost attribution.
--
-- ── Every trigger on order_details was read before writing this ─────────────
-- A recipe_id-only UPDATE is inert apart from the pointer, and each of these
-- was measured on the real rows rather than assumed:
--   handle_order_detail_logic   -- its money block is gated on quantity,
--                                  product_id, amount_override, discount_kind
--                                  and discount_value. None change, so no
--                                  unit_cost_at_sale re-stamp at today's cost.
--   its ungated tail            -- rewrites roasted_weight only when it is 0
--                                  and the product has a weight: 0 rows here.
--   record_list_price_when_missing -- ungated, and it WRITES list_price_total.
--                                  It sorts after guard_script_reprice, so the
--                                  guard would not catch it. It needs
--                                  total_price <> 0; all 1,274 carry 0. 0 rows.
--   trg_sync_consumable_usage_upd  -- gated on quantity/product_id: no stock
--                                  recompute, so no stampede over 1,274 rows.
--   trg_update_order_totals_upd -- gated on total_price/roasted_weight: silent.
--   guard_script_reprice        -- refuses a script only if a price column
--                                  moves. None does.
--   guard_posted_order_detail_immutable -- all 649 documents pass its carve-out,
--                                  verified term by term: closed_reason
--                                  'delivered', invoice_number null,
--                                  invoice_sent_at null, shop_order_ref null,
--                                  not legacy, paid_at null, invoice_state not
--                                  paid/partial, no un-voided allocation.
--   trg_audit_update, roast_plan_touch -- fire, and should.
--
-- ── Two things this deliberately does NOT do ────────────────────────────────
-- 1. Product uk-9cfc5c96 ("Golden Hour - Brazil", whose recipe_id currently
--    names Golden Hour Kenya) is left exactly as it is. Owner, asked which
--    recipe it should use: "dont touch it". Its 11 lines keep pointing at
--    Waikapu. That is a decision, not an oversight, and a later pass must not
--    "fix" it.
-- 2. No trigger guards order_details.recipe_id. It is the hottest table in the
--    app and the app has never produced one of these -- 1,270 of 1,270 correct
--    -- so a per-row cross-table lookup on every order line forever would be
--    paid to catch a fault only a bulk load script has ever caused. The 11
--    rows above would also violate it. The protection that fits the actual
--    risk is running the cross-tenant FK sweep after a tenant is cloned.

begin;

do $$
declare
  v_before integer;
  v_fixed  integer;
  v_after  integer;
begin
  select count(*) into v_before
    from public.order_details od
    join public.roast_recipes wk on wk.recipe_id = od.recipe_id
   where wk.company_id is distinct from od.company_id;

  -- Scoped by the fault, not by a tenant id: any line pointing at another
  -- company's recipe, whose own product names a recipe of the line's own
  -- company. Nothing is invented and nothing is read from the other tenant --
  -- the join to roast_recipes only IDENTIFIES the fault.
  update public.order_details od
     set recipe_id = p.recipe_id
    from public.products p,
         public.roast_recipes wk,
         public.roast_recipes ours
   where p.product_id    = od.product_id
     and wk.recipe_id    = od.recipe_id
     and ours.recipe_id  = p.recipe_id
     and wk.company_id   is distinct from od.company_id   -- the line is wrong
     and p.company_id    =  od.company_id                 -- its product is ours
     and ours.company_id =  od.company_id                 -- and so is the target
     and od.product_id  <> 'uk-9cfc5c96';                 -- owner: leave this one

  get diagnostics v_fixed = row_count;

  select count(*) into v_after
    from public.order_details od
    join public.roast_recipes wk on wk.recipe_id = od.recipe_id
   where wk.company_id is distinct from od.company_id;

  raise notice 'Cross-tenant recipe pointers: % before, % repaired, % left (expected: the Golden Hour - Brazil lines the owner kept).',
    v_before, v_fixed, v_after;

  -- A line left over that is NOT on the product he excluded means a case this
  -- migration did not understand -- a product with no recipe of its own, say.
  -- Better to stop than to half-repair and report success.
  if exists (
    select 1 from public.order_details od
      join public.roast_recipes wk on wk.recipe_id = od.recipe_id
     where wk.company_id is distinct from od.company_id
       and od.product_id <> 'uk-9cfc5c96')
  then
    raise exception
      'A cross-tenant recipe pointer survived on a product other than the one deliberately excluded. Its product has no same-company recipe to inherit; this needs a person.';
  end if;
end;
$$;

-- ── Verify ──────────────────────────────────────────────────────────────────
do $$
declare
  v_left      integer;
  v_identity  integer;
  v_money     integer;
begin
  -- Only the excluded product's lines may still cross.
  select count(*) into v_left
    from public.order_details od
    join public.roast_recipes wk on wk.recipe_id = od.recipe_id
   where wk.company_id is distinct from od.company_id;
  if v_left <> (select count(*) from public.order_details od2
                  join public.roast_recipes wk2 on wk2.recipe_id = od2.recipe_id
                 where wk2.company_id is distinct from od2.company_id
                   and od2.product_id = 'uk-9cfc5c96') then
    raise exception 'Cross-tenant recipe pointers remain outside the excluded product (% total).', v_left;
  end if;

  -- The repaired rows now satisfy the identity the app itself maintains.
  select count(*) into v_identity
    from public.order_details od
    join public.products p on p.product_id = od.product_id
   where od.recipe_id is not null
     and od.company_id = '752af3ed-4'
     and od.product_id <> 'uk-9cfc5c96'
     and od.recipe_id is distinct from p.recipe_id;
  if v_identity <> 0 then
    raise exception
      '% UK line(s) still disagree with their product''s recipe.', v_identity;
  end if;

  -- 🔴 The one that could genuinely fail: nothing paid for a money column.
  -- These lines all carried total_price 0 and list_price_total 0 before, and
  -- record_list_price_when_missing is ungated and sorts past the reprice
  -- guard, so this is the assertion that would catch it having fired.
  select count(*) into v_money
    from public.order_details od
    join public.orders o on o.order_id = od.order_id
   where od.company_id = '752af3ed-4'
     and o.order_date <= date '2026-04-08'
     and (coalesce(od.list_price_total, 0) <> 0 or coalesce(od.total_price, 0) <> 0);
  if v_money <> 0 then
    raise exception
      'A money column moved on % pre-clone UK line(s). Nothing here may write one.', v_money;
  end if;

  raise notice 'Recipe pointers repaired; every UK line now names a UK recipe, and no money column moved.';
end;
$$;

commit;
