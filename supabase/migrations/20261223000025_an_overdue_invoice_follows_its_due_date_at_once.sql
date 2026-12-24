-- an overdue invoice follows its due date at once
--
-- WHAT WAS WRONG
--  Overdue is a stored state (orders.invoice_state), and only the hourly job moves an
--  invoice between 'open' and 'overdue': cron job recompute_overdue_invoices runs
--  recompute_overdue_invoices_all() -> recompute_overdue_invoices(company) for every
--  company whose book of record is STRATA. Nothing else does. Of the 25 triggers on
--  public.orders on prod (read-only, 2026-12-23) none moves invoice_state when due_date
--  changes, and setOrderDueDate (orders/actions.ts) writes due_date alone. Every badge
--  reads the stored state: the Orders list, the order page, Accounting > Invoices, the
--  customer's A/R page and the buyer's Orders page in the shop.
--  So for up to an hour:
--   - a due date moved later still read Overdue;
--   - a due date moved earlier, past today, still read Invoice sent;
--   - a COD order marked Delivered with a back-dated "Delivered on" got its due date from
--     zzz_z_due_on_fulfilment and still read Invoice sent until the next run.
--  Staging has no pg_cron, so there the state never moved on its own at all.
--
-- WHAT THIS DOES
--  A trigger, zzz_z_zz_overdue_follows_due_date, BEFORE UPDATE on orders, that makes the
--  hourly job's judgement the moment the due date moves, in the same statement:
--   - only when the due date in the row differs from the stored one, including a due date
--     an earlier trigger wrote (zzz_z_due_on_fulfilment, zzz_z_due_on_send). The trigger
--     has no column list on purpose: a column list fires only on columns the caller's
--     UPDATE names, and those two triggers write due_date themselves. A BEFORE trigger's
--     WHEN sees the row as earlier triggers left it;
--   - only an invoice that is 'open' or 'overdue'. Paid, partial, void, written off and
--     draft are left as they are, as the hourly job leaves them;
--   - only in a company whose book of record is STRATA (billing_settings.invoice_of_record
--     = 'strata'), as the hourly job. A QuickBooks-mode company's invoices are not ours to
--     move;
--   - "today" is the company's own date: the earliest facility time zone, else UTC, the
--     same expression recompute_overdue_invoices uses. A due date before today is
--     'overdue'; a later one, today, or none is 'open'.
--  It never puts an invoice in a state the next hourly run would not put it in; it only
--  does so sooner. The hourly job stays as it is, for the day rolling over.
--
--  🔴 ITS NAME IS THE PERMISSION MODEL. Postgres fires same-event triggers in name order
--  (bytewise). zzz_guard_order_invoice_columns refuses a change to invoice_state by a
--  caller without the money keys ('overdue') or the issue keys ('open'). On prod
--  (read-only, 2026-12-23) staff and assistant_roaster hold invoice.print, which issues,
--  and no money key. finalize_invoice writes invoice_state 'open' and the due date in one
--  statement, so a staff member's "Issue number and print" on an order whose due date is
--  already past is, after this, an 'overdue' invoice at once. Named zzz_z_zz_... this
--  sorts after every zzz_guard_* and every zzz_z_* trigger, so the guard sees the 'open'
--  the caller wrote and passes, and the system then re-judges it. Named trg_... it would
--  fire first, and that issue would die with "You may not re-state an invoice's balance."
--  Sorting after the two due-date triggers is the other half: fired before them, it would
--  miss every date they write, and a COD order delivered on a past day would still read
--  Invoice sent. And after zzz_z_void_on_cancel, so a cancel's void is final. V2 pins the
--  order.
--  The guard still refuses a caller who writes invoice_state directly; this trigger only
--  follows a due date the guard has already let through (it asks payments.terms_edit, or
--  the issue keys while the number is being minted), or one the system derived.
--
--  The Activity log credits the flip to the person who changed the date, in the same
--  statement as the date, not to System an hour later.
--
-- NOT DONE HERE: an INSERT that arrives already 'open' with a past due date (imported
--  history, an opening balance) still waits for the hourly job, as today.
--
-- HOW IT IS PROVED
--  P1 (pre) pins recompute_overdue_invoices by md5, because this repeats its judgement:
--  2c657dc77f728509b74a9ab8f060823a, read on prod and on staging on 2026-12-23, equal.
--  It also requires the five triggers this sorts after, enabled.
--  V1-V4 (post) raise if the function is callable by a member, if the trigger's name
--  sorts before any guard or due-date trigger (control: trg_overdue_follows_due_date
--  raises V2), if the trigger is not the shape described (a column list raises V3), or if
--  the hourly rule and this one stopped judging on the same calendar.
--  A rolled-back probe of an order write is deliberately NOT in the verify block, as in
--  20261209000002: one write to a tenant's order fires every trigger on orders, the
--  customer metrics and the Activity log.
--  Behaviour, 2026-12-23, on a throwaway local PostgreSQL 17 database holding a stub of
--  orders: the five triggers this sorts after by name, a stand-in guard that refuses a
--  money state to a caller with no money key, a stand-in COD due-date trigger, and
--  recompute_overdue_invoices made from prod's exact text (its md5 matched the pin).
--  Applied with ON_ERROR_STOP: exit 0, V1-V4 passed. Each case rolled back:
--   an overdue date moved a week later: open; a week before today: overdue; to today:
--     open; cleared: open;
--   a COD order marked Delivered three days ago by a caller with no money key: the
--     stand-in wrote the due date, this trigger read it: overdue, nothing refused;
--   a number issued with its due date already past, by a caller with no money key:
--     overdue, nothing refused;
--   partial, paid, and a QuickBooks-mode company's overdue invoice, date moved: unchanged;
--   an update that moves no date: unchanged;
--   after those writes, recompute_overdue_invoices found 0 rows to change.
--  Controls, each of which must fail: the trigger renamed trg_overdue_follows_due_date
--  raised V2, and the past-due issue above was refused "You may not re-state an invoice's
--  balance."; recreated as BEFORE UPDATE OF due_date it raised V3 and left the back-dated
--  COD delivery open; with no trigger (the old text) a date moved later stayed overdue;
--  EXECUTE granted to authenticated raised V1; another BEFORE UPDATE trigger named to sort
--  after this one raised V2; a changed recompute_overdue_invoices raised P1.
--  Staging, the same day, one begin ... rollback as the demo company's company_admin:
--  the old text confirmed (an overdue date moved a week later stayed overdue). The run
--  then stopped on the throttled staging at a setup write (a delivered order moved back
--  to Open hit the 90 s statement timeout in roast_plan_mark_company_dirty) before this
--  migration ran, and rolled back.
--
-- ROLLBACK (no down file; never edit this once applied):
--  drop trigger zzz_z_zz_overdue_follows_due_date on public.orders;
--  drop function public.overdue_follows_due_date();
--  States it moved stay where it put them, which is where the next hourly run would have
--  put them.

