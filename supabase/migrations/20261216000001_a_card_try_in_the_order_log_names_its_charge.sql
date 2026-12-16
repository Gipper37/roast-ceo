-- A card try in an order's Activity names its charge, so the screen can show how it came out.
--
-- 🔴 WHY. Maui Specialty Chocolates tried to pay two invoices by emailed pay link five
-- times (2026-12-11 and 12-15). Every try was declined by their bank ("No account").
-- The roaster could not see one of them: each order's Activity showed
-- "Signed-in user · Card sale pending", five times, for good.
--
--   * The log row is written AFTER INSERT on payment_transactions
--     (zzzz_order_activity_charge, 20261125000002), and the pay link and the terminal
--     insert their charge as 'pending' and write the answer by UPDATE. So every try
--     was logged before anyone knew how it went, and nothing logged the answer.
--   * The row did not say which charge it was, and it cannot be found again by time:
--     `order_activity.happened_at` is clock_timestamp() and the charge's `created_at`
--     is now(), so the two never match (0 of 82 on prod). Two clocks, one event.
--   * A pay-link try is the customer's, made with no one signed in, and the actor
--     resolved to "Signed-in user" (13 rows), which reads as a staff member.
--   * The bank's reason was not stored: the gateway's notice of a decline carries it
--     in `response_body.card.processor_response_text`, the webhook read only
--     `response_text` and `msg`, and it wrote that null over the reason the charge had
--     stored. 16 of 16 declines on prod have none. Fixed in the app, and repaired here.
--
-- WHAT. The answer is not copied into the log: the charge row is where it lives, and the
-- Activity reader (lib/orders/orderActivity.ts) reads it by the id this row now carries.
-- That shows every try's outcome, past ones included, with no second copy to keep true.
--
--   1. Card tries get their own trigger function, order_activity_card_try, which writes
--      the same row as before plus `payment_transaction_id`, and names the customer
--      when no one is signed in. order_activity_money_row is left exactly as prod has it
--      (it serves allocations still); its charge branch is unused from here.
--   2. The 82 try rows already on prod get their charge's id. Each matches exactly one
--      charge on its order, for the same amount, created at most 0.015 s before it
--      (measured on prod 2026-12-16), and the match is taken only where it is one to
--      one both ways. The 13 "Signed-in user" tries are relabelled as the customer's.
--   3. The 16 declines with no stored reason get the bank's words from their own reply.
--
-- ORDER. The trigger is swapped first: its ACCESS EXCLUSIVE lock waits out any charge
-- being inserted and holds the next one back until this commits, so no try can be logged
-- the old way between the backfill and the swap. Everything after it is a few hundred
-- rows, and the checks at the end read the catalog only.

begin;

set local lock_timeout = '5s';

create function public.order_activity_card_try()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_member text;
  v_label  text;
  v_via    text;
begin
  -- A charge with no order (a storefront checkout attaches its order later) is not an
  -- order's business, as before.
  if new.order_id is null then
    return null;
  end if;

  select a.team_member_id, a.label, a.via into v_member, v_label, v_via
    from public.order_activity_actor() a limit 1;

  -- A sale tried with nobody signed in is the customer's own, on the pay link. Staff
  -- charges reserve under the staff member's login (reserve_terminal_charge and
  -- reserve_order_charge, called with createUserClient), and the storefront checkout
  -- inserts with no order. Without this the pay link's server key resolved to
  -- "Signed-in user".
  if v_member is null and auth.uid() is null and new.type = 'sale' then
    v_label := 'Customer, online';
    v_via   := 'customer';
  end if;

  insert into public.order_activity
    (company_id, order_id, event, actor_team_member_id, actor_label, actor_via, detail)
  values
    (new.company_id, new.order_id, 'payment_attempted', v_member, v_label, v_via,
     jsonb_build_object(
       'payment_transaction_id', new.payment_transaction_id,
       'type', new.type, 'status', new.status,
       'amount_cents', new.gross_amount_cents,
       'response_text', nullif(new.response_text, '')));

  return null;
end;
$$;

