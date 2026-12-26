-- a coffee already counted twice on an arrived order can be combined (cc-494)
--
-- WHAT WAS WRONG
--  A lot counted on the floor waits in Receipts to record until its purchase is known. When
--  the same coffee is also a line on an order, marking the order as arrived puts the line
--  into stock on top of the counted lot: one delivery, on the shelf twice.
--
--  1. merge_lot_into_shipment_line ("Combine them") refused any order line holding stock,
--     because two real deliveries can share a lot number. So once the order had arrived, the
--     double count could not be combined away: the roaster had to un-receive the whole order,
--     combine, and receive it again.
--  2. record_lot_receipt, recording a waiting lot into an order, warned "that order already
--     has a line for this coffee" for ANY line of the same coffee source, even when the two
--     lot numbers were different and it was plainly another lot. It did not say that going
--     ahead marks the whole order as arrived. And it was hardly ever seen: the warning about
--     a received date after the count comes first, and "Record anyway" on that one passes the
--     flag that silences both.
--
-- WHAT THIS DOES
--  1. Combine is also allowed when the line's stock is only what the order itself put there:
--     remaining_lbs equals its amount, the line was not a lot on the floor before its
--     paperwork (here_first), nothing was roasted from it (the check that was already there),
--     and nobody has counted it since. The weekly "system: replay checkpoint" rows are not
--     counts: they copy the book number, so they do not block it. A line somebody counted is
--     refused with its own sentence. The coffee's stock total is worked out again after the
--     line goes, because only an UPDATE of remaining_lbs refreshes total_stock_lbs, not a
--     DELETE.
--  2. The warning looks at the lot number as well as the source. Different numbers: no
--     warning. Same number: combine them instead. A number missing on either side: they may
--     be the same delivery, and Combine is not offered on such a pair (the screens match on
--     the number), so it says to take the other line off. Each says that recording marks the
--     whole order as arrived, when the order has not arrived yet. When the date warning is
--     due as well, the two are said together, so one "Record anyway" answers both knowingly.
--
-- WHAT THIS DOES NOT CHANGE
--  No row is rewritten when this is applied. Signatures, warning codes and grants are as they
--  were, so the live app works with it unchanged. The live app does not offer Combine on a
--  line holding stock; the app change for cc-494 does.
--
-- ORDER. Database first, then the app, which is the normal release order.
--
-- HOW IT IS PROVED
--  P1 pins both live texts by md5. Prod and staging, read-only, 2026-12-25, the same on both:
--     merge_lot_into_shipment_line 909858db82cf4e61670370d5901093c6
--     record_lot_receipt           8bb74b9fda2767cbaf7338c88f0a0d79
--  Every piece is replaced only if it is found exactly once.
--  V1 raises unless putting the old pieces back gives the pinned texts byte for byte.
--  V2 raises unless security, search_path, owner, volatility and grants are unchanged.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of both
--  functions and of recalculate_origin_total_stock, over stub tables with no row security.
--  Order line 304 lb and counted lot 304 lb, so the stored stock total starts at 608:
--    combine, order arrived, line untouched           before: refused   after: total 304, one lot
--    the same, with only a weekly checkpoint on it    before: refused   after: total 304, one lot
--    counted by a person / partly used / roasted from / here before its paperwork: refused
--    combine, order not arrived                       as before
--    record: same number, different case and spaces   warns, says combine, says it arrives
--    record: different numbers                        before: warned    after: records
--    record: number missing on either side            warns, says take the other line off
--    record: dated after the count as well            before: date only after: both said
--  A second run refuses at P1. NOT run on staging: row security, the replay and the real
--  cost and stock triggers are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive both functions with the
--  pieces below swapped back.

begin;
set local lock_timeout = '5s';

create temporary table cc494_piece (
  fn text not null, n int not null, old_text text not null, new_text text not null,
  primary key (fn, n)
) on commit drop;
create temporary table cc494_fn (
  fn text primary key, pinned text not null, attrs text
) on commit drop;

insert into cc494_fn (fn, pinned) values
  ('public.merge_lot_into_shipment_line(text,text)', '909858db82cf4e61670370d5901093c6'),
  ('public.record_lot_receipt(text,numeric,text,date,numeric,text,boolean,numeric)', '8bb74b9fda2767cbaf7338c88f0a0d79');