begin;
set local lock_timeout = '3s';

-- P1. Preconditions.
do $pre$
declare
  v_missing text;
begin
  if to_regprocedure('public.overdue_follows_due_date()') is not null then
    raise exception 'P1: public.overdue_follows_due_date() already exists';
  end if;
  if exists (select 1 from pg_trigger t
              where t.tgrelid = 'public.orders'::regclass
                and t.tgname = 'zzz_z_zz_overdue_follows_due_date') then
    raise exception 'P1: zzz_z_zz_overdue_follows_due_date already exists on public.orders';
  end if;

  -- The hourly rule this repeats. If it changed, this trigger must change with it.
  if to_regprocedure('public.recompute_overdue_invoices(text)') is null then
    raise exception 'P1: public.recompute_overdue_invoices(text) is missing';
  end if;
  if (select md5(p.prosrc) from pg_proc p
       where p.oid = 'public.recompute_overdue_invoices(text)'::regprocedure)
     is distinct from '2c657dc77f728509b74a9ab8f060823a' then
    raise exception 'P1: recompute_overdue_invoices is not the rule this trigger repeats';
  end if;

  -- The triggers it must fire after: the two guards that check what the caller wrote, the
  -- two that write a due date, and the cancel that voids.
  select string_agg(n, ', ') into v_missing
    from unnest(array['zzz_guard_order_invoice_columns', 'zzz_guard_posted_order',
                      'zzz_z_due_on_fulfilment', 'zzz_z_due_on_send',
                      'zzz_z_void_on_cancel']) as n
   where not exists (select 1 from pg_trigger t
                      where t.tgrelid = 'public.orders'::regclass
                        and t.tgname = n
                        and t.tgenabled = 'O'
                        and (t.tgtype & 2) = 2      -- BEFORE
                        and (t.tgtype & 16) = 16);  -- UPDATE
  if v_missing is not null then
    raise exception 'P1: missing, disabled or not BEFORE UPDATE on public.orders: %', v_missing;
  end if;

  if (select count(*) from information_schema.columns
       where table_schema = 'public'
         and ((table_name = 'orders' and column_name in ('due_date', 'invoice_state', 'company_id'))
           or (table_name = 'billing_settings' and column_name in ('company_id', 'invoice_of_record'))
           or (table_name = 'facilities' and column_name in ('company_id', 'time_zone')))) <> 7 then
    raise exception 'P1: a column this trigger reads or writes is missing';
  end if;
