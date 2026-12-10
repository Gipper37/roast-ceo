-- An item code is not a product name.
--
-- Owner, 2026-12-05, on the consumable "Monin SF Vanilla": renaming it in
-- inventory DID rename its product; renaming the product did NOT rename the
-- inventory item. And the requirement behind it -- staff need the supplier's
-- item code, customers must never see it.
--
-- THE ONE-WAY RENAME, root-caused.
--   inventory -> product WORKS, and it is a trigger, not an action:
--     renameConsumable (inventory/actions.ts:1789) writes only
--     consumable_inventory_item; trg_propagate_consumable_name ->
--     propagate_consumable_name_to_products() writes BOTH
--     product_groups.group_name AND products.product_name for every variant
--     with that source_consumable_id. Added by 20260715000001 (variant only),
--     widened to the group by 20260716000001.
--   product -> inventory HAS NO COUNTERPART. renameProductGroup
--     (products/actions.ts:119) writes group_name, then touches each child
--     variant to re-fire trg_build_product_name, and never reads
--     consumable_inventory. Worse, that touch is a deliberate no-op for resale
--     rows: compile_product_name() returns NULL when source_consumable_id IS
--     NOT NULL (20260715000001, to stop the old "srm" drift), so
--     build_product_name() returns NEW unchanged.
--   Net: renaming a resale product leaves THREE names and two of them stale.
--   On prod 44 of 107 resale variants had diverged.
--
-- WHY THE FIX IS A TRIGGER AND NOT A WRITE IN renameProductGroup. That action
-- is one of several writers of group_name -- the QuickBooks importer
-- (configuration/qbImportActions.ts:1335,1342), the Shopify mapping route and
-- the merge paths all write it too. Putting the write-back in the action fixes
-- one caller and leaves the rest one-way, which is exactly
-- gotcha_the_lock_is_on_the_caller_not_the_operation. It goes on the operation.
--
-- WHY A CODE COLUMN AND NOT A SECOND NAME. Asked; owner chose it. Shopify --
-- the model -- carries one customer-facing Title plus structured codes (SKU,
-- barcode, vendor) and renders Title + code on supplier-facing documents. A
-- second free-text name is a second thing to keep in step, and the two
-- migrations above are the record of failing to keep two in step. A code is
-- also matchable against a supplier catalogue; text buried in a name is not.
--
-- WHAT THE CODE IS DOING IN THE NAMES TODAY, which is the live bug: because the
-- Products page is the side that does not sync, that is where the codes
-- accumulated. 14 shop-VISIBLE products print a supplier code at a customer
-- right now -- "Monin Caramel 750ml (M-AR009A)", "Monin SF Hazelnut 750ml
-- (M-AS023A)", "Monin Blue Raspberry 1lt (M-FR195F)".
--
-- 🔴 A CONSUMABLE MAY BACK MORE THAN ONE PRODUCT, and the shipped trigger did
-- not know it. Measured on prod: 3 of 104 resale consumables back TWO product
-- groups each --
--     4.75 x .315 Tin Tie     -> "Tin Tie Case" | "Tin Tie Individual"
--     Toddy Cold Brew Filters -> "Toddy Cold Brew Filters" | "Toddy Filters"
--     Monin Basil Concentrate -> two groups of the same name
-- so a case and a single off one stock item are deliberately two products with
-- two names. 20260716000001's UPDATE has no such guard: renaming that tin tie
-- renames BOTH groups to "4.75 x .315 Tin Tie" and the distinction is gone. One
-- of three is not a coincidence to design around, it is the case the guard
-- exists for, so BOTH directions below propagate a NAME only when the
-- consumable backs exactly ONE group. The CODE propagates regardless: a code
-- identifies the stock item, and a case and a single legitimately share the
-- supplier's code for the tin tie.
--
-- NO NEW PERMISSION KEY, for the reason 20261116000001 gives for
-- order_status_emails_enabled: this is not a new thing to be allowed to do.
-- The code field on a consumable rides inventory.edit, on a product
-- product.edit, and the six document switches ride company.edit -- the key
-- companies_edit already enforces in RLS on the table they live on, so the
-- button and the policy admit the same role (company_admin) in both
-- directions.
--
-- NO COLUMN GRANT, and this was checked rather than assumed -- see
-- gotcha_a_new_column_inherits_no_column_privilege, where customers' UPDATE is
-- column-by-column so a new column is silently read-only. Read off prod:
--   consumable_inventory  authenticated=arwdxm/postgres   (relation-level)
--   product_groups        authenticated=arwxm/postgres    (relation-level)
--   companies             authenticated=rwxm/postgres     (relation-level)
-- and pg_attribute.attacl IS NULL on every column of all three, so there is no
-- column-level ACL for a new column to miss out on. The verify block asserts
-- the privilege anyway, because a privilege is the thing a block that reads
-- pg_attribute and pg_proc cannot see.

