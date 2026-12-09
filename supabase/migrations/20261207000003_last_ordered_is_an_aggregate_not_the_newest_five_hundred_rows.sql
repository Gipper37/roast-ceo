-- LAST ORDERED IS AN AGGREGATE, NOT THE NEWEST FIVE HUNDRED ROWS.
--
-- The New Order form sorts customers and product variants by recency, so the
-- ones you reach for most recently float to the top. It got the dates from
-- fetchOrderSortData, which read the newest 500 `orders` rows and the newest
-- 1000 `order_details` rows and took the first date it saw per key. A row cap
-- is not a date window: on MCR's facility those caps reach back only to
-- 2026-10-12 and 2026-11-13, so
--
--     138 of 220 customers         and   219 of 378 product variants
--
-- had no date at all and sorted as if they had never been ordered -- 37% and
-- 42%. The cap also tightens silently as the roastery gets busier, and 1000 is
-- exactly PostgREST's own response cap, so that read could never have returned
-- more however the limit was written.
--
-- Pulling the rows instead is the wrong trade: a date window wide enough to
-- cover every customer is 18 months, which is 4,796 orders and 17,064 detail
-- rows on one facility -- seventeen paged round trips on every form open, to
-- compute 378 maxima. So compute the maxima in the database. 220 and 378 rows.
--
-- The product side also gains a filter it never had. The old details read
-- carried NO order_status condition while the orders read beside it did, so a
-- cancelled order still made its products look recently ordered. Both sides
-- now agree, and both use IS DISTINCT FROM rather than `<> 'Canceled'` -- see
-- 20261207000001 for why a NULL status is not a cancelled order.
--
-- 🔴 NO NEW PERMISSION KEY, DELIBERATELY. This replaces a read that already
-- sits behind requirePermission('order.view'), and security_invoker = true
-- means the caller's own RLS on `orders` and `order_details` decides the rows,
-- exactly as the two direct reads did. The readable surface is unchanged.
--
-- 🔴 AND THE GRANT IS NARROWED BY HAND, BECAUSE THE SCHEMA'S DEFAULT IS WRONG.
-- Prod carries `ALTER DEFAULT PRIVILEGES ... FOR postgres IN SCHEMA public
-- GRANT ... ON TABLES TO authenticated` with `arwdxm`, so a new relation in
-- public arrives granting `authenticated` INSERT, UPDATE, DELETE and
-- REFERENCES; five of the six most recently created views carry exactly that.
-- `revoke ... from public, anon` does NOT revoke from authenticated, so
-- authenticated is revoked by name and then granted SELECT alone. A view with
-- GROUP BY is not auto-updatable, so the inherited write grant would be inert
-- -- but inert by accident is not a reason to hold it.

begin;

set local lock_timeout = '5s';

create view public.last_ordered_by_customer with (security_invoker = true) as
select o.facility_id,
       o.customer_id,
       max(o.order_date) as last_ordered_on
  from public.orders o
 where o.order_status is distinct from 'Canceled'
   and o.customer_id is not null
 group by o.facility_id, o.customer_id;

revoke all on public.last_ordered_by_customer from public;
revoke all on public.last_ordered_by_customer from anon;
revoke all on public.last_ordered_by_customer from authenticated;
grant select on public.last_ordered_by_customer to authenticated;
grant all on public.last_ordered_by_customer to service_role;

create view public.last_ordered_by_product with (security_invoker = true) as
select od.facility_id,
       od.product_id,
       max(od.order_date) as last_ordered_on
  from public.order_details od
  join public.orders o on o.order_id = od.order_id
 where o.order_status is distinct from 'Canceled'
   and od.product_id is not null
 group by od.facility_id, od.product_id;

revoke all on public.last_ordered_by_product from public;
revoke all on public.last_ordered_by_product from anon;
revoke all on public.last_ordered_by_product from authenticated;
grant select on public.last_ordered_by_product to authenticated;
grant all on public.last_ordered_by_product to service_role;

-- ---------------------------------------------------------------------------
-- Postcondition. Its control is that every assertion here WOULD have fired
-- before the statements above ran: neither view existed.
-- ---------------------------------------------------------------------------

do $$
declare v_bad int;
begin
  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'v'
     and c.relname in ('last_ordered_by_customer','last_ordered_by_product')
     and coalesce(array_position(c.reloptions, 'security_invoker=true'), 0) > 0;
  if v_bad <> 2 then
    raise exception 'expected 2 caller-run (security_invoker=true) views, found %', v_bad;
  end if;

  -- authenticated can read them and nothing more; anon cannot read them at all
  select count(*) into v_bad
    from (values ('public.last_ordered_by_customer'),
                 ('public.last_ordered_by_product')) as t(rel)
   where not has_table_privilege('authenticated', t.rel, 'select');
  if v_bad > 0 then
    raise exception 'authenticated cannot read % of the 2 views', v_bad;
  end if;

  select count(*) into v_bad
    from (values ('public.last_ordered_by_customer'),
                 ('public.last_ordered_by_product')) as t(rel)
   where has_table_privilege('authenticated', t.rel, 'insert')
      or has_table_privilege('authenticated', t.rel, 'update')
      or has_table_privilege('authenticated', t.rel, 'delete')
      or has_table_privilege('authenticated', t.rel, 'references');
  if v_bad > 0 then
    raise exception 'the schema default leaked a write privilege to authenticated on % view(s)', v_bad;
  end if;

  select count(*) into v_bad
    from (values ('public.last_ordered_by_customer'),
                 ('public.last_ordered_by_product')) as t(rel)
   where has_table_privilege('anon', t.rel, 'select');
  if v_bad > 0 then
    raise exception 'anon can read % of the 2 views', v_bad;
  end if;

  -- and neither carries the null-unsafe predicate this release is removing
  select count(*) into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'v'
     and c.relname in ('last_ordered_by_customer','last_ordered_by_product')
     and pg_get_viewdef(c.oid) like '%order_status <> ''Canceled''%';
  if v_bad > 0 then
    raise exception 'null-unsafe order_status predicate present in % of the 2 new views', v_bad;
  end if;
end $$;

commit;
