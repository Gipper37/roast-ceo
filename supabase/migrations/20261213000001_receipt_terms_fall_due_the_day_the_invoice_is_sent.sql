-- receipt terms fall due the day the invoice reaches the customer
--
-- Owner, 2026-12-10: "yes on due on receipt." 2026-12-14: a receipt-kind invoice falls due
-- on the delivery day, and a later email does not move it. The printed invoice rides with
-- the order, so an invoice that is printed and never emailed must still get a date.
--
-- WHAT WAS WRONG
--  1. finalize_invoice dated a receipt-kind invoice by its order date
--     (20261209000002:213-220), so an invoice nobody had sent or delivered was due the day
--     the order was placed. Shop orders are now numbered at checkout. Every such invoice
--     would turn Overdue at the next recompute: on the roaster's screens, on the buyer's
--     Orders page, in aging and for late fees.
--     Prod, read-only, 2026-12-14 09:05 HST: 11 open receipt invoices in scope, all in the
--     one STRATA company, all due on their order date and all overdue. 7 were sent, 9 were
--     delivered, and 1 was neither. None is an opening balance or a QuickBooks import.
--  2. Past due was judged on two calendars. recompute_overdue_invoices uses the company
--     calendar, COALESCE(NULLIF(MIN(facilities.time_zone), ''), 'UTC').
--     recompute_invoice_ar_state and apply_late_fee used UTC's current_date. Once a due
--     date is a local day, an invoice sent after 14:00 HST would read overdue the moment
--     either of them ran.
--  3. apply_late_fee's fee window was due_date - order_date. For receipt terms that gave
--     7 days while the due date was the order date. Dated by the send or the delivery, it
--     would become however long the invoice sat.
--
-- WHAT THIS DOES
--  1. terms_due_on_send(term): true for a receipt-kind term. An unknown id answers NULL,
--     so the order-date rule stays for it, in SQL and in the app. ("Send" is kept in the
--     names: the invoice reaching the customer, by email or with the order.)
--  2. receipt_due_day(...): the day a receipt-kind invoice falls due, on the company
--     calendar. It is the earlier of two days:
--     a. the day it was first sent: the earliest of invoice_sent_at (which moves on every
--        resend), the non-failed invoice or receipt email_log rows and the invoice_sent
--        Activity rows;
--     b. the day it went out: the first day it was both numbered and its order Shipped or
--        Delivered. That is delivered_on when one was stamped or typed, else the day it went
--        out, and never earlier than the day it was numbered. orders has no numbered-at
--        column. The instant is the first invoice_state_changed Activity row from no state.
--        An invoice numbered before the log began (2026-11-26 03:16 UTC) has none, and its
--        delivery day counts as it stands.
--     receipt_due_on(order) answers the stored day (item 9), or, where none is stored yet,
--     the day as the order stands now; NULL for one item 4 never dates. The backfill, its
--     checks and the app's terms changes use it.
--  3. finalize_invoice writes that day for a receipt-kind term. A NULL term reads as
--     receipt, as finalize_invoice snapshots it. Sent before numbering: the first send.
--     Already Shipped or Delivered at numbering (the door: delivered, then numbered): the
--     numbering day. Neither: NULL, so not yet due. Net and COD are untouched.
--  4. zzz_z_due_on_send stores the day in invoice_received_on (item 9) in the first
--     statement that records one of these on a numbered invoice:
--     - it is numbered while its order is already Shipped or Delivered;
--     - it is first sent;
--     - it goes out (a move to Shipped or Delivered, or a new delivered_on on one).
--     The day is receipt_due_day over the order as it stands in that statement: the earlier
--     of the two when both are known (a send and a move in one statement). It is stored for
--     every kind, and never again: a later send, a resend, a later move, a delivered_on
--     typed after it or a restamped status_changed_at cannot move it. So emailed on 12-03
--     and then marked delivered with a back-dated 12-02, it stays 12-03: the day recorded
--     first, the day the email named. A receipt-kind invoice with no due date falls due
--     that day, and the trigger also fires on a terms change and on a cleared due date, so
--     a person's clear, or a stale write of NULL that lands after the day was stored, comes
--     back as the stored day. A typed date survives, and void and written-off invoices are
--     skipped. An opening balance is dated by its first send, the day its email prints;
--     going out does not count for it.
--     The move's instant is now() in the statement that moves it (or numbers an order
--     already out). A delivered_on written with the move that equals the facility's today
--     is the Delivery screen's own stamp, not a typed day, so the move is read on the
--     company calendar, as the Orders screen's two-statement move already is. Nor is a
--     delivered_on the moving statement leaves as it was, on an order moving out from a
--     status that was not out (no status included): it is left over from a going-out that
--     was undone, which the app keeps on purpose. Delivered while unnumbered, back to
--     Open, numbered, then Delivered or Shipped on the Orders screen falls due the move's
--     company day, not the numbering day. One list of the out statuses serves both tests.
--     It dates only an invoice STRATA issued: posted, with an invoice state, and not a
--     legacy or QuickBooks import. Prod holds 4,001 numbered imports, all unposted and
--     undated; 3,754 are QuickBooks imports Delivered with no terms, which read as receipt.
--     A delivered_on written on one, as a data fix would, must date nothing.
--     Every sender writes invoice_sent_at through stampInvoiceSent, so one trigger covers
--     them all: orders/actions.ts:886 and :954, lib/ar/paidReceipts.ts:92 and the fulfilled
--     email (lib/shop/fulfilledEmail.ts:450), app at f41dd729. It sorts after every guard in
--     collate "C" order. It also sorts after zzz_z_due_on_fulfilment, which it leaves alone.
--  5. Every first-send and numbering read names the order's own company. RLS does not
--     scope them. due_on_send is security definer. finalize_invoice is invoker, but it also
--     runs on the service role (issue_paid_checkout_invoice, the fulfilled email, the Issue
--     invoice action), which bypasses RLS. And email_log admits any member's row whose
--     company_id is their own, whatever order its metadata names. Without the predicate, a
--     member of one company could log an "invoice" naming another company's order and move
--     that order's due date earlier.
--  6. recompute_invoice_ar_state and apply_late_fee judge past due on the company
--     calendar, with recompute_overdue_invoices' own expression. apply_late_fee reads the
--     term the paper prints (the override, then the snapshot, then 'receipt'). Terms that
--     fall due on an event (receipt: the send or the delivery; COD: the delivery) keep the
--     7-day window they had.
--  7. reserve_terminal_charge keeps undated invoices last (not yet due), and among them
--     takes the oldest order first, not the lowest id. invoice_ar_balances gains
--     order_date as its LAST column, so the screens that list invoices from it break a
--     due-date tie the same way.
--  8. Backfill: every invoice STRATA issued that is not void or written off gets
--     invoice_received_on as it stands (receipt_due_on before any day is stored), or none
--     if it was neither sent nor out. Each receipt invoice still dated by its order date,
--     open, overdue, partial or paid, falls due that day instead (paid too: a voided or
--     refunded payment reopens it). A typed date, other kinds, an opening balance and a
--     QuickBooks import keep their due date. Where the Activity log shows the first send
--     before the first move out, the send was recorded first and its day stands, as the
--     trigger keeps it; elsewhere the log cannot say, and the earlier of the two as they
--     stand is used. Prod: 2 paid receipt invoices (ac77579b, b31efc32) were emailed a
--     second before a drop back-dated to 11-27 was recorded; they fall due on the email
--     day. Each moved due date is named in a NOTICE and gets a due_date_set Activity row
--     as System (item 10), and recompute_overdue_invoices_all() runs after. Prod,
--     read-only, 2026-12-14 13:41 HST: 416 invoices in scope, 382 rows written, 378 of them
--     given a received day; of the 14 open ones dated by their order date 8 move later, 4
--     go to NULL (3 placed today and 1 Packed, none sent or out) and 2 keep their date; of
--     the 49 paid ones 42 move, all later, and 7 keep their date: 54 due dates move. The
--     open counts grow with every unsent receipt order placed before this lands.
--     The UPDATE fires the orders row triggers (skip_audit leaves updated_at alone).
--     update_order_metrics re-reads each row's customer_category from its customer: that
--     fills it in on 107 of the 382 rows, where it is NULL today (totals, weights and
--     intervals already match the recompute), and changes it on none.
--     trigger_refresh_customer_stats re-reads the order stats of their 129 customers.
--  9. orders.invoice_received_on (date): the day the customer had the invoice. Written by
--     the database alone: zzz_guard_invoice_received_on refuses a member's insert or update
--     that sets it (42501), and sorts before zzz_z_due_on_send, so it never sees the
--     database's own write. ADD COLUMN holds ACCESS EXCLUSIVE on orders from step 5 to
--     COMMIT, where the build before this one held SHARE ROW EXCLUSIVE: reads of orders
--     now wait over the backfill too. Prod, read-only, 2026-12-14: the backfill's read of
--     its 416 rows ran in 0.32 s (EXPLAIN ANALYZE), the row triggers' reads for the 382 it
--     writes in 0.22 s, and recompute_overdue_invoices_all's own mean there is 39 ms, its
--     max 945 ms. The writes themselves cannot be timed read-only.
-- 10. order_activity_row logs a due date that moves as due_date_set (from, to, and the
--     rule that set it: 'received' or 'delivered', else none), whoever moved it.
--  COD due dates stay on the facility calendar in this build. zzz_z_due_on_fulfilment,
--  due_on_fulfilment and finalize_invoice's COD branch are not touched, and V13 proves
--  the first two. That is the one exception to 6.
--  Every function changed here (finalize_invoice, recompute_invoice_ar_state,
--  apply_late_fee, reserve_terminal_charge, order_activity_row) is derived from its live
--  text by exact-once replacements, never retyped. This sorts after 20261210000002: apply_late_fee's live text is
--  20261210000001's, and step 3b derives from it.
--
-- HOW IT IS PROVED
--  V1-V16 below raise if the change is not in place. Each comment names the edit that
--  trips it. V3, V4, V4b, V4c, V5 and V16 read the data, V12 runs the rule on literals,
--  and the rest read the catalog. V11 and V12 count the company predicates with their leading "and", so
--  a negated predicate, or one bound to anything but the order's company, fails them as
--  well as a missing one.
--  Rehearsed 2026-12-14 twice from scratch, on two fresh copies of the prod-schema template
--  (prod's schema with main's pending migrations): this file, then 20261213000002, 03 and
--  04, applied in order as postgres with ON_ERROR_STOP. Exit 0 and one COMMIT on each.
--  The order of events: every row of the 48 in addendum B's table (46-48 added
--  2026-12-14: Delivered while unnumbered, back to Open, numbered, then Delivered or Shipped
--  on the Orders screen, and the same from no status), each in its own transaction that
--  rolled back, on a third copy. Each is seeded through the app's own
--  writes as the app's roles: staff on the Delivery screen (status and delivered_on in one
--  UPDATE), the Orders screen's status and then its stamp, the proof save, Print
--  (finalize_invoice as the member), the email_log row and stampInvoiceSent, the terms and
--  due-date edits, void, write-off and the reissue insert, in companies on three
--  calendars; the server's own connection only for imports, opening balances and data
--  fixes. All 48 pass. Each row has a control that depends on the delivery branch (the
--  went-out term of receipt_due_day). On a scratch copy with that term replaced by NULL,
--  all 48 controls failed, and so did 27 of the rows. The 21 that still passed never reach
--  that term: they are dated by a send or by a day already stored, skipped, left undated,
--  or COD. Rows 46-48 failed on the text before 2026-12-14 (due the numbering day, 12-06),
--  and row 48 fails with the leftover rule's coalesce removed (a NULL status read as out).
--  The verifier's two cases pass: U1 (the Orders screen after an undone unnumbered
--  delivery) 3 of 3, U2 (the fulfilled email on an order delivered while unnumbered) 4 of 4.
--  On the same copy, as regression: the cross-company cases (a company A email_log row or
--  Activity send row naming company B's order moves neither the trigger's nor
--  finalize_invoice's date, and A's numbering row does not floor B's delivery; with the
--  predicate removed, each one moved it); the addendum's own cases for the event table
--  and its review; and the suites that proved this migration's
--  first draft and 20261213000002-04 (finalize, the send trigger,
--  recompute_invoice_ar_state, apply_late_fee, invoice_ar_balances, the gateway money,
--  checkout numbering, the fulfilled email, the actor, cancel voids, status emails). 208
--  checks, all as expected.
--  The backfill: rows seeded on an untouched copy as the app left them before this build,
--  then this body run in the same transaction, which rolled back. Neither sent nor out
--  goes to NULL and open. Delivered, sent, both in either order, a delivery before
--  numbering, and no numbering row each take the rule's day. A typed date, net_30 and COD
--  are left alone. A paid receipt invoice takes the rule's day and keeps it when its
--  payment is voided. An email the Activity log shows before a back-dated drop keeps the
--  send day. 22 checks, all as expected.
--  Every verify block both passes and raises. This body passes over those seeded rows,
--  and each of these 34 edits of it raises its own block:
--  - V1: the helper written kind <> 'cod'; an unknown term answering true.
--  - V2: finalize passing NULL for the numbering instant; finalize made security definer.
--  - V3: the backfill UPDATE removed.
--  - V4: the backfill narrowed to orders neither sent nor out; paid rows left out.
--  - V4b: the backfill giving a day only to a sent invoice. V4c: the Activity derive
--    removed.
--  - V5: recompute_overdue_invoices_all() removed.
--  - V6: the trigger renamed to sort before a guard; payment_terms, due_date or
--    invoice_number dropped from its columns; the cleared-date event dropped.
--  - V7, V8 and V9: their derivation not run.
--  - V10: the view replaced without security_invoker.
--  - V11: the call bound to old.company_id; a later statement reading the move as now();
--    the import skip removed; going out counted for an opening balance; the facility's
--    today read as a typed day; the leftover delivered_on rule removed, loosened to any
--    move, or written with a second list of the out statuses.
--  - V12: a company predicate removed; the numbering floor's greatest() made least();
--    receipt_due_on ignoring the stored day.
--  - V13: due_on_fulfilment re-derived to change a comment.
--  - V14: the guard renamed to sort after zzz_z_due_on_send.
--  - V15: the due_date_set block emitted twice.
--  - V16: invoice_received_on left out of the UPDATE.
--  After 20261213000004, orders' BEFORE UPDATE triggers fire in this order (collate "C"):
--  orders_payment_terms_available, trg_audit_update, trg_order_status_changed_at,
--  trg_orders_stamp_allocated_at, trg_stamp_order_revision_header,
--  trigger_update_order_metrics, zx_guard_void_needs_refund, zy_stamp_document_closed,
--  zzz_guard_demo_readonly, zzz_guard_fulfilled_email, zzz_guard_invoice_received_on,
--  zzz_guard_order_invoice_columns, zzz_guard_posted_order, zzz_z_due_on_fulfilment,
--  zzz_z_due_on_send, zzz_z_void_on_cancel. The AFTER triggers follow, with
--  zzzz_order_activity last.
--
-- ROLLBACK (no down file; never edit this once applied):
--  1. Re-derive each of the five functions with the inverse replacements: the same DO
--     pattern with each pair swapped, asserting each new text is found exactly once.
--  2. drop trigger zzz_z_due_on_send on public.orders; drop function public.due_on_send();
--     drop trigger zzz_guard_invoice_received_on on public.orders; drop function
--     public.guard_invoice_received_on(); drop function public.receipt_due_on(text);
--     alter table public.orders drop column invoice_received_on (ACCESS EXCLUSIVE again,
--     brief); then drop function
--     public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz) and
--     public.terms_due_on_send(text), once nothing calls them.
--  3. Restore the backfilled due dates. Every "before" value was order_date by
--     construction, and the NOTICE lines name every id. Then select
--     public.recompute_overdue_invoices_all(); The due_date_set Activity rows stay: they
--     record what happened, and the restore writes its own. So does the customer_category
--     the UPDATE's trigger filled in (item 8): it is the customer's own, which any edit of
--     the order writes.
--  4. invoice_ar_balances: drop order_date only after the app stops reading it, by
--     re-creating the view from its live definition without the column (DROP and CREATE,
--     since CREATE OR REPLACE cannot remove one), WITH (security_invoker = true), and
--     re-granting SELECT to authenticated and service_role.
--  5. Roll the app's receipt change back in the same release. Otherwise the app keeps
--     answering "On receipt" for invoices nothing in the database dates.

