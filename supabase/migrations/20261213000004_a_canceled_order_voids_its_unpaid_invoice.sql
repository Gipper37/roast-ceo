-- a canceled order voids its unpaid invoice
--
-- WHAT WAS WRONG
--  1. Shop orders are now numbered at checkout. Canceling one moved order_status and left
--     invoice_state 'open', with a live pay token, so the buyer's Orders page and pay
--     page still asked for the money. The pay action and the pay page filter only
--     "balance > 0 and not void": pay/actions-pay.ts:196-205; pay/[ref]/page.tsx:262-269.
--  2. order_gateway_money_cents subtracted a partial refund twice once checkout charges
--     are booked (migration 2): the webhook's reconcile shrinks the booking to what was
--     kept (reconcileArToKeptAmount), and the refund also stayed in the refund term. A
--     $100 order refunded $60 read 0 held, so zx_guard_void_needs_refund let the cancel
--     through with $40 of the buyer's money still on it.
--
-- WHAT THIS DOES
--  1. order_gateway_money_cents subtracts only the refunds that live bookings have not
--     already absorbed. Three exact-once replacements, never retyped.
--  2. zzz_z_void_on_cancel: when an order moves INTO Canceled, its invoice is voided in
--     the same statement, and closed 'voided', if every one of these holds:
--       it is posted and numbered;
--       it is not imported history and not an opening balance;
--       its state is open or overdue;
--       nothing is paid or credited on it.
--     zx_guard_void_needs_refund has already refused the move if gateway money is on it.
--     An invoice with a hand payment or a credit on it is left as it is: the A/R void
--     path handles that money, and a status move must not. Every Canceled writer goes
--     through orders (the status pills and bulk, the Shopify drain and folds, standing
--     orders, reissue and voidInvoice), so this is decided once. Reissue and voidInvoice
--     set void themselves, so the WHEN skips them. It sorts after zy_stamp_document_closed
--     and every zzz_guard_*, so it does what that stamp does for a void.
--  3. Backfill: canceled orders already in that state are voided, each named in a
--     NOTICE. Prod, read-only, 2026-12-13: numbered Canceled orders are 8 void and 7 with
--     no state, none open, overdue or partial, so the backfill is empty there. It exists
--     for staging and any other database.
--
-- HOW IT IS PROVED
--  D1 (the data) and D2-D4 (the catalog) below. D2 asks for the WHEN's own text, so a
--  reversed WHEN fails it.
--  Rehearsed 2026-12-13 on two fresh copies of the prod-schema template, applied as
--  postgres with ON_ERROR_STOP: exit 0 and one COMMIT on each.
--  Tested on a third copy, each case inside a transaction that rolled back, each with a
--  control that must fail:
--    order_gateway_money_cents: $100 booked, $60 refunded, booking shrunk to $40: 4000
--      (the old text: 0); $10 refunded, shrunk to $90: 9000 (old: 8000); $20 refunded,
--      shrunk to $80: 8000 (old: 6000); booked with no refund: 10000; a full refund with
--      the booking voided: 0; unbooked $100 with $60 refunded: 4000.
--    A manager's cancel voids an open invoice and closes it 'voided' (the template left it
--      open). With a hand payment, read partial or still open, it is left as it was. With
--      gateway money, zx refuses the cancel. Booked, refunded $60 and shrunk to $40, zx
--      still refuses it (the template let it through). Reopen keeps the void. An
--      assistant_roaster's cancel of an unclosed invoice voids it.
--    Over seeded rows: a canceled order with an open unpaid invoice is voided by the
--      backfill, and one with a hand payment is left alone.
--  D1 raised with the backfill UPDATE removed. D2 raised with the WHEN reversed, and with
--  the earlier draft's tgattr::int2[] equality, which is 0-based and so could only raise.
--  D4 raised with a grant to anon added between step 1 and D4, and with step 1's record
--  of the grants removed. It passed on a copy where anon could already call the function,
--  the staging case, which the earlier check ("anon may not") rolled back.
--
-- ROLLBACK (no down file; never edit this once applied):
--  1. drop trigger zzz_z_void_on_cancel on public.orders; drop function public.void_on_cancel();
--  2. The invoices it voided stay void. A void is the document's history, and recovery is
--     Revise and reissue. The NOTICE lines name every backfilled id.
--  3. order_gateway_money_cents: re-derive with the three replacements swapped, asserting
--     each new text is found exactly once. Only with migration 2's checkout booking also
--     rolled back: with bookings live, the old text subtracts a partial refund twice.

begin;
set local lock_timeout = '3s';

