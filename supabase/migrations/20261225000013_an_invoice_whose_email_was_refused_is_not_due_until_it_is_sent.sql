-- an invoice whose email was refused is not due until it is sent
--
-- WHAT WAS WRONG
--  An order can go out before it has an invoice number. Send invoice then numbers it and
--  emails it. An invoice due on receipt that is numbered while its order is already Shipped or
--  Delivered is dated in that same statement (finalize_invoice and zzz_z_due_on_send,
--  20261213000001): due that day, because the invoice is taken to have reached the customer.
--  When the email provider then refuses the email, nothing has reached them. The order went
--  out before the invoice existed, so no copy went with it either. The invoice was still due
--  that day, and read Overdue the next morning, for a bill the customer never got.
--  The shipped or delivered email does the same when it is the one that numbers the order.
--  Nothing could take the day back: a cleared due date is put back from invoice_received_on,
--  and a member may not write that column.
--  Prod, read-only, 2026-12-25: 0 failed invoice emails so far, so no invoice is in this
--  state and there is no data to repair.
--
-- WHAT THIS DOES
--  1. release_unsent_invoice_day(order): the app calls it when the send that numbered the
--     invoice reached nobody. It clears invoice_received_on, and the due date where the
--     numbering is what set it. It answers true when it did, and false, changing nothing,
--     unless all of these hold:
--      - the invoice is one STRATA issued, open or overdue, and was never sent;
--      - its order is Shipped or Delivered, and went out BEFORE it was numbered. An order
--        that went out with a number carried its invoice, and keeps its day;
--      - no invoice or receipt email about it is on record as anything but failed.
--     A due date somebody typed, net terms and COD keep their date: only a date the numbering
--     itself wrote as the received day is cleared. A member needs invoice.send, the key the
--     send asked for. The server's own connection (the shipped email) is trusted.
--  2. zzz_guard_invoice_received_on lets that one function clear the column, for that one
--     order, in that one transaction, by a setting the function sets and clears itself: the
--     shape resolve_stuck_checkout_charge uses.
--  3. due_on_send: going out dates an invoice only in the statement that takes the order out,
--     or that numbers an order already out. Before, any later statement on an undated
--     invoice whose order was out counted it as well, so the first good send would have dated
--     a released invoice back to the day it was numbered. Now that send dates it, on the day
--     the email itself prints. Moving a released order from Shipped to Delivered does not date
--     it (it was already out); taking it back to Open and out again does, since it now has an
--     invoice to go with it.
--  4. receipt_due_on answers the same: the stored day, else the first send.
--  Nothing else moves. An invoice numbered on an order already out is still due that day when
--  its email is accepted, when it is printed, and when the provider did not answer (it may
--  have gone, so the app does not call this).
--
--  ONE CORNER of 3: an invoice written off, then delivered, then restored without ever being
--  sent used to take its delivery day on the next terms change. It now waits for its first
--  send, or a typed date. Prod, read-only, 2026-12-25: 0 issued invoices are out with no
--  received day.
--
-- HOW IT IS PROVED
--  P1 pins the three functions this derives from by md5, read on prod and on staging on
--  2026-12-25, equal. Each is derived by exact-once replacements, never retyped. V1-V4 raise
--  if a change is not in place or moved an attribute or a grant.
--  Behaviour, 2026-12-25, on a throwaway local PostgreSQL 17 holding a stub of orders, prod's
--  exact texts of finalize_invoice and the due-date, guard and Activity functions, and their
--  triggers as prod defines them. Permissions, companies and tax were stubs. This file applied
--  with exit 0, then as a member:
--   delivered, numbered, refused: no due date, not received; a terms change there and back and
--     a move between Delivered and Shipped leave it so; a good send three days later: due that
--     day;
--   the same back to Open and out again: due the day it goes out again;
--   net 30, COD, and a date typed before the number: the due date stays;
--   numbered and then delivered, or a copy on record as sent: false, nothing changed;
--   another company's order: false; no invoice.send: refused; a member clearing
--     invoice_received_on directly: refused, as before.
--  Applied a second time it raises P1. Not rehearsed on staging yet.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the three functions with
--  the replacements swapped, asserting each new text is found exactly once, and drop function
--  public.release_unsent_invoice_day(text) once the app no longer calls it. Released invoices
--  stay undated until they are sent.

begin;
set local lock_timeout = '3s';