begin;

-- 🔴 A LOCK TIMEOUT, because section 2 takes ACCESS EXCLUSIVE on public.companies
-- and auth_is_demo_only() reads that table on every write to 181 others. The
-- whole transaction is a few seconds on prod's row counts, but an ALTER that
-- cannot get the lock does not wait politely: it queues, and everything behind
-- it queues too. Five seconds, then fail and roll back -- a red release is
-- cheaper than a locked-out roastery (gotcha_charging_a_roast_holds_locks_for_17_seconds).
set local lock_timeout = '5s';

-- ── 1. The code itself ─────────────────────────────────────────────
-- On the consumable because that is what a purchase order buys, and on the
-- group because product_groups IS the product and the owner wants the field on
-- roasted products too. Green coffee is deliberately untouched: the coffee PO
-- already prints Lot/Ref from the ordered line's lot_id
-- (inventory/shipments/[shipment_id]/page.tsx:552) and owner, 2026-12-05:
-- "no contract number though as we don't get that until after the PO is sent."
alter table public.consumable_inventory add column if not exists item_code text;
alter table public.product_groups       add column if not exists item_code text;

comment on column public.consumable_inventory.item_code is
  'The supplier''s own code for this item (Shopify''s "supplier SKU"). Printed on purchase orders beside the name so a vendor can match the line to their catalogue. NEVER customer-facing by default: the six companies.item_code_on_* switches decide which documents render it, and only the purchase-order one defaults on. Kept in step with product_groups.item_code by trigger in both directions.';

comment on column public.product_groups.item_code is
  'This product''s stock code (Shopify''s SKU). For a resale consumable it is the linked consumable_inventory.item_code, kept in step by trigger in both directions; for anything else it is the roastery''s own. Not a name: it reaches a customer-facing surface only when the matching companies.item_code_on_* switch is on.';

-- ── 2. Which documents may print the code ──────────────────────────
-- Owner, 2026-12-05: "make each of those a settings option for the company",
-- then: "leave all off by default except POs. and it shoud have a switch too."
-- So six switches, and the purchase order is one of them -- it is the document
-- the code exists for, but it is still a document, and a roastery that does not
-- want it there can say so. Every other default is off, which also means this
-- migration changes nothing anybody can see on the day it lands: it moves the
-- codes out of the names into a field, and the only place they come back is the
-- PO.
--
-- ON companies, NOT shop_config, and this is the second answer to the
-- question. shop_config looked right -- it already holds the branding the PO
-- letterhead reads -- but shop_config.slug is NOT NULL with no default, so a
-- roastery that has never opened a storefront has no row and cannot be given
-- one without inventing its public address. Read off prod: 3 of 5 companies
-- have no shop_config row. Those three still send purchase orders, so the
-- switches would have been unreachable for the majority of tenants, and a
-- settings card would have offered six toggles that every save refused.
-- companies is the one per-tenant row that always exists -- it IS the tenant --
-- and "which of our documents print a supplier's code" is a company-wide
-- policy, not a storefront setting.
alter table public.companies
  add column if not exists item_code_on_purchase_orders boolean not null default true,
  add column if not exists item_code_on_storefront      boolean not null default false,
  add column if not exists item_code_on_invoices        boolean not null default false,
  add column if not exists item_code_on_order_emails    boolean not null default false,
  add column if not exists item_code_on_packing_notes   boolean not null default false,
  add column if not exists item_code_on_bag_labels      boolean not null default false;

