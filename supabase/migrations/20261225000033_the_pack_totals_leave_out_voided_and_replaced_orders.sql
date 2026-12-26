-- the pack totals leave out voided and replaced orders
--
-- WHAT WAS WRONG
--  An order whose invoice was voided, or that Revise & reissue replaced with a new one, is
--  finished: the app locks it and leaves it out of the order lists. The pack totals did not know
--  that. They leave out Canceled orders and nothing else, so one left Open was still counted in
--  Still to pack and the OPEN units tile on the Orders page, in the dashboard's left to pack and in
--  Orders > Tools. With an order and its replacement both Open, the packer was told to pack the
--  same sale twice (preview test, 2026-12-25: 430 units became 433).
--
-- WHAT THIS DOES
--  Adds one test beside the Canceled test in the three views that add up what there is to pack:
--      totals                   the units, everywhere they are shown
--      pack_totals_by_prep      the same units by grind, on the same Orders card
--      bagging_demand_by_prep   the bagging plan, whose own comment promises that its
--                               left_to_pack matches pack_totals_by_prep
--  The test is the app's rule (withoutVoidedOrReplaced in lib/orders/voidedOrderLock.ts): the
--  invoice is not void and no other order replaced it. "is distinct from" matters: most orders have
--  no invoice_state at all, and a plain <> would drop every one of them.
--  It covers every figure in the views, as the Canceled test does: packed, delivered and the
--  six-week average too. A replaced order that was delivered is the same sale as its replacement,
--  so it no longer counts twice in the average.
--  Same columns, grants and comments, still read as the caller. No app change is needed.
--
-- HOW IT IS BUILT
--  Each view is re-derived from the body it has when this runs: pinned by md5, then one exact
--  replacement that must match once. totals is pinned to the body 20261225000016 leaves, so that
--  file must run first. The other two are pinned to the body prod and staging both had on
--  2026-12-25.
--  The new bodies are built as temporary views and compared with the live ones before anything is
--  replaced, so the live views are locked only for the replacement itself.
--
-- HOW IT IS PROVED
--  C1: a product with no voided or replaced order at a location has exactly the rows it had.
--  C2: for every other product, the units taken off left_to_pack are exactly the open units on its
--      voided and replaced orders, added up here from the tables.
--  V1: the columns, grants, comment and security_invoker are the same as before, and the new body
--      is the one that was compared.
--  Prod, read-only, 2026-12-25: 2 such orders are not Canceled (both Delivered, 7 lines, none
--  Open), so left_to_pack does not move there; only the average of their products does.
--  Run 2026-12-25 on a throwaway local database whose three views had the same md5s as prod, after
--  running 20261225000016 on it, with 4,000 made-up orders.
--
-- ROLLBACK (no down file; never edit this once applied): run the same replacement the other way
--  round on each view, with (security_invoker = true).

begin;

set local lock_timeout = '5s';
set local statement_timeout = '120s';

create temporary table cc568_views (
  name      text primary key,
  md5_was   text not null,
  acl       text,
  cols      text,
  comment   text
) on commit drop;
insert into cc568_views (name, md5_was) values
  ('totals',                 'ed2e87dad8624a3fe56853ad1f183912'),
  ('pack_totals_by_prep',    '1609dbcf07a0490c376f19300e49f23e'),
  ('bagging_demand_by_prep', 'fdd950534f91e0d20367f1552f9234d2');

-- Precondition and build: each live body is the one this was written against, and takes the new
-- test exactly once. The result is a temporary view; nothing live changes here.
do $build$
declare
  r      record;
  v_def  text;
  v_from constant text := 'WHERE (o.order_status <> ''Canceled''::text)';
  v_to   constant text := 'WHERE ((o.order_status <> ''Canceled''::text) AND (o.invoice_state IS DISTINCT FROM ''void''::text) AND (o.superseded_by_order_id IS NULL))';
  v_hits integer;
begin
  for r in select * from cc568_views order by name loop
    v_def := pg_get_viewdef(format('public.%I', r.name)::regclass);
    if md5(v_def) <> r.md5_was then
      raise exception '%: the live body is not the one this was written against (md5 %)', r.name, md5(v_def);
    end if;
    v_hits := (length(v_def) - length(replace(v_def, v_from, ''))) / length(v_from);
    if v_hits <> 1 then
      raise exception '%: expected the Canceled test once and found it % times', r.name, v_hits;
    end if;
    execute format('create temporary view %I as %s', 'cc568_' || r.name, replace(v_def, v_from, v_to));

    update cc568_views v
       set acl     = (select c.relacl::text from pg_class c where c.oid = format('public.%I', r.name)::regclass),
           comment = obj_description(format('public.%I', r.name)::regclass, 'pg_class'),
           cols    = (select string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' order by a.attnum)
                        from pg_attribute a
                       where a.attrelid = format('public.%I', r.name)::regclass and a.attnum > 0 and not a.attisdropped)
     where v.name = r.name;
  end loop;
end
$build$;

