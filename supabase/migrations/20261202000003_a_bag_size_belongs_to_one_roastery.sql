-- A bag size belongs to one roastery.
--
-- Owner, 2026-12-02: "why is 5lbs global. what about EU users. they shouldn't
-- see 5lbs as a standard."
--
-- He is right, and it is measurable. Social Hour Coffee Roasters UK
-- (company 752af3ed-4, facilities.country_code GB, company_parameters units =
-- 'kg') is offered exactly seven active coffee bag sizes today:
--
--   100g  1KG  227g  50g  "Case of 6"  Sample  ...and 5lbs
--
-- Six are theirs. The seventh is size_id 34e787be, company_id IS NULL, and it
-- carries product_type_id = 'ptype_coffee', so the product-type gate does not
-- filter it out -- it lands squarely in the coffee bag-size dropdown. It is also
-- the only one of the seven they cannot archive, because no write policy on this
-- table admits a NULL company_id (see below).
--
-- WHY IT IS GLOBAL, since that was the question: no migration made it. The audit
-- columns say it was one hand insert on 2026-02-24 08:30:16.825887+00 with
-- created_by 'ryhagler@gmail.com' -- the only email in created_by across all 42
-- rows of this table, and the only size row created that day. What let it
-- through is _archive/20260223100011_company_id_not_null.sql, landed the day
-- BEFORE, which hand-listed `size` among "global lookup tables" and so withheld
-- the CHECK (company_id IS NOT NULL) that products and every other tenant table
-- received. RLS did not reach this table until the ~2026-05 squash. So on
-- 2026-02-24 nothing refused a NULL, and nothing has since.
--
-- That premise was false. `size` is not a shared catalogue: 41 of its 42 rows
-- are tenant-owned, the lowest global share of any lookup table by a wide
-- margin, and two OTHER tenants already own a private "5lbs" of their own. Bag
-- sizes are a merchandising decision, and Shopify -- the model we follow -- ships
-- no global option-value list either; a size belongs to the shop.
--
-- Re-owning the row is the whole fix, and it fixes it everywhere at once rather
-- than screen by screen: products.size is a foreign key to size_id, which does
-- not change, so all 120 MCR variants and all 5,447 order lines keep pointing at
-- the same row and nothing re-reads. 5lbs then leaves every other tenant's offer
-- on all ~15 screens that read this table, the tenant-scoped duplicate check in
-- addSize becomes correct as written, and MCR gains the ability to rename,
-- re-weight and archive its own 5lb bag -- which it does not have today.
--
-- Written as a set-based UPDATE, not as a literal id, so it is correct on any
-- database: it re-owns a global size to the one company using it, and leaves
-- alone any global row that nobody uses or that two companies share. On prod
-- that is exactly one row, 34e787be -> 9ShiyDAXhV.
--
-- NOT DONE HERE, deliberately: `catalog_read_global` on public.size (SELECT
-- USING company_id IS NULL) should admit zero rows after this and is then a dead
-- path, but staging has not been read and a policy drop is not something to
-- guess at. It is harmless once the CHECK below is in place. On the list.
--
-- ALSO NOT DONE HERE: the four size UPDATE paths -- company/actions.ts:1087,
-- :1100 and products/actions.ts:1447, :1456 -- do not ask for rows back, so an
-- RLS refusal updates nothing, raises nothing, and the screen reports a
-- successful save. That is how "MCR cannot archive its own 5lb size" stayed
-- invisible. This migration removes today's instance of it; the pattern is a
-- separate defect and it is on the list.

begin;

update public.size s
   set company_id = (
         select min(p.company_id)
           from public.products p
          where p.size = s.size_id
       ),
       updated_at = now(),
       updated_by = 'migration-20261202000003'
 where s.company_id is null
   and (
         select count(distinct p.company_id)
           from public.products p
          where p.size = s.size_id
       ) = 1;

-- The guard 20260223100011 withheld on a false premise. NOT VALID so a global
-- row this UPDATE deliberately left alone cannot fail the release; every write
-- from here on is checked. Verified first that all five size write paths in the
-- app set company_id explicitly: company/actions.ts addSize,
-- products/actions.ts createSize and resolveCaseSize,
-- api/shopify/create-size/route.ts, and the QuickBooks importer's upsert.
alter table public.size
  add constraint size_company_id_not_null
  check (company_id is not null) not valid;

comment on column public.size.company_id is
  'The roastery this bag size belongs to. REQUIRED. Globals are not a concept on this table: it is a merchandising list, not a shared catalogue, and a NULL here offered one tenant''s imperial size to every other tenant (including a kg roastery in GB) while making it unarchivable by anybody, since no write policy admits a NULL. One row reached that state by hand on 2026-02-24, before this table had RLS or this CHECK; see 20261202000003.';

commit;