-- 0. Preconditions: the two triggers this is ordered after, the money read it excludes
--    with, and the columns it writes.
do $pre$
begin
  if to_regprocedure('public.void_on_cancel()') is not null then
    raise exception 'void_on_cancel already exists';
  end if;
  if (select count(*) from pg_trigger t
       where t.tgrelid = 'public.orders'::regclass and t.tgenabled = 'O'
         and t.tgname in ('zx_guard_void_needs_refund', 'zy_stamp_document_closed')) <> 2 then
    raise exception 'zx_guard_void_needs_refund or zy_stamp_document_closed is missing or disabled';
  end if;
  if to_regprocedure('public.order_gateway_money_cents(text[])') is null then
    raise exception 'order_gateway_money_cents(text[]) is missing';
  end if;
  -- Step 1 derives from this exact text (20261112000006's, as on prod 2026-12-11).
  if (select md5(p.prosrc) from pg_proc p
       where p.oid = 'public.order_gateway_money_cents(text[])'::regprocedure)
     is distinct from '7ef1afc433cd56270dbc6080e8135b03' then
    raise exception 'order_gateway_money_cents is not the text this migration derives from';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'orders'
         and column_name in ('voided_at', 'written_off_at', 'document_closed_at', 'document_closed_reason',
                             'is_opening_balance', 'is_legacy_import', 'posted', 'invoice_state')) <> 8 then
    raise exception 'an orders column this trigger reads or writes is missing';
  end if;
end
$pre$;

-- 1. order_gateway_money_cents: a refund counts once. Term (d) subtracted every approved
--    refund on the order, but a live booking that reconcileArToKeptAmount has already
--    shrunk counts in (a) at what was kept, so its refund is already netted. (d) now
--    subtracts only the refunds no live booking has absorbed: each live booking absorbed
--    its sale's gross less what it still books, never less than nothing. Derived from the
--    live text by three exact-once replacements, never retyped. CREATE OR REPLACE keeps
--    the owner, the grants and SET search_path.
do $derive_money$
declare
  v_def   text := pg_get_functiondef('public.order_gateway_money_cents(text[])'::regprocedure);
  v_pairs text[] := array[
    array['-- (d) less whatever has already gone back. A PARTIAL refund leaves' || chr(10)
          || '           --     the payment standing, so this has to net against (a), not be' || chr(10)
          || '           --     clamped away inside a term of its own.',
          '-- (d) less what has gone back that (a) does not already net. A partial' || chr(10)
          || '           --     refund on a booked charge shrinks its booking, so (a) counts' || chr(10)
          || '           --     what was kept; only refunds beyond what live bookings absorbed' || chr(10)
          || '           --     are subtracted here.'],
    array['- coalesce((select sum(t.gross_amount_cents)',
          '- greatest(coalesce((select sum(t.gross_amount_cents)'],
    array['and t.type = ''refund'' and t.status = ''approved''), 0)',
          'and t.type = ''refund'' and t.status = ''approved''), 0)' || chr(10)
          || '                    - coalesce((select sum(greatest(s.gross_amount_cents - p3.amount_cents, 0))' || chr(10)
          || '                                  from public.payment_transactions s' || chr(10)
          || '                                  join public.invoice_payments p3' || chr(10)
          || '                                    on p3.payment_transaction_id = s.payment_transaction_id' || chr(10)
          || '                                   and p3.voided_at is null' || chr(10)
          || '                                 where s.order_id = o.order_id and s.company_id = o.company_id' || chr(10)
          || '                                   and s.type = ''sale''), 0), 0)']
  ];
  v_hits int;
begin
  for i in 1 .. array_length(v_pairs, 1) loop
    v_hits := (length(v_def) - length(replace(v_def, v_pairs[i][1], ''))) / length(v_pairs[i][1]);
    if v_hits <> 1 then
      raise exception 'order_gateway_money_cents: anchor % found % times, expected exactly 1', i, v_hits;
    end if;
    v_def := replace(v_def, v_pairs[i][1], v_pairs[i][2]);
  end loop;
  -- The grants as they stand, so D4 can prove the replace kept them. D4 compares with
  -- this, never with one role's grant: this migration grants nothing on this function,
  -- and anon holds different grants on staging and prod (1ccd504).
  perform set_config('strata.m4_money_acl',
                     coalesce((select p.proacl::text from pg_proc p
                                where p.oid = 'public.order_gateway_money_cents(text[])'::regprocedure),
                              'default'),
                     true);
  execute v_def;
end
$derive_money$;