end
$pre$;

-- 1. The trigger's function.
create function public.overdue_follows_due_date()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_tz    text;
  v_today date;
begin
  -- Reads: OLD.due_date; NEW.due_date, NEW.invoice_state, NEW.company_id;
  --   billing_settings.invoice_of_record and facilities.time_zone for NEW.company_id.
  -- Writes: NEW.invoice_state, only from 'open' or 'overdue' to one of the two.
  -- The judgement recompute_overdue_invoices makes every hour, made when the due date
  -- moves. NEW is the row as every earlier trigger left it, so a due date written by
  -- zzz_z_due_on_fulfilment or zzz_z_due_on_send counts as a move.
  if new.due_date is not distinct from old.due_date then
    return new;
  end if;
  if coalesce(new.invoice_state, '') not in ('open', 'overdue') then
    return new;
  end if;
  -- Only a company whose book of record is STRATA, as the hourly job.
  if not exists (select 1 from public.billing_settings bs
                  where bs.company_id = new.company_id
                    and bs.invoice_of_record = 'strata') then
    return new;
  end if;

  -- The company's own date, the same expression as recompute_overdue_invoices.
  select coalesce(nullif(min(f.time_zone), ''), 'UTC') into v_tz
    from public.facilities f
   where f.company_id = new.company_id;
  v_today := (current_timestamp at time zone coalesce(v_tz, 'UTC'))::date;

  if new.due_date is not null and new.due_date < v_today then
    new.invoice_state := 'overdue';
  else
    new.invoice_state := 'open';
  end if;
  return new;
end
$$;
revoke all on function public.overdue_follows_due_date() from public;
revoke all on function public.overdue_follows_due_date() from anon;
revoke all on function public.overdue_follows_due_date() from authenticated;
comment on function public.overdue_follows_due_date() is
  'Trigger zzz_z_zz_overdue_follows_due_date: when an open or overdue invoice''s due date moves, re-judges open/overdue at once, as the hourly recompute_overdue_invoices would. STRATA-billing companies only. Its name sorts after every guard on orders on purpose.';

-- 2. The trigger. No column list: zzz_z_due_on_fulfilment and zzz_z_due_on_send write
--    due_date themselves, and a column list fires only on what the caller's UPDATE names.
create trigger zzz_z_zz_overdue_follows_due_date
  before update on public.orders
  for each row
  when (old.due_date is distinct from new.due_date)
  execute function public.overdue_follows_due_date();

-- Verify, against the catalog as it now stands.
do $verify$
declare
  v_def    text;
  v_name   text;
  v_mine   text;
  v_hourly text;
  v_late   text;
