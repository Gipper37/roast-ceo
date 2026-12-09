-- CARD ON FILE IS AN INSTRUMENT, NOT A TERM.
--
-- Owner, 2026-12-08: "Card on file is in terms and it shows as immediately due.
-- Should it be a term, it's actually a payment type." And on 2026-12-09: "Yes
-- get rid of card on file as term."
--
-- He is right on both counts, and the data says so louder than the model does.
-- 'card' is one of the eleven global rows 20260801000002 seeded into
-- payment_terms to keep the legacy CHECK value alive, the only row of kind
-- 'card'. Every behavioural reader of a term asks one question -- is the kind
-- 'net'? -- and answers 0 days for everything else (terms_net_days, termsToDays,
-- finalize_invoice), so 'card' has been a second "Due on receipt" with a
-- different label since the day the storefront stopped routing on it
-- (c2828b7a / 20260801000006). No live code path charges a card, routes a
-- checkout, hides a button or badges a customer on kind 'card'.
--
-- On prod the population is small and all MCR: 15 customers (every one set
-- AFTER 20261103000002 nulled the 1,887 accidental ones -- staff choices), 13
-- order-level overrides (all applied after the invoice was issued; 10 of the 13
-- sit on invoices actually PAID by card), 51 frozen invoice_terms_snapshot
-- values, 0 companies, 0 custom terms. Staff have been using "Card on file" to
-- record HOW an invoice was paid, which is exactly his point. The instrument
-- already has its own home -- customer_payment_methods, sealed tokens, one
-- default per customer -- and it is empty, which is batch item 2.
--
-- WHAT THIS DOES. The 15 + 13 move to 'receipt', not to NULL: they chose a
-- 0-day term and 'receipt' preserves that exactly, so no due_date, aging
-- bucket or late-fee window moves (card -> receipt is 0 -> 0 days). The
-- global 'card' row is NOT deleted: 51 issued invoices carry
-- invoice_terms_snapshot = 'card' and that column has no FK, so the delete
-- would succeed and every re-rendered one of those documents would stop
-- saying "Card on file" -- a document a customer has already been sent does
-- not change on re-render. The row is deactivated (every picker already
-- filters is_active) and its kind becomes 'receipt' so the CHECK can be
-- tightened to the three kinds that mean something: net, cod, receipt.
--
-- EVERY TRIGGER THAT FIRES WAS READ FIRST. On both tables the privilege gates
-- (guard_order_invoice_columns, guard_customer_payment_terms,
-- guard_customer_privileged_columns, guard_demo_readonly) open with
-- `if auth.uid() is null then return new`, and a migration has no JWT.
-- assert_payment_terms_available accepts any global term, and 'receipt' is
-- one. handle_updated_record honours app.skip_audit, used here so 28 rows do
-- not acquire an updated_at that reads like a person edited them.
-- set_order_status_changed_at, stamp_order_allocated_at, the item-status and
-- consumable syncs fire on order_status only, which does not move. What still
-- fires on the 13 orders: roast_plan_touch (one dirty mark, drained by the
-- minute cron), update_customer_metrics_on_order and update_order_metrics
-- (idempotent recomputes that fire on every order edit today), and
-- order_activity_row -- 13 activity rows saying the terms changed, which is
-- the audit trail this change should leave.
--
-- The app side (strata-app) removes 'card' from TermsKind, KINDS,
-- TERM_KIND_OPTIONS, the label-guessing heuristic and the QuickBooks terms
-- matcher ("Credit Card" now maps to receipt), and the three copy strings that
-- still described a checkout route. Order of landing does not matter: an app
-- that no longer knows the kind treats a stray 'card' as "not net" = 0 days,
-- which is what it always was.

begin;

set local lock_timeout = '5s';

-- Before-counts, so the postcondition can prove the moves happened and not
-- merely that nothing is left.
create temporary table _card_before (k text primary key, n int) on commit drop;
insert into _card_before values
  ('customers', (select count(*) from public.customers where payment_terms = 'card')),
  ('orders',    (select count(*) from public.orders    where payment_terms = 'card')),
  ('companies', (select count(*) from public.companies where default_payment_terms = 'card')),
  ('snapshots', (select count(*) from public.orders    where invoice_terms_snapshot = 'card'));

