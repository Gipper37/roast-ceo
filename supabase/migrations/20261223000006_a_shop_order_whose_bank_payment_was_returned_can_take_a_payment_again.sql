-- a shop order whose bank payment was returned can take a payment again
--
-- WHAT WAS WRONG
--  public.reserve_order_charge refuses a card on an order a checkout already took money on:
--
--      if v_o.payment_status is not null
--         and v_o.payment_status not in ('failed', 'voided') then
--        raise exception 'This order has a card payment from checkout on it, ...';
--
--  The ActivityPay webhook writes 'returned' to orders.payment_status when the bank takes a
--  bank-account payment back (onReturned, 20261003000011), days or weeks after the sale, and
--  voids the ledger payment so the invoice owes again. But 'returned' is not in that list, so
--  a card on such an order is refused with "a card payment from checkout on it" although its
--  checkout money is gone. The app asks the same question (lib/shop/checkoutPayment.ts
--  cardMoneyAtCheckout), so it does not even offer Send invoice, Record payment or Charge a
--  card on an unnumbered returned order; that half is the app commit beside this one.
--
-- WHAT THIS DOES
--  'returned' joins 'failed' and 'voided' as a status with no checkout money on the order.
--  One exact-once replacement on the live text, never retyped. 'refunded' and
--  'partially_refunded' stay refused: a refund is money the roaster chose to give back, not
--  money owed again. Billing twice is not a risk here: a returned payment's money has left
--  the roaster's account, and the webhook has already voided its ledger payment.
--
-- ORDER. This goes out BEFORE the app commit that admits 'returned'. Alone it changes
--  nothing a person can reach: the app still refuses a returned order before it calls this.
--  The app alone would offer Charge a card and then fail here.
--
-- HOW IT IS PROVED
--  P1 pins the live text by md5 and records the attributes. The md5 pin was checked against
--  prod on 2026-12-23 and matches. V1 raises unless the guard reads exactly ('failed',
--  'voided', 'returned') once and the rest of the body is byte-identical; V2 unless
--  security, search_path, owner, volatility and grants are unchanged and there is still one
--  overload. V1 raised against the unchanged function (control).
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP. Then, in a
--  transaction that rolled back, as the demo company's company_admin on an unnumbered order:
--   payment_status 'returned': reserved (the old text: refused, "a card payment from
--     checkout on it");
--   'captured', 'pending', 'refunded', 'partially_refunded': still refused;
--   'failed' and no status: still reserved.
--
-- ROLLBACK (no down file; never edit this once applied): re-derive with the replacement
--  swapped, asserting the new text is found exactly once. Only with the app commit rolled
--  back first, or the app offers Charge a card that this refuses.

begin;
set local lock_timeout = '5s';

-- P1. Preconditions: the function is the text this derives from.
do $pre$
begin
  if to_regprocedure('public.reserve_order_charge(text,bigint,text,text,bigint,bigint)') is null then
    raise exception 'P1: public.reserve_order_charge(text,bigint,text,text,bigint,bigint) is missing';
  end if;
  -- 20261209000007's text, as on staging 2026-12-23.
  if (select md5(p.prosrc) from pg_proc p
       where p.oid = 'public.reserve_order_charge(text,bigint,text,text,bigint,bigint)'::regprocedure)
     is distinct from 'b08c913d53c939d315cead74094dcce2' then
    raise exception 'P1: reserve_order_charge is not the text this migration derives from';
  end if;
  perform set_config('strata.cc56_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'),
                                       length(p.prosrc))
                        from pg_proc p
                       where p.oid = 'public.reserve_order_charge(text,bigint,text,text,bigint,bigint)'::regprocedure),
                     true);
end
$pre$;

-- 1. A returned payment is no checkout money.
do $derive$
declare
  v_def  text := pg_get_functiondef('public.reserve_order_charge(text,bigint,text,text,bigint,bigint)'::regprocedure);
  v_old  text := 'and v_o.payment_status not in (''failed'', ''voided'') then';
  v_new  text := 'and v_o.payment_status not in (''failed'', ''voided'', ''returned'') then';
  v_hits int;
begin
  v_hits := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_hits <> 1 then
    raise exception 'reserve_order_charge: the checkout guard was found % times, expected exactly 1', v_hits;
  end if;
  execute replace(v_def, v_old, v_new);
end
$derive$;

-- Verify, against the function as it now stands.
do $verify$
declare
  v_src    text;
  v_before text := current_setting('strata.cc56_attrs', true);
  v_after  text;
  v_n      int;
begin
  select p.prosrc into v_src from pg_proc p
   where p.oid = 'public.reserve_order_charge(text,bigint,text,text,bigint,bigint)'::regprocedure;
  if v_src is null then
    raise exception 'V0: reserve_order_charge is gone after the rewrite';
  end if;

  -- V1. The guard admits a returned payment, once, and nothing else moved. Raises on the old
  --     text, whose list was ('failed', 'voided').
  select count(*) into v_n from regexp_matches(v_src, 'v_o\.payment_status not in \(''failed'', ''voided'', ''returned''\) then', 'g');
  if v_n <> 1 then
    raise exception 'V1: expected the checkout guard to read (failed, voided, returned) once, found %', v_n;
  end if;
  if position('not in (''failed'', ''voided'') then' in v_src) <> 0 then
    raise exception 'V1: the old (failed, voided) guard is still in reserve_order_charge';
  end if;
  if coalesce(v_before, '') = '' then
    raise exception 'V2 control: the attributes were never recorded, so V1 and V2 prove nothing';
  end if;
  if length(v_src) - split_part(v_before, '|', 6)::int <> length(', ''returned''') then
    raise exception 'V1: the body changed by % characters, expected %',
      length(v_src) - split_part(v_before, '|', 6)::int, length(', ''returned''');
  end if;
  if position('for update' in v_src) = 0
     or position('This order already has an invoice' in v_src) = 0
     or position('This order has a card payment from checkout on it' in v_src) = 0 then
    raise exception 'V1: the rewritten reserve_order_charge is missing body that was there before';
  end if;

  -- V2. Attributes and grants unchanged, one overload.
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p
   where p.oid = 'public.reserve_order_charge(text,bigint,text,text,bigint,bigint)'::regprocedure;
  if v_after is distinct from regexp_replace(v_before, '\|[0-9]+$', '') then
    raise exception 'V2: the rewrite changed reserve_order_charge''s security, search_path, owner, volatility or grants (was %, now %)',
      v_before, v_after;
  end if;
  select count(*) into v_n from pg_proc p
   where p.pronamespace = 'public'::regnamespace and p.proname = 'reserve_order_charge';
  if v_n <> 1 then
    raise exception 'V2: there are % reserve_order_charge overloads; the app would still reach the old one', v_n;
  end if;

  raise notice 'reserve_order_charge: a returned payment is no checkout money, so the order can take a payment again';
end
$verify$;

notify pgrst, 'reload schema';

commit;