-- 🔴 AND THE DEFAULTS AGAIN, EXPLICITLY, because `add column if not exists` is
-- a no-op on a database that already has the column -- including its OLD
-- default. An earlier copy of this file defaulted packing notes and bag labels
-- to true; it reached no database that matters, but a migration that is only
-- correct on a database that has never seen it is not correct. The verify
-- block below caught this on exactly such a database, which is what it is for.
alter table public.companies
  alter column item_code_on_purchase_orders set default true,
  alter column item_code_on_storefront      set default false,
  alter column item_code_on_invoices        set default false,
  alter column item_code_on_order_emails    set default false,
  alter column item_code_on_packing_notes   set default false,
  alter column item_code_on_bag_labels      set default false;

comment on column public.companies.item_code_on_storefront is
  'Whether the shop prints an item code beside a product name. Default FALSE: a supplier''s code is not for a customer, and 14 shop-visible products were printing one when this landed.';
comment on column public.companies.item_code_on_invoices is
  'Whether invoices and invoice PDFs print the item code. Default FALSE.';
comment on column public.companies.item_code_on_order_emails is
  'Whether order confirmation and order status emails print the item code. Default FALSE.';
comment on column public.companies.item_code_on_packing_notes is
  'Whether packing labels and delivery notes print the item code. Default FALSE: a packing note goes in the box, so a customer reads it.';
comment on column public.companies.item_code_on_bag_labels is
  'Whether the bag-label sheet prints the item code. Default FALSE: the label is on the bag the customer holds.';
comment on column public.companies.item_code_on_purchase_orders is
  'Whether a purchase order prints the item code beside what is being ordered. Default TRUE, and the only one of these defaulting on: the code is the supplier''s own, and it is what makes an order unambiguous to them.';

-- ── 3. A shared helper, so both directions agree on "one product" ──
-- One function, called by both triggers, so the two can never drift on what
-- counts as safe to rename. STABLE and not definer: both callers are triggers
-- running as the writer, and the rows they count are rows that writer can see.
create or replace function public.consumable_backs_one_group(p_consumable_id text)
  returns boolean
  language sql
  stable
as $function$
  select count(distinct p.group_id) = 1
    from public.products p
   where p.source_consumable_id = p_consumable_id
     and p.group_id is not null;
$function$;

comment on function public.consumable_backs_one_group(text) is
  'Whether this consumable is sold as exactly one product. A name may only propagate between a consumable and its product when this is true: on prod 3 of 104 resale consumables back two groups each ("Tin Tie Case" and "Tin Tie Individual" off one tin tie), and renaming either one cannot rename the other. A code is exempt -- the code identifies the stock item, which both products genuinely share.';

-- ── 4. The propagation carries the code, and stops clobbering siblings ──
-- Built on the body deployed on prod (pg_get_functiondef), not retyped from the
-- migration that created it: gotcha_never_retype_a_function_body.
create or replace function public.propagate_consumable_name_to_products()
  returns trigger
  language plpgsql
as $function$
begin
  if new.consumable_inventory_item is distinct from old.consumable_inventory_item then
    -- Rename the PRODUCT (the product_group) this consumable is sold as -- but
    -- only when there is exactly one, or a rename erases the difference
    -- between a case and a single.
    if public.consumable_backs_one_group(new.consumable_inventory_id) then
      update public.product_groups pg
         set group_name = new.consumable_inventory_item,
             updated_at = now()
        from public.products p
       where p.group_id = pg.group_id
         and p.source_consumable_id = new.consumable_inventory_id
         and pg.group_name is distinct from new.consumable_inventory_item;
    end if;

    -- Rename the variant(s) from THEIR OWN GROUP, not from the consumable.
    -- Resale is unsized, so a variant's name is its product's name; reading it
    -- off the group is right for the single-group case (the group was just
    -- renamed above) and is the only thing that is right for the two-group
    -- case, where the old body gave both variants the consumable's name.
    -- shop_display_name is left alone, as it always has been.
    update public.products p
       set product_name = pg.group_name,
           updated_at   = now()
      from public.product_groups pg
     where pg.group_id = p.group_id
       and p.source_consumable_id = new.consumable_inventory_id
       and p.product_name is distinct from pg.group_name;
  end if;

  -- The code travels the same road as the name, in its own IF: a code can
  -- change without the name changing, and the trigger now fires on either.
  -- No one-group guard -- see consumable_backs_one_group's comment.
  if new.item_code is distinct from old.item_code then
    update public.product_groups pg
       set item_code  = new.item_code,
           updated_at = now()
      from public.products p
     where p.group_id = pg.group_id
       and p.source_consumable_id = new.consumable_inventory_id
       and pg.item_code is distinct from new.item_code;
  end if;

  return null; -- AFTER trigger
