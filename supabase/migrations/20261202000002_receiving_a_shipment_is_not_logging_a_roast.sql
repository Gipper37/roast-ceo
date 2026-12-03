-- Receiving a shipment is not logging a roast.
--
-- Saving a received date on a purchase order fires trg_shipment_lot_recompute,
-- and the replay under it rewrites roast_log_lot_consumption. That chain is
-- SECURITY INVOKER, so it ran as the operator -- and that table's write policy
-- gates on auth_roast_log_company_ids(), which needs roast.log. Maile holds
-- accounting_admin: inventory.purchase yes, roast.log no. Measured as her, with
-- her JWT, on prod, inside an aborted block:
--
--   42501: new row violates row-level security policy
--          for table "roast_log_lot_consumption"
--
-- date_received and shipping_cost are columns of ONE update statement, so the
-- whole header rolled back and both values she typed were lost. The DELETE in
-- the same replay is the worse half: RLS turns a refused DELETE into zero rows
-- and raises nothing, so a receive with nothing to re-allocate would have left
-- the ledger stale in silence.
--
-- Same reasoning as 20260910000021 for the cost ledger: permission belongs on
-- the ACT -- receiving a purchase needs inventory.purchase, logging a roast
-- needs roast.log -- not on the bookkeeping that follows from it.
--
-- ───────────────────────────────────────────────────────────────────────────
-- WHY THE TWO FOREIGN KEYS SHIP IN THE SAME MIGRATION
--
-- I first told the owner this ALTER added no surface, "because a trigger
-- function is not user-callable and its only input is a row the caller's own
-- RLS let them write". That was WRONG, and the body is why:
--
--     SELECT DISTINCT origin, facility_id, company_id
--       FROM public.coffee_inventory_purchased
--      WHERE shipment_id = NEW.shipment_id
--
-- NEW.shipment_id only chooses WHICH cip rows. The (origin, facility_id) the
-- replay then works on are those rows' own columns, and `authenticated` holds
-- INSERT and UPDATE on all three. cip's FKs to coffee_inventory(origin_id) and
-- facilities(facility_id) are single-column, nothing ties either to
-- cip.company_id, and coffee_inventory's primary key is origin_id alone. So a
-- tenant could point a row it owns at another tenant's origin and fire the
-- trigger from its own shipment. Today the INVOKER status this ALTER removes is
-- the only thing stopping that write from landing.
--
-- So the fence has to be replaced, not just removed. Declarative beats a
-- doorman here: a doorman inside this function would guard this entry only, and
-- record_group_count_lbs, coffee_lot_count_recompute and deduct_one_roast are
-- three more INVOKER entries into the same replay. A composite FK guards the
-- DATA, so every path is covered and nothing can craft its way past it.
--
-- Measured on prod before writing this: 0 of 375 cip rows point at an origin or
-- a facility belonging to another company, and neither parent has a NULL
-- company_id, so both constraints validate as they are added. The 2 cip rows
-- with a NULL origin satisfy MATCH SIMPLE and the loop above already skips them.
--
-- NOT RETYPED. ALTER FUNCTION flips prosecdef and pins search_path without
-- touching the body; CREATE OR REPLACE would rewrite all of it.
--
-- NO GRANT CHANGES. 20260910000021 revoked EXECUTE on the cost-ledger writers
-- "because nothing calls them", and 20260910000022 had to put it back the same
-- day: a trigger FUNCTION runs without its invoker holding EXECUTE, but a
-- function it calls in turn does not. recompute_or_enqueue and
-- recompute_origin_lot_consumption keep theirs for exactly that reason.
--
-- WHAT THIS DOES NOT FIX, on purpose: record_group_count_lbs is INVOKER too and
-- calls the replay core directly, so an accounting_admin recording a group count
-- hits the identical refusal. accounting_admin is the only role holding
-- inventory.count without roast.log. That is a second decision -- the core
-- itself, or a doorman'd wrapper -- and it is on project_open_list.md.

begin;

-- The parents need a unique key on the pair before anything can reference it.
-- Both are redundant against the existing primary keys (origin_id, facility_id
-- are already unique on their own); they exist so the composite FKs below can
-- be declared at all.
alter table public.coffee_inventory
  add constraint coffee_inventory_origin_company_key
  unique (origin_id, company_id);

alter table public.facilities
  add constraint facilities_facility_company_key
  unique (facility_id, company_id);

-- A purchase row may only name an origin and a facility that belong to the same
-- company as the purchase. This is what makes the replay below safe to run with
-- definer rights: the (origin, facility) it reads can no longer be steered
-- outside the caller's own tenant.
alter table public.coffee_inventory_purchased
  add constraint coffee_inventory_purchased_origin_company_fkey
  foreign key (origin, company_id)
  references public.coffee_inventory (origin_id, company_id);

alter table public.coffee_inventory_purchased
  add constraint coffee_inventory_purchased_facility_company_fkey
  foreign key (facility_id, company_id)
  references public.facilities (facility_id, company_id);

alter function public.shipment_lot_recompute()
  security definer
  set search_path to 'public', 'pg_temp';

comment on function public.shipment_lot_recompute() is
  'Replays lot consumption after a shipment is received or voided. SECURITY DEFINER since 20261202000002: it is system bookkeeping fired by a trigger, and the operator receiving the purchase need not also hold roast.log. Tenancy is held by the two composite foreign keys added in that same migration -- coffee_inventory_purchased_origin_company_fkey and _facility_company_fkey -- NOT by this function, which reads (origin, facility_id) straight off the cip rows and does not check them.';

commit;
