-- One UPC may sit on several variants.
--
-- 20260907000031 made a UPC unique per company (uq_products_gtin), reasoning that two
-- variants sharing one is always a mistake. It is not: a variant is a size x CHANNEL,
-- so the same 12oz bag sold wholesale and sold retail is two variant rows and one
-- physical bag with one barcode on it. The index refused the second, so a roaster
-- could put the bag's UPC on only one of them. Shopify allows a barcode on any number
-- of variants for the same reason.
--
-- Nothing in the app or the database looks a product up BY its UPC, so no reader
-- assumed one row per code (checked 2026-12-22: no .eq('gtin'), no function joins on
-- it). The check-digit constraint stays: a UPC must still add up.
--
-- The unique index is replaced by a plain one on the same key, so a lookup by code
-- stays cheap if one is ever written. Prod holds 56 coded variants: both statements
-- are instant once the lock is taken.

begin;

set local lock_timeout = '5s';

drop index if exists public.uq_products_gtin;

create index if not exists ix_products_company_gtin
  on public.products (company_id, gtin) where gtin is not null;

do $$
begin
  if exists (select 1 from pg_index i join pg_class c on c.oid = i.indexrelid
              where i.indrelid = 'public.products'::regclass and i.indisunique
                and pg_get_indexdef(i.indexrelid) ilike '%(company_id, gtin)%') then
    raise exception 'a unique index on products (company_id, gtin) is still there';
  end if;
  if not exists (select 1 from pg_constraint where conname = 'products_gtin_valid'
                  and conrelid = 'public.products'::regclass) then
    raise exception 'products_gtin_valid is gone: a UPC must still pass its check digit';
  end if;
end $$;

commit;
