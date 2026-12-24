-- a late fee needs an invoice that was emailed over a week ago
--
-- WHAT WAS WRONG
--  The screen offers a late fee only on an invoice that is due a reminder: posted, past
--  due, still owing, and last emailed to the customer more than seven days ago. Never one
--  nobody was sent, however overdue (lib/ar/sendList.ts reminderDue, REMINDER_GAP_DAYS = 7;
--  lib/ar/lateFeeEligible.ts dueAReminder). bulkSendInvoices reads the list again before it
--  charges, so a stale tab cannot get round it either.
--  public.apply_late_fee asks for none of that. It checks posted, an open, partial or
--  overdue state, a due date in the past, a rate, the once-per-terms-period cadence, not an
--  opening balance and not card-paid at checkout, and it never reads invoice_sent_at. It is
--  SECURITY INVOKER with EXECUTE granted to authenticated, so a direct call to
--  /rest/v1/rpc/apply_late_fee by anyone holding ar.late_fee_apply could put a fee on an
--  invoice the customer had never been emailed, or had been emailed yesterday.
--  Read-only, 2026-12-23: the live text does not contain invoice_sent_at on prod or on
--  staging. Prod has no late-fee lines at all yet, so nothing already charged is affected.
--
-- WHAT THIS DOES
--  apply_late_fee reads o.invoice_sent_at with the rest of the order and, right after the
--  past-due check, refuses unless the invoice was last emailed more than seven days ago:
--    "a late fee needs an invoice last emailed to the customer over a week ago, and this one
--     was never emailed" (or "... was emailed in the last week").
--  Seven days is written as 168 hours, the screen's REMINDER_GAP_DAYS in milliseconds,
--  whatever the session's time zone. The words reach a person: bulkSendInvoices shows any
--  refusal but the cadence one as the row's reason. They do not contain "terms period",
--  which bulkSendInvoices reads as the cadence working and sends the row anyway.
--  The app's own call still passes: it charges the fee BEFORE it emails, so at this point
--  invoice_sent_at still holds the previous send, which reminder_due already required to be
--  over a week old, and the database's now() is a moment later than the app's, so its line
--  is never stricter than the screen's. Nothing else changes: the body is derived from its
--  live text by two exact-once replacements, never retyped, and keeps SECURITY INVOKER, no
--  search_path, its owner, volatility and grants. This only refuses more; it never charges
--  more.
--  One DO block, so it is all or nothing under any runner; no BEGIN/COMMIT lines, as
--  20261210000002.
--
-- ORDER. No app change. The app already refuses every case this refuses, so it can go out
--  on its own, before or after any app release.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 and records its attributes. The pin is the text of
--  20261213000001 step 3b; read 2026-12-23, it matches on prod and on staging. V1 raises
--  unless the select reads invoice_sent_at and the body carries exactly one email guard,
--  after the past-due check and before the fee line is written; the old text has neither,
--  so V1 raises against it. V2 raises unless every earlier refusal is still there and the
--  body grew by exactly the two replacements. V3 raises unless security, search_path,
--  owner, volatility and grants are unchanged and there is still one apply_late_fee.
--  On a scratch Postgres holding prod's exact text (md5 matched): applied cleanly, the diff
--  against the old text is the select column and the guard only, a second run stops at P1,
--  and V1 raised against the unchanged function (control).
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP, as the demo
--  company's company_admin, with a 1.5% late fee rate set inside the same transaction:
--   before (old text): a never-emailed overdue invoice took a fee of 44.40, and one
--     emailed 3 days ago took 2.16;
--   after: the never-emailed one is refused "... and this one was never emailed", the
--     3-day one "... and this one was emailed in the last week", one last emailed
--     2026-11-07 takes its fee (0.31), and a second fee on it is still refused with the
--     "terms period" cadence message the app reads.
--  (Staging has no overdue demo invoice that was never emailed, and the sent stamp cannot
--  be cleared, so those two stamps were set with triggers off, inside the rolled-back
--  transaction.)
--
-- ROLLBACK (no down file; never edit this once applied): re-derive with the guard removed
--  and ", o.invoice_sent_at" taken out of the select, asserting each is found exactly once.

