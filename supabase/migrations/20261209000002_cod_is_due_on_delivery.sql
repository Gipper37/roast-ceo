-- COD IS DUE ON DELIVERY.
--
-- Owner, 2026-12-09: "Yes cod should become overdue after delivery."
--
-- Today every term that is not Net N falls due on the ORDER date: finalize_invoice
-- writes due_date = order_date + terms_net_days, and terms_net_days answers 0 for
-- any kind that is not 'net'. Cron job 31 (recompute_overdue_invoices_all, every
-- hour at :30, STRATA-billing companies only) then flips any open invoice whose
-- due_date is before the facility's local today to 'overdue'. So invoice 105586,
-- a COD order issued at 09:24 HST on Monday, read OVERDUE at 00:30 on Tuesday --
-- and was delivered at 08:07 that morning. 64 of MCR's 79 overdue invoices were
-- 0-day terms, 54 of them COD.
--
-- The catalog already says what COD means: 20260801000002:42-43 -- "'cod' = due
-- on delivery. 'receipt' = due immediately." Shopify draws the same line between
-- Due on receipt and Due on fulfillment. So the scope is kind 'cod' alone;
-- 'receipt' keeps falling due the day it is issued, and this migration does not
-- touch it.
--
-- THE DELIVERY FACT IS orders.delivered_on (20260923000005: "the day the order
-- actually went out"), present on every one of the 292 posted Delivered orders
-- on prod. status_changed_at is a fallback only -- it moved from 08:07 to 09:37
-- on 105586 within one morning as a driver flipped the status back and forth --
-- and order_date is the last resort, never reached on prod today. The canonical
-- expression COALESCE(delivered_on, status_changed_at at tz, order_date) is the
-- one 20260926000007 already uses for stock.
--
-- WHAT CHANGES.
--  1. terms_due_on_fulfilment(terms_id): one truth beside terms_net_days.
--  2. finalize_invoice: the LIVE body (pg_get_functiondef, 2026-12-09) with three
--     edits and nothing else -- two variables declared, two columns added to the
--     first SELECT INTO, and the one due_date line gains a fulfilment branch. A
--     COD invoice issued after delivery is due on the delivery day; one issued
--     before delivery has NO due date yet. A manual due date set before posting
--     still wins (outer coalesce, as today). Net terms are untouched.
--  3. A trigger that stamps the due date the moment the order is delivered.
--     🔴 ITS NAME IS THE PERMISSION MODEL. Postgres fires same-event triggers in
--     name order (bytewise), and zzz_guard_order_invoice_columns refuses any
--     change to due_date by a caller without payments.terms_edit -- which is
--     every driver. Named 'zzz_z_...' this trigger sorts AFTER the guard ('z' >
--     'g'), so the guard sees due_date NULL -> NULL and passes, and the system
--     then derives the value. Named 'trg_...' it would fire first and every
--     "Delivered" by a driver would die with "You may not change an invoice's
--     terms or due date." The postcondition pins the name with COLLATE "C".
--     It reads the kind from coalesce(payment_terms, invoice_terms_snapshot) --
--     the same resolution the printed invoice uses, because payments.terms_edit
--     may override an issued invoice's terms and the paper follows the override.
--     Found in review of the app side: a Net-30 invoice overridden to COD before
--     delivery would otherwise never get a due date and read "Due on delivery"
--     forever.
--     It fires on the status transition, not only on delivered_on, because the
--     bulk status path writes order_status in one statement and delivered_on in
--     a second (orders/actions.ts), so at the transition delivered_on may still
--     be NULL -- the fallback is the facility's local today, never order_date
--     (that recreates the bug) and never status_changed_at (whether it is
--     stamped yet depends on trigger order).
--  4. A backfill, due_date ONLY, of the posted COD invoices that still carry
--     the derived order_date: delivered ones get their delivery day, undelivered
--     ones get NULL. Then recompute_overdue_invoices_all() runs, as the single
--     writer of invoice_state, so the 29 'overdue -> open' activity rows say
--     System exactly as every night's do. app.skip_audit wraps the UPDATE only.
--     On prod at 00:35 HST 2026-12-09: 57 rows (30 -> NULL, 27 -> delivered_on);
--     overdue 82 -> 53. The two 'partial' COD invoices do not move: the recompute
--     never touches partial, today or after.
--     The predicate `due_date = order_date` protects the one known manual due
--     date (a card invoice whose due date is not its order date): a verify block
--     asserting "no undelivered COD has a due date" without that shape would
--     raise on any future manual date and roll the whole release back.
--  5. Nothing else moves: recompute_overdue_invoices already treats NULL as
--     not-due and already flips overdue back to open; apply_late_fee refuses a
--     NULL due date ('not past due'); the aging buckets, the register and the
--     reminder eligibility all read NULL as current. invoice_ar_balances passes
--     due_date through unchanged.
--
-- A rolled-back probe of a Delivered transition is deliberately NOT in the verify
-- block: a write to a tenant's order row fires all twenty triggers, the customer
-- metrics and the activity log. The behavioural check belongs on staging through
-- the real flows -- markOrderDelivered on a COD invoice, and the two-statement
-- bulk flip -- by a role WITHOUT payments.terms_edit.
--
-- The app side (strata-app) follows: dueDateAfterTerms learns the kind rule,
-- setOrderInvoiceTerms passes delivered_on, and every surface that would print a
-- due date alone prints "Due on delivery" while it is pending -- the invoice PDF
-- and email are the one NULL-unsafe reader today (they would derive order_date).

begin;

set local lock_timeout = '3s';

-- 1. One truth: which kinds fall due on fulfilment. Mirrors terms_net_days.
create or replace function public.terms_due_on_fulfilment(p_terms_id text)
returns boolean
language sql
stable
as $$
  select t.kind = 'cod'
    from public.payment_terms t
   where t.terms_id = p_terms_id
$$;
revoke all on function public.terms_due_on_fulfilment(text) from public;
revoke all on function public.terms_due_on_fulfilment(text) from anon;
comment on function public.terms_due_on_fulfilment(text) is
  'True for the kinds whose invoice falls due the day the order is delivered (cod). receipt and net are due from the order date. Beside terms_net_days on purpose: the two together are the whole due-date rule.';

-- 2. finalize_invoice: the live body with three edits.
CREATE OR REPLACE FUNCTION public.finalize_invoice(p_order_id text)
 RETURNS text
 LANGUAGE plpgsql
AS $function$
declare
  v_company_id  text;
  v_customer    text;
  v_order_date  date;
  v_existing    text;
  v_legacy      boolean;
  v_status      text;
  v_total       numeric;
  v_opening     boolean;
  v_facility_id text;
  v_facility_tz text;
  v_today       date;
  v_cutover     date;
  v_terms       text;
  v_days        integer;
  v_delivered_on date;
  v_status_changed_at timestamptz;
  v_num         text;
  v_seq         bigint;
begin
  select company_id, customer_id, order_date, invoice_number, is_legacy_import,
         order_status, order_total, is_opening_balance, facility_id,
         delivered_on, status_changed_at
    into v_company_id, v_customer, v_order_date, v_existing, v_legacy,
         v_status, v_total, v_opening, v_facility_id,
         v_delivered_on, v_status_changed_at
    from public.orders
   where order_id = p_order_id
   for update;

  if not found then
    raise exception 'order % not found (or not accessible)', p_order_id;
  end if;
  if v_existing is not null then
    return v_existing;                 -- already finalized — idempotent
  end if;
  if coalesce(v_legacy, false) then
    raise exception 'order % is a legacy import — it keeps its original QB number', p_order_id;
  end if;
  if coalesce(v_opening, false) then
    raise exception 'order % is an opening-balance stub — already an invoice', p_order_id;
  end if;
  if v_status = 'Canceled' then
    raise exception 'order % is canceled — cannot invoice it', p_order_id;
  end if;
  if coalesce(v_total, 0) <= 0 then
    raise exception 'order % has no billable total — cannot issue a zero-dollar invoice', p_order_id;
  end if;

  -- Clean-start: pre-cutover orders stay in QuickBooks, never finalized in STRATA.
  -- Timezone-aware so an order dated the facility's own local "today" (or later) is
  -- never blocked by a UTC-skewed cutover_date.
  select cutover_date into v_cutover from public.billing_settings where company_id = v_company_id;
  select time_zone   into v_facility_tz from public.facilities   where facility_id = v_facility_id;
  v_today := (now() at time zone coalesce(nullif(v_facility_tz, ''), 'UTC'))::date;
  if v_cutover is not null and v_order_date is not null
     and v_order_date < v_cutover
     and v_order_date < v_today then
    raise exception 'order % predates the STRATA cutover (%) — pre-cutover invoices stay in QuickBooks', p_order_id, v_cutover;
  end if;

  -- Terms: the per-order override wins, else the customer's own, else the
  -- company default. A customer with no terms of their own (NULL) follows the
  -- roaster's "New customers get" setting, live (20261103000002).
  select coalesce(
           (select payment_terms from public.orders    where order_id    = p_order_id),
           (select payment_terms from public.customers where customer_id = v_customer),
           (select default_payment_terms from public.companies where company_id = v_company_id)
         ) into v_terms;
  -- Was: CASE v_terms WHEN 'net_15' THEN 15 ... ELSE 0 END — one of five copies.
  v_days := coalesce(public.terms_net_days(v_terms), 0);

  -- TAX, BEFORE THE DOOR SHUTS.
  --
  -- finalize_invoice never mentioned tax. An order that had never had tax
  -- resolved -- a line added by a path that does not call recompute_order_tax,
  -- or an order created before a rate existed -- was posted with no tax on it,
  -- and posting is irreversible: recompute_order_tax refuses a posted order,
  -- and reviseAndReissueInvoice clones into a fresh draft that was equally
  -- untaxed. The roaster owed the GET and had no way to put it on the
  -- document.
  --
  -- Resolved here, at the last moment it still can be. Deliberately not fatal:
  -- a tenant with tax switched off resolves nothing, which is correct and must
  -- not block an invoice.
  begin
    perform public.recompute_order_tax(p_order_id);
  exception when others then
    -- Never let a tax recompute be the reason an invoice cannot be issued.
    raise notice 'tax could not be recomputed for % at finalize: %', p_order_id, sqlerrm;
  end;

  select a.invoice_sequence, a.invoice_number into v_seq, v_num
    from public.allocate_invoice_number(v_company_id) a;

  update public.orders
     set invoice_number         = v_num,
         invoice_sequence       = v_seq,
         invoice_state          = 'open',
         -- A due date set manually before posting survives; else derive from terms.
         -- COD is due on DELIVERY (20261209000002): an undelivered COD invoice has
         -- no due date yet, and the zzz_z_due_on_fulfilment trigger stamps it the
         -- day the order is delivered. Every other kind keeps order_date + days.
         due_date               = coalesce(due_date,
                                    case when coalesce(public.terms_due_on_fulfilment(coalesce(v_terms, 'receipt')), false)
                                         then case when v_status in ('Delivered', 'Shipped')
                                                   then coalesce(v_delivered_on,
                                                                 (v_status_changed_at at time zone coalesce(nullif(v_facility_tz, ''), 'UTC'))::date,
                                                                 v_order_date)
                                                   else null end
                                         else coalesce(v_order_date, current_date) + v_days end),
         invoice_terms_snapshot = coalesce(v_terms, 'receipt'),
         posted                 = true,
         pay_token              = coalesce(pay_token, gen_random_uuid()::text)
   where order_id = p_order_id;

  return v_num;
end;
$function$;


-- 3. The due date is stamped the day the order is delivered.
create or replace function public.due_on_fulfilment()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_tz text;
begin
  -- Reads: NEW.invoice_number, NEW.due_date, NEW.invoice_state,
  -- NEW.payment_terms, NEW.invoice_terms_snapshot, NEW.order_status, NEW.delivered_on,
  -- NEW.facility_id; payment_terms.kind by terms_id; facilities.time_zone by
  -- facility_id. Writes: NEW.due_date only. Does NOT read status_changed_at
  -- (unstable), order_date (that is the bug), customers or companies (the
  -- snapshot is frozen at issue).
  if new.invoice_number is null or new.due_date is not null then return new; end if;
  if coalesce(new.invoice_state, '') in ('void', 'written_off') then return new; end if;
  -- The kind the PAPER prints: payments.terms_edit may override an issued
  -- invoice's terms through orders.payment_terms, and invoiceDispatch prints
  -- that override ahead of the frozen snapshot. Reading the snapshot alone
  -- left a Net-30 invoice overridden to COD before delivery undated forever.
  if not coalesce(public.terms_due_on_fulfilment(coalesce(new.payment_terms, new.invoice_terms_snapshot)), false) then return new; end if;
  if new.order_status not in ('Delivered', 'Shipped') then return new; end if;

  select coalesce(nullif(f.time_zone, ''), 'UTC') into v_tz
    from public.facilities f
   where f.facility_id = new.facility_id;

  new.due_date := coalesce(new.delivered_on, (now() at time zone coalesce(v_tz, 'UTC'))::date);
  return new;
end
$$;
revoke all on function public.due_on_fulfilment() from public;
revoke all on function public.due_on_fulfilment() from anon;
revoke all on function public.due_on_fulfilment() from authenticated;

drop trigger if exists zzz_z_due_on_fulfilment on public.orders;
create trigger zzz_z_due_on_fulfilment
  before update of order_status, delivered_on on public.orders
  for each row
  when (new.order_status in ('Delivered', 'Shipped')
        and new.invoice_number is not null
        and new.due_date is null
        and (old.order_status is distinct from new.order_status
             or old.delivered_on is distinct from new.delivered_on))
  execute function public.due_on_fulfilment();

comment on column public.orders.due_date is
  'When the invoice falls due. Net terms: order_date + N. Due on receipt: order_date. COD: the day the order is DELIVERED -- NULL on an issued COD invoice means not yet delivered, so not yet due; zzz_z_due_on_fulfilment stamps it. A date typed by hand survives both.';

-- 4. Backfill: due_date only, then one recompute as the single writer of state.
create temporary table _cod_before (k text primary key, n int) on commit drop;
insert into _cod_before
select 'cod_derived', count(*)
  from public.orders o
  join public.payment_terms t on t.terms_id = coalesce(o.payment_terms, o.invoice_terms_snapshot)
  join public.billing_settings bs on bs.company_id = o.company_id
 where t.kind = 'cod' and bs.invoice_of_record = 'strata'
   and o.posted and o.invoice_state in ('open', 'overdue', 'partial')
   and o.due_date = o.order_date;
insert into _cod_before
select 'overdue_before', count(*)
  from public.orders o join public.billing_settings bs on bs.company_id = o.company_id
 where bs.invoice_of_record = 'strata' and o.invoice_state = 'overdue';

select set_config('app.skip_audit', 'true', true);

update public.orders o
   set due_date = case when o.order_status in ('Delivered', 'Shipped')
                       then coalesce(o.delivered_on,
                                     (o.status_changed_at at time zone coalesce(nullif(f.time_zone, ''), 'UTC'))::date,
                                     o.order_date)
                       else null end
  from public.payment_terms t, public.facilities f, public.billing_settings bs
 where t.terms_id = coalesce(o.payment_terms, o.invoice_terms_snapshot) and t.kind = 'cod'
   and f.facility_id = o.facility_id
   and bs.company_id = o.company_id and bs.invoice_of_record = 'strata'
   and o.posted and o.invoice_state in ('open', 'overdue', 'partial')
   and o.due_date = o.order_date;   -- the derived shape only; a hand-typed date is left alone

select set_config('app.skip_audit', 'false', true);

-- NOT under skip_audit: this must look like every other night's run.
select public.recompute_overdue_invoices_all();

-- 5. Postconditions. Each would have raised before the statements above ran,
--    or would raise under the edit named beside it.
do $$
declare
  v_bad int;
  v_overdue_before int;
  v_overdue_after int;
begin
  -- P1: no undelivered COD invoice still carries the derived order_date
  --     (control: delete the `else null` branch of the backfill -> 30 raise)
  select count(*) into v_bad
    from public.orders o
    join public.payment_terms t on t.terms_id = coalesce(o.payment_terms, o.invoice_terms_snapshot)
    join public.billing_settings bs on bs.company_id = o.company_id
   where t.kind = 'cod' and bs.invoice_of_record = 'strata'
     and o.posted and o.invoice_state in ('open', 'overdue', 'partial')
     and o.order_status not in ('Delivered', 'Shipped')
     and o.due_date = o.order_date;
  if v_bad > 0 then raise exception 'P1: % undelivered COD invoice(s) still due on their order date', v_bad; end if;

  -- P2: no delivered COD invoice delivered after its order date still carries
  --     the order date (control: skip the UPDATE -> 27 raise)
  select count(*) into v_bad
    from public.orders o
    join public.payment_terms t on t.terms_id = coalesce(o.payment_terms, o.invoice_terms_snapshot)
    join public.billing_settings bs on bs.company_id = o.company_id
   where t.kind = 'cod' and bs.invoice_of_record = 'strata'
     and o.posted and o.invoice_state in ('open', 'overdue', 'partial')
     and o.order_status in ('Delivered', 'Shipped')
     and o.delivered_on > o.order_date
     and o.due_date = o.order_date;
  if v_bad > 0 then raise exception 'P2: % delivered COD invoice(s) still due on their order date, not their delivery date', v_bad; end if;

  -- P3: nothing reads overdue with no due date or a due date not yet passed, in
  --     the company's own calendar (control: comment out the recompute -> 29 raise)
  select count(*) into v_bad
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id
    join lateral (select coalesce(nullif(min(f.time_zone), ''), 'UTC') as tz
                    from public.facilities f where f.company_id = o.company_id) z on true
   where bs.invoice_of_record = 'strata'
     and o.invoice_state = 'overdue'
     and (o.due_date is null or o.due_date >= (current_timestamp at time zone z.tz)::date);
  if v_bad > 0 then raise exception 'P3: % invoice(s) read overdue with no due date, or one not yet passed', v_bad; end if;

  -- P4: and nothing reads open with a due date already passed (the recompute's
  --     contract in the other direction)
  select count(*) into v_bad
    from public.orders o
    join public.billing_settings bs on bs.company_id = o.company_id
    join lateral (select coalesce(nullif(min(f.time_zone), ''), 'UTC') as tz
                    from public.facilities f where f.company_id = o.company_id) z on true
   where bs.invoice_of_record = 'strata'
     and o.invoice_state = 'open'
     and o.due_date is not null and o.due_date < (current_timestamp at time zone z.tz)::date;
  if v_bad > 0 then raise exception 'P4: % invoice(s) read open with a due date already passed', v_bad; end if;

  -- P5: the trigger exists AND sorts after the guards -- the name IS the permission model
  --     (control: name it trg_due_on_fulfilment -> raises)
  select count(*) into v_bad
    from pg_trigger
   where tgrelid = 'public.orders'::regclass
     and tgname = 'zzz_z_due_on_fulfilment'
     and tgname::text collate "C" > 'zzz_guard_order_invoice_columns'
     and tgname::text collate "C" > 'zzz_guard_posted_order';
  if v_bad <> 1 then raise exception 'P5: zzz_z_due_on_fulfilment is missing or does not sort after the zzz_guard triggers'; end if;

  -- P6: finalize_invoice carries the fulfilment branch and no longer the old
  --     one-line derivation -- the PAIR, because a positive substring test
  --     passes its own negation (control: apply the old body -> the second raises)
  select count(*) into v_bad
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'finalize_invoice'
     and p.prosrc like '%terms_due_on_fulfilment%'
     and p.prosrc not like '%coalesce(due_date, coalesce(v_order_date, current_date) + v_days)%';
  if v_bad <> 1 then raise exception 'P6: finalize_invoice does not carry the fulfilment branch, or still carries the old derivation'; end if;

  select n into v_overdue_before from _cod_before where k = 'overdue_before';
  select count(*) into v_overdue_after
    from public.orders o join public.billing_settings bs on bs.company_id = o.company_id
   where bs.invoice_of_record = 'strata' and o.invoice_state = 'overdue';
  raise notice 'cod is due on delivery: % derived COD due dates re-based; overdue % -> %',
    (select n from _cod_before where k = 'cod_derived'), v_overdue_before, v_overdue_after;
end $$;

notify pgrst, 'reload schema';

commit;