begin
  -- V1. Definer with a pinned search_path, and no member may call it directly.
  if not exists (select 1 from pg_proc p
                  where p.oid = 'public.overdue_follows_due_date()'::regprocedure
                    and p.prosecdef
                    and p.proconfig = array['search_path=public, pg_temp']) then
    raise exception 'V1: overdue_follows_due_date is not security definer with search_path public, pg_temp';
  end if;
  if has_function_privilege('authenticated', 'public.overdue_follows_due_date()', 'execute')
     or has_function_privilege('anon', 'public.overdue_follows_due_date()', 'execute') then
    raise exception 'V1: overdue_follows_due_date is executable by a member';
  end if;

  -- V2. The name is the permission model. The trigger on this function, whatever it is
  --     called, sorts after the two guards, the two due-date triggers and the cancel, and
  --     no other BEFORE UPDATE trigger on orders sorts after it. Control: the same trigger
  --     named trg_overdue_follows_due_date raises here.
  select string_agg(t.tgname::text, ', ') into v_name
    from pg_trigger t
   where t.tgrelid = 'public.orders'::regclass
     and t.tgfoid = 'public.overdue_follows_due_date()'::regprocedure;
  if v_name is distinct from 'zzz_z_zz_overdue_follows_due_date' then
    raise exception 'V2: overdue_follows_due_date should drive exactly one trigger, zzz_z_zz_overdue_follows_due_date; found: %',
      coalesce(v_name, 'none');
  end if;
  select string_agg(n, ', ') into v_late
    from unnest(array['zzz_guard_order_invoice_columns', 'zzz_guard_posted_order',
                      'zzz_z_due_on_fulfilment', 'zzz_z_due_on_send',
                      'zzz_z_void_on_cancel']) as n
   where n collate "C" >= v_name collate "C";
  if v_late is not null then
    raise exception 'V2: % does not sort after: %', v_name, v_late;
  end if;
  select string_agg(t.tgname::text, ', ') into v_late
    from pg_trigger t
   where t.tgrelid = 'public.orders'::regclass
     and not t.tgisinternal
     and t.tgenabled = 'O'
     and (t.tgtype & 2) = 2      -- BEFORE
     and (t.tgtype & 16) = 16    -- UPDATE
     and t.tgname::text <> v_name
     and t.tgname::text collate "C" > v_name collate "C";
  if v_late is not null then
    raise exception 'V2: these BEFORE UPDATE triggers on orders fire after %: %', v_name, v_late;
  end if;

  -- V3. BEFORE UPDATE, row-level, enabled, no column list, and the WHEN asks whether the
  --     due date moved. "BEFORE UPDATE OF due_date" would miss the dates the due-date
  --     triggers write, and raises here.
  select pg_get_triggerdef(t.oid) into v_def
    from pg_trigger t
   where t.tgrelid = 'public.orders'::regclass
     and t.tgname = 'zzz_z_zz_overdue_follows_due_date'
     and t.tgenabled = 'O'
     and (t.tgtype & 1) = 1      -- ROW
     and (t.tgtype & 2) = 2      -- BEFORE
     and (t.tgtype & 16) = 16    -- UPDATE
     and (t.tgtype & 4) = 0      -- not INSERT
     and (t.tgtype & 8) = 0      -- not DELETE
     and coalesce(array_length(t.tgattr::int2[], 1), 0) = 0;
  if v_def is null then
    raise exception 'V3: zzz_z_zz_overdue_follows_due_date is disabled, has a column list, or is not BEFORE UPDATE FOR EACH ROW';
  end if;
  if position('BEFORE UPDATE ON public.orders FOR EACH ROW WHEN ((old.due_date IS DISTINCT FROM new.due_date)) EXECUTE FUNCTION ' in v_def) = 0 then
    raise exception 'V3: zzz_z_zz_overdue_follows_due_date is not the trigger this migration describes: %', v_def;
  end if;

  -- V4. The hourly rule is still the one this repeats, and both judge on the same
  --     calendar with the same comparison.
  select lower(p.prosrc) into v_hourly from pg_proc p
   where p.oid = 'public.recompute_overdue_invoices(text)'::regprocedure;
  select lower(p.prosrc) into v_mine from pg_proc p
   where p.oid = 'public.overdue_follows_due_date()'::regprocedure;
  if position('coalesce(nullif(min(f.time_zone), ''''), ''utc'')' in v_hourly) = 0
     or position('coalesce(nullif(min(f.time_zone), ''''), ''utc'')' in v_mine) = 0
     or position('(current_timestamp at time zone coalesce(v_tz, ''utc''))::date' in v_hourly) = 0
     or position('(current_timestamp at time zone coalesce(v_tz, ''utc''))::date' in v_mine) = 0
     or position('due_date < v_today' in v_hourly) = 0
     or position('due_date < v_today' in v_mine) = 0
     or position('invoice_of_record = ''strata''' in v_mine) = 0 then
    raise exception 'V4: overdue_follows_due_date and recompute_overdue_invoices no longer judge overdue the same way';
  end if;

  raise notice 'overdue_follows_due_date: an open or overdue invoice is re-judged the moment its due date moves';
end
$verify$;

notify pgrst, 'reload schema';

commit;