comment on function public.order_activity_card_try() is
  'Logs a card try against an order, naming its charge (detail.payment_transaction_id), so the Activity reader shows how the try came out from the charge row itself -- see 20261216000001.';

-- A trigger function is never called by a role: firing it checks no privilege.
revoke all on function public.order_activity_card_try() from public, anon, authenticated;

-- 1. The swap, first: see ORDER above.
drop trigger zzzz_order_activity_charge on public.payment_transactions;
create trigger zzzz_order_activity_charge
after insert on public.payment_transactions
for each row execute function public.order_activity_card_try();

comment on function public.order_activity_money_row() is
  'Logs a payment against an order. Separate from order_activity_row because payments do not move an orders column -- see 20261125000002. Carries the allocation id so the reader can tell WHICH payment the log already holds -- see 20261125000006. Allocations only since 20261216000001: card tries have order_activity_card_try, and the payment_transactions branch here is no longer reached.';

-- 2. The try rows already logged, and who they name.
do $backfill$
declare
  v_named    int;
  v_left     int;
  v_relabel  int;
begin
  with pairs as (
    select a.order_activity_id, t.payment_transaction_id
      from public.order_activity a
      join public.payment_transactions t
        on t.order_id = a.order_id
       and t.company_id = a.company_id
       and t.gross_amount_cents = (a.detail ->> 'amount_cents')::bigint
       and a.happened_at >= t.created_at
       and a.happened_at <= t.created_at + interval '10 seconds'
     where a.event = 'payment_attempted'
       and not (a.detail ? 'payment_transaction_id')
  ), one_to_one as (
    select p.order_activity_id, p.payment_transaction_id
      from pairs p
     where (select count(*) from pairs q where q.order_activity_id = p.order_activity_id) = 1
       and (select count(*) from pairs q where q.payment_transaction_id = p.payment_transaction_id) = 1
  )
  update public.order_activity a
     set detail = a.detail || jsonb_build_object('payment_transaction_id', o.payment_transaction_id)
    from one_to_one o
   where a.order_activity_id = o.order_activity_id;
  get diagnostics v_named = row_count;

  select count(*) into v_left
    from public.order_activity
   where event = 'payment_attempted'
     and not (detail ? 'payment_transaction_id');

  -- "Signed-in user" is what order_activity_actor says for a JWT with no email and no
  -- subject. A staff login always has both, so on a card try it is the pay link.
  update public.order_activity
     set actor_label = 'Customer, online',
         actor_via   = 'customer'
   where event = 'payment_attempted'
     and actor_team_member_id is null
     and actor_label = 'Signed-in user'
     and detail ->> 'type' = 'sale';
  get diagnostics v_relabel = row_count;

  raise notice 'card tries: % now name their charge, % still do not; % relabelled as the customer''s',
    v_named, v_left, v_relabel;
end;
$backfill$;

-- 3. The bank's reason, where the webhook erased it.
do $repair$
declare
  v_repaired int;
begin
  update public.payment_transactions t
     set response_text = left(btrim(t.raw_response #>> '{data,response_body,card,processor_response_text}'), 500)
   where t.status = 'declined'
     and nullif(btrim(t.response_text), '') is null
     and nullif(btrim(t.raw_response #>> '{data,response_body,card,processor_response_text}'), '') is not null;
  get diagnostics v_repaired = row_count;
  raise notice 'declines: % got their bank''s reason back', v_repaired;
end;
$repair$;

-- The catalog only: the trigger fires the new function, and nothing else does.
do $verify$
begin
  if not exists (
    select 1 from pg_trigger
     where tgrelid = 'public.payment_transactions'::regclass
       and tgname = 'zzzz_order_activity_charge'
       and tgfoid = 'public.order_activity_card_try()'::regprocedure
       and not tgisinternal
  ) then
    raise exception 'zzzz_order_activity_charge does not fire order_activity_card_try';
  end if;
  if exists (
    select 1 from pg_trigger
     where tgrelid = 'public.payment_transactions'::regclass
       and tgfoid = 'public.order_activity_money_row()'::regprocedure
  ) then
    raise exception 'payment_transactions still fires order_activity_money_row: every try would be logged twice';
  end if;
end;
$verify$;

commit;