-- 2. The trigger's function.
create function public.void_on_cancel()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
begin
  -- Reads:
  --   NEW.invoice_number, posted, invoice_state, voided_at, written_off_at,
  --   is_legacy_import, is_opening_balance, document_closed_at;
  --   invoice_payment_allocations joined to live invoice_payments, and live credit_memos,
  --   for this order.
  -- Writes: NEW.invoice_state, NEW.voided_at, NEW.document_closed_at,
  --   NEW.document_closed_reason.
  if new.invoice_number is null or not coalesce(new.posted, false) then
    return new;
  end if;
  if coalesce(new.invoice_state, '') not in ('open', 'overdue') then
    return new;
  end if;
  if new.voided_at is not null or new.written_off_at is not null then
    return new;
  end if;
  if coalesce(new.is_legacy_import, false) or coalesce(new.is_opening_balance, false) then
    return new;
  end if;
  if exists (select 1
               from public.invoice_payment_allocations a
               join public.invoice_payments p on p.payment_id = a.payment_id
              where a.order_id = new.order_id and p.voided_at is null)
     or exists (select 1 from public.credit_memos m
                 where m.applied_to_order_id = new.order_id and m.voided_at is null) then
    return new;   -- money or a credit is on it: the A/R void path handles that, not a status move
  end if;

  new.invoice_state := 'void';
  new.voided_at     := now();
  -- This runs after zy_stamp_document_closed, so it does here what that stamp does for
  -- a void (20261112000005:82-95). The time a closed document closed never moves; a
  -- void supersedes the reason.
  new.document_closed_at     := coalesce(new.document_closed_at, now());
  new.document_closed_reason := 'voided';
  return new;
end
$$;
revoke all on function public.void_on_cancel() from public;
revoke all on function public.void_on_cancel() from anon;
revoke all on function public.void_on_cancel() from authenticated;

-- Rows already in that state. Gateway money is left out: zx_guard_void_needs_refund
-- would refuse the void, and the app never lets such a cancel through. Each such row is
-- named. The UPDATE writes the two void columns only; zy_stamp_document_closed stamps
-- the closure itself, and a direct write to those columns would be cleared.
-- The table lock first, as in migration 1: the trigger DDL below needs SHARE ROW
-- EXCLUSIVE on orders, and asking for it while this UPDATE holds row locks could deadlock
-- with an order write waiting on one of them.
lock table public.orders in share row exclusive mode;

create temporary table _void_backfill (order_id text primary key) on commit drop;

insert into _void_backfill (order_id)
select o.order_id
  from public.orders o
 where o.order_status = 'Canceled'
   and o.invoice_number is not null
   and coalesce(o.posted, false)
   and o.invoice_state in ('open', 'overdue')
   and o.voided_at is null and o.written_off_at is null
   and not coalesce(o.is_legacy_import, false)
   and not coalesce(o.is_opening_balance, false)
   and not exists (select 1 from public.invoice_payment_allocations a
                     join public.invoice_payments p on p.payment_id = a.payment_id
                    where a.order_id = o.order_id and p.voided_at is null)
   and not exists (select 1 from public.credit_memos m
                    where m.applied_to_order_id = o.order_id and m.voided_at is null);

do $money$
declare
  r record;
begin
  for r in
    select g.order_id, g.cents
      from public.order_gateway_money_cents(coalesce((select array_agg(order_id) from _void_backfill), '{}'::text[])) g
     where g.cents > 0
  loop
    raise notice 'void on cancel: % is canceled with % cents of gateway money on it; left for a person', r.order_id, r.cents;
    delete from _void_backfill where order_id = r.order_id;
  end loop;
  for r in select order_id from _void_backfill order by order_id loop
    raise notice 'void on cancel backfill: %', r.order_id;
  end loop;
end
$money$;

update public.orders o
   set invoice_state = 'void',
       voided_at     = now()
  from _void_backfill b
 where b.order_id = o.order_id;

-- D1. Data postcondition, before the trigger DDL. Every canceled invoice in that state
--     with no money on it is now void. Raises if the UPDATE above is removed and any row
--     qualified. On prod none did, so on prod this guards only later databases; on staging
--     it can fail.
do $verify_data$
declare
  v_n int;
begin
  select count(*) into v_n
    from public.orders o
   where o.order_status = 'Canceled'
     and o.invoice_number is not null
     and coalesce(o.posted, false)
     and o.invoice_state in ('open', 'overdue')
     and o.voided_at is null and o.written_off_at is null
     and not coalesce(o.is_legacy_import, false)
     and not coalesce(o.is_opening_balance, false)
     and not exists (select 1 from public.invoice_payment_allocations a
                       join public.invoice_payments p on p.payment_id = a.payment_id
                      where a.order_id = o.order_id and p.voided_at is null)
     and not exists (select 1 from public.credit_memos m
                      where m.applied_to_order_id = o.order_id and m.voided_at is null)
     and not exists (select 1 from public.order_gateway_money_cents(array[o.order_id]) g where g.cents > 0);
  if v_n <> 0 then
    raise exception 'D1: % canceled orders still carry an open invoice with nothing paid on it', v_n;
  end if;
end
$verify_data$;

