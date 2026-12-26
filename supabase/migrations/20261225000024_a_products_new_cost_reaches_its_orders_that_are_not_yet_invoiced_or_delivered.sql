-- a product's new cost reaches its orders that are not yet invoiced or delivered (cc-39)
--
-- WHAT WAS WRONG
--  An order line keeps the product's cost from the moment the line was written
--  (order_details.unit_cost_at_sale). 20261102000001 added the step that carries a later
--  change in that cost to lines already written: trg_product_cogs_touch puts the product in
--  product_cogs_recompute_queue, and drain_product_cogs_queue, on a timer every minute,
--  re-costs its lines. The timer runs. The trigger does not, so the queue is always empty.
--  It is AFTER UPDATE OF total_unit_cogs, and Postgres fires an "UPDATE OF column" trigger
--  only when the UPDATE statement itself names that column. Nothing names it: every cost
--  change is `update products set updated_at = now()`, and trg_update_product_cogs, a BEFORE
--  trigger, works the new cost out and puts it in the row. A column changed that way does
--  not count. (20261102000001's own check asserted the "OF total_unit_cogs" that broke it.)
--
-- WHAT THIS DOES
--  1. The trigger watches every update of a product and still acts only when the cost is
--     different (its WHEN is unchanged).
--  2. The drain re-costs only lines of orders that are still open: not delivered, shipped,
--     emailed, paid, voided or written off (document_closed_at), no invoice number yet, not
--     canceled, not imported history. Books closed through a date still apply on top.
--
-- WHY 2 COMES WITH 1
--  As written, the drain re-costs every line of the product since the books were closed,
--  invoiced and delivered ones included, and only one of five companies has ever closed its
--  books. That never happened because the queue was never fed. Fixing the trigger alone
--  would start it: on prod, 2026-12-25, up to 7,421 lines on delivered or invoiced orders
--  would change, by $51,349.80 net, as their products' costs next moved. Cost at the time of
--  sale is kept on purpose. With the narrower drain the reach today is 103 lines on 52 open
--  orders, 25 of which would change, by $18.78 net.
--
-- WHAT THIS DOES NOT CHANGE
--  No order line is touched by this file, and nothing is queued. A line already out of date
--  is corrected the next time its product's cost changes, or keeps the cost it has.
--  The other paths that re-cost past lines (a coffee or supply delivery being received or
--  corrected, a coffee count) are not touched and keep their own rules.
--  The new figure is still the cost as of the order's date, from product_cogs_for_keys, not
--  a copy of total_unit_cogs. No price, total or tax moves.
--
-- ORDER. The drain is narrowed before the trigger is switched on, in one transaction. No app
--  change: the app live today works with this applied.
--
-- HOW IT IS PROVED
--  P1 pins the drain by md5(pg_get_functiondef) and the trigger by md5(pg_get_triggerdef),
--  read from prod and from staging 2026-12-25, the same on both. No migration waiting ahead
--  of this one names either.
--  V1 raises unless taking the new piece back out gives the text P1 found, byte for byte.
--  V2 raises unless the drain's security, settings, owner and grants are unchanged.
--  V3 raises unless the trigger is enabled, is AFTER UPDATE with no column list, and still
--  has its WHEN.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of these
--  functions and triggers, the cost functions and the order guards, over prod's column lists,
--  nine orders of one product at 12.00 a line. A signed-in user's coffee and bag cost change
--  moved the product from 6.00 to 7.50 each, then the drain ran:
--    as prod is today      nothing queued, no line changed (the fault)
--    trigger fixed alone   8 orders changed, delivered, emailed, paid and canceled included
--    this file             only the open and the packed order changed, 12.00 to 15.00;
--                          delivered, emailed, numbered, paid, canceled, imported and
--                          closed-books orders kept 12.00
--  No line's price moved, a price edit queued nothing, and a second run refuses at P1.
--  Not run on staging: the every-minute timer and row security on every table are for the
--  rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): drop trigger
--  trg_product_cogs_touch on public.products. Nothing is queued after that. Do not put the
--  old drain back while the trigger is on.

begin;
set local lock_timeout = '5s';

-- P1. Both pieces are the text this derives from. Records the drain's attributes.
do $pre$
declare
  v_drain regprocedure := to_regprocedure('public.drain_product_cogs_queue(integer)');
  v_md5   text;
begin
  if v_drain is null then
    raise exception 'P1: drain_product_cogs_queue is missing';
  end if;
  v_md5 := md5(pg_get_functiondef(v_drain));
  if v_md5 is distinct from '4f3c6584390f991b8c027e057976469e' then
    raise exception 'P1: drain_product_cogs_queue is not the text this migration derives from (md5 %)', v_md5;
  end if;
  select md5(pg_get_triggerdef(t.oid)) into v_md5
    from pg_trigger t
   where t.tgrelid = 'public.products'::regclass and t.tgname = 'trg_product_cogs_touch';
  if v_md5 is distinct from '3ec215d2c2be7f93a871a0fdd0236624' then
    raise exception 'P1: trg_product_cogs_touch is not the trigger this migration replaces (md5 %)', v_md5;
  end if;
  perform set_config('strata.cc39_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = v_drain),
                     true);
