-- receipt terms fall due the day the invoice is sent
--
-- Owner, 2026-12-10: "yes on due on receipt."
--
-- WHAT WAS WRONG
--  1. finalize_invoice dated a receipt-kind invoice by its order date
--     (20261209000002:213-220), so an invoice nobody had sent was due the day the order
--     was placed. Shop orders are now numbered at checkout. Every unsent receipt invoice
--     would turn Overdue at the next recompute: on the roaster's screens, on the buyer's
--     Orders page, in aging and for late fees.
--     Prod, read-only, 2026-12-13 23:08 HST: 11 open receipt invoices in scope, all in
--     the one STRATA company and all due on their order date. 4 were never sent, and all
--     4 read overdue. 7 were sent; the first send moves the date on 6. None is an opening
--     balance or a QuickBooks import.
--  2. Past due was judged on two calendars. recompute_overdue_invoices uses the company
--     calendar, COALESCE(NULLIF(MIN(facilities.time_zone), ''), 'UTC').
--     recompute_invoice_ar_state and apply_late_fee used UTC's current_date. Once a due
--     date is a local day, an invoice sent after 14:00 HST would read overdue the moment
--     either of them ran.
--  3. apply_late_fee's fee window was due_date - order_date. For receipt terms that gave
--     7 days while the due date was the order date. Dated by the send, it would become
--     however long the invoice sat unsent.
--
-- WHAT THIS DOES
--  1. terms_due_on_send(term): true for a receipt-kind term. An unknown id answers NULL,
--     so the order-date rule stays for it, in SQL and in the app.
--  2. finalize_invoice writes NO due date for a receipt-kind term (a NULL term reads as
--     receipt, as finalize_invoice snapshots it), unless the order was already sent.
--     Then it writes the company day of the FIRST send: the earliest of invoice_sent_at
--     (which moves on every resend), the non-failed invoice or receipt email_log rows and
--     the invoice_sent Activity rows. Net and COD are untouched.
--  3. zzz_z_due_on_send writes that same day when a numbered invoice with no due date is
--     first sent (BEFORE UPDATE OF invoice_sent_at, from NULL). Every sender writes
--     invoice_sent_at, so one trigger covers them all: orders/actions.ts:732 and :801,
--     lib/ar/paidReceipts.ts:86, and the fulfilled email through stampInvoiceSent.
--     A resend never moves the date, a typed date survives, and void and written-off
--     invoices are skipped. It sorts after both guards in collate "C" order, as
--     zzz_z_due_on_fulfilment does: the guards check what the caller wrote, and this
--     writes what the send means.
--  4. Every first-send read names the order's own company. RLS does not scope them.
--     due_on_send is security definer. finalize_invoice is invoker, but it also runs on
--     the service role (issue_paid_checkout_invoice, the fulfilled email, the Issue
--     invoice action), which bypasses RLS. And email_log admits any member's row whose
--     company_id is their own, whatever order its metadata names. Without the predicate,
--     a member of one company could log an "invoice" naming another company's order and
--     move that order's due date earlier. Prod, the same read: the predicate changes the
--     first send of none of the 11.
--  5. recompute_invoice_ar_state and apply_late_fee judge past due on the company
--     calendar, with recompute_overdue_invoices' own expression. apply_late_fee reads the
--     term the paper prints (the override, then the snapshot, then 'receipt'). Terms that
--     fall due on an event (receipt: the send; COD: the delivery) keep the 7-day window
--     they had.
--  6. reserve_terminal_charge keeps undated invoices last (not yet due), and among them
--     takes the oldest order first, not the lowest id. invoice_ar_balances gains
--     order_date as its LAST column, so the screens that list invoices from it break a
--     due-date tie the same way.
--  7. Backfill: each open receipt invoice still dated by its order date gets the company
--     day of its first send, read as in 2 and 4, or NULL if it was never sent. A typed
--     date, an opening balance and a QuickBooks import are left alone. Each changed id is
--     named in a NOTICE, and recompute_overdue_invoices_all() runs after.
--  COD due dates stay on the facility calendar in this build: zzz_z_due_on_fulfilment and
--  finalize_invoice's COD branch are not touched. That is the one exception to 5. On
--  prod the two calendars give the same day for all 11 invoices above.
--  Every function changed here is derived from its live text by exact-once replacements,
--  never retyped. This sorts after 20261210000002: apply_late_fee's live text is
--  20261210000001's, and step 3b derives from it.
--
-- HOW IT IS PROVED
--  V1-V11 below raise if the change is not in place. Each comment names the edit that
--  trips it. V3, V4, V4b and V5 read the data, the rest the catalog. V2 and V11 count
--  the company predicates with their leading "and", so a negated predicate, or one bound
--  to anything but the order's company, fails them as well as a missing one.
--  Rehearsed 2026-12-13 on two fresh copies of the prod-schema template, applied as
--  postgres with ON_ERROR_STOP: exit 0 and one COMMIT on each.
--  Tested on a third copy, every case seeded inside a transaction that rolled back, each
--  with a control that must fail (the untouched template, or the same case with one
--  input changed):
--    finalize_invoice: never sent, NULL; sent before numbering, the company day of the
--      first send, read from the email log; a NULL term snapshots 'receipt'; an unknown
--      id keeps the order date; net_30 and COD unchanged.
--    zzz_z_due_on_send: a 21:30 HST send in a company on the Chicago calendar is the next
--      day; a 16:00 HST send is the Chicago day, not the UTC one; a member's send dates
--      it; a failed log row is ignored; a NULL term with a NULL snapshot is dated; a
--      resend does not move it; a typed date survives; void is skipped.
--    A company A email_log row, or Activity row, naming company B's order moves neither
--      the trigger's, finalize_invoice's nor the backfill's date. With the predicate
--      removed, each moved it three days early.
--    recompute_invoice_ar_state reads open at 22:57 Honolulu on the due day; the same
--      case in a UTC company reads overdue. apply_late_fee gives a receipt invoice the
--      7-day window and judges past due on the company calendar.
--    invoice_ar_balances: order_date last; security_invoker set; a member reads only
--      their own company's rows, and through the view without it, the other company's.
--  The negative controls the checks describe, each run and each raised: V3 with the
--  backfill UPDATE removed, V4 with the backfill narrowed to unsent invoices, V4b with
--  the CASE's sent branch dropped, V5 with recompute_overdue_invoices_all() removed (all
--  four over seeded rows); V6 with the earlier draft's tgattr::int2[] equality, which is
--  0-based and so could only raise; V10 on the view replaced without security_invoker;
--  V2 and V11 with a company predicate removed, negated or bound to OLD.
--
-- ROLLBACK (no down file; never edit this once applied):
--  1. Re-derive each of the four functions with the inverse replacements: the same DO
--     pattern with each pair swapped, asserting each new text is found exactly once.
--  2. drop trigger zzz_z_due_on_send on public.orders; drop function public.due_on_send();
--     then drop function public.terms_due_on_send(text), once neither finalize_invoice
--     nor apply_late_fee calls it.
--  3. Restore the backfilled rows. Every "before" value was order_date by construction,
--     and the NOTICE lines name every id. Then select public.recompute_overdue_invoices_all();
--  4. invoice_ar_balances: drop order_date only after the app stops reading it, by
--     re-creating the view from its live definition without the column (DROP and CREATE,
--     since CREATE OR REPLACE cannot remove one), WITH (security_invoker = true), and
--     re-granting SELECT to authenticated and service_role.
--  5. Roll the app's dueDateFor change back in the same release. Otherwise dueDateFor
--     keeps answering NULL for receipt terms while nothing in the database dates those
--     invoices on send.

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

