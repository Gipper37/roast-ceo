-- a counted lot keeps its bag size when its delivery is edited (cc-44)
--
-- WHAT WAS WRONG
--  Coffee can be counted on the shelf before its purchase is recorded. The count sets the
--  lot's weight and bag size. Recording the purchase later (record_lot_receipt and
--  record_lot_receipts) may give a different number of bags, the delivery's rather than the
--  count's, and both functions put the counted weight and bag size back on purpose.
--  The next edit of that delivery undid it. Edit Shipment sends every line back whole, so
--  changing a note was enough. The weight went through as an exact weight, and
--  compute_coffee_purchase_amount then worked out a new bag size from it: 15 bags of 154 lb
--  counted, 20 bags on the delivery, one save, and the lot read 115.5 lb a bag. The shelf
--  then showed 20 bags where 15 were counted, and the next count in bags was weighed at
--  115.5 lb each.
--
-- WHAT THIS DOES
--  One condition in compute_coffee_purchase_amount. On an update of a counted lot
--  (here_first) whose exact weight did not change, the bag size on the line stays. A weight
--  somebody changes still sets the bag size, and so does a line with no bag size. Lots that
--  arrived as deliveries, and every insert, behave as before.
--  The weight itself is kept by the app: the same release makes Edit Shipment show a counted
--  lot's weight and send it back.
--
-- WHAT THIS DOES NOT CHANGE
--  No row is rewritten and no stock figure moves when this is applied. Prod, read-only,
--  2026-12-25: two counted lots are on a delivery, both still at their counted weight.
--
-- ORDER. This first, then the app, as every release goes. The app on prod today works on the
--  new body.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 (prod and staging agreed, 2026-12-25).
--  V1 raises unless the new condition is there exactly once and taking it out gives the
--  pinned text byte for byte. V2 raises unless security, search_path, owner, volatility and
--  grants are unchanged. V3 raises unless the trigger still runs it.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text over stub
--  tables, with the update save_shipment_lines makes. Counted at 15 bags of 154 lb (2,310 lb),
--  20 bags on the delivery: 115.5 lb a bag before, 154 after, 2,310 lb both times. A weight
--  typed over the count, a line with no bag size, a delivery that was never counted and an
--  insert gave the same answer before and after. A second run is refused at P1.
--  Not run on staging: row security and the other triggers are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the function with the
--  condition put back to "IF NEW.bags_ordered > 0 THEN".

begin;
set local lock_timeout = '5s';

do $mig$
declare
  v_fn    regprocedure := to_regprocedure('public.compute_coffee_purchase_amount()');
  v_old   text;
  v_new   text;
  v_after text;
  v_attrs text;
  v_from  constant text := '            IF NEW.bags_ordered > 0 THEN' || chr(10);
  v_to    constant text :=
       '            -- A counted lot (here_first) whose weight did not change keeps the bag' || chr(10)
    || '            -- size it was counted in: the bags on its delivery are not the bags counted.' || chr(10)
    || '            IF NEW.bags_ordered > 0' || chr(10)
    || '               AND NOT (TG_OP = ''UPDATE'' AND COALESCE(NEW.here_first, false)' || chr(10)
    || '                        AND NEW.amount IS NOT DISTINCT FROM OLD.amount' || chr(10)
    || '                        AND NULLIF(NEW.bag_size, '''') IS NOT NULL) THEN' || chr(10);
begin
  -- P1. The function is the text this derives from.
  if v_fn is null then
    raise exception 'P1: public.compute_coffee_purchase_amount() is missing';
  end if;
  v_old := pg_get_functiondef(v_fn);
  if md5(v_old) is distinct from '15cac31752f2644b820b840e72438fa7' then
    raise exception 'P1: compute_coffee_purchase_amount is not the text this derives from (md5 %)', md5(v_old);
  end if;
  if (length(v_old) - length(replace(v_old, v_from, ''))) / length(v_from) <> 1 then
    raise exception 'P1: the condition to replace is not there exactly once';
  end if;
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                   p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_attrs from pg_proc p where p.oid = v_fn;

  v_new := replace(v_old, v_from, v_to);
  execute v_new;

  -- V1. The new condition once, and nothing else moved.
  v_after := pg_get_functiondef(v_fn);
  if (length(v_after) - length(replace(v_after, v_to, ''))) / length(v_to) <> 1 then
    raise exception 'V1: the new condition is not there exactly once';
  end if;
  if replace(v_after, v_to, v_from) is distinct from v_old then
    raise exception 'V1: something other than the condition changed';
  end if;

  -- V2. Same security, search_path, owner, volatility and grants.
  if v_attrs is distinct from (
       select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                        p.provolatile, coalesce(p.proacl::text, 'default'))
         from pg_proc p where p.oid = v_fn) then
    raise exception 'V2: the function''s security, owner or grants changed';
  end if;

  -- V3. The lot table still runs it.
  if not exists (
       select 1 from pg_trigger t
        where t.tgrelid = 'public.coffee_inventory_purchased'::regclass
          and t.tgfoid = v_fn and t.tgenabled <> 'D') then
    raise exception 'V3: coffee_inventory_purchased no longer runs compute_coffee_purchase_amount';
  end if;
end
$mig$;

commit;
