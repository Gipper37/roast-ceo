-- a checkout card approved again after a decline goes back on its invoice (cc-563)
--
-- WHAT WAS WRONG
--  A shop card charge is booked on the order's invoice when the payment provider approves it.
--  If the provider then declines it, the app's webhook voids that booking, the invoice owes
--  again and the order reads as a failed payment. If the provider then approves it after all,
--  nothing put it back: issue_paid_checkout_invoice refuses a charge whose booking was voided
--  ("a person decides"), and the webhook leaves a numbered order alone. The card had paid and
--  the invoice went on owing, with an email to staff as the only trace.
--
-- WHAT THIS DOES
--  1. put_back_declined_checkout_charge(order, sale), for the server alone. When the voided
--     booking is the one the decline voided, and nothing else has touched that invoice since,
--     it books the same charge again under its own first date and sets the order's card back
--     to captured, in one transaction. It answers 'put_back'. Any doubt at all (another
--     payment, credit, refund or charge on the order, a changed total, a void or canceled
--     order, a booking a person voided) and it writes nothing and answers 'left_alone', and
--     the webhook asks a person, as it does today.
--     A NEW payment row, not the voided one brought back: the void stays in the history, the
--     allocation guard checks the new one like any other, and the closed-document stamp is
--     written again by its own trigger.
--  2. One comment inside resolve_stuck_checkout_charge, and the comment on
--     payment_transactions.landed_by_hand_at, said a decline does not reach an order with an
--     invoice, or one the provider approved itself. Neither is true any more. Words only: the
--     function's text is read from the live database, one comment line is swapped, and
--     everything else is checked to be unchanged.
--
-- RELEASE ORDER: before the app. The app's webhook calls the new function; the app that is
-- live now does not, so on its own this changes nothing anyone sees.
--
-- PINNED TO: resolve_stuck_checkout_charge md5 74cd3d7c37a1478d4afdb4e7db8a9bb9, read from
-- prod and staging 2026-12-25. No waiting migration rewrites it.
--
-- HOW IT IS PROVED: run 2026-12-25 on a throwaway local Postgres 17 with prod's own text of
-- resolve_stuck_checkout_charge, issue_paid_checkout_invoice, recompute_invoice_ar_state and
-- guard_allocation_not_overapplied over bare tables with prod's columns. A declined charge
-- approved again went back once (captured, paid, the first paid date) on an open and an
-- overdue invoice; a second call wrote nothing. Left alone, with nothing written: a booking a
-- person voided, a canceled order, a void invoice, a changed total, a sale reading declined, a
-- refund waiting, a credit, a part payment by check, and a company on QuickBooks. A second
-- run of the file refuses. Not run on staging: the orders triggers are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): drop
-- put_back_declined_checkout_charge(text, text) once no live app calls it. The comments can stay.

begin;
set local lock_timeout = '5s';

-- 1. Book it again, or leave everything as it is.
create function public.put_back_declined_checkout_charge(p_order_id text, p_payment_transaction_id text)
returns text
language plpgsql
security invoker
set search_path to 'public', 'pg_temp'
as $$
declare
  -- Word for word what issue_paid_checkout_invoice writes, then what the webhook's decline
  -- adds (DECLINED_VOID_MEMO in app/api/webhooks/activitypay/route.ts).
  c_booked   constant text := 'Card payment at checkout';
  c_declined constant text := 'Card payment at checkout. Voided: the payment provider declined this charge after it was applied.';
  v_txn     record;
  v_order   record;
  v_date    date;
  v_payment public.invoice_payments.payment_id%type;