-- 2. finalize_invoice, derived: four replacements, each anchor present exactly once.
--    The receipt branch dates by the FIRST send, on the company calendar. Both log
--    reads are skipped when the order was never sent, and both name the order's own
--    company. RLS does not scope them: finalize_invoice is invoker, but it also runs
--    on the service role (issue_paid_checkout_invoice, the fulfilled email, the Issue
--    invoice action), which bypasses RLS, and email_log takes any member's row whose
--    company_id is their own, whatever order its metadata names.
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
          || repeat(' ', 41) || 'then (least(v_sent_at,' || chr(10)
          || repeat(' ', 52) || '(select min(e.sent_at) from public.email_log e' || chr(10)
          || repeat(' ', 53) || 'where v_sent_at is not null and e.company_id = v_company_id' || chr(10)
          || repeat(' ', 54) || 'and e.metadata ->> ''order_id'' = p_order_id' || chr(10)
          || repeat(' ', 54) || 'and e.event_type in (''invoice'', ''receipt'') and e.status is distinct from ''failed''),' || chr(10)
          || repeat(' ', 52) || '(select min(a.happened_at) from public.order_activity a' || chr(10)
          || repeat(' ', 53) || 'where v_sent_at is not null and a.company_id = v_company_id' || chr(10)
          || repeat(' ', 54) || 'and a.order_id = p_order_id and a.event = ''invoice_sent''))' || chr(10)
          || repeat(' ', 46) || 'at time zone (select coalesce(nullif(min(f.time_zone), ''''), ''UTC'')' || chr(10)
          || repeat(' ', 59) || 'from public.facilities f where f.company_id = v_company_id))::date' || chr(10)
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
  v_tz text;
begin
  -- Reads:
  --   NEW.invoice_number, NEW.due_date, NEW.invoice_state, NEW.payment_terms,
  --   NEW.invoice_terms_snapshot, NEW.invoice_sent_at, OLD.invoice_sent_at,
  --   NEW.order_id, NEW.company_id;
  --   payment_terms.kind by terms_id; facilities.time_zone by company_id; the
  --   earliest non-failed invoice or receipt email_log row for the order, and its
  --   earliest invoice_sent Activity row, both in NEW.company_id only.
  -- Writes: NEW.due_date only, and only from NULL.
  if new.invoice_number is null or new.due_date is not null or new.invoice_sent_at is null then
    return new;
  end if;
  if old.invoice_sent_at is not null then
    return new;   -- the first send dates it; a resend never moves it
  end if;
  if coalesce(new.invoice_state, '') in ('void', 'written_off') then
    return new;
  end if;
  -- The kind the paper prints: the override, then the snapshot, then 'receipt', which
  -- is what finalize_invoice snapshots for a NULL term. An unknown id answers NULL.
  if not coalesce(public.terms_due_on_send(coalesce(new.payment_terms, new.invoice_terms_snapshot, 'receipt')), false) then
    return new;
  end if;

  -- The company calendar: the one recompute_overdue_invoices, recompute_invoice_ar_state
  -- and apply_late_fee judge past due on.
  select coalesce(nullif(min(f.time_zone), ''), 'UTC') into v_tz
    from public.facilities f
   where f.company_id = new.company_id;

  -- The FIRST send, read as finalize_invoice and the backfill read it: a send whose
  -- stamp failed is still in the email log and the Activity log. Both reads name the
  -- order's own company. This function is definer, so no RLS applies here, and a
  -- member may write an email_log row for their own company naming any order id.
  new.due_date := (least(new.invoice_sent_at,
                         (select min(e.sent_at) from public.email_log e
                           where e.metadata ->> 'order_id' = new.order_id
                             and e.company_id = new.company_id
                             and e.event_type in ('invoice', 'receipt')
                             and e.status is distinct from 'failed'),
                         (select min(a.happened_at) from public.order_activity a
                           where a.order_id = new.order_id
                             and a.company_id = new.company_id
                             and a.event = 'invoice_sent'))
                   at time zone coalesce(v_tz, 'UTC'))::date;
  return new;
end
$$;
revoke all on function public.due_on_send() from public;
revoke all on function public.due_on_send() from anon;
revoke all on function public.due_on_send() from authenticated;

-- 5. Backfill: the open receipt invoices that finalize dated by their order date.
--    The table lock first: the trigger DDL in step 7 needs SHARE ROW EXCLUSIVE on
--    orders, and asking for it while holding row locks from this UPDATE would deadlock
--    with any order write waiting on one of those rows. Taken first, it makes order
--    writes wait from here to COMMIT, a few short statements later; lock_timeout bounds
--    how long this waits to get it.
--    Sent: the day of the FIRST send on the company calendar. invoice_sent_at moves
--      forward on every resend, so this takes the earliest of it, the invoice email log
--      and the Activity log, each read in the order's own company.
--    Not sent: no date until it is.
--    Only the derived shape (due_date = order_date) is touched; a date somebody typed is
--    left alone. Opening balances and invoices imported from QuickBooks keep the due date
--    they came with.
lock table public.orders in share row exclusive mode;

create temporary table _receipt_backfill (
  order_id   text primary key,
  before_due date,
  after_due  date
) on commit drop;

insert into _receipt_backfill (order_id, before_due, after_due)
select o.order_id,
       o.due_date,
       case when o.invoice_sent_at is null then null
            else (least(o.invoice_sent_at, fs.first_log, fs.first_act)
                  at time zone (select coalesce(nullif(min(f.time_zone), ''), 'UTC') from public.facilities f
                                 where f.company_id = o.company_id))::date
       end
  from public.orders o
  join public.billing_settings bs
    on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
  cross join lateral (
    select (select min(e.sent_at) from public.email_log e
             where e.metadata ->> 'order_id' = o.order_id
               and e.company_id = o.company_id
               and e.event_type in ('invoice', 'receipt')
               and e.status is distinct from 'failed') as first_log,
           (select min(a.happened_at) from public.order_activity a
             where a.order_id = o.order_id
               and a.company_id = o.company_id
               and a.event = 'invoice_sent') as first_act
  ) fs
 where o.posted
   and o.invoice_number is not null
   and not coalesce(o.is_legacy_import, false)
   and not coalesce(o.is_opening_balance, false)
   and o.qb_txn_id is null
   and o.invoice_state in ('open', 'overdue', 'partial')
   and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
   and o.due_date = o.order_date;

delete from _receipt_backfill where after_due is not distinct from before_due;

select set_config('app.skip_audit', 'true', true);

update public.orders o
   set due_date = b.after_due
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
  for r in select order_id, before_due, after_due from _receipt_backfill order by order_id loop
    raise notice 'receipt backfill: % due % -> %', r.order_id, r.before_due, r.after_due;
  end loop;

  -- V3. No unsent receipt invoice is still dated by its order date.
  --     Raises on prod (4 rows) if the UPDATE in step 5 is removed.
  select count(*) into v_n
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   where o.posted and o.invoice_number is not null and not coalesce(o.is_legacy_import, false)
     and not coalesce(o.is_opening_balance, false) and o.qb_txn_id is null
     and o.invoice_state in ('open', 'overdue', 'partial')
     and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
     and o.invoice_sent_at is null
     and o.due_date = o.order_date;
  if v_n <> 0 then
    raise exception 'V3: % unsent receipt invoices still fall due on their order date', v_n;
  end if;

  -- V4. No sent receipt invoice is dated by its order date when its first send came later.
  --     Raises on prod (6 rows on 2026-12-13) if the sent rows are left out of the backfill: its WHERE
  --     narrowed to unsent orders, or the UPDATE removed.
  select count(*) into v_n
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   where o.posted and o.invoice_number is not null and not coalesce(o.is_legacy_import, false)
     and not coalesce(o.is_opening_balance, false) and o.qb_txn_id is null
     and o.invoice_state in ('open', 'overdue', 'partial')
     and coalesce(public.terms_due_on_send(coalesce(o.payment_terms, o.invoice_terms_snapshot, 'receipt')), false)
     and o.invoice_sent_at is not null
     and o.due_date = o.order_date
     and (least(o.invoice_sent_at,
                (select min(e.sent_at) from public.email_log e
                  where e.metadata ->> 'order_id' = o.order_id
                    and e.company_id = o.company_id
                    and e.event_type in ('invoice', 'receipt')
                    and e.status is distinct from 'failed'),
                (select min(a.happened_at) from public.order_activity a
                  where a.order_id = o.order_id and a.company_id = o.company_id
                    and a.event = 'invoice_sent'))
          at time zone (select coalesce(nullif(min(f.time_zone), ''), 'UTC') from public.facilities f
                         where f.company_id = o.company_id))::date <> o.order_date;
  if v_n <> 0 then
    raise exception 'V4: % sent receipt invoices are still dated by their order date', v_n;
  end if;

  -- V4b. Every row the backfill touched that had been sent now carries a date.
  --      Raises on prod (every sent row in the backfill: 11 on 2026-12-10, 7 on
  --      2026-12-13) if the sent branch of the CASE is dropped, so the sent
  --      rows get NULL like the unsent ones. V4 cannot see that edit: a NULL date is not
  --      "dated by its order date". Scoped to this migration's own rows, so no other
  --      data can trip it.
  select count(*) into v_n
    from _receipt_backfill b
    join public.orders o on o.order_id = b.order_id
   where o.invoice_sent_at is not null
     and o.due_date is null;
  if v_n <> 0 then
    raise exception 'V4b: % sent receipt invoices lost their due date instead of moving it', v_n;
  end if;

  -- V5. An undated invoice is not overdue.
  --     Raises on prod (4 rows) if recompute_overdue_invoices_all() is removed.
  select count(*) into v_n
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   where o.posted and o.invoice_number is not null
     and o.invoice_state = 'overdue'
     and o.due_date is null;
  if v_n <> 0 then
    raise exception 'V5: % undated invoices are still overdue', v_n;
  end if;
end
$verify_data$;

-- 7. The trigger. It sorts after both guards in collate "C" order, as
--    zzz_z_due_on_fulfilment does: the guards check what the caller wrote, and this
--    writes what the send means.
create trigger zzz_z_due_on_send
  before update of invoice_sent_at on public.orders
  for each row
  when (old.invoice_sent_at is null
        and new.invoice_sent_at is not null
        and new.invoice_number is not null
        and new.due_date is null)
  execute function public.due_on_send();

comment on column public.orders.due_date is
  'When the invoice falls due. Net terms: order_date + N. Due on receipt: the day the invoice is first SENT, on the company calendar; NULL on an issued receipt invoice means not sent yet, so not yet due, and zzz_z_due_on_send stamps it. COD: the day the order is delivered; zzz_z_due_on_fulfilment stamps it. A date typed by hand survives all three. Past due is judged on the company calendar.';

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

  -- V2. finalize_invoice carries the new branch exactly once and kept the COD branch.
  --     It is still invoker with its member grant. Raises if the derivation did not run.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.finalize_invoice(text)'::regprocedure;
  if (length(v_src) - length(replace(v_src, 'public.terms_due_on_send(', ''))) / length('public.terms_due_on_send(') <> 1
     or position('then (least(v_sent_at,' in v_src) = 0
     or position('from public.facilities f where f.company_id = v_company_id))::date' in v_src) = 0
     or position('delivered_on, status_changed_at, invoice_sent_at' in v_src) = 0
     or position('v_delivered_on, v_status_changed_at, v_sent_at' in v_src) = 0
     or position('public.terms_due_on_fulfilment(coalesce(v_terms' in v_src) = 0 then
    raise exception 'V2: finalize_invoice is not the derived text';
  end if;
  -- The two first-send reads name the order's company. Raises if either predicate is
  -- dropped or bound to anything but v_company_id: finalize_invoice also runs on the
  -- service role, which bypasses RLS, so this predicate is the only thing keeping
  -- another company's email_log row out of the due date.
  if (length(v_src) - length(replace(v_src, 'and e.company_id = v_company_id', '')))
     / length('and e.company_id = v_company_id') <> 1
     or (length(v_src) - length(replace(v_src, 'and a.company_id = v_company_id', '')))
     / length('and a.company_id = v_company_id') <> 1 then
    raise exception 'V2: finalize_invoice reads the first send without naming the order''s company';
  end if;
  if (select p.prosecdef from pg_proc p where p.oid = 'public.finalize_invoice(text)'::regprocedure) then
    raise exception 'V2: finalize_invoice became security definer';
  end if;
  if not has_function_privilege('authenticated', 'public.finalize_invoice(text)', 'execute')
     or not has_function_privilege('service_role', 'public.finalize_invoice(text)', 'execute') then
    raise exception 'V2: finalize_invoice lost a grant';
  end if;

  -- V6. The trigger is BEFORE UPDATE OF invoice_sent_at, row-level and enabled, and it
  --     sorts after every guard. Raises if it is renamed to sort before one
  --     (e.g. zz_due_on_send).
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
       and array(select unnest(t.tgattr::int2[])) = array[(select a.attnum from pg_attribute a
                                       where a.attrelid = 'public.orders'::regclass
                                         and a.attname = 'invoice_sent_at')]::int2[]) then
    raise exception 'V6: zzz_z_due_on_send is missing, disabled, or not before update of invoice_sent_at';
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

  -- V11. due_on_send reads the first send of the order's own company only. It is
  --      definer, so no RLS applies inside it. Raises if either company predicate is
  --      dropped or bound to anything but new.company_id; the leading "and" keeps a
  --      negated predicate from matching.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.due_on_send()'::regprocedure;
  if (length(v_src) - length(replace(v_src, 'and e.company_id = new.company_id', '')))
     / length('and e.company_id = new.company_id') <> 1
     or (length(v_src) - length(replace(v_src, 'and a.company_id = new.company_id', '')))
     / length('and a.company_id = new.company_id') <> 1 then
    raise exception 'V11: due_on_send reads the first send without naming the order''s company';
  end if;
end
$verify_catalog$;

commit;