insert into cc494_piece (fn, n, old_text, new_text) values
('public.merge_lot_into_shipment_line(text,text)', 1,
$o$         remaining_lbs, company_id, facility_id
    into v_dup$o$,
$n$         remaining_lbs, company_id, facility_id, amount, here_first, origin
    into v_dup$n$),
('public.merge_lot_into_shipment_line(text,text)', 2,
$o$  if coalesce(v_dup.remaining_lbs, 0) > 0 then
    raise exception 'That shipment line holds stock of its own, so it is not a duplicate. Edit the lines directly instead.';
  end if;$o$,
$n$  -- cc-494: except stock the order itself put there by arriving, untouched since. That is
  -- the double count this function is here to undo.
  if coalesce(v_dup.remaining_lbs, 0) > 0 then
    if v_dup.here_first or v_dup.remaining_lbs is distinct from v_dup.amount then
      raise exception 'That shipment line holds stock of its own, so it is not a duplicate. Edit the lines directly instead.';
    end if;
    -- The weekly checkpoint copies the book number. Nobody looked at the shelf.
    if exists (select 1 from public.coffee_lot_count c
                where c.origin_purchase_id = p_duplicate_purchase_id
                  and c.reason is distinct from 'system: replay checkpoint') then
      raise exception 'That order line has been counted since the order arrived, so its stock is not taken off for you. If the two really are one delivery, un-receive the order first, then combine them.';
    end if;
  end if;$n$),
('public.merge_lot_into_shipment_line(text,text)', 3,
$o$  delete from public.coffee_inventory_purchased where origin_purchase_id = p_duplicate_purchase_id;
$o$,
$n$  delete from public.coffee_inventory_purchased where origin_purchase_id = p_duplicate_purchase_id;
  -- cc-494: a deleted line does not refresh the coffee's stored stock total by itself.
  if coalesce(v_dup.remaining_lbs, 0) > 0 and v_dup.origin is not null then
    perform public.recalculate_origin_total_stock(v_dup.origin, v_dup.facility_id);
  end if;
$n$),
('public.record_lot_receipt(text,numeric,text,date,numeric,text,boolean,numeric)', 1,
$o$  v_lot record; v_count_date date; v_ship text;
begin$o$,
$n$  v_lot record; v_count_date date; v_ship text; v_same_number boolean; v_same_coffee text;
begin$n$),
('public.record_lot_receipt(text,numeric,text,date,numeric,text,boolean,numeric)', 2,
$o$  if v_count_date is not null and p_received_date > v_count_date and not p_confirm_past_count then$o$,
$n$  -- cc-494: does the order already carry a stock-less line that is, or may be, THIS lot?
  -- Receiving the order would seed that line to its amount on top of this counted lot.
  -- Two different lot numbers are two lots. Worked out before the date warning, because one
  -- confirm flag answers both and they have to be said together.
  if p_shipment_id is not null and not p_confirm_past_count then
    select v_lot.coffee_source_id is not null
           and coalesce(lower(btrim(o.lot_id)) = lower(nullif(btrim(v_lot.lot_id), '')), false)
      into v_same_number
      from public.coffee_inventory_purchased o
     where o.shipment_id = p_shipment_id and o.origin_purchase_id <> p_origin_purchase_id
       and o.coffee_source_id is not distinct from v_lot.coffee_source_id
       and coalesce(o.remaining_lbs, 0) = 0
       and (nullif(btrim(o.lot_id), '') is null or nullif(btrim(v_lot.lot_id), '') is null
            or lower(btrim(o.lot_id)) = lower(btrim(v_lot.lot_id)))
       and not exists (select 1 from public.roast_log_lot_consumption r where r.origin_purchase_id = o.origin_purchase_id)
     order by 1 desc limit 1;
    if found then
      v_same_coffee := case when v_same_number
        then 'That order already has a line for this coffee and lot number, with nothing received against it. If it is the same delivery, combine the two instead (Edit Shipment, then Combine them).'
        else 'That order already has a line for this coffee with nothing received against it, and with no lot number to tell the two apart. If it is the same delivery, take that line off the order as well, or the coffee is counted twice.'
        end
        || case when exists (select 1 from public.shipment_received s
                              where s.shipment_id = p_shipment_id and s.date_received is null)
             then ' Recording this lot marks the whole order as arrived, so every coffee on it goes into stock.'
             else '' end;
    end if;
  end if;
  if v_count_date is not null and p_received_date > v_count_date and not p_confirm_past_count then$n$),