begin
  -- The sale, then the order: the order resolve_stuck_checkout_charge and the webhook lock in.
  select t.payment_transaction_id, t.company_id, t.gross_amount_cents, t.provider_transaction_id,
         t.type, t.status
    into v_txn
    from public.payment_transactions t
   where t.payment_transaction_id::text = p_payment_transaction_id
     and t.order_id = p_order_id
     for update;
  if not found or v_txn.type <> 'sale' or v_txn.status <> 'approved'
     or coalesce(v_txn.gross_amount_cents, 0) <= 0 then
    return 'left_alone';
  end if;

  select o.company_id, o.customer_id, o.invoice_number, o.shop_order_ref, o.payment_status,
         o.order_status, o.invoice_state, o.posted,
         round((coalesce(o.order_total, 0) + coalesce(o.tax_amount, 0)) * 100)::bigint as total_cents
    into v_order
    from public.orders o
   where o.order_id = p_order_id
     and o.company_id = v_txn.company_id
     for update;
  if not found
     or v_order.shop_order_ref is null
     or v_order.invoice_number is null
     or not coalesce(v_order.posted, false)
     or v_order.payment_status is distinct from 'failed'
     or v_order.order_status is not distinct from 'Canceled'
     or coalesce(v_order.invoice_state, '') not in ('open', 'overdue')
     -- The invoice is still for exactly what the card took. STRATA takes no part payments by card.
     or v_order.total_cents <> v_txn.gross_amount_cents then
    return 'left_alone';
  end if;
  if not exists (select 1 from public.billing_settings b
                  where b.company_id = v_order.company_id and b.invoice_of_record = 'strata') then
    return 'left_alone';
  end if;

  -- A charge through the invoice (the terminal, a pay link) is not the checkout's.
  if exists (select 1 from public.terminal_charge_holds h
              where h.payment_transaction_id = v_txn.payment_transaction_id) then
    return 'left_alone';
  end if;

  -- The decline is what took it off the invoice, and only the decline: a booking still
  -- standing, or one voided for any other reason, is somebody's decision.
  if exists (select 1 from public.invoice_payments p
              where p.payment_transaction_id = v_txn.payment_transaction_id
                and (p.voided_at is null or p.memo is distinct from c_declined)) then
    return 'left_alone';
  end if;
  select p.received_date into v_date
    from public.invoice_payments p
   where p.payment_transaction_id = v_txn.payment_transaction_id
   order by p.voided_at desc
   limit 1;
  if not found then
    return 'left_alone';
  end if;

  -- Nobody has paid it another way, or is paying it now, and nothing has gone back.
  if exists (select 1 from public.invoice_payment_allocations a
               join public.invoice_payments p on p.payment_id = a.payment_id
              where a.order_id = p_order_id and p.voided_at is null)
     or exists (select 1 from public.credit_memos m
                 where m.applied_to_order_id = p_order_id and m.voided_at is null)
     or exists (select 1 from public.terminal_charge_holds h
                  join public.payment_transactions x on x.payment_transaction_id = h.payment_transaction_id
                 where h.order_id = p_order_id and x.status in ('approved', 'pending'))
     or exists (select 1 from public.payment_transactions x
                 where x.order_id = p_order_id
                   and x.payment_transaction_id <> v_txn.payment_transaction_id
                   and x.status in ('approved', 'pending')) then
    return 'left_alone';
  end if;

  update public.orders o
     set payment_status         = 'captured',
         payment_transaction_id = coalesce(v_txn.provider_transaction_id, o.payment_transaction_id),
         payment_failed_at      = null,
         payment_failure_reason = null
   where o.order_id = p_order_id;

  -- The first booking again, on its own date: the money arrived the day the card was charged.
  insert into public.invoice_payments
    (company_id, customer_id, method, amount_cents, received_date, payment_transaction_id, memo, source)
  values
    (v_order.company_id, v_order.customer_id, 'card', v_txn.gross_amount_cents, v_date,
     v_txn.payment_transaction_id, c_booked, 'online')
  returning payment_id into v_payment;

  insert into public.invoice_payment_allocations (company_id, payment_id, order_id, amount_cents)
  values (v_order.company_id, v_payment, p_order_id, v_txn.gross_amount_cents);

  -- Writes the paid date too: the decline cleared it.
  perform public.recompute_invoice_ar_state(p_order_id);
  return 'put_back';
end
$$;

comment on function public.put_back_declined_checkout_charge(text, text) is
  'The payment provider approved a shop card charge it had declined: books it on its invoice again and sets the order back to captured, or writes nothing and answers left_alone when anything else has touched that invoice. Called by the ActivityPay webhook only. See cc-563.';

revoke all on function public.put_back_declined_checkout_charge(text, text) from public;
revoke all on function public.put_back_declined_checkout_charge(text, text) from anon;
revoke all on function public.put_back_declined_checkout_charge(text, text) from authenticated;
grant execute on function public.put_back_declined_checkout_charge(text, text) to service_role;

