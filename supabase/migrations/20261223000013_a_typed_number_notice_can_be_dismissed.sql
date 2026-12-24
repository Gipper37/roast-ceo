-- a typed number notice can be dismissed
--
-- WHAT WAS WRONG
--  When the payment provider reports a refund, void, bank return, dispute or decline on a
--  charge whose number was typed by hand, the webhook leaves the invoice alone and keeps a
--  row in payment_staff_alerts (20261103000017). Every such row is a yellow notice on each
--  order it names, for good. There was no way to close it: the table had nothing to record
--  that someone had dealt with it, and a member can only read it. So once a roaster had
--  looked the number up and written to us, the warning stayed on the order forever, and a
--  notice that never goes away stops being read.
--
-- WHAT THIS DOES
--  1. payment_staff_alerts.dismissed_at and dismissed_by (the auth user id as text, the way
--     stock_count_dismissal.dismissed_by and orders.created_by hold it). Both NULL on every
--     row, no default, no backfill, and a CHECK that they are set together. The order page
--     shows only rows with no dismissed_at. The row and the email already sent stay as the
--     record of what was reported.
--  2. dismiss_payment_staff_alert(p_alert_id uuid), SECURITY DEFINER, the only way a person
--     writes those two columns: authenticated still has SELECT on the table and nothing
--     else. It stamps now() and the caller once and returns the stamp. A second call, or
--     two people at once, change nothing and get the first stamp back.
--     It refuses, in plain words:
--       no signed-in user                                    42501
--       an id that is not one of the caller's companies' alerts, or is a kind no order
--       page shows (card_declined, approved_after_failed)    P0002, the same answer for
--                                                            both, so an id from another
--                                                            company learns nothing
--       a caller without payment.record in that company      42501
--  One dismissal is for everyone in the company, and on every order the alert names: it is
--  one report, dealt with once.
--
-- WHO MAY DISMISS. payment.record, the key that writes payments. The notice is READ by
--  payment.record or ar.view (the read policy, unchanged here), but ar.view is the read-only
--  A/R key, and hiding a payments warning from everyone is a write. Prod role_permissions,
--  read-only, 2026-12-23: every role holding ar.view also holds payment.record except
--  accounting_view, which keeps seeing the notice and gets no Dismiss button.
--
-- NO BEGIN / COMMIT, on purpose, as in 20261210000002: supabase db push applies a file and
--  its ledger row as one implicit transaction, and a file with no COMMIT of its own can be
--  rehearsed inside begin ... rollback. The lock timeout is a plain SET, reset at the end,
--  because SET LOCAL outside an explicit block may do nothing.
--
-- RELEASE ORDER. This applies before the frontend. The new order page reads dismissed_at;
--  against a database without it, every order page would show "could not read" to whoever
--  holds either key. The app as it is on prod reads named columns only, so this is safe to
--  apply first. Prod, read-only 2026-12-23: payment_staff_alerts has 0 rows, no trigger, the
--  nine columns of 20261103000017, the one read policy, and authenticated holds SELECT only.
--  Staging the same day: 0 rows, the same nine columns.
--
-- HOW IT IS PROVED
--  P1 refuses to start unless the table is the one 20261103000017 made and nothing this adds
--  exists yet. V1 raises unless the columns, the CHECK, the function (definer, fixed
--  search_path, one of it, asking payment.record), its grants (authenticated may execute,
--  anon and PUBLIC may not) and the table grants (authenticated may still only SELECT) are as
--  above, and V2 unless a call with no signed-in user is refused before it reads anything.
--  Rehearsed on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP: P1, V1 and V2
--  passed and it rolled back.
--
-- ROLLBACK (no down file; never edit this once applied). After the app stops reading them:
--  drop function public.dismiss_payment_staff_alert(uuid);
--  alter table public.payment_staff_alerts drop constraint payment_staff_alerts_dismissed_together,
--    drop column dismissed_by, drop column dismissed_at;

set lock_timeout = '5s';