end;
$function$;

-- The trigger has to watch item_code too, or the IF above is dead.
drop trigger if exists trg_propagate_consumable_name on public.consumable_inventory;
create trigger trg_propagate_consumable_name
  after update of consumable_inventory_item, item_code on public.consumable_inventory
  for each row execute function public.propagate_consumable_name_to_products();

-- ── 5. The write-back: the direction that was missing ──────────────
-- A resale product and its inventory item are two sides of one thing, and the
-- owner renames from whichever screen he is on.
--
-- IT TERMINATES, and that is worth checking rather than asserting. Renaming a
-- group fires this, which writes the consumable; that fires the propagation,
-- which writes the group back; the group's value is now equal, so
-- `pg.group_name is distinct from` matches no rows and the chain stops at depth
-- three. Same from the other side. Every write in both functions is guarded by
-- IS DISTINCT FROM, which is what makes that true -- do not remove one.
create or replace function public.propagate_group_name_to_consumable()
  returns trigger
  language plpgsql
as $function$
declare
  v_consumable_id text;
begin
  -- The consumable this product is sold out of, if it is a resale product.
  select p.source_consumable_id
    into v_consumable_id
    from public.products p
   where p.group_id = new.group_id
     and p.source_consumable_id is not null
   limit 1;

  if v_consumable_id is null then
    return null; -- not a resale product; nothing on the inventory side to touch
  end if;

  if new.group_name is distinct from old.group_name
     and public.consumable_backs_one_group(v_consumable_id) then
    update public.consumable_inventory
       set consumable_inventory_item = new.group_name,
           updated_at                = now()
     where consumable_inventory_id = v_consumable_id
       and consumable_inventory_item is distinct from new.group_name;
  end if;

  if new.item_code is distinct from old.item_code then
    update public.consumable_inventory
       set item_code  = new.item_code,
           updated_at = now()
     where consumable_inventory_id = v_consumable_id
       and item_code is distinct from new.item_code;
  end if;

  return null; -- AFTER trigger
end;
$function$;

comment on function public.propagate_group_name_to_consumable() is
  'Renaming a product renames the inventory item it is sold out of. The mirror of propagate_consumable_name_to_products, which had no counterpart: renaming a resale product wrote group_name and nothing else, leaving the consumable and -- because compile_product_name skips resale rows -- the variant name both stale. On the operation and not in renameProductGroup, because the QuickBooks importer, the Shopify mapping route and the merge paths write group_name too. Refuses to rename a consumable that backs more than one product.';

drop trigger if exists trg_propagate_group_name on public.product_groups;
create trigger trg_propagate_group_name
  after update of group_name, item_code on public.product_groups
  for each row execute function public.propagate_group_name_to_consumable();


-- ── 6. Splitting the codes out of the names that already carry them ──
-- Owner, 2026-12-05: "strip the code and put into code field, put the size in
-- the size field".
--
-- WRITTEN AS A PARSE, NOT AS A LIST OF IDS, so it is correct on any tenant's
-- database -- MCR is the test case, not the spec. What it does on prod, read
-- before it was written here: 11 consumable names and 14 group names, 25 rows,
-- every one of them a real supplier code.
--
-- 🔴 THE PATTERN IS DELIBERATELY TIGHT, and the loose version is why. The first
-- cut, `\([A-Z0-9][A-Za-z0-9/-]+\)`, also matched "Maui Blend - Blue Bag
-- (Safeway)", "Organic Flavor (Peru)", "Beardy Brew (Vinyl)" and "Piko Espresso
-- (Vinyl)" -- four coffee products where the bracket is part of the NAME, a
-- customer and a collaborator. A code here must be UPPERCASE-only and must
-- contain a digit, which admits M-AR009A, AF-4490 and 106604 and rejects all
-- four of those. feedback_a_loose_query_manufactures_a_finding.
--
-- The size list is matched case-insensitively and anchored to the end of what
-- is left after the code comes out, so "25 Lbs", "8LBS", "750ml", "64oz" and
-- "1lt" all land in unit_size and nothing mid-name is touched.
--
-- NOTHING IS OVERWRITTEN: item_code and unit_size are only filled where they
-- are empty (coalesce), so a re-run is a no-op and a value already entered by
-- hand wins. A name that is nothing BUT a code is left alone rather than blanked.
create temporary table _item_code_split on commit drop as
with
  consumable_parsed as (
    select 'consumable'::text as kind,
           ci.consumable_inventory_id as id,
           ci.consumable_inventory_id as cid,
           (regexp_match(ci.consumable_inventory_item,
              '[(]([A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*)[)]'))[1] as code,
           btrim(regexp_replace(ci.consumable_inventory_item,
              '[[:space:]]*[(][A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*[)]', '', 'g')) as no_code
      from public.consumable_inventory ci
     where ci.consumable_inventory_item ~ '[(][A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*[)]'
  ),
  group_parsed as (
    select 'group'::text as kind,
           pg.group_id::text as id,
           (select p.source_consumable_id
              from public.products p
             where p.group_id = pg.group_id
               and p.source_consumable_id is not null
             limit 1) as cid,
           (regexp_match(pg.group_name,
              '[(]([A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*)[)]'))[1] as code,
           btrim(regexp_replace(pg.group_name,
              '[[:space:]]*[(][A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*[)]', '', 'g')) as no_code
      from public.product_groups pg
     where pg.group_name ~ '[(][A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*[)]'
  ),
  all_parsed as (select * from consumable_parsed union all select * from group_parsed)