-- P1. Preconditions: the texts this derives from are the texts that are live.
do $pre$
declare
  v_fn  text;
  v_md5 text;
begin
  if to_regprocedure('public.release_unsent_invoice_day(text)') is not null then
    raise exception 'P1: public.release_unsent_invoice_day(text) already exists';
  end if;
  for v_fn, v_md5 in
    select * from (values
      ('public.due_on_send()',               'fe76668b25c8ce03522e2c69968c73f9'),
      ('public.receipt_due_on(text)',        '78973e7df9ec7aacda55cbea93963aed'),
      ('public.guard_invoice_received_on()', '9536414068652a02342f10d41ad4aede')) as t(fn, m)
  loop
    if to_regprocedure(v_fn) is null then
      raise exception 'P1: % is missing', v_fn;
    end if;
    if (select md5(p.prosrc) from pg_proc p where p.oid = to_regprocedure(v_fn)) is distinct from v_md5 then
      raise exception 'P1: % is not the text this migration derives from', v_fn;
    end if;
    perform set_config('strata.s42_attrs_' || md5(v_fn),
                       (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                         p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                          from pg_proc p where p.oid = to_regprocedure(v_fn)), true);
  end loop;
  if to_regprocedure('public.receipt_due_day(text, text, timestamptz, timestamptz, date, timestamptz)') is null
     or to_regprocedure('public.terms_due_on_send(text)') is null
     or to_regprocedure('public.auth_has_permission(text, text)') is null
     or to_regprocedure('public.auth_company_ids()') is null then
    raise exception 'P1: a function this calls is missing';
  end if;
end
$pre$;

