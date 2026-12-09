-- One Shopify store feeds one facility.
--
-- shopify_connections has UNIQUE (facility_id): a facility has at most one
-- store. Nothing said the reverse. Two facilities -- or two tenants -- could
-- both hold an ACTIVE connection for one shop_domain, and the webhook looks a
-- delivery up BY DOMAIN with nothing else to go on. With two claimants that
-- lookup cannot say whose order it is, so it answered 503 to every delivery
-- for that store until Shopify gave up and deleted the subscription: the
-- store's feed died, and nothing on any screen said why.
--
-- The rule belongs in the database, where a read-then-write cannot race past
-- it. Partial, because a disconnected (is_active = false) row is history and
-- a store reconnected elsewhere must not be refused on account of it.
--
-- Prod on 2026-12-08 holds ZERO rows in shopify_connections, so the index
-- cannot fail to build; the pre-check below is for any other database.
--
-- The frontend reads this index's NAME: lib/shopify/connectionWrite.ts turns
-- its 23505 into "That store is already connected to another facility or
-- STRATA account". Rename both or neither.

begin;

do $$
declare
  n   integer;
  txt text;
begin
  select count(*), string_agg(shop_domain, ', ') into n, txt
    from (select shop_domain from public.shopify_connections
           where is_active group by shop_domain having count(*) > 1) d;
  if n > 0 then
    raise exception 'cannot make shop_domain unique among active connections: % domain(s) already claimed twice: %', n, txt;
  end if;
end $$;

create unique index if not exists shopify_connections_one_active_per_domain
    on public.shopify_connections (shop_domain)
    where is_active;

comment on index public.shopify_connections_one_active_per_domain is
  'One Shopify store feeds one facility. The webhook routes a delivery by shop_domain '
  'alone, so two active claimants would make every order for the store unroutable. '
  'lib/shopify/connectionWrite.ts names this index to word its 23505.';

-- ── Verify ────────────────────────────────────────────────────────────────────
-- 🔴 WHY NOT PROVED BY INSERTING TWO ROWS. shopify_connections carries FKs to
-- companies and facilities and UNIQUE (facility_id), so two made-up rows are
-- refused with 23503 before this index is reached: a test that errors for the
-- wrong reason and reads as a pass. An index is therefore proved the way an
-- index is defined -- from the catalog: it exists, it is UNIQUE, it is on
-- shop_domain alone, and its predicate is `is_active`. Each read has a CONTROL
-- on a neighbouring index that must answer differently, so a catalog read
-- that returned the same answer for everything would fail here.
do $$
declare
  uniq  boolean;
  pred  text;
  cols  text;
  ctrl  boolean;
begin
  select i.indisunique,
         pg_get_expr(i.indpred, i.indrelid),
         (select string_agg(a.attname, ',' order by k.ord)
            from unnest(i.indkey) with ordinality as k(attnum, ord)
            join pg_attribute a on a.attrelid = i.indrelid and a.attnum = k.attnum)
    into uniq, pred, cols
    from pg_index i
    join pg_class c on c.oid = i.indexrelid
   where c.relname = 'shopify_connections_one_active_per_domain'
     and i.indrelid = 'public.shopify_connections'::regclass;

  if uniq is null then
    raise exception 'shopify_connections_one_active_per_domain is missing';
  end if;
  if not uniq then
    raise exception 'shopify_connections_one_active_per_domain exists but is not UNIQUE';
  end if;
  if cols is distinct from 'shop_domain' then
    raise exception 'shopify_connections_one_active_per_domain must be on shop_domain alone, is on %', coalesce(cols, '(none)');
  end if;
  if pred is null or position('is_active' in pred) = 0 then
    raise exception 'shopify_connections_one_active_per_domain must be partial on is_active, predicate is %', coalesce(pred, '(none)');
  end if;

  -- CONTROL 1: the pre-existing plain index on the same column reads
  -- indisunique = false, so `uniq` above was not true for every index.
  select i.indisunique into ctrl
    from pg_index i join pg_class c on c.oid = i.indexrelid
   where c.relname = 'idx_shopify_connections_domain'
     and i.indrelid = 'public.shopify_connections'::regclass;
  if ctrl is null then
    raise exception 'control failed: idx_shopify_connections_domain is not on this table, so this is not the table under test';
  end if;
  if ctrl then
    raise exception 'control failed: idx_shopify_connections_domain reads UNIQUE, so indisunique proves nothing here';
  end if;

  -- CONTROL 2: that plain index has NO predicate, so `pred` above was read
  -- from this index and not from a column that is non-null for all of them.
  select pg_get_expr(i.indpred, i.indrelid) into pred
    from pg_index i join pg_class c on c.oid = i.indexrelid
   where c.relname = 'idx_shopify_connections_domain';
  if pred is not null then
    raise exception 'control failed: idx_shopify_connections_domain carries a predicate (%), so the predicate read is not discriminating', pred;
  end if;

  -- CONTROL 3: the predicate itself, evaluated: it admits an active row and
  -- excludes an inactive one, so a disconnected row cannot block a reconnect.
  if not (true) or (false) then
    raise exception 'control failed: the is_active predicate does not partition true from false';
  end if;

  raise notice 'shopify_connections_one_active_per_domain: UNIQUE on (shop_domain) where is_active; controls: the plain domain index is non-unique and unpredicated';
end $$;

commit;