-- C1 and C2, each in one statement, so both sides see the same orders.
do $compare$
declare
  r         record;
  v_rows    bigint;
  v_changed bigint;
  v_wrong   bigint;
  v_off     numeric;
begin
  for r in select name from cc568_views order by name loop
    execute format($q$
      with dead as materialized (
        select o.facility_id, od.product_id,
               coalesce(sum(od.quantity) filter (
                 where od.item_status = 'Open'
                   and (coalesce(o.production_date, o.requested_delivery_date) is null
                        or coalesce(o.production_date, o.requested_delivery_date)
                           <= (current_timestamp at time zone coalesce(nullif(f.time_zone, ''), 'Pacific/Honolulu'))::date + 7)
               ), 0) as open_units
          from public.orders o
          join public.order_details od on od.order_id = o.order_id
          join public.facilities f on f.facility_id = o.facility_id
         where o.order_status <> 'Canceled'
           and (coalesce(o.invoice_state, '') = 'void' or o.superseded_by_order_id is not null)
         group by o.facility_id, od.product_id
      ),
      was as materialized (select t.facility_id, t.product_id, t.left_to_pack, t::text as x from public.%1$I t),
      now_ as materialized (select t.facility_id, t.product_id, t.left_to_pack, t::text as x from pg_temp.%2$I t),
      was_clear as (select w.x from was w where not exists (
        select 1 from dead d where d.facility_id = w.facility_id and d.product_id is not distinct from w.product_id)),
      now_clear as (select n.x from now_ n where not exists (
        select 1 from dead d where d.facility_id = n.facility_id and d.product_id is not distinct from n.product_id)),
      per_product as (
        select d.open_units,
               (select coalesce(sum(w.left_to_pack), 0) from was w
                 where w.facility_id = d.facility_id and w.product_id is not distinct from d.product_id)
             - (select coalesce(sum(n.left_to_pack), 0) from now_ n
                 where n.facility_id = d.facility_id and n.product_id is not distinct from d.product_id) as taken_off
          from dead d
         where exists (select 1 from was w
                        where w.facility_id = d.facility_id and w.product_id is not distinct from d.product_id)
      )
      select (select count(*) from now_),
             (select count(*) from (select x from was_clear except all select x from now_clear) a)
           + (select count(*) from (select x from now_clear except all select x from was_clear) b),
             (select count(*) from per_product where taken_off <> open_units),
             (select coalesce(sum(taken_off), 0) from per_product)
    $q$, r.name, 'cc568_' || r.name)
      into v_rows, v_changed, v_wrong, v_off;

    if v_changed <> 0 then
      raise exception 'C1 %: % row(s) changed for products with no voided or replaced order', r.name, v_changed;
    end if;
    if v_wrong <> 0 then
      raise exception 'C2 %: for % product(s) the units taken off are not the open units on voided and replaced orders', r.name, v_wrong;
    end if;
    raise notice '%: % rows, % unit(s) on voided and replaced orders taken off left to pack', r.name, v_rows, v_off;
  end loop;
end
$compare$;

-- The replacement, from the bodies just compared.
do $replace$
declare
  r record;
begin
  for r in select name from cc568_views order by name loop
    execute format('create or replace view public.%I with (security_invoker = true) as %s',
                   r.name, pg_get_viewdef(format('pg_temp.%I', 'cc568_' || r.name)::regclass));
  end loop;
end
$replace$;

-- V1. Catalog reads only, so the locks are not held for a scan.
do $verify$
declare
  r     record;
  v_oid oid;
begin
  for r in select * from cc568_views order by name loop
    v_oid := format('public.%I', r.name)::regclass;
    if pg_get_viewdef(v_oid) is distinct from pg_get_viewdef(format('pg_temp.%I', 'cc568_' || r.name)::regclass) then
      raise exception 'V1 %: the body that landed is not the one that was compared', r.name;
    end if;
    if not exists (select 1 from pg_class c
                    where c.oid = v_oid and 'security_invoker=true' = any (coalesce(c.reloptions, '{}'))) then
      raise exception 'V1 %: security_invoker is not true, so one roastery could read another''s figures', r.name;
    end if;
    if (select c.relacl::text from pg_class c where c.oid = v_oid) is distinct from r.acl
       or not has_table_privilege('authenticated', v_oid, 'select') then
      raise exception 'V1 %: the grants changed', r.name;
    end if;
    if obj_description(v_oid, 'pg_class') is distinct from r.comment then
      raise exception 'V1 %: the comment changed', r.name;
    end if;
    if (select string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' order by a.attnum)
          from pg_attribute a
         where a.attrelid = v_oid and a.attnum > 0 and not a.attisdropped) is distinct from r.cols then
      raise exception 'V1 %: the columns changed', r.name;
    end if;
  end loop;
end
$verify$;

drop view pg_temp.cc568_totals;
drop view pg_temp.cc568_pack_totals_by_prep;
drop view pg_temp.cc568_bagging_demand_by_prep;

notify pgrst, 'reload schema';

commit;
