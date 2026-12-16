-- Accounting can charge a card a customer saved, and save one while charging it.
--
-- A buyer can save a card at checkout and pay an invoice with it later
-- (20260920000005). Nothing on the roaster's side could use that card. The
-- only staff card charges, Take payment under Accounting and Charge a card on
-- an order, took a card typed in that minute and nothing else, so a saved card
-- could be charged by one person, the customer, and accounting chasing an
-- invoice had to ring them and have the number read out again. Owner,
-- 2026-12-15: build "a way for accounting to charge a customer's saved card",
-- and "they also need to be able to save a card they charge too".
--
-- ── A KEY OF ITS OWN for the charge ───────────────────────────────────────
-- Shopify keeps this as a separate staff permission, "pay orders by vaulted
-- card" (it is what orderCreateMandatePayment asks for), apart from taking a
-- card payment. Charging a card nobody is reading out is a different act from
-- keying one in while the cardholder is on the line, so it does not ride on
-- payment.charge_card.
--
-- Granted to the INTERSECTION of the two keys it combines, measured on a copy
-- of prod rather than assumed: payment.charge_card is granted to 6 roles and
-- payment.saved_methods to 4 (accounting_admin, company_admin, facility_admin,
-- manager), all 4 among the 6. A roastmaster takes a card at the terminal
-- while the customer reads it out; charging the one on file is the back
-- office's. The app asks for payment.charge_card as well on every charge, so
-- a role later given this key alone is offered nothing it cannot finish.
--
-- Plan gated to match payment.charge_card, enterprise and enterprise_plus:
-- there is no staff card charge on the other two plans to put a saved card in.
--
-- 🔴 IT IS ALSO THE DEPLOY INTERLOCK. An unknown key is denied silently, so
-- until this file lands currentUserCan('payment.charge_saved_card') is false
-- for everyone and no saved card is ever offered. The app can ship before,
-- with or after this file.
--
-- ── SEEING, SAVING AND REMOVING stay with payment.saved_methods ─────────
-- The key that already governs a customer's saved cards. Its description
-- promised removing one, which nothing did until this release, and said
-- nothing of saving one, which this release adds (while charging, and on its
-- own from the customer page), so it is rewritten to say what it now allows.
-- Shopify keeps managing a card on file apart from charging one, as this does.
-- Same roles, same plans: nothing about who holds it changes.

begin;

insert into public.permissions
  (permission_id, category, label, description, default_deny_message, is_plan_gated, sort_order)
values (
  'payment.charge_saved_card',
  'Payments',
  'Charge saved cards',
  'Charge a card a customer has saved, without them reading the number out again: against their open invoices or an order, and never for more than is owed. Only the brand and last four digits are ever shown. Also needs permission to take card payments.',
  'You do not have permission to charge saved cards.',
  true,
  84
)
on conflict (permission_id) do nothing;

insert into public.role_permissions (role_id, permission_id, granted)
values ('accounting_admin', 'payment.charge_saved_card', true),
       ('company_admin',    'payment.charge_saved_card', true),
       ('facility_admin',   'payment.charge_saved_card', true),
       ('manager',          'payment.charge_saved_card', true)
on conflict (role_id, permission_id) do nothing;

insert into public.plan_permissions (plan_id, permission_id, granted, updated_reason)
values ('enterprise',      'payment.charge_saved_card', true,  'A staff card charge: Enterprise and above, like taking a card by phone'),
       ('enterprise_plus', 'payment.charge_saved_card', true,  'A staff card charge: Enterprise and above, like taking a card by phone'),
       ('pro',             'payment.charge_saved_card', false, 'A staff card charge: Enterprise and above, like taking a card by phone'),
       ('starter',         'payment.charge_saved_card', false, 'A staff card charge: Enterprise and above, like taking a card by phone')
on conflict (plan_id, permission_id) do nothing;

update public.permissions
   set description = 'See the cards a customer has saved, save one for them with their permission (while charging it, or on its own), and remove one or make it their default. Only the brand and last four digits are ever shown: the card itself stays with the payment processor. Charging a saved card is a separate permission.',
       updated_at  = now()
 where permission_id = 'payment.saved_methods';


-- Did it land as written? Equality, not a substring: a test for a word passes
-- on its own negation, and an UPDATE that matched no row leaves the old text.
do $verify$
declare
  v_roles text;
  v_plans text;
begin
  if not exists (
    select 1 from public.permissions
     where permission_id = 'payment.charge_saved_card' and is_plan_gated
  ) then
    raise exception 'payment.charge_saved_card was not created, or is not plan gated';
  end if;

  select string_agg(role_id, ',' order by role_id) into v_roles
    from public.role_permissions
   where permission_id = 'payment.charge_saved_card' and granted;
  if v_roles is distinct from 'accounting_admin,company_admin,facility_admin,manager' then
    raise exception 'payment.charge_saved_card should be granted to accounting_admin, company_admin, facility_admin and manager; found %',
      coalesce(v_roles, 'no role');
  end if;

  select string_agg(plan_id, ',' order by plan_id) into v_plans
    from public.plan_permissions
   where permission_id = 'payment.charge_saved_card' and granted;
  if v_plans is distinct from 'enterprise,enterprise_plus' then
    raise exception 'payment.charge_saved_card should be granted to enterprise and enterprise_plus; found %',
      coalesce(v_plans, 'no plan');
  end if;

  if (select description from public.permissions where permission_id = 'payment.saved_methods')
     is distinct from 'See the cards a customer has saved, save one for them with their permission (while charging it, or on its own), and remove one or make it their default. Only the brand and last four digits are ever shown: the card itself stays with the payment processor. Charging a saved card is a separate permission.'
  then
    raise exception 'payment.saved_methods does not exist, or its description was not rewritten';
  end if;
end
$verify$;

commit;
