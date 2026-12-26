-- a shop order remembers its buyer was sent the confirmation
--
-- WHAT WAS WRONG
--  A shop card payment the bank has not answered for yet ends the checkout as "pending". The
--  roastery was emailed about the order; the buyer was sent no confirmation then, and none
--  when the payment settled later. The app now sends one from the checkout when the payment is
--  pending, and one from the payment webhook when a charge settles that the checkout could not
--  confirm. Those are two separate requests that can run at the same moment, and nothing on
--  the order said whether the other had already emailed the buyer.
--
-- WHAT THIS DOES
--  Adds orders.confirmation_email_claimed_at (timestamptz, NULL, no default, no backfill). The
--  app sets it in one UPDATE ... WHERE confirmation_email_claimed_at IS NULL before it sends,
--  so of two requests only one gets the row and sends. It clears it again only when nothing
--  went out.
--  NULL on an existing order does not mean its buyer was not emailed: the stamp starts here.
--  Nothing re-sends for those, because only a charge moving from pending or failed to captured
--  sends from the webhook. Prod, read-only, 2026-12-25: 5 shop orders, all captured, none
--  pending, so none is waiting on such a charge.
--  No guard trigger, unlike the fulfilled email's stamps (20261213000003). A member who can
--  edit the order can write this through the table grant, and the most that does is hold back
--  or repeat one confirmation on an order whose card is still unsettled; no screen reads it.
--  A copied or reissued order is inserted column by column by the app, which does not name it.
--  Lock: AccessExclusiveLock on orders, held to the commit. Adding a nullable column with no
--  default rewrites and scans no rows.
--
-- RELEASE ORDER
--  Before the app that writes it, or with it (migrations reach prod first). The app live today
--  neither reads nor writes it. If the app ran without the column, a paid order would still be
--  confirmed and the failure reported; a pending one would not be confirmed.
--
-- HOW IT IS PROVED
--  P1 raises if the column is already there. V1 raises unless it is a nullable timestamptz with
--  no default that the server's role can read and write, and no order has it set.
--  NOT rehearsed: written and read only. A rehearsal must show exit 0 and one COMMIT, and that
--  the claim UPDATE above, run twice on one order as service_role, returns one row and then none.
--
-- ROLLBACK (no down file; never edit this once applied), after the app stops writing it:
--  alter table public.orders drop column confirmation_email_claimed_at;

begin;
set local lock_timeout = '3s';

-- P1. Precondition.
do $pre$
begin
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'orders'
                and column_name = 'confirmation_email_claimed_at') then
    raise exception 'P1: orders.confirmation_email_claimed_at already exists';
  end if;
end
$pre$;

alter table public.orders
  add column confirmation_email_claimed_at timestamptz;
comment on column public.orders.confirmation_email_claimed_at is
  'When a shop card order''s one confirmation email to the buyer was claimed, by the checkout (approved or pending) or by the payment webhook (a charge that settled later), whichever came first. Set before the send, only where NULL, and cleared when nothing went out. A claim alone does not mean the email arrived: email_log has each send. NULL on a bill-later order, and on any order from before this column.';

-- V1. Postcondition.
do $verify$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'orders'
                    and column_name = 'confirmation_email_claimed_at'
                    and data_type = 'timestamp with time zone'
                    and is_nullable = 'YES' and column_default is null) then
    raise exception 'V1: orders.confirmation_email_claimed_at is missing, mistyped, required or defaulted';
  end if;
  if not has_column_privilege('service_role', 'public.orders', 'confirmation_email_claimed_at', 'SELECT')
     or not has_column_privilege('service_role', 'public.orders', 'confirmation_email_claimed_at', 'UPDATE') then
    raise exception 'V1: the server cannot read and write orders.confirmation_email_claimed_at';
  end if;
  if exists (select 1 from public.orders where confirmation_email_claimed_at is not null) then
    raise exception 'V1: an order already reads as confirmed';
  end if;
end
$verify$;

notify pgrst, 'reload schema';

commit;
