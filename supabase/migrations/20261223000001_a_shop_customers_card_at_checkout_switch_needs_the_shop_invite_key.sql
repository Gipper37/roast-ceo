-- A SHOP CUSTOMER'S CARD AT CHECKOUT SWITCH NEEDS THE SHOP INVITE KEY.
--
-- customers.shop_pay_at_checkout is the per-customer "Card at checkout" /
-- "Bill later" switch on the Shop page. The screen and its action
-- (setCustomerShopPayAtCheckout) require shop.customer_invite. The database
-- only ever asked guard_customer_privileged_columns, which requires
-- customer.edit for ANY column. On prod customer.edit is granted to eight
-- roles and shop.customer_invite to three (company_admin, facility_admin,
-- manager), so accounting_admin, assistant_roaster, roastery_manager,
-- roastmaster and sales_person can flip a customer to Bill later (or back)
-- with one direct PATCH to /rest/v1/customers, past a screen that refuses them.
-- Found by the chain design review (to-do s57); verified against prod's
-- role_permissions on 2026-12-23.
--
-- WHAT THIS DOES. A column guard of the same shape as
-- guard_customer_payment_terms: it fires only when the switch actually moves
-- (or, on INSERT, when it is created anything but its default of true), and
-- then requires shop.customer_invite in that customer's company. Service role,
-- cron and migrations carry no JWT and pass, the same first line as every
-- guard on this table.
--
-- WHO ELSE WRITES THE COLUMN. Read 2026-12-23: no function in public mentions
-- it (prosrc), and the app writes it in exactly one place, the action above,
-- which already requires the same key. Every role holding shop.customer_invite
-- also holds customer.edit, so nobody who can save the switch today loses it.
--
-- The plan half (turning it off is Enterprise+) is not enforced here on
-- purpose: checkout reads the plan itself and ignores the switch below
-- Enterprise+ (lib/shop/billLater.ts), so a stored false on a lower plan
-- changes nothing a buyer sees.

begin;

set local lock_timeout = '5s';

create or replace function public.guard_customer_shop_pay_at_checkout()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then return new; end if;

  if tg_op = 'INSERT' then
    if new.shop_pay_at_checkout is not false then return new; end if;
  elsif new.shop_pay_at_checkout is not distinct from old.shop_pay_at_checkout then
    return new;
  end if;

  if public.auth_has_permission('shop.customer_invite', new.company_id) then
    return new;
  end if;

  raise exception 'Only someone who can manage shop customers can change whether a customer pays by card at checkout.'
    using errcode = 'insufficient_privilege',
          detail  = 'shop.customer_invite is required to change customers.shop_pay_at_checkout';
end;
$$;

comment on function public.guard_customer_shop_pay_at_checkout() is
  'Card at checkout / Bill later is a shop decision: shop.customer_invite, the key the Shop page and setCustomerShopPayAtCheckout ask. guard_customer_privileged_columns alone let any customer.edit role flip it.';

revoke all on function public.guard_customer_shop_pay_at_checkout() from public, anon, authenticated;

drop trigger if exists zzz_guard_customer_shop_pay_at_checkout on public.customers;
create trigger zzz_guard_customer_shop_pay_at_checkout
  before insert or update of shop_pay_at_checkout on public.customers
  for each row execute function public.guard_customer_shop_pay_at_checkout();

-- Postcondition. Each assertion would have raised before the statements above.
do $$
declare
  v_def text;
begin
  if not exists (
    select 1 from pg_trigger
     where tgrelid = 'public.customers'::regclass
       and tgname  = 'zzz_guard_customer_shop_pay_at_checkout'
       and tgenabled <> 'D'
  ) then
    raise exception 'the shop_pay_at_checkout guard trigger is missing or disabled';
  end if;

  select pg_get_triggerdef(oid) into v_def from pg_trigger
   where tgrelid = 'public.customers'::regclass
     and tgname  = 'zzz_guard_customer_shop_pay_at_checkout';
  if v_def not like '%BEFORE INSERT OR UPDATE OF shop_pay_at_checkout%' then
    raise exception 'the guard does not fire on the switch: %', v_def;
  end if;

  if not exists (select 1 from public.permissions where permission_id = 'shop.customer_invite') then
    raise exception 'shop.customer_invite is not in the permission catalogue, so the guard would refuse everyone';
  end if;

  raise notice 'customers.shop_pay_at_checkout now requires shop.customer_invite for a person''s write';
end $$;

notify pgrst, 'reload schema';

commit;