-- P1. Preconditions.
do $pre$
begin
  if to_regclass('public.payment_staff_alerts') is null then
    raise exception 'P1: payment_staff_alerts is missing (20261103000017)';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'payment_staff_alerts'
         and column_name in ('alert_id', 'company_id', 'kind', 'order_ids', 'created_at')) <> 5 then
    raise exception 'P1: payment_staff_alerts is not the table 20261103000017 made';
  end if;
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'payment_staff_alerts'
                and column_name in ('dismissed_at', 'dismissed_by')) then
    raise exception 'P1: a column this migration adds already exists';
  end if;
  if exists (select 1 from pg_proc
              where pronamespace = 'public'::regnamespace and proname = 'dismiss_payment_staff_alert') then
    raise exception 'P1: dismiss_payment_staff_alert already exists';
  end if;
  if to_regprocedure('public.auth_has_permission(text,text)') is null
     or to_regprocedure('public.auth_company_ids()') is null then
    raise exception 'P1: auth_has_permission(text, text) or auth_company_ids() is missing';
  end if;
  if not exists (select 1 from public.permissions where permission_id = 'payment.record') then
    raise exception 'P1: payment.record is not in the permission catalogue, so nobody could dismiss';
  end if;
end
$pre$;

-- 1. Who dismissed it, and when. 0 rows on prod and staging, so the CHECK's scan is nothing.
alter table public.payment_staff_alerts
  add column dismissed_at timestamptz,
  add column dismissed_by text,
  add constraint payment_staff_alerts_dismissed_together
    check ((dismissed_at is null) = (dismissed_by is null));

comment on column public.payment_staff_alerts.dismissed_at is
  'When someone closed the notice on the order, having dealt with the report. NULL: it still shows. Written only by dismiss_payment_staff_alert. The row stays as the record of what was reported.';
comment on column public.payment_staff_alerts.dismissed_by is
  'The auth user id, as text, of whoever closed the notice. Set together with dismissed_at (payment_staff_alerts_dismissed_together).';

-- 2. The one way a person closes it.
create function public.dismiss_payment_staff_alert(p_alert_id uuid)
returns timestamptz
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  v_company text;
  v_at      timestamptz;
begin
  -- Reads: auth.uid(); the alert's company_id, only among the caller's companies.
  -- Writes: dismissed_at and dismissed_by on that one row, once.
  if auth.uid() is null then
    raise exception 'Sign in to dismiss this notice.'
      using errcode = 'insufficient_privilege';
  end if;

  -- Only the kinds an order page shows. Not found and another company's alert give the
  -- same answer, so an id from elsewhere learns nothing.
  select a.company_id into v_company
    from public.payment_staff_alerts a
   where a.alert_id = p_alert_id
     and a.kind in ('refund', 'void', 'return', 'dispute', 'decline')
     and a.company_id in (select public.auth_company_ids());
  if v_company is null then
    raise exception 'This notice could not be found. Refresh the page.'
      using errcode = 'no_data_found';
  end if;

  -- payment.record, the key that writes payments. ar.view reads the notice but is read-only.
  if not public.auth_has_permission('payment.record', v_company) then
    raise exception 'You do not have permission to dismiss this notice.'
      using errcode = 'insufficient_privilege';
  end if;

  update public.payment_staff_alerts
     set dismissed_at = now(),
         dismissed_by = auth.uid()::text
   where alert_id = p_alert_id
     and dismissed_at is null
  returning dismissed_at into v_at;

  -- Already closed, by this person or someone else a moment ago: that stands.
  if v_at is null then
    select a.dismissed_at into v_at from public.payment_staff_alerts a where a.alert_id = p_alert_id;
  end if;
  return v_at;
end
$$;

comment on function public.dismiss_payment_staff_alert(uuid) is
  'Closes a typed-number notice on the order for everyone in the company: stamps dismissed_at and dismissed_by once and returns the stamp. Needs payment.record in the alert''s company. The only writer of those two columns for a person.';

revoke all on function public.dismiss_payment_staff_alert(uuid) from public, anon, authenticated;
grant execute on function public.dismiss_payment_staff_alert(uuid) to authenticated;

-- V1. The catalog as it now stands.
do $verify$
declare
  v_def text;
  v_fn  oid := to_regprocedure('public.dismiss_payment_staff_alert(uuid)');