end
$pre$;

-- 1. The drain leaves every closed, invoiced, canceled or imported order alone.
do $derive$
declare
  v_olds text[] := array[
    $old$            -- OPEN lines only. books_closed_through is the freeze line; posted
            -- invoices are included on purpose, because their COGS may move
            -- while their price may not.
$old$,
    $old$              join public.companies cmp on cmp.company_id = od.company_id
$old$,
    $old$               and od.order_date > coalesce(cmp.books_closed_through, '-infinity'::date);
$old$];
  v_news text[] := array[
    $new$            -- cc-39: only lines of orders still open. Cost at the time of sale is
            -- kept once an order is delivered, invoiced or paid. A line nobody has
            -- been billed for yet follows its product. Closed books still count.
$new$,
    $new$              join public.companies cmp on cmp.company_id = od.company_id
              join public.orders o on o.order_id = od.order_id
$new$,
    $new$               and od.order_date > coalesce(cmp.books_closed_through, '-infinity'::date)
               and o.document_closed_at is null
               and o.invoice_number is null
               and o.order_status is distinct from 'Canceled'
               and not coalesce(o.is_legacy_import, false);
$new$];
  v_def  text := pg_get_functiondef('public.drain_product_cogs_queue(integer)'::regprocedure);
  v_hits int;
  i      int;
begin
  for i in 1 .. 3 loop
    v_hits := (length(v_def) - length(replace(v_def, v_olds[i], ''))) / length(v_olds[i]);
    if v_hits <> 1 then
      raise exception 'drain_product_cogs_queue: piece % was found % times, expected exactly 1', i, v_hits;
    end if;
    v_def := replace(v_def, v_olds[i], v_news[i]);
    -- the verify block swaps exactly this text back
    perform set_config('strata.cc39_old' || i, v_olds[i], true);
    perform set_config('strata.cc39_new' || i, v_news[i], true);
  end loop;
  execute v_def;
end
$derive$;

comment on procedure public.drain_product_cogs_queue(integer) is
  'Re-cost the order lines of queued products, on orders not yet delivered, invoiced, paid or canceled. One product per transaction, 3 attempts then ''failed''.';
comment on table public.product_cogs_recompute_queue is
  'Products whose total_unit_cogs changed, so the unit_cost_at_sale on their orders not yet delivered or invoiced needs rebuilding. Drained by drain_product_cogs_queue every minute.';

-- 2. The trigger sees a cost that a BEFORE trigger worked out. No column list, on purpose:
--    with "OF total_unit_cogs" it only fires when the UPDATE names that column.
create or replace trigger trg_product_cogs_touch
    after update on public.products
    for each row
    when (old.total_unit_cogs is distinct from new.total_unit_cogs)
    execute function public.product_cogs_touch();

comment on function public.product_cogs_touch() is
  'AFTER UPDATE on products, when total_unit_cogs changed: enqueue, never re-cost inline. The trigger must not say OF total_unit_cogs: the cost is set by a BEFORE trigger, which a column list does not see.';

do $verify$
declare
  v_drain regprocedure := 'public.drain_product_cogs_queue(integer)'::regprocedure;
  v_def   text := pg_get_functiondef(v_drain);
  v_attrs text;
  i       int;
begin
  -- V1. Nothing in the drain moved except the three pieces.
  for i in 1 .. 3 loop
    v_def := replace(v_def, current_setting('strata.cc39_new' || i), current_setting('strata.cc39_old' || i));
  end loop;
  if md5(v_def) is distinct from '4f3c6584390f991b8c027e057976469e' then
    raise exception 'V1: drain_product_cogs_queue differs from the old text by more than the new pieces';
  end if;

  -- V2.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, coalesce(p.proacl::text, 'default'))
    into v_attrs from pg_proc p where p.oid = v_drain;
  if v_attrs is distinct from current_setting('strata.cc39_attrs') then
    raise exception 'V2: security, settings, owner or grants of the drain changed: %', v_attrs;
  end if;

  -- V3. tgtype 17 is AFTER (no 2) + ROW (1) + UPDATE (16). tgattr is the column list.
  if not exists (
      select 1 from pg_trigger t
       where t.tgrelid = 'public.products'::regclass
         and t.tgname  = 'trg_product_cogs_touch'
         and t.tgenabled = 'O'
         and t.tgtype  = 17
         and cardinality(t.tgattr::int2[]) = 0
         and t.tgqual is not null) then
    raise exception 'V3: trg_product_cogs_touch does not watch every update of a product';
  end if;

  raise notice 'cc-39: a changed product cost now queues the product; only open orders are re-costed';
end
$verify$;

commit;
