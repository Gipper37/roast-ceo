-- issued receipt invoices get the day the customer had them
--
-- WHAT WAS WRONG
--  20261213000001 dates a receipt-kind invoice by the day the customer had it, stored in
--  orders.invoice_received_on when the invoice is numbered, first sent or goes out. An
--  invoice issued before it has no received day, and keeps the due date finalize_invoice
--  gave it, its order date, so it reads Overdue at the next recompute: on the roaster's
--  screens, on the buyer's Orders page, in aging and for late fees.
--  20261213000001's first draft backfilled them in its own transaction, after ADD COLUMN
--  had taken ACCESS EXCLUSIVE on orders: its UPDATE fired every orders row trigger on 382
--  rows and recompute_overdue_invoices_all ran while every read and write of orders
--  waited, and an authenticator request dies at 8 s.
--
-- WHAT THIS DOES
--  The backfill, in a transaction of its own after 20261213000001-04. It takes no table
--  lock stronger than ROW EXCLUSIVE on orders: no read of orders waits for it, and a write
--  waits only if it touches one of the rows this locks, until this commits. A row an app
--  transaction holds makes this wait up to lock_timeout (3 s) and fail, with nothing
--  written; it can be run again.
--  1. Locks every invoice STRATA issued that is not void or written off (posted, numbered,
--     not a legacy or QuickBooks import, in a company whose invoice of record is STRATA)
--     FOR NO KEY UPDATE, the lock the UPDATE takes anyway, before reading them, so no write
--     lands between the read and the UPDATE. Every check below counts over that set.
--  2. Each one with no received day gets one, as it stands (receipt_due_on): the earlier
--     of its first send and the day it went out; neither sent nor out, none yet. Where the
--     Activity log shows the first send before the first move out (the log began 2026-11-26
--     03:16 UTC), the send was recorded first and its day stands, as the trigger keeps it:
--     a delivered_on back-dated with the later move does not move it. Elsewhere the log
--     cannot say which came first, and the earlier of the two as they stand is used, with
--     one exception the trigger makes too: where the log shows delivered_on was set before
--     the last move out from a status that was not out, and not since (left over from a
--     going-out that was undone, which the app keeps), the move's own instant stands for
--     the day it went out, not that delivered_on. A day already stored is never
--     recomputed: zzz_z_due_on_send stored it when the send, the move or the numbering
--     happened, between 20261213000001 and this file.
--  3. Each receipt invoice still dated by its order date (due_date = order_date), open,
--     overdue, partial or paid, falls due on its received day instead, stored or new, or
--     has no due date if it has none. Paid ones too, because a voided or refunded payment
--     reopens them. A date somebody typed, every other kind, an opening balance and a
--     QuickBooks import keep their due date. A receipt invoice the trigger stamped between
--     the two files kept its order date (the trigger fills only a missing due date), so it
--     is re-dated to the stamped day here.
--  4. Only the rows that change are written. Each moved due date is named in a NOTICE and
--     gets a due_date_set Activity row as System (20261213000001's step 5c). Then
--     recompute_overdue_invoices_all() runs, as every night's run does.
--  5. Run again, it finds every day stored and every date moved, and writes nothing.
--  The UPDATE fires the orders row triggers (skip_audit leaves updated_at alone):
--  update_order_metrics re-reads each row's customer_category from its customer, and
--  trigger_refresh_customer_stats re-reads its customers' order stats.
--  zzz_z_due_on_send hears it, since it writes due_date, and changes nothing: its WHEN
--  holds only where a due date goes to NULL with no received day, an invoice neither sent
--  nor out, and there it computes the same NULL (V4b).
--  Prod, read-only, 2026-12-14 14:57 HST (13:41 in brackets): 417 invoices in scope (416),
--  383 rows written (382), 379 of them given a received day (378). Of the 14 open ones
--  dated by their order date 8 move later, 4 go to NULL (at 13:41, 3 placed that day and 1
--  Packed, none sent or out) and 2 keep their date; of the 49 paid ones 42 move, all
--  later, and 7 keep their date: 54 due dates move (54). 20261213000004 voids none of
--  these 417 first. At 13:41, 2 paid receipt invoices (ac77579b, b31efc32) were emailed a
--  second before a drop back-dated to 11-27 was recorded; they fall due on the email day.
--  1 invoice out now went out, was undone and went out again with its first delivered_on
--  kept; step 2's leftover rule dates it by that last move, and at 15:32 HST that gives
--  the same day delivered_on did (the numbering day floors both), so the rule moves no
--  received day and no due date on prod today. The open counts grow
--  with every unsent receipt order placed before this lands. update_order_metrics fills
--  customer_category on 107 of the 383 rows, where it is NULL, and changes it on none;
--  the stats of 130 customers are re-read. Prod, 13:41: the read of the rows ran in
--  0.32 s (EXPLAIN ANALYZE), the row triggers' reads for the rows it writes in 0.22 s,
--  and recompute_overdue_invoices_all's own mean there is 39 ms, its max 945 ms. The
--  writes themselves cannot be timed read-only.
--
-- HOW IT IS PROVED
--  V3, V4, V4b, V16, V4c, V5 and V17 below raise if the backfill is not in place, each
--  over the rows step 1 locked and no others. Each comment names the edit that trips it.
--  Rows seeded on an untouched copy of the prod-schema template as the app left them
--  before this build, then 20261213000001-04, then what the app does between those and
--  this file (an invoice emailed, an order emailed before the build marked delivered with
--  an earlier day typed, a day the server stored), then this body, all in one transaction
--  that rolled back. Neither sent nor out goes to NULL and open. Delivered, sent, both in
--  either order, a delivery before numbering, and no numbering row each take the rule's
--  day. A typed date, net_30 and COD are left alone. A paid receipt invoice takes the
--  rule's day and keeps it when its payment is voided. An email the Activity log shows
--  before a back-dated drop keeps the send day. A canceled order's open invoice, voided
--  by 20261213000004, is left alone. A day stored between the two files stands, and a
--  receipt invoice still dated by its order date takes it, with one System Activity row;
--  skipping such a row would leave it on its order date (its control). Delivered 12-03
--  while unnumbered, back to Open, numbered 12-06 and delivered again 12-10 with 12-03
--  kept takes 12-10 (with delivered_on as it stands, 12-06: its control, and what this
--  file gave before the rule); the same with 12-08 typed by the second delivery takes
--  12-08. Run a second time it writes nothing and logs nothing. 26 checks and 10
--  controls, all as expected.
--  Every verify block both passes and raises. This body passes over those rows, and each
--  of these 10 edits of it raises its own block: V3 the UPDATE removed; V4 the backfill
--  narrowed to orders neither sent nor out, paid rows left out, rows with a stored day
--  skipped; V4b invoice_received_on left out of the UPDATE, a day given only to a sent
--  invoice (the 1.7 draft); V16 a day given to the receipt kinds alone; V4c the UPDATE run
--  with the row triggers off; V5 recompute_overdue_invoices_all() removed; V17 the stored
--  day recomputed as the order stands.
--  Rehearsed 2026-12-14 twice from scratch on copies of the prod-schema template, in
--  version order after 20261213000001-04 and before 20261214000003, as postgres with
--  ON_ERROR_STOP: exit 0 and one COMMIT on each file. Locks, read per statement in that
--  rehearsal: no ACCESS EXCLUSIVE on orders, order_details, customers or email_log at any
--  point.
--
-- ROLLBACK (no down file; never edit this once applied):
--  Restore the moved due dates: every "before" value was the order date by construction,
--  and the NOTICE lines name every id and both days. Then select
--  public.recompute_overdue_invoices_all(); The received days may stay: each is the day
--  the customer had the invoice. The due_date_set Activity rows stay, as the record of what
--  happened, and the restore writes its own. So does the customer_category the UPDATE's
--  trigger filled in: it is the customer's own, which any edit of the order writes.

begin;
set local lock_timeout = '3s';

-- 0. Preconditions: 20261213000001's column, readers, trigger and Activity event.
do $pre$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'orders'
                    and column_name = 'invoice_received_on' and data_type = 'date')
     or to_regprocedure('public.receipt_due_on(text)') is null
     or to_regprocedure('public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz)') is null
     or to_regprocedure('public.terms_due_on_send(text)') is null
     or not exists (select 1 from pg_trigger t
                     where t.tgrelid = 'public.orders'::regclass
                       and t.tgname = 'zzz_z_due_on_send' and t.tgenabled = 'O')
     or position('''event'', ''due_date_set'',' in
                 (select p.prosrc from pg_proc p where p.oid = 'public.order_activity_row()'::regprocedure)) = 0 then
    raise exception 'this backfill needs 20261213000001: invoice_received_on, its readers, zzz_z_due_on_send and the due_date_set Activity row';
  end if;
end
$pre$;

-- 1. The rows, locked before they are read. Row locks only. Every check in step 4 counts
--    over this set, so a narrower computation in step 2 cannot hide a row from them.
create temporary table _receipt_scope (order_id text primary key) on commit drop;

insert into _receipt_scope (order_id)
select o.order_id
  from public.orders o
  join public.billing_settings bs
    on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
 where o.posted
   and o.invoice_number is not null
   and not coalesce(o.is_legacy_import, false)
   and o.qb_txn_id is null
   and o.invoice_state not in ('void', 'written_off')
   for no key update of o;

-- 2. What each one gets: its received day (the stored one, or as it stands), and, where it
--    is a receipt invoice still dated by its order date, that day as its due date.
create temporary table _receipt_backfill (
  order_id        text primary key,
  before_due      date,
  after_due       date,
  before_received date,
  received_on     date,
  redate          boolean
) on commit drop;

insert into _receipt_backfill (order_id, before_due, after_due, before_received, received_on, redate)
select r.order_id, r.due_date,
       case when r.redate then r.received_on else r.due_date end,
       r.invoice_received_on, r.received_on, r.redate
  from (select o.order_id, o.due_date, o.invoice_received_on,
               coalesce(o.invoice_received_on,
                        case when s.first_sent < s.first_out
                             then public.receipt_due_day(o.company_id, o.order_id, o.invoice_sent_at, null, null, null)
                             -- delivered_on set before the last move out and not by it: left over
                             -- from a going-out that was undone. The move's own instant dates it,
                             -- as zzz_z_due_on_send's rule does for the same move after the build.
                             when o.order_status in ('Delivered', 'Shipped')
                                  and not coalesce(o.is_opening_balance, false)
                                  and o.delivered_on is not null
                                  and s.last_out is not null
                                  and (s.last_dated is null or s.last_dated < s.last_out)
                             then public.receipt_due_day(o.company_id, o.order_id, o.invoice_sent_at, s.last_out, null, null)
                             else public.receipt_due_on(o.order_id) end) as received_on,
               (o.invoice_state in ('open', 'overdue', 'partial', 'paid')
                and not coalesce(o.is_opening_balance, false)
                and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
                and o.due_date = o.order_date) as redate
          from _receipt_scope sc
          join public.orders o on o.order_id = sc.order_id
          cross join lateral (
            select least(o.invoice_sent_at,
                         (select min(e.sent_at) from public.email_log e
                           where o.invoice_sent_at is not null and e.company_id = o.company_id
                             and e.metadata ->> 'order_id' = o.order_id
                             and e.event_type in ('invoice', 'receipt') and e.status is distinct from 'failed'),
                         (select min(a.happened_at) from public.order_activity a
                           where o.invoice_sent_at is not null and a.company_id = o.company_id
                             and a.order_id = o.order_id and a.event = 'invoice_sent')) as first_sent,
                   (select min(a.happened_at) from public.order_activity a
                     where a.company_id = o.company_id and a.order_id = o.order_id
                       and a.event = 'status_changed' and a.detail ->> 'to' in ('Delivered', 'Shipped')) as first_out,
                   -- The last move out from a status that was not out, and the last time
                   -- delivered_on was set. One UPDATE that moves and stamps logs the stamp
                   -- after the move, so a stamp by the move itself is not before it.
                   (select max(a.happened_at) from public.order_activity a
                     where a.company_id = o.company_id and a.order_id = o.order_id
                       and a.event = 'status_changed' and a.detail ->> 'to' in ('Delivered', 'Shipped')
                       and coalesce(a.detail ->> 'from', '') not in ('Delivered', 'Shipped')) as last_out,
                   (select max(a.happened_at) from public.order_activity a
                     where a.company_id = o.company_id and a.order_id = o.order_id
                       and a.event = 'delivery_date_set') as last_dated) s) r;

-- 3. The writes, only where something changes. Each moved due date writes its due_date_set
--    Activity row as System.
select set_config('app.skip_audit', 'true', true);

update public.orders o
   set invoice_received_on = b.received_on,
       due_date            = b.after_due
  from _receipt_backfill b
 where b.order_id = o.order_id
   and (b.received_on is distinct from b.before_received
        or b.after_due is distinct from b.before_due);

select set_config('app.skip_audit', 'false', true);

-- NOT under skip_audit: this must look like every other night's run.
select public.recompute_overdue_invoices_all();

-- 4. Data postconditions, each over the rows step 1 locked and no others. Each check names
--    the edit that would make it raise.
do $verify_data$
declare
  v_n int;
  r   record;
begin
  for r in select order_id, before_due, after_due from _receipt_backfill
            where after_due is distinct from before_due order by order_id loop
    raise notice 'receipt backfill: % due % -> %', r.order_id, r.before_due, r.after_due;
  end loop;
  raise notice 'receipt backfill: % invoices in scope, % already had a received day, % given one, % due dates moved',
    (select count(*) from _receipt_scope),
    (select count(*) from _receipt_backfill where before_received is not null),
    (select count(*) from _receipt_backfill where before_received is null and received_on is not null),
    (select count(*) from _receipt_backfill where after_due is distinct from before_due);

  -- V3. No receipt invoice that was neither sent nor went out, and has no day stored,
  --     still falls due on its order date. Raises if the UPDATE in step 3 is removed.
  select count(*) into v_n
    from _receipt_scope sc
    join public.orders o on o.order_id = sc.order_id
   where not coalesce(o.is_opening_balance, false)
     and o.invoice_state in ('open', 'overdue', 'partial', 'paid')
     and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
     and o.invoice_sent_at is null
     and coalesce(o.order_status, '') not in ('Delivered', 'Shipped')
     and o.invoice_received_on is null
     and o.due_date = o.order_date;
  if v_n <> 0 then
    raise exception 'V3: % receipt invoices neither sent nor gone out still fall due on their order date', v_n;
  end if;

  -- V4. No receipt invoice, open or paid, is dated by its order date when the day the
  --     customer had it is another day. Raises if the rows that were sent or went out are
  --     left out of the backfill (its redate narrowed to orders neither sent nor Shipped or
  --     Delivered), if paid ones are left out, or if the UPDATE is removed.
  select count(*) into v_n
    from _receipt_scope sc
    join public.orders o on o.order_id = sc.order_id
   where not coalesce(o.is_opening_balance, false)
     and o.invoice_state in ('open', 'overdue', 'partial', 'paid')
     and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
     and o.due_date = o.order_date
     and public.receipt_due_on(o.order_id) <> o.order_date;
  if v_n <> 0 then
    raise exception 'V4: % receipt invoices that were sent or went out are still dated by their order date', v_n;
  end if;

  -- V4b. Every row this wrote ends as step 2 computed it: no trigger the UPDATE fired moved
  --      a due date or a received day, so the NOTICE lines above, the record a rollback
  --      reads, name the days the rows have. Raises if invoice_received_on is dropped from
  --      the UPDATE, and if the backfill dates by the send alone, as the 1.7 draft did:
  --      case when o.invoice_sent_at is null then null else public.receipt_due_on(o.order_id) end.
  --      zzz_z_due_on_send is live here, and puts a cleared due date back from the move on
  --      an invoice that went out, so the data would come out right and the record wrong.
  select count(*) into v_n
    from _receipt_backfill b
    join public.orders o on o.order_id = b.order_id
   where o.due_date is distinct from b.after_due
      or o.invoice_received_on is distinct from b.received_on;
  if v_n <> 0 then
    raise exception 'V4b: % rows do not have the days this backfill computed for them', v_n;
  end if;

  -- V16. Every one that was sent, or went out and is not an opening balance, carries the
  --      day the customer had it, whatever its terms. Raises if step 2 gives a day to the
  --      receipt kinds alone: a net or COD invoice whose terms later change to receipt would
  --      then read the day as it stands, not as it was first recorded.
  select count(*) into v_n
    from _receipt_scope sc
    join public.orders o on o.order_id = sc.order_id
   where (o.invoice_sent_at is not null
          or (o.order_status in ('Delivered', 'Shipped') and not coalesce(o.is_opening_balance, false)))
     and o.invoice_received_on is null;
  if v_n <> 0 then
    raise exception 'V16: % invoices that reached the customer carry no invoice_received_on', v_n;
  end if;

  -- V4c. Every due date this moved has its Activity row, written as System, from the old
  --      day to the new. Raises if the UPDATE runs with the row triggers off
  --      (session_replication_role = replica), so a due date would move with no Activity row.
  select count(*) into v_n
    from _receipt_backfill b
   where b.after_due is distinct from b.before_due
     and not exists (select 1 from public.order_activity a
                      where a.order_id = b.order_id
                        and a.event = 'due_date_set'
                        and a.actor_via = 'system'
                        and a.detail ->> 'from' is not distinct from b.before_due::text
                        and a.detail ->> 'to' is not distinct from b.after_due::text);
  if v_n <> 0 then
    raise exception 'V4c: % due dates the backfill moved have no Activity row', v_n;
  end if;

  -- V5. None of these invoices is undated and overdue. Raises if
  --     recompute_overdue_invoices_all() is removed: a date moved to NULL stays overdue.
  select count(*) into v_n
    from _receipt_scope sc
    join public.orders o on o.order_id = sc.order_id
   where o.invoice_state = 'overdue'
     and o.due_date is null;
  if v_n <> 0 then
    raise exception 'V5: % undated invoices are still overdue', v_n;
  end if;

  -- V17. A day stored before this file stands. Raises if step 2 recomputes the day as the
  --      order stands where one is already stored (its coalesce dropped): the day the
  --      trigger recorded when the customer had the invoice would move.
  select count(*) into v_n
    from _receipt_backfill b
    join public.orders o on o.order_id = b.order_id
   where b.before_received is not null
     and o.invoice_received_on is distinct from b.before_received;
  if v_n <> 0 then
    raise exception 'V17: % received days stored before this backfill were changed by it', v_n;
  end if;
end
$verify_data$;

commit;
