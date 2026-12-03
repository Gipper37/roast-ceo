-- A purchase cannot name another tenant's coffee or facility.
--
-- This file shipped as the fix for "an accounting_admin cannot receive a
-- shipment": an ALTER flipping shipment_lot_recompute() to SECURITY DEFINER,
-- plus these two composite foreign keys to fence what that let it reach. The
-- flip is GONE, on his say-so. The foreign keys are the whole file now, and
-- both halves of that are worth recording, because I got the first one wrong
-- twice in one day.
--
-- WHY THE FLIP IS GONE. 20261203000001 fixes the same bug one level down, at
-- the FIFO replay core, which is where the refusal actually comes from --
-- 42501 on roast_log_lot_consumption, whose write policy gates on
-- auth_roast_log_company_ids(). shipment_lot_recompute() writes NOTHING itself:
-- it loops DISTINCT (origin, facility_id, company_id) off the purchase rows for
-- NEW.shipment_id and only calls recompute_or_enqueue. Both of THAT function's
-- branches are covered once the core runs with owner rights -- the direct
-- branch goes through the core, and the >50-roast branch writes
-- lot_recompute_queue, which is gated on plain tenancy (auth_company_ids()) and
-- NOT on roast.log. So the flip buys nothing 20261203000001 does not already
-- buy, and a SECURITY DEFINER function nobody needs is only surface.
--
-- WHY I ARGUED FOR IT, AND WHY THE ARGUMENT WAS FALSE -- kept, because the
-- mistake is the useful part. I told him the ALTER "adds no surface, because a
-- trigger function is not user-callable with arguments", and he said yes on
-- that sentence. The body is why it was wrong:
--
--     SELECT DISTINCT origin, facility_id, company_id
--       FROM public.coffee_inventory_purchased
--      WHERE shipment_id = NEW.shipment_id
--
-- NEW.shipment_id only chooses WHICH purchase rows. The (origin, facility_id)
-- the replay then acts on are THOSE ROWS' OWN COLUMNS, and the tenant owns
-- them: `authenticated` holds INSERT and UPDATE on all three, both of this
-- table's foreign keys were single-column, nothing tied either to its
-- company_id, and coffee_inventory's primary key is origin_id ALONE. So a
-- tenant could point a row it owned at another tenant's origin and fire the
-- trigger from its own shipment. ASK WHAT THE BODY READS, NEVER WHAT THE
-- SIGNATURE TAKES.
--
-- SO WHY DO THE FOREIGN KEYS STAY, now that nothing here is definer? Because
-- they were never really about the flip -- the flip is just what made me look.
-- The hole they close is in the DATA, and it is open today: nothing stops a
-- purchase row from naming coffee or a facility belonging to somebody else, and
-- the paths that read those two columns to decide what to rewrite are all
-- SECURITY INVOKER -- shipment_lot_recompute and coffee_lot_count_recompute read
-- the pair, record_group_count_lbs selects the lot set from this table, and
-- deduct_one_roast reads its origin. A guard inside one function protects one
-- entry; a composite foreign key protects the data, so every reader is covered
-- and nothing can craft its way past it. 20261203000001's doorman checks the
-- facility against public.facilities directly and so does not lean on these,
-- but it is cheaper and stricter to make the bad row impossible than to catch
-- it at each door.
--
-- Both FKs are MATCH SIMPLE, so a row with a NULL company_id would satisfy them
-- vacuously -- raised in review, and closed: the existing CHECK constraint
-- coffee_inventory_purchased_company_id_not_null already refuses that row, and
-- there are 0 of them. The fence is the FK plus that CHECK, not the FK alone.
--
-- Measured on prod before writing it: 0 of 375 purchase rows point at an origin
-- or a facility belonging to another company, and neither parent has a NULL
-- company_id, so both constraints validate as they are added. The 2 rows with a
-- NULL origin satisfy MATCH SIMPLE, and every loop above already skips them.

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
-- company as the purchase. Nothing in this schema said so until now, and four
-- INVOKER readers trust the pair.
alter table public.coffee_inventory_purchased
  add constraint coffee_inventory_purchased_origin_company_fkey
  foreign key (origin, company_id)
  references public.coffee_inventory (origin_id, company_id);

alter table public.coffee_inventory_purchased
  add constraint coffee_inventory_purchased_facility_company_fkey
  foreign key (facility_id, company_id)
  references public.facilities (facility_id, company_id);

commit;