select kind, id, cid, code,
       (regexp_match(no_code,
          '[[:space:]]([0-9]+(\.[0-9]+)?[[:space:]]?(lbs|lb|gal|kg|ml|oz|ct|pk|lt|l|g)|[0-9]+/[0-9]+(oz|gal))[[:space:]]*$',
          'i'))[1] as sz,
       btrim(regexp_replace(no_code,
          '[[:space:]]([0-9]+(\.[0-9]+)?[[:space:]]?(lbs|lb|gal|kg|ml|oz|ct|pk|lt|l|g)|[0-9]+/[0-9]+(oz|gal))[[:space:]]*$',
          '', 'i')) as nm
  from all_parsed;

-- 6a. Consumables whose own name carried the code.
update public.consumable_inventory ci
   set consumable_inventory_item = s.nm,
       item_code  = coalesce(ci.item_code, s.code),
       unit_size  = coalesce(nullif(btrim(coalesce(ci.unit_size, '')), ''), s.sz),
       updated_at = now()
  from _item_code_split s
 where s.kind = 'consumable'
   and ci.consumable_inventory_id = s.id
   and s.nm <> '';

-- 6b. Products whose name carried the code. The code and the pack size belong
-- on the inventory item -- that is where a purchase order reads them -- and the
-- cleaned name goes on both sides. Both writes are explicit rather than left to
-- the triggers above, so the end state of this release does not depend on which
-- order they happen to fire in. Where the two names disagreed the group's wins:
-- it is the one he edited last, which is why this also corrects "Monin Lavendar"
-- to "Monin Lavender" and "Monin Raspeberry" to "Monin Raspberry".
update public.consumable_inventory ci
   set consumable_inventory_item = s.nm,
       item_code  = coalesce(ci.item_code, s.code),
       unit_size  = coalesce(nullif(btrim(coalesce(ci.unit_size, '')), ''), s.sz),
       updated_at = now()
  from _item_code_split s
 where s.kind = 'group'
   and s.cid is not null
   and ci.consumable_inventory_id = s.cid
   and s.nm <> ''
   and public.consumable_backs_one_group(s.cid);

update public.product_groups pg
   set group_name = s.nm,
       item_code  = coalesce(pg.item_code, s.code),
       updated_at = now()
  from _item_code_split s
 where s.kind = 'group'
   and pg.group_id::text = s.id
   and s.nm <> '';