-- 1. The three derived texts.
do $derive$
declare
  v_fns   text[] := array['public.due_on_send()', 'public.receipt_due_on(text)', 'public.guard_invoice_received_on()'];
  v_old   text[] := array[
    -- due_on_send
    '      -- The move''s own instant is now() in the statement that moves it or numbers an order' || chr(10)
    || '      -- already out (trg_order_status_changed_at has just set status_changed_at to it). Any' || chr(10)
    || '      -- other statement reads status_changed_at, which an app writer can restamp with no' || chr(10)
    || '      -- move; once the backfill (20261214000002) has stored a day on the invoices issued' || chr(10)
    || '      -- before this, only a row that skipped its move (void, written off, unposted) and came' || chr(10)
    || '      -- back reaches that with no day stored.' || chr(10)
    || '      v_out_at := case when v_move or v_numbering then now() else coalesce(new.status_changed_at, now()) end;',
    -- receipt_due_on
    '                                         case when o.order_status in (''Delivered'', ''Shipped'')' || chr(10)
    || '                                               and not coalesce(o.is_opening_balance, false)' || chr(10)
    || '                                              then coalesce(o.status_changed_at, now()) end,' || chr(10),
    -- guard_invoice_received_on
    '  if (tg_op = ''INSERT'' and new.invoice_received_on is not null)' || chr(10)];
  v_new   text[] := array[
    '      -- Going out counts in the statement that takes the order out, or that numbers one already' || chr(10)
    || '      -- out, and its instant is now() there. In any other statement an order that is out with' || chr(10)
    || '      -- no day stored is one whose invoice email was refused (release_unsent_invoice_day), or' || chr(10)
    || '      -- one that skipped its move (written off) and came back: it did not go out with this' || chr(10)
    || '      -- invoice as far as anyone recorded, so its first send dates it and going out does not.' || chr(10)
    || '      v_out_at := case when v_numbering or (v_move and not coalesce(old.order_status = any(v_out), false)) then now() end;',
    '                                         -- No day stored on an order that is out: its send was refused' || chr(10)
    || '                                         -- (release_unsent_invoice_day). Only a send dates it.' || chr(10)
    || '                                         null::timestamptz,' || chr(10),
    '  -- The one way past it: release_unsent_invoice_day, having passed every check of its own,' || chr(10)
    || '  -- for this order, in this transaction, and only to clear the day.' || chr(10)
    || '  if tg_op = ''UPDATE'' and new.invoice_received_on is null' || chr(10)
    || '     and coalesce(current_setting(''app.release_unsent_invoice_day'', true), '''') = new.order_id then' || chr(10)
    || '    return new;' || chr(10)
    || '  end if;' || chr(10)
    || '  if (tg_op = ''INSERT'' and new.invoice_received_on is not null)' || chr(10)];
  v_def   text;
  v_hits  int;
begin
  for i in 1 .. array_length(v_fns, 1) loop
    v_def := pg_get_functiondef(to_regprocedure(v_fns[i]));
    v_hits := (length(v_def) - length(replace(v_def, v_old[i], ''))) / length(v_old[i]);
    if v_hits <> 1 then
      raise exception '%: anchor found % times, expected exactly 1', v_fns[i], v_hits;
    end if;
    execute replace(v_def, v_old[i], v_new[i]);
  end loop;
end
$derive$;

-- 2. The release.
create function public.release_unsent_invoice_day(p_order_id text)
returns boolean
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_o           record;
  v_numbered_at timestamptz;
  v_clear_due   boolean;
begin
  -- Reads: orders; the Activity log and email_log of the order's own company; the terms' kind;
  --   auth.uid(), the caller's companies and invoice.send.
  -- Writes: orders.invoice_received_on and orders.due_date, only to NULL.
  -- The company filter comes first, so another company's order reads as one that is not there.
  -- A definer function runs past row level security.
  select o.order_id, o.company_id, o.invoice_number, o.posted, o.invoice_state, o.is_legacy_import,
         o.is_opening_balance, o.qb_txn_id, o.invoice_sent_at, o.order_status,
         o.invoice_received_on, o.due_date, o.payment_terms, o.invoice_terms_snapshot
    into v_o
    from public.orders o
   where o.order_id = p_order_id
     and (auth.uid() is null or o.company_id in (select public.auth_company_ids()))
     for update;
  if not found then
    return false;
  end if;
  if auth.uid() is not null and not public.auth_has_permission('invoice.send', v_o.company_id) then
    raise exception 'You may not send an invoice.' using errcode = 'insufficient_privilege';
  end if;

  if v_o.invoice_number is null
     or not coalesce(v_o.posted, false)
     or coalesce(v_o.invoice_state, '') not in ('open', 'overdue')
     or coalesce(v_o.is_legacy_import, false)
     or coalesce(v_o.is_opening_balance, false)
     or v_o.qb_txn_id is not null
     or v_o.invoice_sent_at is not null
     or v_o.invoice_received_on is null
     or coalesce(v_o.order_status, '') not in ('Delivered', 'Shipped') then
    return false;
  end if;

  -- When it was numbered, as receipt_due_day reads it. With no such row it cannot be shown
  -- that the order went out first, so the day stands.
  select min(a.happened_at) into v_numbered_at
    from public.order_activity a
   where a.order_id = v_o.order_id
     and a.company_id = v_o.company_id
     and a.event = 'invoice_state_changed'
     and a.detail -> 'from' = 'null'::jsonb;
  if v_numbered_at is null then
    return false;
  end if;

  -- It went out after it was numbered: its invoice went with it.
  if exists (select 1 from public.order_activity a
              where a.order_id = v_o.order_id
                and a.company_id = v_o.company_id
                and a.event = 'status_changed'
                and a.detail ->> 'to' in ('Delivered', 'Shipped')
                and coalesce(a.detail ->> 'from', '') not in ('Delivered', 'Shipped')
                and a.happened_at >= v_numbered_at) then
    return false;
  end if;

  -- An address on the customer got it, even if the first one did not.
  if exists (select 1 from public.email_log e
              where e.company_id = v_o.company_id
                and e.metadata ->> 'order_id' = v_o.order_id
                and e.event_type in ('invoice', 'receipt')
                and e.status is distinct from 'failed') then
    return false;
  end if;

  -- The due date goes only where the numbering wrote it: terms due on receipt, dated the
  -- received day, from no date. One typed before the number was minted has no such row.
  v_clear_due := v_o.due_date is not distinct from v_o.invoice_received_on
    and coalesce(public.terms_due_on_send(coalesce(v_o.payment_terms, v_o.invoice_terms_snapshot, 'receipt')), false)
    and exists (select 1 from public.order_activity a
                 where a.order_id = v_o.order_id
                   and a.company_id = v_o.company_id
                   and a.event = 'due_date_set'
                   and a.happened_at >= v_numbered_at
                   and a.detail -> 'from' = 'null'::jsonb
                   and a.detail ->> 'to' = v_o.invoice_received_on::text);

  perform set_config('app.release_unsent_invoice_day', v_o.order_id, true);
  update public.orders o
     set invoice_received_on = null,
         due_date = case when v_clear_due then null else o.due_date end
   where o.order_id = v_o.order_id;
  perform set_config('app.release_unsent_invoice_day', '', true);
  return true;
end
$$;
revoke all on function public.release_unsent_invoice_day(text) from public;
revoke all on function public.release_unsent_invoice_day(text) from anon;
grant execute on function public.release_unsent_invoice_day(text) to authenticated, service_role;
comment on function public.release_unsent_invoice_day(text) is
  'Takes back the received day, and the due date the numbering made of it, from an invoice numbered on an order already out whose email then reached nobody. The app calls it after the refusal. True when it did; false, changing nothing, where the invoice was sent, went out with its order, or was not dated by its numbering. Its first good send dates it.';

comment on column public.orders.invoice_received_on is
  'The day the customer had this invoice, on the company calendar: the earlier of its first send and the day its order went out (Shipped or Delivered) while it had a number, as both stood when the first of them was recorded; an order already out when it is numbered had it that day, unless the email that numbered it was refused (release_unsent_invoice_day clears it, and the first good send sets it). Written by the database alone (zzz_z_due_on_send, and for invoices issued before it the backfill 20261214000002), and never moved otherwise. A receipt-kind invoice falls due this day. NULL: not yet received. Not a payment date.';

-- Verify, against the catalog as it now stands.
do $verify$
declare
  v_fn  text;
  v_src text;
begin
  -- V1. The derived functions kept every attribute and grant.
  foreach v_fn in array array['public.due_on_send()', 'public.receipt_due_on(text)', 'public.guard_invoice_received_on()'] loop
    if (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                         p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
          from pg_proc p where p.oid = to_regprocedure(v_fn))
       is distinct from current_setting('strata.s42_attrs_' || md5(v_fn), true) then
      raise exception 'V1: % changed its security, owner, search_path or grants', v_fn;
    end if;
  end loop;

  -- V2. Going out counts only in the statement that takes the order out or numbers it, and
  --     no reader falls back on status_changed_at for it.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.due_on_send()'::regprocedure;
  if position('v_out_at := case when v_numbering or (v_move and not coalesce(old.order_status = any(v_out), false)) then now() end;' in v_src) = 0
     or position('coalesce(new.status_changed_at, now())' in v_src) > 0 then
    raise exception 'V2: due_on_send still dates an invoice by an order that was already out';
  end if;
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.receipt_due_on(text)'::regprocedure;
  if position('status_changed_at' in v_src) > 0
     or position('coalesce(o.invoice_received_on,' in v_src) = 0 then
    raise exception 'V2: receipt_due_on does not answer the stored day, else the first send';
  end if;

  -- V3. The guard still refuses a member, and its one exception is this order, clearing only.
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.guard_invoice_received_on()'::regprocedure;
  if position('invoice_received_on is set by the database when the invoice reaches the customer' in v_src) = 0
     or position('new.invoice_received_on is null' || chr(10)
                 || '     and coalesce(current_setting(''app.release_unsent_invoice_day'', true), '''') = new.order_id' in v_src) = 0 then
    raise exception 'V3: guard_invoice_received_on is not the guard with the one exception';
  end if;

  -- V4. The release is definer with a pinned search_path, closed to anon, open to a member and
  --     the server, and scoped to the caller's company with the send key.
  if not exists (select 1 from pg_proc p
                  where p.oid = 'public.release_unsent_invoice_day(text)'::regprocedure
                    and p.prosecdef
                    and p.proconfig = array['search_path=public, pg_temp'])
     or has_function_privilege('anon', 'public.release_unsent_invoice_day(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.release_unsent_invoice_day(text)', 'execute')
     or not has_function_privilege('service_role', 'public.release_unsent_invoice_day(text)', 'execute') then
    raise exception 'V4: release_unsent_invoice_day has the wrong security or grants';
  end if;
  select p.prosrc into v_src from pg_proc p where p.oid = 'public.release_unsent_invoice_day(text)'::regprocedure;
  if position('o.company_id in (select public.auth_company_ids())' in v_src) = 0
     or position('auth_has_permission(''invoice.send'', v_o.company_id)' in v_src) = 0 then
    raise exception 'V4: release_unsent_invoice_day is not scoped to the caller''s company and the send key';
  end if;

  raise notice 'an invoice whose email was refused waits for the email that reaches the customer';
end
$verify$;

notify pgrst, 'reload schema';

commit;