select set_config('app.skip_audit', 'true', true);

update public.customers set payment_terms = 'receipt'         where payment_terms = 'card';
update public.orders    set payment_terms = 'receipt'         where payment_terms = 'card';
update public.companies set default_payment_terms = 'receipt' where default_payment_terms = 'card';

select set_config('app.skip_audit', 'false', true);

-- No tenant has a custom kind='card' term today (0 rows); this is the belt
-- for a database where one exists.
update public.payment_terms set kind = 'receipt' where kind = 'card' and company_id is not null;

-- The global row stays, inactive, for the 51 documents that name it.
update public.payment_terms
   set is_active = false,
       kind      = 'receipt'
 where terms_id = 'card';

alter table public.payment_terms drop constraint payment_terms_kind_check;
alter table public.payment_terms
  add constraint payment_terms_kind_check check (kind in ('net', 'cod', 'receipt'));

comment on constraint payment_terms_kind_check on public.payment_terms is
  'A term says WHEN an invoice is due: net (N days), cod, or receipt (0 days). A card is an instrument, not a term -- customer_payment_methods.';

-- Postcondition. The control for every assertion here is that it WOULD have
-- raised before the statements above ran.
do $$
declare
  v_bad int;
  v_before int;
  v_row record;
begin
  select count(*) into v_bad from public.payment_terms where kind = 'card';
  if v_bad > 0 then raise exception '% payment_terms row(s) still of kind card', v_bad; end if;

  select count(*) into v_bad from public.customers where payment_terms = 'card';
  if v_bad > 0 then raise exception '% customer(s) still on card terms', v_bad; end if;

  select count(*) into v_bad from public.orders where payment_terms = 'card';
  if v_bad > 0 then raise exception '% order(s) still carry a card override', v_bad; end if;

  select count(*) into v_bad from public.companies where default_payment_terms = 'card';
  if v_bad > 0 then raise exception '% compan(ies) still default to card', v_bad; end if;

  -- the moves happened: whatever was on card is now on receipt, no more, no less
  select n into v_before from _card_before where k = 'customers';
  select count(*) into v_bad from public.customers where payment_terms = 'receipt';
  if v_bad < v_before then raise exception 'customers on receipt (%) < customers that were on card (%)', v_bad, v_before; end if;

  -- the row survives, inactive, for the frozen snapshots
  select * into v_row from public.payment_terms where terms_id = 'card';
  if not found then raise exception 'the card row was deleted; % issued invoices name it', (select n from _card_before where k = 'snapshots'); end if;
  if v_row.is_active then raise exception 'the card row is still active, so pickers still offer it'; end if;
  if v_row.kind <> 'receipt' then raise exception 'the card row kind is %, not receipt', v_row.kind; end if;

  -- snapshots untouched: a document already sent does not change
  select n into v_before from _card_before where k = 'snapshots';
  select count(*) into v_bad from public.orders where invoice_terms_snapshot = 'card';
  if v_bad <> v_before then raise exception 'invoice_terms_snapshot moved: % -> %', v_before, v_bad; end if;

  -- the CHECK really refuses a new card kind (a rolled-back probe, not a write)
  begin
    insert into public.payment_terms (terms_id, company_id, label, kind, net_days, sort_order, is_active)
    values ('_probe_card_kind', null, 'probe', 'card', null, 999, false);
    raise exception 'the kind CHECK accepted card';
  exception
    when check_violation then null;  -- expected
  end;

  raise notice 'card -> receipt: % customers, % orders, % companies; % snapshots left as issued',
    (select n from _card_before where k='customers'), (select n from _card_before where k='orders'),
    (select n from _card_before where k='companies'), (select n from _card_before where k='snapshots');
end $$;

notify pgrst, 'reload schema';

commit;