-- 2. The words that are out of date. Only words.
comment on column public.payment_transactions.landed_by_hand_at is
  'A person said this checkout charge landed and the payment provider has not confirmed it since. onApproved clears it. A later decline moves the order to failed with or without it; the mark is how staff are told a person had said otherwise.';

do $derive$
declare
  c_fn    constant regprocedure := 'public.resolve_stuck_checkout_charge(uuid, boolean, text)'::regprocedure;
  c_old   constant text := '  -- Numbered, its money is the ledger''s to say. onApproved and onDeclined skip these too.' || chr(10);
  c_new   constant text :=
       '  -- Numbered, its money is the invoice''s to say, so nobody settles it from here. The payment' || chr(10)
    || '  -- provider''s own late answer still reaches it: onDeclined voids the booking and takes the paid' || chr(10)
    || '  -- mark off the order, and onApproved puts both back (put_back_declined_checkout_charge).' || chr(10);
  v_def   text := pg_get_functiondef(c_fn);
  v_was   text;
  v_now   text;
begin
  -- P1. The text this was written against.
  if md5(v_def) <> '74cd3d7c37a1478d4afdb4e7db8a9bb9' then
    raise exception 'P1: resolve_stuck_checkout_charge is not the text this migration derives from (md5 %)', md5(v_def);
  end if;
  if (length(v_def) - length(replace(v_def, c_old, ''))) / length(c_old) <> 1 then
    raise exception 'P1: the comment to replace was not found exactly once';
  end if;
  select concat_ws('|', p.prosecdef, p.proconfig::text, p.proowner::regrole, p.provolatile, p.proacl::text)
    into v_was from pg_proc p where p.oid = c_fn;

  execute replace(v_def, c_old, c_new);

  -- V1. The new words are there once, and putting the old ones back gives the text P1 found.
  v_now := pg_get_functiondef(c_fn);
  if position(c_new in v_now) = 0 or md5(replace(v_now, c_new, c_old)) <> md5(v_def) then
    raise exception 'V1: more than the one comment changed in resolve_stuck_checkout_charge';
  end if;
  -- V2. Who it runs as and who may call it are unchanged.
  select concat_ws('|', p.prosecdef, p.proconfig::text, p.proowner::regrole, p.provolatile, p.proacl::text)
    into v_now from pg_proc p where p.oid = c_fn;
  if coalesce(v_was, '') = '' or v_now is distinct from v_was then
    raise exception 'V2: the rewrite changed the security, owner or grants of resolve_stuck_checkout_charge (was %, now %)', v_was, v_now;
  end if;
end
$derive$;

-- Verify the new function: the server's alone, run as the caller, with a pinned search_path.
do $verify$
declare
  c_fn constant regprocedure := 'public.put_back_declined_checkout_charge(text, text)'::regprocedure;
begin
  if has_function_privilege('authenticated', c_fn, 'execute')
     or has_function_privilege('anon', c_fn, 'execute')
     or not has_function_privilege('service_role', c_fn, 'execute') then
    raise exception 'V3: put_back_declined_checkout_charge may be called by the wrong roles';
  end if;
  if (select p.prosecdef or p.proconfig is null from pg_proc p where p.oid = c_fn) then
    raise exception 'V3: put_back_declined_checkout_charge must run as its caller with a pinned search_path';
  end if;
  -- V4. The booking this looks for is the one the checkout writes.
  if position('''Card payment at checkout''' in
       (select p.prosrc from pg_proc p where p.oid = 'public.issue_paid_checkout_invoice(text, text)'::regprocedure)) = 0 then
    raise exception 'V4: issue_paid_checkout_invoice no longer writes the memo this looks for';
  end if;
  -- V5. An order that is not there is left alone, not an error: the webhook retries on errors.
  if public.put_back_declined_checkout_charge('cc-563 no such order', 'cc-563 no such charge') is distinct from 'left_alone' then
    raise exception 'V5: an unknown charge was not left alone';
  end if;
  raise notice 'a declined checkout charge approved again can go back on its invoice';
end
$verify$;

notify pgrst, 'reload schema';

commit;