begin;
set local lock_timeout = '3s';

-- 0. The texts this derives from are the texts that are live.
do $pre$
declare
  v_src text;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.finalize_invoice(text)'::regprocedure;
  if position('public.terms_due_on_fulfilment(coalesce(v_terms, ''receipt''))' in v_src) = 0 then
    raise exception 'finalize_invoice is not the 20261209000002 text this migration derives from';
  end if;
  if position('v_sent_at' in v_src) > 0 then
    raise exception 'finalize_invoice already reads invoice_sent_at';
  end if;
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.apply_late_fee(text)'::regprocedure;
  if position('late fees cannot be applied to an opening balance' in v_src) = 0 then
    raise exception 'apply_late_fee is not the 20261210000001 text this migration derives from';
  end if;
  if not exists (select 1 from public.payment_terms where terms_id = 'receipt' and kind = 'receipt') then
    raise exception 'the receipt term is missing, so a NULL term would not read as due on send';
  end if;
  if to_regprocedure('public.terms_due_on_send(text)') is not null
     or to_regprocedure('public.due_on_send()') is not null then
    raise exception 'terms_due_on_send or due_on_send already exists';
  end if;
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'invoice_ar_balances'
                and column_name = 'order_date') then
    raise exception 'invoice_ar_balances already has order_date';
  end if;
  if to_regprocedure('public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz)') is not null
     or to_regprocedure('public.receipt_due_on(text)') is not null then
    raise exception 'receipt_due_day or receipt_due_on already exists';
  end if;
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'orders'
                and column_name = 'invoice_received_on')
     or to_regprocedure('public.guard_invoice_received_on()') is not null then
    raise exception 'orders.invoice_received_on or guard_invoice_received_on already exists';
  end if;
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.order_activity_row()'::regprocedure;
  if position('''event'', ''delivery_date_set'',' in v_src) = 0
     or position('    if new.invoice_sent_at is distinct from old.invoice_sent_at' || chr(10) in v_src) = 0 then
    raise exception 'order_activity_row is not the 20261125000002 text this migration derives from';
  end if;
  if position('due_date_set' in v_src) > 0 then
    raise exception 'order_activity_row already logs a due date';
  end if;
  -- COD is not touched (V13): its function and trigger texts as they stand now.
  if to_regprocedure('public.due_on_fulfilment()') is null
     or not exists (select 1 from pg_trigger t
                     where t.tgrelid = 'public.orders'::regclass and t.tgname = 'zzz_z_due_on_fulfilment') then
    raise exception 'due_on_fulfilment or zzz_z_due_on_fulfilment is missing';
  end if;
  perform set_config('m1.cod_function',
                     (select md5(p.prosrc) from pg_proc p where p.oid = 'public.due_on_fulfilment()'::regprocedure), true);
  perform set_config('m1.cod_trigger',
                     (select md5(pg_get_triggerdef(t.oid)) from pg_trigger t
                       where t.tgrelid = 'public.orders'::regclass and t.tgname = 'zzz_z_due_on_fulfilment'), true);
end
$pre$;

-- 1. Which terms fall due on the send. This has the same shape as terms_due_on_fulfilment.
--    A term it cannot find answers NULL, and every caller reads NULL as false. So an
--    unreadable or deleted term keeps the old order-date rule rather than losing its date.
create function public.terms_due_on_send(p_terms_id text)
returns boolean
language sql
stable
as $$
  select t.kind = 'receipt' from public.payment_terms t where t.terms_id = p_terms_id
$$;
revoke all on function public.terms_due_on_send(text) from public;
revoke all on function public.terms_due_on_send(text) from anon;
grant execute on function public.terms_due_on_send(text) to authenticated, service_role;

-- 1b. When a receipt-kind invoice falls due: the earlier of the day it was first sent and
--     the day it went out, the first day it was both numbered and its order Shipped or
--     Delivered. The printed invoice rides with the order, so going out is the customer
--     receiving it. Every receipt date in the database comes from here.
--       p_sent_at      orders.invoice_sent_at. NULL: never sent, and neither log is read
--                      (as before: a send whose stamp failed counts once one has landed).
--       p_out_at       NULL: not Shipped or Delivered. Otherwise when it went out, for the
--                      day used when no delivered_on was stamped or typed.
--       p_delivered_on orders.delivered_on: the day staff typed, or the mover's day.
--       p_numbered_at  when the invoice was numbered; NULL reads the first
--                      invoice_state_changed Activity row from no state. With none (numbered
--                      before the log began on 2026-11-26), the delivery day counts as it
--                      stands. Otherwise an invoice never falls due before it was numbered.
--     Days are the company's calendar, the one past due is judged on. Every read names the
--     order's own company: this is invoker, but finalize_invoice also runs on the service
--     role, which bypasses RLS, and email_log admits a member's row for their own company
--     naming any order id. Run by a member, a row RLS hides drops out of least() and
--     greatest(), so a send reads later and the numbering floor is lost.
create function public.receipt_due_day(
  p_company_id   text,
  p_order_id     text,
  p_sent_at      timestamptz,
  p_out_at       timestamptz,
  p_delivered_on date,
  p_numbered_at  timestamptz
)
returns date
language sql
stable
as $$
  select least(
           (least(p_sent_at,
                  (select min(e.sent_at) from public.email_log e
                    where p_sent_at is not null
                      and e.company_id = p_company_id
                      and e.metadata ->> 'order_id' = p_order_id
                      and e.event_type in ('invoice', 'receipt')
                      and e.status is distinct from 'failed'),
                  (select min(a.happened_at) from public.order_activity a
                    where p_sent_at is not null
                      and a.company_id = p_company_id
                      and a.order_id = p_order_id
                      and a.event = 'invoice_sent'))
            at time zone z.zone)::date,
           case when p_out_at is not null then
             greatest(coalesce(p_delivered_on, (p_out_at at time zone z.zone)::date),
                      (coalesce(p_numbered_at,
                                (select min(a.happened_at) from public.order_activity a
                                  where a.order_id = p_order_id
                                    and a.company_id = p_company_id
                                    and a.event = 'invoice_state_changed'
                                    and a.detail -> 'from' = 'null'::jsonb))
                       at time zone z.zone)::date)
           end)
    from (select coalesce(nullif(min(f.time_zone), ''), 'UTC') as zone
            from public.facilities f
           where f.company_id = p_company_id) z
$$;
revoke all on function public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz) from public;
revoke all on function public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz) from anon;
grant execute on function public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz) to authenticated, service_role;

-- 2. finalize_invoice, derived: four replacements, each anchor present exactly once.
--    The receipt branch is receipt_due_day with this order's facts: the first send if it
--    was sent before numbering, and, if it is already Shipped or Delivered, the numbering
--    day (now), since an invoice cannot fall due before it exists. The numbering instant
--    is passed, not read: its Activity row is written after this UPDATE.
do $derive_finalize$
declare
  v_def   text := pg_get_functiondef('public.finalize_invoice(text)'::regprocedure);
  v_pairs text[] := array[
    array['v_status_changed_at timestamptz;',
          'v_status_changed_at timestamptz;' || chr(10) || '  v_sent_at     timestamptz;'],
    array['delivered_on, status_changed_at' || chr(10),
          'delivered_on, status_changed_at, invoice_sent_at' || chr(10)],
    array['v_delivered_on, v_status_changed_at' || chr(10),
          'v_delivered_on, v_status_changed_at, v_sent_at' || chr(10)],
    array['else coalesce(v_order_date, current_date) + v_days end),',
          'when coalesce(public.terms_due_on_send(coalesce(v_terms, ''receipt'')), false)' || chr(10)
          || repeat(' ', 41) || 'then public.receipt_due_day(v_company_id, p_order_id, v_sent_at,' || chr(10)
          || repeat(' ', 69) || 'case when v_status in (''Delivered'', ''Shipped'') then now() end,' || chr(10)
          || repeat(' ', 69) || 'v_delivered_on, now())' || chr(10)
          || repeat(' ', 41) || 'else coalesce(v_order_date, current_date) + v_days end),']
  ];
  v_hits int;
begin
  for i in 1 .. array_length(v_pairs, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_pairs[i][1], ''))) / length(v_pairs[i][1]);
    if v_hits <> 1 then
      raise exception 'finalize_invoice: anchor % found % times, expected exactly 1', i, v_hits;
    end if;
    v_def := replace(v_def, v_pairs[i][1], v_pairs[i][2]);
  end loop;
  execute v_def;
end
$derive_finalize$;

-- 3a. recompute_invoice_ar_state: "past due" on the company calendar, not UTC.
--     The expression is recompute_overdue_invoices' own. A company with no facility
--     reads 'UTC', which is what it read before.
do $derive_recompute$
declare
  v_def  text := pg_get_functiondef('public.recompute_invoice_ar_state(text)'::regprocedure);
  v_old  text := 'v_due < current_date THEN ''overdue''';
  v_new  text := 'v_due < (SELECT (CURRENT_TIMESTAMP AT TIME ZONE COALESCE(NULLIF(MIN(f.time_zone), ''''), ''UTC''))::date'
                 || chr(10) || '                                       FROM public.facilities f'
                 || chr(10) || '                                      WHERE f.company_id = (SELECT o2.company_id FROM public.orders o2'
                 || chr(10) || '                                                             WHERE o2.order_id = p_order_id)) THEN ''overdue''';
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'recompute_invoice_ar_state: anchor found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_old, v_new);
end
$derive_recompute$;

-- 3b. apply_late_fee: "past due" on the company calendar. Terms due on an event get a
--     7-day window. The term read is the one the paper prints: the override, then the
--     snapshot, then 'receipt', as finalize_invoice defaults it.
do $derive_late_fee$
declare
  v_def   text := pg_get_functiondef('public.apply_late_fee(text)'::regprocedure);
  v_pairs text[] := array[
    array['v_order.due_date >= current_date then',
          'v_order.due_date >= (select (current_timestamp at time zone coalesce(nullif(min(f.time_zone), ''''), ''UTC''))::date'
          || chr(10) || '                              from public.facilities f where f.company_id = v_order.company_id) then'],
    array['v_window_days := greatest(coalesce(v_order.due_date - v_order.order_date, 28), 7);',
          'v_window_days := case' || chr(10)
          || '                     when exists (select 1 from public.orders o2' || chr(10)
          || '                                   where o2.order_id = p_order_id' || chr(10)
          || '                                     and (coalesce(public.terms_due_on_send(coalesce(o2.payment_terms, o2.invoice_terms_snapshot, ''receipt'')), false)' || chr(10)
          || '                                          or coalesce(public.terms_due_on_fulfilment(coalesce(o2.payment_terms, o2.invoice_terms_snapshot, ''receipt'')), false)))' || chr(10)
          || '                       then 7' || chr(10)
          || '                     else greatest(coalesce(v_order.due_date - v_order.order_date, 28), 7)' || chr(10)
          || '                   end;']
  ];
  v_hits int;
begin
  for i in 1 .. array_length(v_pairs, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_pairs[i][1], ''))) / length(v_pairs[i][1]);
    if v_hits <> 1 then
      raise exception 'apply_late_fee: anchor % found % times, expected exactly 1', i, v_hits;
    end if;
    v_def := replace(v_def, v_pairs[i][1], v_pairs[i][2]);
  end loop;
  execute v_def;
end
$derive_late_fee$;

-- 3c. reserve_terminal_charge: undated invoices stay last (not yet due), oldest order first.
do $derive_reserve$
declare
  v_def  text := pg_get_functiondef('public.reserve_terminal_charge(text[], bigint, text, text, bigint, bigint)'::regprocedure);
  v_old  text := 'order by o.due_date nulls last, o.order_id';
  v_new  text := 'order by o.due_date nulls last, o.order_date nulls last, o.order_id';
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'reserve_terminal_charge: anchor found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_old, v_new);
end
$derive_reserve$;

-- 4. The trigger's function. Created here, attached in step 7.
create function public.due_on_send()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  -- The statuses that mean the order went out, named once: the test that this row is out
  -- and the test that it was not already out before this statement read the same set.
  v_out       constant text[] := array['Delivered', 'Shipped'];
  v_numbering boolean := old.invoice_number is null;
  v_move      boolean := old.order_status is distinct from new.order_status;
  v_out_at    timestamptz;
  v_delivered date := new.delivered_on;
begin
  -- Reads:
  --   OLD.invoice_number, OLD.order_status; NEW.invoice_number, NEW.invoice_received_on,
  --   NEW.due_date, NEW.invoice_state, NEW.payment_terms, NEW.invoice_terms_snapshot,
  --   NEW.company_id, NEW.order_id, NEW.facility_id, NEW.invoice_sent_at, NEW.order_status,
  --   NEW.status_changed_at, NEW.delivered_on, NEW.posted, NEW.is_legacy_import,
  --   NEW.is_opening_balance, NEW.qb_txn_id; payment_terms.kind by terms_id; the time zone
  --   of NEW.facility_id; and, through receipt_due_day, facilities.time_zone, the first send
  --   in email_log and the Activity log, and the numbering instant in the Activity log, in
  --   NEW.company_id only.
  -- Writes: NEW.invoice_received_on, only from NULL; NEW.due_date, only from NULL, only on a
  --   receipt-kind invoice, and only to NEW.invoice_received_on.
  -- invoice_received_on is the day the customer had the invoice: the earlier of its first
  -- send and the day it went out, as both stand in the first statement that records either
  -- (or numbers an order already out). It is set there and never again, so a later send, a
  -- later move, a delivered_on typed after it or a restamped status_changed_at cannot move
  -- it, and every reader after that statement (receipt_due_on, this trigger when a date is
  -- cleared) gets the day the customer was first told.
  if new.invoice_number is null then
    return new;
  end if;
  -- Only an invoice STRATA issued: posted with an invoice state, as recompute_invoice_ar_state
  -- reads one, and not an import. Prod holds 4,001 numbered imports, all unposted and
  -- undated; 3,754 are QuickBooks imports Delivered with no terms, which read as receipt
  -- below. A delivered_on written on one must not date a QuickBooks document. An opening
  -- balance is dated by its first send, the day its email prints; it never went out from
  -- here, so going out does not count for it.
  if not coalesce(new.posted, false) or new.invoice_state is null
     or coalesce(new.is_legacy_import, false)
     or new.qb_txn_id is not null then
    return new;
  end if;
  if coalesce(new.invoice_state, '') in ('void', 'written_off') then
    return new;
  end if;
  if new.invoice_received_on is null then
    if new.order_status = any(v_out) and not coalesce(new.is_opening_balance, false) then
      -- The move's own instant is now() in the statement that moves it or numbers an order
      -- already out (trg_order_status_changed_at has just set status_changed_at to it). Any
      -- other statement reads status_changed_at, which an app writer can restamp with no
      -- move; after the backfill only a row that skipped its move (void, written off,
      -- unposted) and came back reaches that with no day stored.
      v_out_at := case when v_move or v_numbering then now() else coalesce(new.status_changed_at, now()) end;
      -- The Delivery screen stamps delivered_on with the facility's today in the move's own
      -- UPDATE, and the company calendar may already be on another day. That stamp is the
      -- move's day, not one somebody typed, so the move is read on the company calendar,
      -- as the Orders screen's two-statement move already is.
      if v_move and new.delivered_on = (select (now() at time zone coalesce(nullif(f.time_zone, ''), 'UTC'))::date
                                          from public.facilities f
                                         where f.facility_id = new.facility_id) then
        v_delivered := null;
      end if;
      -- A move out from a status that was not out, in a statement that leaves delivered_on
      -- as it was: that delivered_on is left over from a going-out that was undone, which
      -- the app keeps on purpose (orders/actions.ts, the 2026-09-26 incident), not this
      -- move's day. Delivered on 12-03 while unnumbered, back to Open, numbered 12-06, then
      -- Delivered or Shipped on the Orders screen on 12-14 (status first, a stamp only where
      -- none is set): due 12-14, the move's company day, not 12-06. A NULL status was not out.
      if v_move and not coalesce(old.order_status = any(v_out), false)
         and new.delivered_on is not distinct from old.delivered_on then
        v_delivered := null;
      end if;
    end if;
    new.invoice_received_on := public.receipt_due_day(new.company_id, new.order_id, new.invoice_sent_at,
                                                      v_out_at, v_delivered,
                                                      case when v_numbering then now() end);
  end if;
  -- The kind the paper prints: the override, then the snapshot, then 'receipt', which
  -- is what finalize_invoice snapshots for a NULL term. An unknown id answers NULL.
  if new.due_date is null
     and coalesce(public.terms_due_on_send(coalesce(new.payment_terms, new.invoice_terms_snapshot, 'receipt')), false) then
    new.due_date := new.invoice_received_on;
  end if;
  return new;
end
$$;
revoke all on function public.due_on_send() from public;
revoke all on function public.due_on_send() from anon;
revoke all on function public.due_on_send() from authenticated;

-- 5. The column, its reader, its guard and the Activity event, then the backfill.
--    ADD COLUMN takes ACCESS EXCLUSIVE on orders and holds it to COMMIT. It stands where
--    the build before this one took SHARE ROW EXCLUSIVE, which already held order writes
--    from here to COMMIT; what changes is that reads of orders wait over the same few
--    statements too. lock_timeout bounds how long this waits to get it. Taken first, it
--    also means no row lock from the UPDATE below is held while the trigger DDL in step 7
--    asks for its lock.
alter table public.orders add column invoice_received_on date;
comment on column public.orders.invoice_received_on is
  'The day the customer had this invoice, on the company calendar: the earlier of its first send and the day its order went out (Shipped or Delivered) while it had a number, as both stood when the first of them was recorded; an order already out when it is numbered had it that day. Written by the database alone (zzz_z_due_on_send, the step-5 backfill of 20261213000001), once, and never moved. A receipt-kind invoice falls due this day. NULL: not yet received. Not a payment date.';

-- 5a. The day the customer had the invoice: the stored day, or, where none is stored yet,
--     the one zzz_z_due_on_send would store as the order stands now. The caller checks the
--     kind. NULL where the trigger dates nothing (unnumbered, not STRATA-issued, void,
--     written off), and for an order the caller cannot read. Used by the backfill, its
--     checks, and the app when a terms change needs the day.
create function public.receipt_due_on(p_order_id text)
returns date
language sql
stable
as $$
  select coalesce(o.invoice_received_on,
                  public.receipt_due_day(o.company_id, o.order_id, o.invoice_sent_at,
                                         case when o.order_status in ('Delivered', 'Shipped')
                                               and not coalesce(o.is_opening_balance, false)
                                              then coalesce(o.status_changed_at, now()) end,
                                         o.delivered_on, null))
    from public.orders o
   where o.order_id = p_order_id and o.invoice_number is not null and o.qb_txn_id is null
     and coalesce(o.posted, false) and o.invoice_state not in ('void', 'written_off')
     and not coalesce(o.is_legacy_import, false)
$$;
revoke all on function public.receipt_due_on(text) from public;
revoke all on function public.receipt_due_on(text) from anon;
grant execute on function public.receipt_due_on(text) to authenticated, service_role;

-- 5b. Only the database writes invoice_received_on. A member's insert or update that sets
--     it is refused; the server's own connection (no JWT) is trusted, as every guard on
--     orders trusts it. zzz_z_due_on_send writes the column after this runs (collate "C":
--     zzz_guard_ < zzz_z_), so this sees only what the caller wrote.
create function public.guard_invoice_received_on()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
begin
  -- Reads: auth.uid(); OLD/NEW.invoice_received_on.
  -- Writes: nothing.
  if auth.uid() is null then
    return new;
  end if;
  if (tg_op = 'INSERT' and new.invoice_received_on is not null)
     or (tg_op = 'UPDATE' and new.invoice_received_on is distinct from old.invoice_received_on) then
    raise exception 'invoice_received_on is set by the database when the invoice reaches the customer'
      using errcode = '42501';
  end if;
  return new;
end
$$;
revoke all on function public.guard_invoice_received_on() from public;
revoke all on function public.guard_invoice_received_on() from anon;
revoke all on function public.guard_invoice_received_on() from authenticated;
create trigger zzz_guard_invoice_received_on
  before insert or update of invoice_received_on on public.orders
  for each row
  execute function public.guard_invoice_received_on();

-- 5c. order_activity_row, derived: a due date that moves is an Activity row, whoever moved
--     it: a person, a terms change, this trigger or the backfill below. One replacement,
--     anchor present exactly once. 'rule' says which rule set the day, where one did:
--     'received' (a receipt kind, the day the customer had it) or 'delivered' (COD, the delivery day).
do $derive_activity$
declare
  v_def  text := pg_get_functiondef('public.order_activity_row()'::regprocedure);
  v_old  text := '    if new.invoice_sent_at is distinct from old.invoice_sent_at' || chr(10);
  v_new  text := '    if new.due_date is distinct from old.due_date then' || chr(10)
              || '      v_events := v_events || jsonb_build_object(' || chr(10)
              || '        ''event'', ''due_date_set'',' || chr(10)
              || '        ''detail'', jsonb_build_object(''from'', old.due_date, ''to'', new.due_date,' || chr(10)
              || '          ''rule'', case when new.due_date is null then null' || chr(10)
              || '                         when new.due_date = new.invoice_received_on' || chr(10)
              || '                          and coalesce(public.terms_due_on_send(coalesce(new.payment_terms, new.invoice_terms_snapshot, ''receipt'')), false)' || chr(10)
              || '                         then ''received''' || chr(10)
              || '                         when new.due_date = new.delivered_on and coalesce(public.terms_due_on_fulfilment(coalesce(new.payment_terms, new.invoice_terms_snapshot, ''receipt'')), false)' || chr(10)
              || '                         then ''delivered'' end));' || chr(10)
              || '    end if;' || chr(10) || chr(10)
              || v_old;
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'order_activity_row: anchor found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_old, v_new);
end
$derive_activity$;

-- 5d. Backfill. Every invoice STRATA issued that is not void or written off gets the day
--     the customer had it, as it stands (receipt_due_on before any day is stored): the
--     earlier of its first send and the day it went out. Neither sent nor out: no day yet.
--     The receipt-kind ones finalize dated by their order date (due_date = order_date),
--     open, overdue, partial or paid, fall due that day instead; paid ones too, because a
--     voided or refunded payment reopens them. A date somebody typed is left alone, as is
--     every other kind's. An opening balance keeps the due date it came with.
--     Where the Activity log shows the first send before the first move out (the log began
--     2026-11-26 03:16 UTC), the send was recorded first and its day stands, as the trigger
--     keeps it: a delivered_on back-dated with the later move does not move it. Elsewhere
--     the log cannot say which came first, and the earlier of the two as they stand is used.
--     The UPDATE that moves a due date writes its due_date_set Activity row (5c), as System.
create temporary table _receipt_backfill (
  order_id    text primary key,
  before_due  date,
  after_due   date,
  received_on date,
  redate      boolean
) on commit drop;

insert into _receipt_backfill (order_id, before_due, after_due, received_on, redate)
select r.order_id, r.due_date,
       case when r.redate then r.received_on else r.due_date end,
       r.received_on, r.redate
  from (select o.order_id, o.due_date,
               case when s.first_sent < s.first_out
                    then public.receipt_due_day(o.company_id, o.order_id, o.invoice_sent_at, null, null, null)
                    else public.receipt_due_on(o.order_id) end as received_on,
               (o.invoice_state in ('open', 'overdue', 'partial', 'paid')
                and not coalesce(o.is_opening_balance, false)
                and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
                and o.due_date = o.order_date) as redate
          from public.orders o
          join public.billing_settings bs
            on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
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
                       and a.event = 'status_changed' and a.detail ->> 'to' in ('Delivered', 'Shipped')) as first_out) s
         where o.posted
           and o.invoice_number is not null
           and not coalesce(o.is_legacy_import, false)
           and o.qb_txn_id is null
           and o.invoice_state not in ('void', 'written_off')) r;

delete from _receipt_backfill
 where received_on is null and after_due is not distinct from before_due;

select set_config('app.skip_audit', 'true', true);

update public.orders o
   set invoice_received_on = b.received_on,
       due_date            = b.after_due
  from _receipt_backfill b
 where b.order_id = o.order_id;

select set_config('app.skip_audit', 'false', true);

-- NOT under skip_audit: this must look like every other night's run.
select public.recompute_overdue_invoices_all();

-- 6. Data postconditions. They run BEFORE the trigger DDL, so the lock that DDL holds
--    until COMMIT covers only the catalog checks below. Each check names the edit that
--    would make it raise.
do $verify_data$
declare
  v_n int;
  r   record;
begin
  for r in select order_id, before_due, after_due from _receipt_backfill
            where after_due is distinct from before_due order by order_id loop
    raise notice 'receipt backfill: % due % -> %', r.order_id, r.before_due, r.after_due;
  end loop;
  raise notice 'invoice_received_on stamped on % invoices',
    (select count(*) from _receipt_backfill where received_on is not null);

  -- V3. No receipt invoice that was neither sent nor went out still falls due on its order
  --     date. Raises on prod (2 rows at 2026-12-14 12:27 HST) if the UPDATE in step 5d is removed.
  select count(*) into v_n
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   where o.posted and o.invoice_number is not null and not coalesce(o.is_legacy_import, false)
     and not coalesce(o.is_opening_balance, false) and o.qb_txn_id is null
     and o.invoice_state in ('open', 'overdue', 'partial', 'paid')
     and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
     and o.invoice_sent_at is null
     and coalesce(o.order_status, '') not in ('Delivered', 'Shipped')
     and o.due_date = o.order_date;
  if v_n <> 0 then
    raise exception 'V3: % receipt invoices neither sent nor gone out still fall due on their order date', v_n;
  end if;

  -- V4. No receipt invoice, open or paid, is dated by its order date when the day it was
  --     first sent or went out is another day. Raises on prod if the rows that were sent or
  --     went out are left out of the backfill (its redate narrowed to orders neither sent
  --     nor Shipped or Delivered), if paid ones are left out, or if the UPDATE is removed.
  select count(*) into v_n
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   where o.posted and o.invoice_number is not null and not coalesce(o.is_legacy_import, false)
     and not coalesce(o.is_opening_balance, false) and o.qb_txn_id is null
     and o.invoice_state in ('open', 'overdue', 'partial', 'paid')
     and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
     and o.due_date = o.order_date
     and public.receipt_due_on(o.order_id) <> o.order_date;
  if v_n <> 0 then
    raise exception 'V4: % receipt invoices that were sent or went out are still dated by their order date', v_n;
  end if;

  -- V4b. Every row the backfill re-dated that was sent or went out now carries a date.
  --      Raises on prod (6 rows at 2026-12-14 12:27 HST, delivered and never emailed: 3 open,
  --      3 paid) if the backfill dates by the send alone, as the 1.7 draft did:
  --      case when o.invoice_sent_at is null then null else public.receipt_due_on(o.order_id) end.
  --      V3 and V4 cannot see that edit: those rows are out, and a NULL date is not "dated
  --      by its order date". Scoped to this migration's own rows, so no other data can trip it.
  select count(*) into v_n
    from _receipt_backfill b
    join public.orders o on o.order_id = b.order_id
   where b.redate
     and (o.invoice_sent_at is not null or o.order_status in ('Delivered', 'Shipped'))
     and o.due_date is null;
  if v_n <> 0 then
    raise exception 'V4b: % receipt invoices that were sent or went out lost their due date', v_n;
  end if;

  -- V4c. Every due date the backfill moved has its Activity row, written as System, from the
  --      old day to the new. Raises if the derive in step 5c is removed or moved after the
  --      UPDATE, so the backfill would move a date the order's Activity never shows.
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

  -- V5. An undated invoice is not overdue.
  --     Raises on prod (1 row on 2026-12-14) if recompute_overdue_invoices_all() is removed.
  select count(*) into v_n
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   where o.posted and o.invoice_number is not null
     and o.invoice_state = 'overdue'
     and o.due_date is null;
  if v_n <> 0 then
    raise exception 'V5: % undated invoices are still overdue', v_n;
  end if;

  -- V16. Every invoice STRATA issued that was sent, or went out and is not an opening
  --      balance, carries the day the customer had it. Raises if invoice_received_on is
  --      dropped from the UPDATE in step 5d: a later cleared date or terms change would
  --      then read the day as it stands, not as it was first recorded.
  select count(*) into v_n
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   where o.posted and o.invoice_number is not null and not coalesce(o.is_legacy_import, false)
     and o.qb_txn_id is null and o.invoice_state not in ('void', 'written_off')
     and (o.invoice_sent_at is not null
          or (o.order_status in ('Delivered', 'Shipped') and not coalesce(o.is_opening_balance, false)))
     and o.invoice_received_on is null;
  if v_n <> 0 then
    raise exception 'V16: % invoices that reached the customer carry no invoice_received_on', v_n;
  end if;
end
$verify_data$;

-- 7. The trigger. It sorts after every guard in collate "C" order, as
--    zzz_z_due_on_fulfilment does: the guards check what the caller wrote, and this
--    writes what the numbering, the send, the move, the terms change or the cleared date
--    means. It also sorts after zzz_z_due_on_fulfilment, which handles COD only; the two
--    never date the same kind. The WHEN is those five events on a numbered invoice with no
--    received day or no due date. A resend is not one: it moves invoice_sent_at from a
--    value, not from NULL. A cleared date is one, so a stale write of NULL (a person's
--    clear read before a delivery committed, a terms patch read before it) comes back as
--    the stored day; a date typed by hand is never NULL, so it survives.
create trigger zzz_z_due_on_send
  before update of invoice_number, invoice_sent_at, order_status, delivered_on, payment_terms, due_date on public.orders
  for each row
  when (new.invoice_number is not null
        and (new.invoice_received_on is null or new.due_date is null)
        and (old.invoice_number is null
             or (old.invoice_sent_at is null and new.invoice_sent_at is not null)
             or (new.order_status in ('Delivered', 'Shipped')
                 and (old.order_status is distinct from new.order_status
                      or old.delivered_on is distinct from new.delivered_on))
             or old.payment_terms is distinct from new.payment_terms
             or (old.due_date is not null and new.due_date is null)))
  execute function public.due_on_send();

comment on column public.orders.due_date is
  'When the invoice falls due. Net terms: order_date + N. Due on receipt: invoice_received_on, the day the customer had the invoice (the earlier of its first send and the day it went out while numbered, set once when the first is recorded); NULL on an issued receipt invoice means neither has happened, so not yet due, and zzz_z_due_on_send stamps it, and puts it back if it is cleared. COD: the day the order is delivered; zzz_z_due_on_fulfilment stamps it. A date typed by hand survives all three. Past due is judged on the company calendar.';
-- 7b. invoice_ar_balances gains order_date as its last column: the pay page, the
--     customer A/R page and the terminal list invoices from it, and they break a due-date
--     tie by order date, as reserve_terminal_charge now does. Derived from the live
--     definition by one exact-once replacement; CREATE OR REPLACE VIEW can only append a
--     column. pg_get_viewdef drops security_invoker, so it is restated. Grants and the
--     comment stay with the relation.
do $derive_view$
declare
  v_def  text := pg_get_viewdef('public.invoice_ar_balances'::regclass);
  v_old  text := 'END AS net_balance_cents' || chr(10) || '   FROM ';
  v_new  text := 'END AS net_balance_cents,' || chr(10) || '    o.order_date' || chr(10) || '   FROM ';
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'invoice_ar_balances: anchor found % times, expected exactly 1', v_hits;
  end if;
  execute 'create or replace view public.invoice_ar_balances with (security_invoker = true) as '
          || replace(v_def, v_old, v_new);
end
$derive_view$;

-- 8. Catalog postconditions.
do $verify_catalog$
declare
  v_src text;
  v_n   int;
begin
  -- V1. The helper answers by kind. Raises if it is written kind <> 'cod' (net terms
  --     would answer true), or with a receipt default for an unknown term.
  if public.terms_due_on_send('receipt') is not true then
    raise exception 'V1: terms_due_on_send(receipt) is not true';
  end if;
  select count(*) into v_n
    from public.payment_terms t
   where t.kind <> 'receipt'
     and coalesce(public.terms_due_on_send(t.terms_id), false);
  if v_n <> 0 then
    raise exception 'V1: % non-receipt terms read as due on send', v_n;
  end if;
  if public.terms_due_on_send('no such term ' || gen_random_uuid()::text) is not null then
    raise exception 'V1: an unknown term must answer NULL, not a guess';
  end if;
  if has_function_privilege('anon', 'public.terms_due_on_send(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.terms_due_on_send(text)', 'execute') then
    raise exception 'V1: terms_due_on_send grants are wrong (finalize_invoice and apply_late_fee run as the member)';
  end if;

  -- V2. finalize_invoice carries the receipt branch exactly once, passes this order's facts
  --     to receipt_due_day (the numbering instant as now()), and kept the COD branch. It is
  --     still invoker with its member grant. Raises if the derivation did not run, or if the
  --     branch passes NULL for the numbering instant, which would let a door-flow invoice
  --     fall due on a delivery day before it existed.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.finalize_invoice(text)'::regprocedure;
  if (length(v_src) - length(replace(v_src, 'public.terms_due_on_send(', ''))) / length('public.terms_due_on_send(') <> 1
     or (length(v_src) - length(replace(v_src, 'then public.receipt_due_day(v_company_id, p_order_id, v_sent_at,', '')))
        / length('then public.receipt_due_day(v_company_id, p_order_id, v_sent_at,') <> 1
     or position('case when v_status in (''Delivered'', ''Shipped'') then now() end,' in v_src) = 0
     or position('v_delivered_on, now())' in v_src) = 0
     or position('delivered_on, status_changed_at, invoice_sent_at' in v_src) = 0
     or position('v_delivered_on, v_status_changed_at, v_sent_at' in v_src) = 0
     or position('public.terms_due_on_fulfilment(coalesce(v_terms' in v_src) = 0 then
    raise exception 'V2: finalize_invoice is not the derived text';
  end if;
  if (select p.prosecdef from pg_proc p where p.oid = 'public.finalize_invoice(text)'::regprocedure) then
    raise exception 'V2: finalize_invoice became security definer';
  end if;
  if not has_function_privilege('authenticated', 'public.finalize_invoice(text)', 'execute')
     or not has_function_privilege('service_role', 'public.finalize_invoice(text)', 'execute') then
    raise exception 'V2: finalize_invoice lost a grant';
  end if;

  -- V6. The trigger is BEFORE UPDATE OF its six columns, row-level and enabled, its WHEN
  --     names the five events, and it sorts after every guard. Raises if it is renamed to
  --     sort before one (e.g. zz_due_on_send), if a column is dropped from it (without
  --     order_status a delivery dates nothing; without due_date a cleared date stays NULL;
  --     without invoice_number numbering an order already out stores no day), or if the
  --     terms-change or cleared-date event is dropped.
  if not exists (
    select 1 from pg_trigger t
     where t.tgrelid = 'public.orders'::regclass
       and t.tgname = 'zzz_z_due_on_send'
       and t.tgenabled = 'O'
       and (t.tgtype & 1) = 1      -- row
       and (t.tgtype & 2) = 2      -- before
       and (t.tgtype & 16) = 16    -- update
       and (t.tgtype & 4) = 0      -- not insert
       and t.tgfoid = 'public.due_on_send()'::regprocedure
       and array(select x from unnest(t.tgattr::int2[]) x order by x)
           = array(select a.attnum from pg_attribute a
                    where a.attrelid = 'public.orders'::regclass
                      and a.attname in ('invoice_number', 'invoice_sent_at', 'order_status', 'delivered_on',
                                        'payment_terms', 'due_date')
                    order by a.attnum)::int2[]
       and position('((new.invoice_received_on IS NULL) OR (new.due_date IS NULL))' in pg_get_triggerdef(t.oid)) > 0
       and position('(old.invoice_number IS NULL)' in pg_get_triggerdef(t.oid)) > 0
       and position('(old.invoice_sent_at IS NULL) AND (new.invoice_sent_at IS NOT NULL)' in pg_get_triggerdef(t.oid)) > 0
       and position('(old.order_status IS DISTINCT FROM new.order_status)' in pg_get_triggerdef(t.oid)) > 0
       and position('(old.delivered_on IS DISTINCT FROM new.delivered_on)' in pg_get_triggerdef(t.oid)) > 0
       and position('(old.payment_terms IS DISTINCT FROM new.payment_terms)' in pg_get_triggerdef(t.oid)) > 0
       and position('(old.due_date IS NOT NULL) AND (new.due_date IS NULL)' in pg_get_triggerdef(t.oid)) > 0) then
    raise exception 'V6: zzz_z_due_on_send is missing, disabled, or not before update of its six columns on its five events';
  end if;
  if (select count(*) from pg_trigger g
       where g.tgrelid = 'public.orders'::regclass
         and g.tgname in ('zzz_guard_order_invoice_columns', 'zzz_guard_posted_order')) <> 2 then
    raise exception 'V6: the two guards this is ordered after are not both present';
  end if;
  if exists (select 1 from pg_trigger g
              where g.tgrelid = 'public.orders'::regclass and not g.tgisinternal
                and g.tgname like 'zzz_guard%'
                and g.tgname collate "C" > 'zzz_z_due_on_send' collate "C") then
    raise exception 'V6: a guard sorts after zzz_z_due_on_send and would check what it wrote';
  end if;
  if has_function_privilege('authenticated', 'public.due_on_send()', 'execute')
     or has_function_privilege('anon', 'public.due_on_send()', 'execute') then
    raise exception 'V6: due_on_send is executable by a member';
  end if;

  -- V7. recompute_invoice_ar_state judges past due on the company calendar. Raises if
  --     the derivation did not run: the UTC text is still there, or the calendar is not.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.recompute_invoice_ar_state(text)'::regprocedure;
  if position('v_due < current_date' in v_src) > 0
     or position('NULLIF(MIN(f.time_zone)' in v_src) = 0
     or (select p.prosecdef from pg_proc p where p.oid = 'public.recompute_invoice_ar_state(text)'::regprocedure)
     or not has_function_privilege('authenticated', 'public.recompute_invoice_ar_state(text)', 'execute') then
    raise exception 'V7: recompute_invoice_ar_state is not the derived invoker text with its member grant';
  end if;

  -- V8. apply_late_fee keeps the 20261210000001 refusals, judges past due on the
  --     company calendar, and gives terms due on an event a 7-day window. Raises if
  --     either replacement did not run.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.apply_late_fee(text)'::regprocedure;
  if position('due_date >= current_date' in v_src) > 0
     or position('v_order.due_date >= (select (current_timestamp at time zone' in v_src) = 0
     or position('public.terms_due_on_send(coalesce(o2.payment_terms' in v_src) = 0
     or position('public.terms_due_on_fulfilment(coalesce(o2.payment_terms' in v_src) = 0
     or position('late fees cannot be applied to an opening balance' in v_src) = 0
     or position('late fees do not apply to an order paid by card at checkout' in v_src) = 0
     or (select p.prosecdef from pg_proc p where p.oid = 'public.apply_late_fee(text)'::regprocedure)
     or not has_function_privilege('authenticated', 'public.apply_late_fee(text)', 'execute') then
    raise exception 'V8: apply_late_fee is not the derived invoker text with its refusals and member grant';
  end if;
  -- apply_late_fee now calls terms_due_on_fulfilment as the member. That grant comes from
  -- default privileges today (20261209000002 revokes only public and anon); this guards it.
  if not has_function_privilege('authenticated', 'public.terms_due_on_fulfilment(text)', 'execute') then
    raise exception 'V8: authenticated cannot execute terms_due_on_fulfilment, so apply_late_fee would fail for a member';
  end if;

  -- V9. reserve_terminal_charge takes undated invoices oldest first. Raises if the
  --     derivation did not run.
  select p.prosrc into v_src from pg_proc p
   where p.oid = 'public.reserve_terminal_charge(text[], bigint, text, text, bigint, bigint)'::regprocedure;
  if (length(v_src) - length(replace(v_src, 'o.due_date nulls last, o.order_date nulls last, o.order_id', '')))
     / length('o.due_date nulls last, o.order_date nulls last, o.order_id') <> 1 then
    raise exception 'V9: reserve_terminal_charge does not order undated invoices by order date';
  end if;

  -- V10. invoice_ar_balances carries order_date as its last column, is still
  --      security_invoker, and a member can still read it. Raises if the view is
  --      replaced without restating security_invoker (pg_get_viewdef drops it), or if
  --      the derivation did not run.
  if (select max(a.attnum) from pg_attribute a
       where a.attrelid = 'public.invoice_ar_balances'::regclass and a.attnum > 0 and not a.attisdropped)
     is distinct from (select a.attnum from pg_attribute a
                        where a.attrelid = 'public.invoice_ar_balances'::regclass and a.attname = 'order_date')
     or not coalesce((select 'security_invoker=true' = any(c.reloptions) from pg_class c
                       where c.oid = 'public.invoice_ar_balances'::regclass), false)
     or not has_table_privilege('authenticated', 'public.invoice_ar_balances', 'SELECT') then
    raise exception 'V10: invoice_ar_balances lacks order_date last, lost security_invoker, or lost its member grant';
  end if;

  -- V11. due_on_send stores the day by receipt_due_day with the order's own company and
  --      facts, dates a receipt kind by that stored day, and reads no log itself. Raises if
  --      the call is bound to OLD (old.company_id), if a statement that is not the move
  --      reads the move as now() instead of the row's status_changed_at (it would take its
  --      own day), if the skip for imports and unposted rows is dropped (a delivered_on
  --      written on a QuickBooks import would date it), if going out counts for an opening
  --      balance, if the facility's today stamped with the move is read as a typed day (a
  --      Midway delivery in a company on a later calendar would fall due the day before it
  --      was made), or if a direct email_log or order_activity read is added beside it.
  --      Also raises if the rule for a delivered_on left over from an undone going-out is
  --      removed or loosened (Delivered while unnumbered, back to Open, numbered, then out
  --      on the Orders screen would fall due the numbering day, not the move's day), or if
  --      a second list of the out statuses is typed beside the one v_out names.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.due_on_send()'::regprocedure;
  if (length(v_src) - length(replace(v_src, 'public.receipt_due_day(new.company_id, new.order_id, new.invoice_sent_at,', '')))
     / length('public.receipt_due_day(new.company_id, new.order_id, new.invoice_sent_at,') <> 1
     or position('v_out_at, v_delivered,' in v_src) = 0
     or position('case when v_numbering then now() end);' in v_src) = 0
     or position('then now() else coalesce(new.status_changed_at, now()) end;' in v_src) = 0
     or position('if new.invoice_received_on is null then' in v_src) = 0
     or position('new.due_date := new.invoice_received_on;' in v_src) = 0
     or position('if not coalesce(new.posted, false) or new.invoice_state is null' in v_src) = 0
     or position('     or coalesce(new.is_legacy_import, false)' || chr(10) in v_src) = 0
     or position('or new.qb_txn_id is not null then' in v_src) = 0
     or position('and not coalesce(new.is_opening_balance, false) then' in v_src) = 0
     or position('if v_move and new.delivered_on = (select (now() at time zone' in v_src) = 0
     or (length(v_src) - length(replace(v_src,
           'if v_move and not coalesce(old.order_status = any(v_out), false)' || chr(10)
           || '         and new.delivered_on is not distinct from old.delivered_on then' || chr(10)
           || '        v_delivered := null;', '')))
        / length('if v_move and not coalesce(old.order_status = any(v_out), false)' || chr(10)
           || '         and new.delivered_on is not distinct from old.delivered_on then' || chr(10)
           || '        v_delivered := null;') <> 1
     or position('if new.order_status = any(v_out) and not coalesce' in v_src) = 0
     or (length(v_src) - length(replace(v_src, '''Shipped''', ''))) / length('''Shipped''') <> 1
     or position('from public.email_log' in v_src) > 0
     or position('from public.order_activity' in v_src) > 0 then
    raise exception 'V11: due_on_send does not date by receipt_due_day for the order''s own company';
  end if;

  -- V12. receipt_due_day is invoker and stable with the member grant finalize_invoice needs,
  --      every read names p_company_id, and the rule holds on literals: a company with no
  --      facility and no logs reads the UTC calendar. Raises if a company predicate is
  --      dropped, negated or bound to anything else, if least and greatest are swapped
  --      (the later day would win, or the numbering floor would become a ceiling), or if
  --      the floor is dropped.
  select p.prosrc into v_src from pg_proc p
   where p.oid = 'public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz)'::regprocedure;
  if (length(v_src) - length(replace(v_src, 'and e.company_id = p_company_id', '')))
     / length('and e.company_id = p_company_id') <> 1
     or (length(v_src) - length(replace(v_src, 'and a.company_id = p_company_id', '')))
     / length('and a.company_id = p_company_id') <> 2
     or position('where f.company_id = p_company_id' in v_src) = 0
     or (select p.prosecdef or p.provolatile <> 's' from pg_proc p
          where p.oid = 'public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz)'::regprocedure)
     or (select p.prosecdef or p.provolatile <> 's' from pg_proc p where p.oid = 'public.receipt_due_on(text)'::regprocedure)
     or has_function_privilege('anon', 'public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz)', 'execute')
     or not has_function_privilege('authenticated', 'public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz)', 'execute')
     or has_function_privilege('anon', 'public.receipt_due_on(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.receipt_due_on(text)', 'execute')
     or position('select coalesce(o.invoice_received_on,' in
                 (select p.prosrc from pg_proc p where p.oid = 'public.receipt_due_on(text)'::regprocedure)) = 0 then
    raise exception 'V12: receipt_due_day or receipt_due_on is not the invoker text, company-scoped, with its grants';
  end if;
  if public.receipt_due_day('no such company', 'x', '2026-12-03 12:00+00', null, null, null) is distinct from date '2026-12-03'
     or public.receipt_due_day('no such company', 'x', null, '2026-12-05 12:00+00', date '2026-12-05', '2026-12-01 12:00+00') is distinct from date '2026-12-05'
     or public.receipt_due_day('no such company', 'x', '2026-12-03 12:00+00', '2026-12-05 12:00+00', date '2026-12-05', '2026-12-01 12:00+00') is distinct from date '2026-12-03'
     or public.receipt_due_day('no such company', 'x', null, '2026-12-05 12:00+00', date '2026-12-01', '2026-12-04 12:00+00') is distinct from date '2026-12-04'
     or public.receipt_due_day('no such company', 'x', null, '2026-12-05 12:00+00', null, '2026-12-01 12:00+00') is distinct from date '2026-12-05'
     or public.receipt_due_day('no such company', 'x', null, null, date '2026-12-05', '2026-12-01 12:00+00') is not null then
    raise exception 'V12: receipt_due_day does not give the earlier of the first send and going out, floored at numbering';
  end if;

  -- V14. invoice_received_on is a date column with its comment, and only the database
  --      writes it: zzz_guard_invoice_received_on is enabled, BEFORE INSERT OR UPDATE OF the
  --      column, sorts before zzz_z_due_on_send, and its function is not a member's to run.
  --      Raises if the guard's trigger is renamed to sort after the trigger that writes the
  --      column: it would then refuse the database's own write in every member's send,
  --      move or numbering.
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'orders'
                    and column_name = 'invoice_received_on' and data_type = 'date')
     or col_description('public.orders'::regclass,
                        (select a.attnum from pg_attribute a
                          where a.attrelid = 'public.orders'::regclass and a.attname = 'invoice_received_on')::int) is null
     or not exists (
       select 1 from pg_trigger t
        where t.tgrelid = 'public.orders'::regclass
          and t.tgname = 'zzz_guard_invoice_received_on'
          and t.tgenabled = 'O'
          and (t.tgtype & 1) = 1 and (t.tgtype & 2) = 2 and (t.tgtype & 4) = 4 and (t.tgtype & 16) = 16
          and t.tgfoid = 'public.guard_invoice_received_on()'::regprocedure
          and array(select x from unnest(t.tgattr::int2[]) x) = array[(select a.attnum from pg_attribute a
                                         where a.attrelid = 'public.orders'::regclass
                                           and a.attname = 'invoice_received_on')]::int2[])
     or exists (select 1 from pg_trigger g
                 where g.tgrelid = 'public.orders'::regclass and not g.tgisinternal
                   and g.tgfoid = 'public.guard_invoice_received_on()'::regprocedure
                   and g.tgname collate "C" > 'zzz_z_due_on_send' collate "C")
     or has_function_privilege('authenticated', 'public.guard_invoice_received_on()', 'execute')
     or has_function_privilege('anon', 'public.guard_invoice_received_on()', 'execute') then
    raise exception 'V14: invoice_received_on is missing, or a member can write it';
  end if;

  -- V15. order_activity_row logs a due date that moves exactly once, and is still the
  --      definer text. Raises if the derive in step 5c is applied twice (every due date
  --      would be two rows); V4c raises first if it is not applied at all.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.order_activity_row()'::regprocedure;
  if (length(v_src) - length(replace(v_src, '''event'', ''due_date_set'',', '')))
     / length('''event'', ''due_date_set'',') <> 1
     or not (select p.prosecdef from pg_proc p where p.oid = 'public.order_activity_row()'::regprocedure) then
    raise exception 'V15: order_activity_row does not log a due date that moves exactly once';
  end if;

  -- V13. COD is untouched: due_on_fulfilment's body and zzz_z_due_on_fulfilment's
  --      definition are the texts $pre$ read. Raises if this migration re-derives either,
  --      even to change a comment.
  if (select md5(p.prosrc) from pg_proc p where p.oid = 'public.due_on_fulfilment()'::regprocedure)
       is distinct from current_setting('m1.cod_function', true)
     or (select md5(pg_get_triggerdef(t.oid)) from pg_trigger t
          where t.tgrelid = 'public.orders'::regclass and t.tgname = 'zzz_z_due_on_fulfilment')
       is distinct from current_setting('m1.cod_trigger', true) then
    raise exception 'V13: COD''s due_on_fulfilment or zzz_z_due_on_fulfilment changed';
  end if;
end
$verify_catalog$;

commit;