-- The trigger. It sorts after zy_stamp_document_closed, every zzz_guard_* and both
-- zzz_z_due_on_* triggers (collate "C"). The guards check what the caller wrote; this
-- writes what the cancel means.
create trigger zzz_z_void_on_cancel
  before update of order_status on public.orders
  for each row
  when (new.order_status = 'Canceled'
        and old.order_status is distinct from 'Canceled'
        and new.invoice_number is not null
        and new.invoice_state in ('open', 'overdue'))
  execute function public.void_on_cancel();

-- D2-D3. Catalog postconditions.
do $verify_catalog$
declare
  v_def boolean;
  v_cfg text[];
begin
  -- D2. BEFORE UPDATE OF order_status, row-level, enabled, on the right function, with a
  --     WHEN that names Canceled, and sorted after every guard and the closure stamp.
  --     Raises if it is renamed to sort before zy_stamp_document_closed (the stamp would
  --     then be cleared), or if the column list is dropped.
  if not exists (
    select 1 from pg_trigger t
     where t.tgrelid = 'public.orders'::regclass
       and t.tgname = 'zzz_z_void_on_cancel'
       and t.tgenabled = 'O'
       and (t.tgtype & 1) = 1
       and (t.tgtype & 2) = 2
       and (t.tgtype & 16) = 16
       and (t.tgtype & 4) = 0
       and t.tgfoid = 'public.void_on_cancel()'::regprocedure
       and array(select unnest(t.tgattr::int2[])) = array[(select a.attnum from pg_attribute a
                                       where a.attrelid = 'public.orders'::regclass
                                         and a.attname = 'order_status')]::int2[]
       and position('WHEN (((new.order_status = ''Canceled''::text) AND (old.order_status IS DISTINCT FROM ''Canceled''::text)'
                    in pg_get_triggerdef(t.oid)) > 0) then
    raise exception 'D2: zzz_z_void_on_cancel is missing, disabled, or not before update of order_status';
  end if;
  if exists (select 1 from pg_trigger g
              where g.tgrelid = 'public.orders'::regclass and not g.tgisinternal
                and (g.tgname like 'zzz_guard%' or g.tgname = 'zy_stamp_document_closed')
                and g.tgname collate "C" > 'zzz_z_void_on_cancel' collate "C") then
    raise exception 'D2: a guard or the closure stamp sorts after zzz_z_void_on_cancel';
  end if;

  -- D3. Definer with a pinned search_path, and no member may call it directly.
  select p.prosecdef, p.proconfig into v_def, v_cfg
    from pg_proc p where p.oid = 'public.void_on_cancel()'::regprocedure;
  if not v_def or v_cfg is null then
    raise exception 'D3: void_on_cancel lost security definer or its search_path';
  end if;
  if has_function_privilege('authenticated', 'public.void_on_cancel()', 'execute')
     or has_function_privilege('anon', 'public.void_on_cancel()', 'execute') then
    raise exception 'D3: void_on_cancel is executable by a member';
  end if;

  -- D4. order_gateway_money_cents nets a refund once and kept its shape: the new term
  --     once, the old comment gone, invoker sql with its search_path, a member may call it
  --     (the bulk cancel pre-check runs as the member; zx_guard_void_needs_refund is a
  --     definer and runs as its owner), and its grants are exactly the ones step 1 recorded
  --     before the replace. It never asks whether anon may call it: this migration grants
  --     nothing on this function, and anon's grants differ between staging and prod, which
  --     is how 20261209000009 rolled back on staging (1ccd504). Raises if step 1 did not
  --     run or a grant changed. The arithmetic is
  --     the 5.2 case (book 100.00, refund 60.00, shrink to 40.00: 4000, not 0).
  select p.prosecdef, p.proconfig into v_def, v_cfg
    from pg_proc p where p.oid = 'public.order_gateway_money_cents(text[])'::regprocedure;
  if (select (length(p.prosrc) - length(replace(p.prosrc, 'sum(greatest(s.gross_amount_cents - p3.amount_cents, 0))', '')))
             / length('sum(greatest(s.gross_amount_cents - p3.amount_cents, 0))')
        from pg_proc p where p.oid = 'public.order_gateway_money_cents(text[])'::regprocedure) <> 1
     or (select position('A PARTIAL refund leaves' in p.prosrc) from pg_proc p
          where p.oid = 'public.order_gateway_money_cents(text[])'::regprocedure) > 0
     or v_def or v_cfg is null
     or not has_function_privilege('authenticated', 'public.order_gateway_money_cents(text[])', 'execute')
     or not has_function_privilege('service_role', 'public.order_gateway_money_cents(text[])', 'execute')
     or (select coalesce(p.proacl::text, 'default') from pg_proc p
          where p.oid = 'public.order_gateway_money_cents(text[])'::regprocedure)
        is distinct from current_setting('strata.m4_money_acl', true) then
    raise exception 'D4: order_gateway_money_cents is not the derived invoker text with its grants';
  end if;
end
$verify_catalog$;

commit;