do $s41$
declare
  c_fn     constant text := 'public.apply_late_fee(text)';
  -- 20261213000001 step 3b's text, as on prod and staging 2026-12-23.
  c_md5    constant text := '7ecfa78f47d5192ca4459d52f0deefd6';
  v_old1   text := 'o.due_date, o.order_date, o.is_opening_balance, o.payment_status,';
  v_new1   text := 'o.due_date, o.order_date, o.is_opening_balance, o.payment_status, o.invoice_sent_at,';
  v_anchor text := '    raise exception ''invoice % is not past due'', p_order_id;' || chr(10)
                || '  end if;' || chr(10);
  v_guard  text :=
       chr(10)
    || '  -- AND ONLY ON AN INVOICE THE CUSTOMER WAS EMAILED OVER A WEEK AGO (20261223 s41).' || chr(10)
    || '  -- The screen offers a fee only on an invoice due a reminder: last emailed more' || chr(10)
    || '  -- than seven days ago, and never one nobody was sent (lib/ar/sendList.ts' || chr(10)
    || '  -- reminderDue; bulkSendInvoices reads the list again before it calls this). A' || chr(10)
    || '  -- direct call skipped that and could fee an invoice the customer had never seen.' || chr(10)
    || '  -- invoice_sent_at holds the LAST email, as on the screen. The app charges before' || chr(10)
    || '  -- it emails, so its own call still reads the previous send here. 168 hours is the' || chr(10)
    || '  -- screen''s REMINDER_GAP_DAYS in milliseconds, whatever the session''s time zone.' || chr(10)
    || '  if v_order.invoice_sent_at is null' || chr(10)
    || '     or v_order.invoice_sent_at >= now() - interval ''168 hours'' then' || chr(10)
    || '    raise exception ''a late fee needs an invoice last emailed to the customer over a week ago, and this one %'',' || chr(10)
    || '      case when v_order.invoice_sent_at is null then ''was never emailed'' else ''was emailed in the last week'' end;' || chr(10)
    || '  end if;' || chr(10);
  v_oid    oid;
  v_md5    text;
  v_before text;
  v_after  text;
  v_len0   int;
  v_def    text;
  v_src    text;
  v_hits   int;
  v_n      int;
  v_msg    text;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. Preconditions: the function is the text this derives from. Records the attributes.
  v_oid := to_regprocedure(c_fn);
  if v_oid is null then
    raise exception 'P1: % is missing', c_fn;
  end if;
  select md5(p.prosrc),
         concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                   p.provolatile, coalesce(p.proacl::text, 'default')),
         length(p.prosrc)
    into v_md5, v_before, v_len0
    from pg_proc p where p.oid = v_oid;
  if v_md5 is distinct from c_md5 then
    raise exception 'P1: apply_late_fee is not the text this migration derives from (md5 %)', v_md5;
  end if;

  -- 1. Read invoice_sent_at, and refuse a fee on an invoice not emailed over a week ago.
  v_def := pg_get_functiondef(v_oid);
  if position('invoice_sent_at' in v_def) <> 0 then
    raise exception 'P1: apply_late_fee already reads invoice_sent_at';
  end if;
  v_hits := (length(v_def) - length(replace(v_def, v_old1, ''))) / length(v_old1);
  if v_hits <> 1 then
    raise exception 'apply_late_fee: the order select was found % times, expected exactly 1', v_hits;
  end if;
  v_hits := (length(v_def) - length(replace(v_def, v_anchor, ''))) / length(v_anchor);
  if v_hits <> 1 then
    raise exception 'apply_late_fee: the past-due refusal was found % times, expected exactly 1', v_hits;
  end if;
  v_def := replace(v_def, v_old1, v_new1);
  v_def := replace(v_def, v_anchor, v_anchor || v_guard);
  execute v_def;

  -- Verify, against the function as it now stands.
  select p.prosrc into v_src from pg_proc p where p.oid = to_regprocedure(c_fn);
  if v_src is null then
    raise exception 'V0: apply_late_fee is gone after the rewrite';
  end if;

  -- V1. The select reads invoice_sent_at, and there is one email guard, after the past-due
  --     check and before anything is written. The old text has neither.
  if position('o.payment_status, o.invoice_sent_at,' in v_src) = 0 then
    raise exception 'V1: apply_late_fee does not read invoice_sent_at with the order';
  end if;
  select count(*) into v_n
    from regexp_matches(v_src, 'a late fee needs an invoice last emailed to the customer over a week ago', 'g');
  if v_n <> 1 then
    raise exception 'V1: apply_late_fee carries % email guards, expected 1', v_n;
  end if;
  if position(('if v_order.invoice_sent_at is null' || chr(10)
               || '     or v_order.invoice_sent_at >= now() - interval ''168 hours'' then') in v_src) = 0 then
    raise exception 'V1: the email guard does not refuse a null or a last-week invoice_sent_at';
  end if;
  if position('a late fee needs an invoice last emailed' in v_src) < position('is not past due' in v_src)
     or position('a late fee needs an invoice last emailed' in v_src) > position('app.late_fee_append' in v_src)
     or position('a late fee needs an invoice last emailed' in v_src) > position('insert into public.order_details' in v_src)
     or position('a late fee needs an invoice last emailed' in v_src) > position('insert into public.product_groups' in v_src) then
    raise exception 'V1: the email guard is not between the past-due check and the first write';
  end if;
  -- bulkSendInvoices reads "terms period" as the cadence working and emails the row anyway.
  if position('terms period' in v_guard) <> 0 then
    raise exception 'V1: the new refusal would read as the cadence one in bulkSendInvoices';
  end if;

  -- V2. Every earlier refusal is still there, and only the two replacements were made.
  foreach v_msg in array array[
    'late fees cannot be applied to an opening balance',
    'late fees do not apply to an order paid by card at checkout',
    'your role cannot apply late fees',
    'late fees apply to open, partial or overdue STRATA invoices only',
    'is not past due',
    'no standard late fee is set',
    'day terms period',
    'nothing outstanding on'
  ] loop
    if position(v_msg in v_src) = 0 then
      raise exception 'V2: apply_late_fee lost the refusal "%"', v_msg;
    end if;
  end loop;
  if length(v_src) - v_len0 <> (length(v_new1) - length(v_old1)) + length(v_guard) then
    raise exception 'V2: apply_late_fee grew by % characters, expected %',
      length(v_src) - v_len0, (length(v_new1) - length(v_old1)) + length(v_guard);
  end if;

  -- V3. Attributes and grants unchanged, one function.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'), p.proowner::regrole,
                   p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p where p.oid = to_regprocedure(c_fn);
  if v_after is distinct from v_before then
    raise exception 'V3: the rewrite changed apply_late_fee''s security, search_path, owner, volatility or grants (was %, now %)',
      v_before, v_after;
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'apply_late_fee';
  if v_n <> 1 then
    raise exception 'V3: there are % apply_late_fee functions; the app would still reach the old one', v_n;
  end if;

  raise notice 'apply_late_fee: a late fee now needs an invoice last emailed to the customer over a week ago';
end
$s41$;

notify pgrst, 'reload schema';