begin
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'payment_staff_alerts'
         and ((column_name = 'dismissed_at' and data_type = 'timestamp with time zone')
           or (column_name = 'dismissed_by' and data_type = 'text'))
         and is_nullable = 'YES' and column_default is null) <> 2 then
    raise exception 'V1: dismissed_at or dismissed_by is missing, mistyped, not null or has a default';
  end if;
  if exists (select 1 from public.payment_staff_alerts where dismissed_at is not null or dismissed_by is not null) then
    raise exception 'V1: a row reads as dismissed straight after the columns were added';
  end if;

  select pg_get_constraintdef(c.oid) into v_def
    from pg_constraint c
   where c.conrelid = 'public.payment_staff_alerts'::regclass
     and c.conname = 'payment_staff_alerts_dismissed_together' and c.contype = 'c' and c.convalidated;
  if v_def is null
     or position('dismissed_at IS NULL' in v_def) = 0
     or position('dismissed_by IS NULL' in v_def) = 0 then
    raise exception 'V1: payment_staff_alerts_dismissed_together is missing or does not pair the two (%)', v_def;
  end if;

  if v_fn is null then
    raise exception 'V1: dismiss_payment_staff_alert(uuid) is missing';
  end if;
  if (select count(*) from pg_proc
       where pronamespace = 'public'::regnamespace and proname = 'dismiss_payment_staff_alert') <> 1 then
    raise exception 'V1: there is more than one dismiss_payment_staff_alert';
  end if;
  if not exists (select 1 from pg_proc p
                  where p.oid = v_fn and p.prosecdef
                    and p.prorettype = 'timestamptz'::regtype
                    and p.proconfig @> array['search_path=public, pg_temp']) then
    raise exception 'V1: dismiss_payment_staff_alert is not SECURITY DEFINER with a fixed search_path returning timestamptz';
  end if;
  if position('auth_has_permission(''payment.record'', v_company)' in (select prosrc from pg_proc where oid = v_fn)) = 0 then
    raise exception 'V1: dismiss_payment_staff_alert does not ask payment.record';
  end if;

  if not has_function_privilege('authenticated', v_fn, 'EXECUTE') then
    raise exception 'V1: authenticated cannot execute dismiss_payment_staff_alert, so nobody can dismiss';
  end if;
  if has_function_privilege('anon', v_fn, 'EXECUTE') then
    raise exception 'V1: anon can execute dismiss_payment_staff_alert';
  end if;
  if exists (select 1 from pg_proc p, aclexplode(p.proacl) a
              where p.oid = v_fn and a.grantee = 0 and a.privilege_type = 'EXECUTE') then
    raise exception 'V1: PUBLIC can execute dismiss_payment_staff_alert';
  end if;

  -- The function is the only way in: a member still reads the table and writes nothing.
  if not has_table_privilege('authenticated', 'public.payment_staff_alerts', 'SELECT') then
    raise exception 'V1: authenticated lost SELECT on payment_staff_alerts, so no order page can read a notice';
  end if;
  if has_any_column_privilege('authenticated', 'public.payment_staff_alerts', 'UPDATE')
     or has_any_column_privilege('authenticated', 'public.payment_staff_alerts', 'INSERT')
     or has_table_privilege('authenticated', 'public.payment_staff_alerts', 'DELETE') then
    raise exception 'V1: authenticated can write payment_staff_alerts directly';
  end if;
  if (select count(*) from pg_policy where polrelid = 'public.payment_staff_alerts'::regclass) <> 1
     or not exists (select 1 from pg_policy
                     where polrelid = 'public.payment_staff_alerts'::regclass
                       and polname = 'payment_staff_alerts_read' and polcmd = 'r') then
    raise exception 'V1: payment_staff_alerts no longer has exactly its one read policy';
  end if;
end
$verify$;

-- V2. A call with no signed-in user is refused, before it reads anything.
do $verify_call$
begin
  begin
    perform public.dismiss_payment_staff_alert(gen_random_uuid());
    raise exception 'V2: dismiss_payment_staff_alert answered a call with no signed-in user';
  exception when insufficient_privilege then
    null;
  end;
  raise notice 'payment_staff_alerts: a typed-number notice can be dismissed by someone with payment.record';
end
$verify_call$;

reset lock_timeout;

notify pgrst, 'reload schema';
