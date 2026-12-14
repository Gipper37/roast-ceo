-- a fulfilled order emails its invoice once
--
-- What a shop order needs to be numbered at checkout, and what one shipped, delivered or
-- picked-up email per order needs. The orders columns for that email are migration 3.
--
-- WHAT WAS WRONG
--  1. order_activity_actor read "Signed-in user" for any JWT with no email or sub, which
--     is every service-role write: checkout settle, webhooks, the Shopify drain, and now
--     the fulfilled email's invoice_sent stamp.
--  2. Nothing numbered a captured storefront card order and booked its sale on the A/R
--     ledger together. A numbered invoice with captured money and no ledger row reads
--     unpaid, and its Pay button takes the money twice.
--  3. The customer status-email switch lived on shop_config. It now covers keyed orders,
--     and 3 of 5 companies have no shop_config row (slug is NOT NULL). The roaster had no
--     switch for its own email per new shop order.
--
-- WHAT THIS DOES
--  1. order_activity_actor: a JWT whose role is service_role reads System, as no JWT
--     does. Derived by one exact-once replacement, never retyped.
--  2. issue_paid_checkout_invoice(order, sale) numbers the order and books its sale in
--     ONE transaction, and books only a charge nothing has booked. It refuses:
--       a payment_status other than captured;
--       a terminal charge, which books itself;
--       a total that issuing moved;
--       a take that is not the invoice total, above or below;
--       a charge whose earlier booking was voided.
--     The last three carry a HINT (total_moved, take_mismatch, booking_voided) that the
--     app turns into plain words. Invoker; the service role alone may call it.
--  3. shop_config.order_notice_enabled: the roaster's one email per shop order, on by
--     default.
--  4. companies.order_status_emails_enabled, off by default, copied from shop_config
--     (prod, read-only, 2026-12-13: no shop has it on). set_order_status_emails keeps the
--     switch's audience, shop.configure (company_admin, facility_admin, manager). It is
--     definer because the companies update policy admits company.edit alone
--     (company_admin).
--  This takes AccessExclusiveLock on shop_config and companies. An order write opens
--  orders and then reads companies (zzz_guard_demo_readonly, finalize_invoice), so a
--  transaction locking companies and then waiting on orders would deadlock with it. No
--  transaction here locks both. No new permission key, role row or plan row:
--  shop.configure and the invoice.* keys exist.
--
-- HOW IT IS PROVED
--  W1 and W2 (the two functions) and W4-W6 (the columns, the copy and the switch) below.
--  W6 asks for the exact refusal line, so a body that refuses the caller who HAS
--  shop.configure fails it.
--  Rehearsed 2026-12-13 on two fresh copies of the prod-schema template, applied as
--  postgres with ON_ERROR_STOP: exit 0 and one COMMIT on each.
--  Tested on a third copy, each case inside a transaction that rolled back, each with a
--  control that must fail:
--    issue_paid_checkout_invoice books once, and a second call returns the number and
--      books nothing. It refuses a terminal-held sale; a moved total, with HINT
--      total_moved, leaving the order unnumbered; a take of 9000 or 11000 against 10000,
--      with HINT take_mismatch; a voided booking, with HINT booking_voided; and
--      payment_status pending. Each HINT was read back from the raise.
--    The service role's JWT reads System (the template read "Signed-in user"); a
--      signed-in non-member's email and a member's name still read.
--    A manager turns the status emails on; an assistant_roaster, and another company's
--      manager, get 42501. A shop with the switch on carries it to its company.
--  W4 raised with the copy removed, over a seeded shop. W6 raised with the permission
--  check reversed.
--
-- ROLLBACK (no down file; never edit this once applied):
--  1. drop function public.issue_paid_checkout_invoice(text, text). The invoice_payments
--     rows it booked are true; void one only through the void path.
--  2. drop function public.set_order_status_emails(text, boolean);
--     alter table public.companies drop column order_status_emails_enabled;
--     alter table public.shop_config drop column order_notice_enabled;
--  3. Re-derive order_activity_actor with the inverse replacement: the same DO pattern,
--     with the exact-once assert.
-- FOLLOW-UP (its own migration, after the app is on prod and a grep proves no reader):
--  Until the new app is promoted, the live app still writes
--  shop_config.order_status_emails_enabled (shop/actions.ts:450). So that migration first
--  repeats this one's copy (the UPDATE in step 4), then raises if any shop has it on
--  while its company has it off (W4's count), and only then
--    alter table public.shop_config drop column order_status_emails_enabled;
--  A switch turned OFF in the old app in that window is not carried; the company's own
--  switch shows what is in force.

begin;
set local lock_timeout = '3s';

-- 0. Preconditions.
do $pre$
declare
  v_src text;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.order_activity_actor()'::regprocedure;
  if (length(v_src) - length(replace(v_src, 'if v_claims is not null then', '')))
     / length('if v_claims is not null then') <> 1 then
    raise exception 'order_activity_actor is not the 20261125000002 text this migration derives from';
  end if;
  if exists (select 1 from information_schema.columns
              where table_schema = 'public'
                and ((table_name = 'companies' and column_name = 'order_status_emails_enabled')
                  or (table_name = 'shop_config' and column_name = 'order_notice_enabled'))) then
    raise exception 'a column this migration adds already exists';
  end if;
  if to_regprocedure('public.auth_has_permission(text, text)') is null
     or to_regclass('public.terminal_charge_holds') is null then
    raise exception 'auth_has_permission(text, text) or terminal_charge_holds is missing';
  end if;
  if not exists (select 1 from public.permissions where permission_id = 'shop.configure') then
    raise exception 'shop.configure is not a permission here, so set_order_status_emails would refuse everyone';
  end if;
end
$pre$;

-- 1. The server's own connection is the system, not a signed-in user.
do $derive$
declare
  v_def text := pg_get_functiondef('public.order_activity_actor()'::regprocedure);
  v_old text := 'if v_claims is not null then';
  v_new text := 'if v_claims is not null and coalesce(v_claims ->> ''role'', '''') <> ''service_role'' then';
begin
  if (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 then
    raise exception 'order_activity_actor: anchor not found exactly once';
  end if;
  execute replace(v_def, v_old, v_new);
end
$derive$;

-- 2. Number a paid checkout order and book its money, together or not at all.
create function public.issue_paid_checkout_invoice(p_order_id text, p_payment_transaction_id text)
returns text
language plpgsql
security invoker
set search_path to 'public', 'pg_temp'
as $$
declare
  v_order   record;
  v_txn     record;
  v_number  text;
  v_before  bigint;
  v_after   bigint;
  v_tz      text;
  v_payment public.invoice_payments.payment_id%type;
begin
  -- Reads: orders (locked), billing_settings.invoice_of_record, payment_transactions,
  --   terminal_charge_holds, invoice_payments, facilities.time_zone.
  -- Writes: through finalize_invoice when unnumbered; one invoice_payments row and one
  --   allocation when this charge is not booked yet; then recompute_invoice_ar_state.
  -- One transaction: any refusal below leaves the order exactly as it was.
  select o.company_id, o.customer_id, o.invoice_number, o.shop_order_ref, o.payment_status,
         o.facility_id, o.order_total, o.tax_amount
    into v_order
    from public.orders o
   where o.order_id = p_order_id
   for update;
  if not found then
    raise exception 'order % not found', p_order_id using errcode = 'P0002';
  end if;
  if v_order.shop_order_ref is null then
    raise exception 'order % is not a storefront order', p_order_id using errcode = '22023';
  end if;
  if v_order.payment_status is distinct from 'captured' then
    raise exception 'order %: the checkout card is %, not captured', p_order_id,
      coalesce(v_order.payment_status, 'absent') using errcode = '22023';
  end if;
  if not exists (select 1 from public.billing_settings b
                  where b.company_id = v_order.company_id and b.invoice_of_record = 'strata') then
    raise exception 'order %: STRATA is not this company''s invoice of record', p_order_id
      using errcode = '22023';
  end if;

  select t.payment_transaction_id, t.gross_amount_cents, t.created_at
    into v_txn
    from public.payment_transactions t
   where t.payment_transaction_id::text = p_payment_transaction_id
     and t.order_id = p_order_id
     and t.company_id = v_order.company_id
     and t.type = 'sale'
     and t.status = 'approved';
  if not found or coalesce(v_txn.gross_amount_cents, 0) <= 0 then
    raise exception 'order %: % is not an approved sale on it', p_order_id, p_payment_transaction_id
      using errcode = '22023';
  end if;
  if exists (select 1 from public.terminal_charge_holds h
              where h.payment_transaction_id = v_txn.payment_transaction_id) then
    raise exception 'order %: % is a terminal charge, which books itself', p_order_id, p_payment_transaction_id
      using errcode = '22023';
  end if;

  v_number := v_order.invoice_number;
  if v_number is null then
    v_before := round((coalesce(v_order.order_total, 0) + coalesce(v_order.tax_amount, 0)) * 100)::bigint;
    v_number := public.finalize_invoice(p_order_id);
    select round((coalesce(o.order_total, 0) + coalesce(o.tax_amount, 0)) * 100)::bigint
      into v_after
      from public.orders o
     where o.order_id = p_order_id;
    if v_after <> v_before then
      raise exception 'order %: issuing it moved the total from % to % cents, so a person decides',
        p_order_id, v_before, v_after using errcode = '22023', hint = 'total_moved';
    end if;
  end if;

  -- Booked already, by an earlier run of this (a retried webhook or a second checkout
  -- path). A live booking is the answer. A charge applied by hand from the stuck-charge
  -- list never reaches here: it has a terminal_charge_holds row, refused above. A voided
  -- booking means somebody took that money back off the ledger, so a person decides.
  -- This replaces the first version's early return for a numbered order: a numbered
  -- order with an unbooked charge is booked, not skipped.
  if exists (select 1 from public.invoice_payments p
              where p.payment_transaction_id = v_txn.payment_transaction_id) then
    if exists (select 1 from public.invoice_payments p
                where p.payment_transaction_id = v_txn.payment_transaction_id
                  and p.voided_at is null) then
      perform public.recompute_invoice_ar_state(p_order_id);
      return v_number;
    end if;
    raise exception 'order %: the booking of % was voided, so a person decides', p_order_id, p_payment_transaction_id
      using errcode = '22023', hint = 'booking_voided';
  end if;

  select round((coalesce(o.order_total, 0) + coalesce(o.tax_amount, 0)) * 100)::bigint
    into v_after
    from public.orders o
   where o.order_id = p_order_id;
  -- STRATA takes no partial card payments (lib/payments/shortApproval.ts at 03fa380b): a
  -- take that is not the invoice is never booked, above or below it.
  if v_txn.gross_amount_cents <> v_after then
    raise exception 'order %: the card took % cents against an invoice of %, so a person decides',
      p_order_id, v_txn.gross_amount_cents, v_after using errcode = '22023', hint = 'take_mismatch';
  end if;

  select coalesce(nullif(f.time_zone, ''), 'UTC') into v_tz
    from public.facilities f
   where f.facility_id = v_order.facility_id;

  -- The same row the pay page writes for a card paid online (finalizePayInvoice's
  -- insert, pay/actions-pay.ts:894-907 at 03fa380b): card, online, the INTERNAL
  -- transaction id. So the refund webhook's ledger reconcile and the invoice refund
  -- treat both alike.
  insert into public.invoice_payments
    (company_id, customer_id, method, amount_cents, received_date, payment_transaction_id, memo, source)
  values
    (v_order.company_id, v_order.customer_id, 'card', v_txn.gross_amount_cents,
     (v_txn.created_at at time zone coalesce(v_tz, 'UTC'))::date,
     v_txn.payment_transaction_id, 'Card payment at checkout', 'online')
  returning payment_id into v_payment;

  insert into public.invoice_payment_allocations (company_id, payment_id, order_id, amount_cents)
  values (v_order.company_id, v_payment, p_order_id, v_txn.gross_amount_cents);

  perform public.recompute_invoice_ar_state(p_order_id);
  return v_number;
end
$$;
revoke all on function public.issue_paid_checkout_invoice(text, text) from public;
revoke all on function public.issue_paid_checkout_invoice(text, text) from anon;
revoke all on function public.issue_paid_checkout_invoice(text, text) from authenticated;
grant execute on function public.issue_paid_checkout_invoice(text, text) to service_role;

-- 3. Function postconditions. They run BEFORE any table DDL: the ALTERs below hold
--    AccessExclusiveLock on shop_config and companies until COMMIT. Each check names the
--    edit that would make it raise.
do $verify_functions$
declare
  v_src text;
  v_cfg text[];
  v_def boolean;
begin
  -- W1. The service role reads System; the member email path and the definer settings
  --     survive. Raises if the derivation did not run, or ate a branch.
  select p.prosrc, p.proconfig, p.prosecdef into v_src, v_cfg, v_def
    from pg_proc p where p.oid = 'public.order_activity_actor()'::regprocedure;
  if position('<> ''service_role'' then' in v_src) = 0 then
    raise exception 'W1: order_activity_actor does not set the service role aside';
  end if;
  if position('''Signed-in user''' in v_src) = 0 or position('''System''' in v_src) = 0 then
    raise exception 'W1: order_activity_actor lost a label';
  end if;
  if not v_def or v_cfg is null then
    raise exception 'W1: order_activity_actor lost security definer or its search_path';
  end if;

  -- W2. The paid-checkout issuer is the server's alone, invoker, with a pinned search_path.
  --     Raises if the authenticated revoke is dropped (revoking from public leaves
  --     authenticated its grant), or if it is made definer.
  if has_function_privilege('authenticated', 'public.issue_paid_checkout_invoice(text, text)', 'execute')
     or has_function_privilege('anon', 'public.issue_paid_checkout_invoice(text, text)', 'execute')
     or not has_function_privilege('service_role', 'public.issue_paid_checkout_invoice(text, text)', 'execute') then
    raise exception 'W2: issue_paid_checkout_invoice grants are wrong';
  end if;
  select p.prosecdef, p.proconfig into v_def, v_cfg
    from pg_proc p where p.oid = 'public.issue_paid_checkout_invoice(text, text)'::regprocedure;
  if v_def or v_cfg is null then
    raise exception 'W2: issue_paid_checkout_invoice must be invoker with a pinned search_path';
  end if;
end
$verify_functions$;

-- 4. The roaster's email per shop order.
alter table public.shop_config
  add column order_notice_enabled boolean not null default true;
comment on column public.shop_config.order_notice_enabled is
  'Email the roaster one notice per shop order placed: items, total, how it is paid, a link to the order. Sent to reply_to_email, else billing_settings.accounting_email; with neither, nothing is sent. Patched by patchShopConfig on shop.configure.';

-- 5. The customer status-email switch, company-wide, and the door that keeps its audience.
alter table public.companies
  add column order_status_emails_enabled boolean not null default false;
comment on column public.companies.order_status_emails_enabled is
  'Email the customer when an order is packed, shipped or delivered, or canceled. Shipped or delivered is one email per order, carrying the invoice where STRATA invoices and the plan has invoice.send. Every order, keyed or storefront; never one Shopify made. Written through set_order_status_emails (shop.configure). Replaces shop_config.order_status_emails_enabled, which a later migration drops.';

update public.companies c
   set order_status_emails_enabled = true
  from public.shop_config s
 where s.company_id = c.company_id
   and s.order_status_emails_enabled
   and not c.order_status_emails_enabled;

create function public.set_order_status_emails(p_company_id text, p_enabled boolean)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
begin
  -- Reads: auth.uid() through auth_has_permission.
  -- Writes: companies.order_status_emails_enabled for p_company_id only.
  -- Definer because the companies update policy admits company.edit alone (company_admin).
  -- This switch belonged to shop.configure when it lived on shop_config, and moving it
  -- must not narrow who may flip it.
  if p_enabled is null then
    raise exception 'Say whether order status emails are on or off.' using errcode = '22004';
  end if;
  if not public.auth_has_permission('shop.configure', p_company_id) then
    raise exception 'You may not change order status emails.' using errcode = '42501';
  end if;
  update public.companies
     set order_status_emails_enabled = p_enabled
   where company_id = p_company_id;
  if not found then
    raise exception 'company % not found', p_company_id using errcode = 'P0002';
  end if;
  return p_enabled;
end
$$;
revoke all on function public.set_order_status_emails(text, boolean) from public;
revoke all on function public.set_order_status_emails(text, boolean) from anon;
grant execute on function public.set_order_status_emails(text, boolean) to authenticated, service_role;

-- 6. Table postconditions. Catalog reads only, while the locks are held.
do $verify_tables$
declare
  v_n   int;
  v_src text;
  v_cfg text[];
  v_def boolean;
begin
  -- W4. The company switch: not null, off by default, every shop that had it on carried
  --     over, and readable like its siblings.
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'companies'
                    and column_name = 'order_status_emails_enabled'
                    and is_nullable = 'NO' and column_default = 'false') then
    raise exception 'W4: companies.order_status_emails_enabled is missing, nullable, or not off by default';
  end if;
  select count(*) into v_n
    from public.shop_config s
    join public.companies c on c.company_id = s.company_id
   where s.order_status_emails_enabled and not c.order_status_emails_enabled;
  if v_n <> 0 then
    raise exception 'W4: % companies lost their order status emails in the move', v_n;
  end if;
  if has_column_privilege('authenticated', 'public.companies', 'order_status_emails_enabled', 'UPDATE')
     is distinct from has_column_privilege('authenticated', 'public.companies', 'default_payment_terms', 'UPDATE')
     or has_column_privilege('authenticated', 'public.companies', 'order_status_emails_enabled', 'SELECT')
     is distinct from has_column_privilege('authenticated', 'public.companies', 'default_payment_terms', 'SELECT') then
    raise exception 'W4: companies.order_status_emails_enabled is not readable and writable like its siblings';
  end if;

  -- W5. The roaster switch: on by default, and readable and writable like the flag beside it.
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'shop_config'
                    and column_name = 'order_notice_enabled'
                    and is_nullable = 'NO' and column_default = 'true') then
    raise exception 'W5: shop_config.order_notice_enabled is missing, nullable, or not on by default';
  end if;
  if has_column_privilege('authenticated', 'public.shop_config', 'order_notice_enabled', 'UPDATE')
     is distinct from has_column_privilege('authenticated', 'public.shop_config', 'order_status_emails_enabled', 'UPDATE')
     or has_column_privilege('authenticated', 'public.shop_config', 'order_notice_enabled', 'SELECT')
     is distinct from has_column_privilege('authenticated', 'public.shop_config', 'order_status_emails_enabled', 'SELECT') then
    raise exception 'W5: shop_config.order_notice_enabled is not readable and writable like its sibling';
  end if;

  -- W6. The switch door: definer with a pinned search_path, asks shop.configure, a member
  --     may call it and anon may not. Raises if it is made invoker (the companies policy
  --     would then refuse a manager), if the key check is dropped, or if the anon revoke
  --     is dropped.
  select p.prosrc, p.proconfig, p.prosecdef into v_src, v_cfg, v_def
    from pg_proc p where p.oid = 'public.set_order_status_emails(text, boolean)'::regprocedure;
  -- The exact refusal line, so a body that raises when the caller HAS the key fails.
  if not v_def or v_cfg is null
     or position('if not public.auth_has_permission(''shop.configure'', p_company_id) then' in v_src) = 0 then
    raise exception 'W6: set_order_status_emails is not a definer that refuses a caller without shop.configure';
  end if;
  if has_function_privilege('anon', 'public.set_order_status_emails(text, boolean)', 'execute')
     or not has_function_privilege('authenticated', 'public.set_order_status_emails(text, boolean)', 'execute') then
    raise exception 'W6: set_order_status_emails grants are wrong';
  end if;
end
$verify_tables$;

notify pgrst, 'reload schema';

commit;
