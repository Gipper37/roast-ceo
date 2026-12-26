-- a refund smaller than an out-of-stock reduction is recorded on the invoice (cc-33)
--
-- WHAT WAS WRONG
--  When a card refund lands, the app lowers how much of that payment the invoice counts
--  as received (invoice_payment_allocations), then lowers the payment itself.
--  guard_allocation_not_overapplied checks every write to that table against the invoice
--  total, including a write that only LOWERS the amount.
--
--  Marking a line out of stock on a paid invoice drops the total first, so for a moment
--  the invoice holds more than it is worth. If the refund that follows covers all of the
--  drop, the lowered figure fits and is saved. If it covers only part, the lowered figure
--  is still above the new total and the guard refused it. Example: a $100 invoice paid by
--  card, $30 out of stock, the total is now $70, $10 goes back. $90 is still over $70, so
--  the write was refused: the card had its $10, and the invoice went on saying $100 was
--  received. The same happens when the automatic refund does not go through (the charge
--  has not settled yet) and a smaller one is sent by hand afterwards.
--
--  The ceiling is there to stop an invoice being paid too much. Taking money OFF an
--  invoice can never do that, however far over it already is.
--
-- WHAT THIS DOES
--  The invoice-total ceiling is not asked of an update that keeps the same payment, the
--  same invoice and the same company and lowers the amount. One condition goes in front
--  of that one test; nothing is retyped.
--
-- WHAT THIS DOES NOT CHANGE
--  A new allocation, a raise, an unchanged amount, or a move to another invoice or payment
--  meets the ceiling as before. Every other refusal still applies to a lowered amount too:
--  a missing or voided payment, an invoice that is void, written off or a draft, another
--  customer's payment, a company not on STRATA invoices, and more than the payment holds.
--  No existing row is touched. Prod, read-only, 2026-12-25: no refund has ever been
--  recorded (payment_transactions holds only sales) and no invoice holds more than its
--  total, so there is nothing to repair.
--
-- ORDER. Works with the app live today; no app change goes with it.
--
-- HOW IT IS PROVED
--  P1 pins the function by md5(prosrc), read from prod and from staging 2026-12-25, the
--  same on both. No migration waiting to ship before this one rewrites it.
--  V1 raises unless the new condition is there exactly once.
--  V2 raises unless taking it out gives the text P1 found, byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged,
--  and the trigger still runs it before every insert and update.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of this
--  function and of recompute_invoice_ar_state, over stub tables. Before: $100 received
--  lowered to $90 on an invoice now worth $70 was refused. After: it saved, the payment
--  followed, and the invoice recomputed to paid with $20 more on it than its total.
--  Still refused after: the same amount again, a raise, a new allocation, a move to
--  another invoice, and a lowered amount on a voided invoice. A second run stops at P1.
--  Not run on staging: row security and the other triggers are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive the function with the
--  condition taken out.

begin;
set local lock_timeout = '5s';

-- P1. The function is the text this derives from. Records its attributes.
do $pre$
declare
  v_fn  regprocedure := to_regprocedure('public.guard_allocation_not_overapplied()');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: guard_allocation_not_overapplied() is missing';
  end if;
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = v_fn;
  if v_md5 is distinct from '8cc08c77d3189730f9a17a0b34e3fdae' then
    raise exception 'P1: guard_allocation_not_overapplied() is not the text this migration derives from (md5 %)', v_md5;
  end if;
  perform set_config('strata.cc33_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = v_fn),
                     true);
end
$pre$;

-- The ceiling on the invoice is not asked of an amount that only comes down.
do $derive$
declare
  v_mark text := '  IF v_ord_alloc + NEW.amount_cents > v_ord_total_cents THEN';
  v_new  text := $piece$  -- cc-33: not asked of a row that only comes DOWN. A refund after an out-of-stock
  -- line lowers it, and when less goes back than the total fell, the lowered figure
  -- is still above the new total. Refusing it left the invoice counting money the
  -- customer's card already had back.
  IF NOT (TG_OP = 'UPDATE'
          AND NEW.payment_id IS NOT DISTINCT FROM OLD.payment_id
          AND NEW.order_id   IS NOT DISTINCT FROM OLD.order_id
          AND NEW.company_id IS NOT DISTINCT FROM OLD.company_id
          AND COALESCE(NEW.amount_cents < OLD.amount_cents, false))
     AND v_ord_alloc + NEW.amount_cents > v_ord_total_cents THEN$piece$;
  v_def  text := pg_get_functiondef('public.guard_allocation_not_overapplied()'::regprocedure);
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_mark, ''))) / length(v_mark);
  if v_hits <> 1 then
    raise exception 'the invoice ceiling test was found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_mark, v_new);
  -- the verify block takes exactly this text back out
  perform set_config('strata.cc33_mark', v_mark, true);
  perform set_config('strata.cc33_new', v_new, true);
end
$derive$;

-- Verify, against the function as it now stands.
do $verify$
declare
  v_fn     regprocedure := 'public.guard_allocation_not_overapplied()'::regprocedure;
  v_new    text := current_setting('strata.cc33_new', true);
  v_mark   text := current_setting('strata.cc33_mark', true);
  v_before text := current_setting('strata.cc33_attrs', true);
  v_src    text;
  v_after  text;
  v_n      int;
begin
  if coalesce(v_new, '') = '' or coalesce(v_mark, '') = '' or coalesce(v_before, '') = '' then
    raise exception 'V control: what was changed was never recorded, so V1 to V3 prove nothing';
  end if;

  -- V1. The condition is there once.
  select p.prosrc into v_src from pg_proc p where p.oid = v_fn;
  v_n := (length(v_src) - length(replace(v_src, v_new, ''))) / length(v_new);
  if v_n <> 1 then
    raise exception 'V1: the new condition is in the function % times, expected 1', v_n;
  end if;

  -- V2. Nothing else moved.
  if md5(replace(v_src, v_new, v_mark)) is distinct from '8cc08c77d3189730f9a17a0b34e3fdae' then
    raise exception 'V2: more than the one condition changed';
  end if;

  -- V3. Attributes, grants and the trigger.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p where p.oid = v_fn;
  if v_after is distinct from v_before then
    raise exception 'V3: the rewrite changed security, search_path, owner, volatility or grants (was %, now %)', v_before, v_after;
  end if;
  -- tgtype 23 = for each row, before, insert or update
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = 'public.invoice_payment_allocations'::regclass
                    and t.tgfoid = v_fn and t.tgtype = 23 and t.tgenabled = 'O') then
    raise exception 'V3: the guard no longer runs before every insert and update on invoice_payment_allocations';
  end if;

  raise notice 'a refund smaller than an out-of-stock reduction can be recorded on its invoice';
end
$verify$;

commit;