('public.record_lot_receipt(text,numeric,text,date,numeric,text,boolean,numeric)', 3,
$o$the count stays as this lot''s stock either way.', v_count_date, p_received_date));$o$,
$n$the count stays as this lot''s stock either way.', v_count_date, p_received_date)
                 || coalesce(' ' || v_same_coffee, ''));$n$),
('public.record_lot_receipt(text,numeric,text,date,numeric,text,boolean,numeric)', 4,
$o$    -- If the order already carries a stock-less line for this coffee, this lot
    -- is almost certainly THAT line: receiving the order would seed the line to
    -- its amount on top of this counted lot. Steer to Combine; confirmable.
    if not p_confirm_past_count and exists (
         select 1 from public.coffee_inventory_purchased o
          where o.shipment_id = v_ship and o.origin_purchase_id <> p_origin_purchase_id
            and o.coffee_source_id is not distinct from v_lot.coffee_source_id
            and coalesce(o.remaining_lbs, 0) = 0
            and not exists (select 1 from public.roast_log_lot_consumption r where r.origin_purchase_id = o.origin_purchase_id)) then
      return jsonb_build_object(
        'warning', 'same_coffee_on_order',
        'message', 'That order already has a line for this coffee with nothing received against it. If this is that coffee, combine it with that line instead (Edit shipment → Combine). Confirm to record it as a separate lot anyway.');
    end if;$o$,
$n$    if v_same_coffee is not null then
      return jsonb_build_object('warning', 'same_coffee_on_order', 'message', v_same_coffee);
    end if;$n$);

-- P1, then swap the pieces.
do $derive$
declare
  v_f record; v_p record; v_fn regprocedure; v_def text; v_hits int;
begin
  for v_f in select * from cc494_fn order by fn loop
    v_fn := to_regprocedure(v_f.fn);
    if v_fn is null then raise exception 'P1: % is missing', v_f.fn; end if;
    v_def := pg_get_functiondef(v_fn);
    if md5(v_def) is distinct from v_f.pinned then
      raise exception 'P1: % is not the text this migration derives from (md5 %)', v_f.fn, md5(v_def);
    end if;
    update cc494_fn set attrs = (
      select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                       p.provolatile, coalesce(p.proacl::text, 'default'))
        from pg_proc p where p.oid = v_fn) where fn = v_f.fn;
    for v_p in select * from cc494_piece where fn = v_f.fn order by n loop
      v_hits := (length(v_def) - length(replace(v_def, v_p.old_text, ''))) / length(v_p.old_text);
      if v_hits <> 1 then
        raise exception '%: piece % was found % times, expected exactly 1', v_f.fn, v_p.n, v_hits;
      end if;
      v_def := replace(v_def, v_p.old_text, v_p.new_text);
    end loop;
    execute v_def;
  end loop;
end
$derive$;

-- Verify, against the functions as they now stand.
do $verify$
declare
  v_f record; v_p record; v_fn regprocedure; v_def text; v_hits int; v_after text; v_seen int := 0;
begin
  for v_f in select * from cc494_fn order by fn loop
    v_fn := to_regprocedure(v_f.fn);
    v_def := pg_get_functiondef(v_fn);
    -- V1. Each new piece is there once, and nothing else moved.
    for v_p in select * from cc494_piece where fn = v_f.fn order by n desc loop
      v_hits := (length(v_def) - length(replace(v_def, v_p.new_text, ''))) / length(v_p.new_text);
      if v_hits <> 1 then
        raise exception 'V1: % has new piece % % times, expected 1', v_f.fn, v_p.n, v_hits;
      end if;
      v_def := replace(v_def, v_p.new_text, v_p.old_text);
      v_seen := v_seen + 1;
    end loop;
    if md5(v_def) is distinct from v_f.pinned then
      raise exception 'V1: more than the listed pieces changed in %', v_f.fn;
    end if;
    -- V2. Attributes and grants unchanged.
    select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                     p.provolatile, coalesce(p.proacl::text, 'default'))
      into v_after from pg_proc p where p.oid = v_fn;
    if v_f.attrs is null or v_after is distinct from v_f.attrs then
      raise exception 'V2: security, search_path, owner, volatility or grants changed on % (was %, now %)',
        v_f.fn, v_f.attrs, v_after;
    end if;
  end loop;
  if v_seen <> 7 then
    raise exception 'V1 control: % pieces were checked, expected 7', v_seen;
  end if;
  raise notice 'cc-494: an untouched double count can be combined, and the receipt warning reads the lot number';
end
$verify$;

notify pgrst, 'reload schema';

commit;