-- 6c. The variant names, from their own group. Closes the divergence the
-- one-way rename left behind, and it is the whole point of the release: a
-- resale variant's name IS its group's name, which is why compile_product_name()
-- returns NULL for these rows.
--
-- 🔴 THE SIZE OF IT, MEASURED RATHER THAN GUESSED: 45 resale variants on prod
-- disagree with their group today and 33 of them are still rewritten after 6a
-- and 6b have stripped the codes. An earlier copy of this comment said "4",
-- which was the count of ONE pattern in it ("Tin Tie Case - Wholesale" against
-- a group called "Tin Tie Case") read as the whole. Most of the 33 GAIN detail,
-- because the group carries the size the variant lost ("Monin Caramel" ->
-- "Monin Caramel 750ml"), and three are typo fixes. Five lose or contradict
-- something, because the group name and the variant name disagree on prod
-- today and this makes the group win:
--   Guittard Sweet Ground Chocolate Syrup -> Guittard Chocolate Sauce
--   Guittard White Choc Sauce 125oz       -> Guittard White Chocolate Sauce
--   Hibiscus Tea 50/1oz                   -> Hibiscus Tea 48/1Gal
--   Mango Black 50/1oz                    -> Mango Black 48/1Gal
--   Traditional Black Tea 50/1oz          -> Traditional Black Tea 48/1Gal
-- The group wins deliberately: product_groups IS the product, the pack size
-- lives in products.size and not in the name, and from here a rename on the
-- product reaches every variant, so a group name that turns out to be the wrong
-- one is a thirty-second fix in the app instead of a stale row forever. All 45
-- before/after pairs are recorded in project_open_list.md before this runs.
--
-- Reading the name off the group rather than the consumable is what keeps the
-- two-group cases right.
update public.products p
   set product_name = pg.group_name,
       updated_at   = now()
  from public.product_groups pg
 where pg.group_id = p.group_id
   and p.source_consumable_id is not null
   and p.product_name is distinct from pg.group_name;

-- ── 7. Verify ──────────────────────────────────────────────────────
-- Asserting only what this release guarantees, never what the design forbids:
-- gotcha_a_verify_block_that_can_only_raise.
do $verify$
declare
  v_n     integer;
  v_txt   text;
begin
  -- 1. The columns.
  select count(*) into v_n from information_schema.columns
   where table_schema = 'public'
     and (   (table_name = 'consumable_inventory' and column_name = 'item_code')
          or (table_name = 'product_groups'       and column_name = 'item_code')
          or (table_name = 'companies' and column_name in (
                'item_code_on_storefront', 'item_code_on_invoices',
                'item_code_on_order_emails', 'item_code_on_packing_notes',
                'item_code_on_bag_labels', 'item_code_on_purchase_orders')));
  if v_n <> 8 then
    raise exception 'expected 8 new columns, found %', v_n;
  end if;

  -- 1b. And their defaults, because the default IS the behaviour on the day
  --     this lands: every document a customer reads must start off, and the
  --     purchase order must start on. Owner, 2026-12-05: "leave all off by
  --     default except POs."
  select count(*) into v_n from information_schema.columns
   where table_schema = 'public' and table_name = 'companies'
     and column_name in ('item_code_on_storefront', 'item_code_on_invoices',
                         'item_code_on_order_emails', 'item_code_on_packing_notes',
                         'item_code_on_bag_labels')
     and column_default = 'false';
  if v_n <> 5 then
    raise exception 'expected 5 customer-facing item-code switches defaulting false, found %', v_n;
  end if;

  select count(*) into v_n from information_schema.columns
   where table_schema = 'public' and table_name = 'companies'
     and column_name = 'item_code_on_purchase_orders'
     and column_default = 'true';
  if v_n <> 1 then
    raise exception 'item_code_on_purchase_orders does not default true';
  end if;

  -- 2. THE PRIVILEGE, which is the thing items 1 and 3 cannot see. A new column
  --    on a table whose UPDATE is granted column by column is silently
  --    read-only and everything else still goes green.
  if not (has_column_privilege('authenticated', 'public.consumable_inventory', 'item_code', 'UPDATE')
      and has_column_privilege('authenticated', 'public.consumable_inventory', 'item_code', 'SELECT')
      and has_column_privilege('authenticated', 'public.product_groups',       'item_code', 'UPDATE')
      and has_column_privilege('authenticated', 'public.product_groups',       'item_code', 'SELECT')
      and has_column_privilege('authenticated', 'public.companies', 'item_code_on_storefront',    'UPDATE')
      and has_column_privilege('authenticated', 'public.companies', 'item_code_on_invoices',      'UPDATE')
      and has_column_privilege('authenticated', 'public.companies', 'item_code_on_order_emails',  'UPDATE')
      and has_column_privilege('authenticated', 'public.companies', 'item_code_on_packing_notes', 'UPDATE')
      and has_column_privilege('authenticated', 'public.companies', 'item_code_on_bag_labels',    'UPDATE')
      and has_column_privilege('authenticated', 'public.companies', 'item_code_on_purchase_orders', 'UPDATE')) then
    raise exception 'authenticated cannot read/write one of the new columns: the field would render, accept typing and never save';
  end if;

  -- 3. Both triggers wired, and each watching BOTH of its columns -- a trigger
  --    that fires only on the name makes the code half of each function dead.
  select count(*) into v_n
    from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
   where not t.tgisinternal
     and (   (c.relname = 'consumable_inventory' and t.tgname = 'trg_propagate_consumable_name')
          or (c.relname = 'product_groups'       and t.tgname = 'trg_propagate_group_name'));
  if v_n <> 2 then
    raise exception 'expected both propagation triggers, found %', v_n;
  end if;

  select pg_get_triggerdef(t.oid) into v_txt from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
   where c.relname = 'consumable_inventory' and t.tgname = 'trg_propagate_consumable_name';
  if v_txt not like '%item_code%' or v_txt not like '%consumable_inventory_item%' then
    raise exception 'trg_propagate_consumable_name does not watch both columns: %', v_txt;
  end if;

  select pg_get_triggerdef(t.oid) into v_txt from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
   where c.relname = 'product_groups' and t.tgname = 'trg_propagate_group_name';
  if v_txt not like '%item_code%' or v_txt not like '%group_name%' then
    raise exception 'trg_propagate_group_name does not watch both columns: %', v_txt;
  end if;

  -- 4. Both directions actually call the one-group guard. Asserted on the
  --    function bodies because this is the assertion that a sibling product
  --    does not get renamed, and there is no catalogue row that says so.
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public'
         and p.proname in ('propagate_consumable_name_to_products', 'propagate_group_name_to_consumable')
         and p.prosrc like '%consumable_backs_one_group%') <> 2 then
    raise exception 'one of the two propagation functions does not consult consumable_backs_one_group';
  end if;

  -- 5. No name on either side still carries a code the parse should have taken.
  select count(*) into v_n from (
    select 1 from public.consumable_inventory
     where consumable_inventory_item ~ '[(][A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*[)]'
    union all
    select 1 from public.product_groups
     where group_name ~ '[(][A-Z0-9][A-Z0-9/-]*[0-9][A-Z0-9/-]*[)]'
  ) x;
  if v_n <> 0 then
    raise exception '% name(s) still carry an item code after the split', v_n;
  end if;

  -- 6. Every code the parse found landed in a code column. Guards the case
  --    where the name was cleaned but the code went nowhere -- the one outcome
  --    of this release that loses information.
  select count(*) into v_n
    from _item_code_split s
   where s.code is not null
     and s.nm <> ''
     and not exists (
           select 1 from public.consumable_inventory ci
            where ci.consumable_inventory_id = coalesce(s.cid, s.id) and ci.item_code = s.code)
     and not exists (
           select 1 from public.product_groups pg
            where pg.group_id::text = s.id and pg.item_code = s.code);
  if v_n <> 0 then
    raise exception '% parsed code(s) were stripped from a name but not stored', v_n;
  end if;

  -- 7. The names that must NOT have been merged are still distinct. The three
  --    two-group consumables are the whole reason for the guard, so the release
  --    says out loud that they survived it.
  select count(*) into v_n from (
    select ci.consumable_inventory_id
      from public.consumable_inventory ci
      join public.products p on p.source_consumable_id = ci.consumable_inventory_id
     group by ci.consumable_inventory_id
    having count(distinct p.group_id) > 1
  ) multi
   where (select count(distinct pg.group_name) from public.products p
            join public.product_groups pg on pg.group_id = p.group_id
           where p.source_consumable_id = multi.consumable_inventory_id) = 1
     and (select count(distinct p.group_id) from public.products p
           where p.source_consumable_id = multi.consumable_inventory_id) > 1;
  -- One of the three ("Monin Basil Concentrate") genuinely has two groups of
  -- the same name already, so 1 is the expected count here, not 0.
  if v_n > 1 then
    raise exception '% multi-product consumable(s) had their product names collapsed into one', v_n;
  end if;

  raise notice 'item_code: 8 columns with the right defaults, privileges held, 2 triggers watching both columns each, both directions guarded, 0 codes left in a name';
end
$verify$;

notify pgrst, 'reload schema';

commit;
