-- only strata writes the email history
--
-- WHAT WAS WRONG
--  email_log is the email history: one row for every email the app sent or tried to send.
--  An order's Activity reads it to say who emailed the invoice, the customer page and the
--  reminders report count it, and since 20261213000001 a receipt-terms invoice falls due
--  from it (receipt_due_day takes the earliest invoice or receipt row that did not fail).
--  Any signed-in team member could still write to it around the app. The table's one
--  policy, tenant_company_access, is FOR ALL to authenticated on the company alone, and
--  authenticated holds INSERT, UPDATE and DELETE on the table. So a member in any role,
--  with nothing but their own login, could add an "invoice" row dated whenever they liked,
--  mark a real send failed or move its date, or delete the history outright.
--  20261214000003 gave the table one writer, log_email, which names the sender itself,
--  checks the company and stamps the time, and said the table's own privileges would be
--  taken away "in a later release", once the app wrote only through it. This is that
--  release.
--  Read on prod, read-only, 2026-12-24: email_log's grants are postgres and service_role
--  everything, authenticated arwdxm (insert, select, update, delete, references, maintain),
--  anon nothing; no column grants; one policy, as above; 922 rows. Three functions name the
--  table: due_on_send and receipt_due_day read it, log_email is the only one that writes
--  it. No view reads it, no foreign key points at it, no cron job names it. Staging, same
--  day: the same policy, functions and triggers, and anon ALSO holds every privilege on
--  the table (its policy names authenticated only, so anon reads and writes no row, but the
--  grant is a default nobody chose).
--  The app, both the one on prod (app main at 9259ea8d) and the one waiting for release:
--  every row is written through log_email (lib/email/logEmail.ts), and a test scans the
--  code for any other writer (lib/email/logEmail.writers.test.ts). The one direct write
--  left is the mail provider's webhook, which moves a row from sent to delivered, opened or
--  bounced on the service role (app/api/webhooks/resend/route.ts).
--
-- WHAT THIS DOES
--  1. Takes every privilege on email_log from public, anon and authenticated, then gives
--     authenticated SELECT back. A member reads the history exactly as before and can no
--     longer insert, update or delete a row. The references and maintain privileges they
--     held go with those three, and so does everything anon holds on staging.
--  2. Replaces tenant_company_access (FOR ALL) with email_log_tenant_read (FOR SELECT), to
--     authenticated, on the same company rule. With no policy that admits a write, a grant
--     handed back by mistake still writes nothing. Row level security is restated on.
--  3. Says so on the table and the policy.
--  Who still writes, and why each still works:
--    - log_email. It is security definer and owned by the table's owner, so neither the
--      revoke nor the policy applies inside it. A member's send is still logged under
--      their own login, for their own company only, named and timed by the database.
--    - The service role (the provider's webhook, and the server's own sends through
--      log_email). It bypasses row level security and keeps every privilege.
--    - A deleted customer still takes their rows with them: the foreign key cascades as
--      the table's owner, whoever deleted the customer. So this lock also rests on members
--      not being able to delete a customer, which 20261028000017 took away (read on prod
--      and staging 2026-12-24: authenticated and anon hold no DELETE on customers).
--  zzz_guard_email_log_actor (20261214000003), which refuses a member who names or
--  changes a sender, is left in place: a third thing in the way if a grant ever returns.
--  WHAT THIS DOES NOT DO. A signed-in member can still call log_email themselves and add
--  a row for their own company. That row carries their name and the moment they made it,
--  they cannot date it, and they cannot change or remove it or any other row afterwards.
--  Closing that as well means every sender that runs on a member's login moves to the
--  server's connection: an app change, and its own piece of work.
--  The policy change holds ACCESS EXCLUSIVE on email_log until COMMIT. Everything under it
--  is grants, comments and catalog reads: no statement reads or writes a row.
--
-- ORDER. Either. The app on prod already writes only through log_email and the service
--  role, so this can reach prod before the app commit beside it, which only brings the
--  code's own notes up to date.
--
-- HOW IT IS PROVED
--  P1 refuses to run unless log_email is there, security definer, and owned by a role
--  that can still insert once members cannot (the table's owner with row level security
--  not forced on it, or a role that bypasses it); and unless service_role bypasses row
--  level security and holds SELECT, INSERT and UPDATE. P2 refuses if the table carries any
--  policy other than the one this replaces or the one it creates, exactly as written, so
--  a policy somebody added or edited is never dropped or left beside the new one unseen.
--  V1 raises if public, anon or authenticated holds INSERT, UPDATE, DELETE, TRUNCATE,
--  REFERENCES, TRIGGER or MAINTAIN on the table or on any column, or if public or anon can
--  read it. V2 raises unless authenticated can still read it. V3 raises unless row level
--  security is on and the table's only policy is email_log_tenant_read: permissive, FOR
--  SELECT, to authenticated alone, on the company rule. V4 raises unless log_email and
--  service_role can still write as P1 found them, log_email is still executable by
--  authenticated and service_role and by neither public nor anon, and the sender guard is
--  still attached and enabled.
--  The whole file was run on a throwaway local Postgres 17.8 (staging was not touched: its
--  testers were on it), built with Supabase's roles (postgres as a non-superuser owner
--  that bypasses row level security, anon, authenticated, service_role), email_log as prod
--  holds it (columns, defaults, constraints, indexes, policy, three triggers, grants), and
--  prod's own text, read 2026-12-24, of log_email, guard_email_log_actor,
--  auth_company_ids, order_activity_actor, guard_demo_readonly and
--  flag_customer_on_email_bounce. Run as postgres with ON_ERROR_STOP: exit 0, one COMMIT.
--  Each case below ran as the role named, with a JWT as PostgREST sets it, in a
--  transaction that rolled back.
--   before (the hole): a member of roastery A inserts an "invoice" row dated a month ago,
--     marks A's real invoice email failed, re-dates it, and deletes it. All four succeed.
--   after: the same four, and a truncate, are refused 42501 "permission denied for table
--     email_log", and nothing is written. The member still reads A's row and not B's.
--     log_email for A still logs, names the member, via login, timed now; log_email for B
--     is still refused 42501. A shop buyer's login (no team row) reads no row and is
--     refused by log_email. anon is refused the read, the insert and log_email. The
--     service role's status update (the webhook) works and still flags the customer on a
--     bounce; its insert works; its log_email logs System, and names a team member it is
--     sent for. The server deleting a customer still takes that customer's rows with it,
--     and a member is refused the customer delete.
--   With INSERT, UPDATE and DELETE granted back to authenticated after the file ran, as a
--     mistake would: the member's insert, update and delete are still refused, now by row
--     level security (the insert) or by finding no row they may change (0 rows), so the
--     policy is doing its half.
--   On staging's shape (anon holding every privilege): the same results, and anon ends
--     with none.
--   A second run of the file passes and changes nothing.
--   Read just before COMMIT, on a fresh copy: the file held ACCESS EXCLUSIVE on email_log,
--     and pg_stat_xact_user_tables showed no scan and no write on any public table.
--  Controls, each on a fresh copy, each refused with nothing changed: a second policy on
--  the table (P2); tenant_company_access with a different rule (P2); log_email made
--  security invoker (P1); row level security forced on the table with log_email owned by a
--  role that does not bypass it (P1). And these edits to the file each raise: the revoke
--  left out (V1); a column grant, UPDATE (status), given back to authenticated after the
--  revoke (V1); the SELECT grant left out (V2); the new policy made FOR ALL (V3); the old
--  policy left beside the new one (V3).
--
-- ROLLBACK (no down file; never edit this once applied):
--    grant insert, update, delete, references, maintain on public.email_log to authenticated;
--    drop policy email_log_tenant_read on public.email_log;
--    create policy tenant_company_access on public.email_log for all to authenticated
--      using (company_id in (select public.auth_company_ids()))
--      with check (company_id in (select public.auth_company_ids()));
--  Nothing in the app needs it back.

begin;
set local lock_timeout = '3s';

-- 0. Preconditions. Catalog reads only.
do $pre$
declare
  v_tbl  regclass     := to_regclass('public.email_log');
  v_fn   regprocedure := to_regprocedure('public.log_email(text, text, text, text, text, text, text, text, jsonb, text)');
  v_rule text         := '(company_idin(selectauth_company_ids()asauth_company_ids))';
  v_bad  text;
begin
  if v_tbl is null then
    raise exception 'P1: public.email_log is missing';
  end if;
  if v_fn is null or to_regprocedure('public.auth_company_ids()') is null then
    raise exception 'P1: log_email or auth_company_ids() is missing: 20261214000003 first';
  end if;

  -- P1. The two writers that stay must still be able to write once members cannot.
  --     log_email: a definer whose owner holds INSERT and is not held to the table's
  --     policies (a superuser, a role that bypasses them, or the table's owner with row
  --     level security not forced on the owner).
  if not exists (
       select 1
         from pg_proc p
         join pg_roles r on r.oid = p.proowner
         join pg_class c on c.oid = v_tbl
        where p.oid = v_fn
          and p.prosecdef
          and has_table_privilege(p.proowner, c.oid, 'INSERT')
          and (r.rolsuper or r.rolbypassrls
               or (c.relowner = p.proowner and not c.relforcerowsecurity))) then
    raise exception 'P1: log_email is not a security definer whose owner can insert into email_log past its policies. Taking the members'' grants away now would leave the history with no writer.';
  end if;
  --     service_role: the provider's webhook updates a row's status on it.
  if not exists (select 1 from pg_roles r where r.rolname = 'service_role' and r.rolbypassrls)
     or not has_table_privilege('service_role', v_tbl, 'SELECT')
     or not has_table_privilege('service_role', v_tbl, 'INSERT')
     or not has_table_privilege('service_role', v_tbl, 'UPDATE') then
    raise exception 'P1: service_role does not bypass row level security, or cannot read, insert into or update email_log';
  end if;

  -- P2. The table's policies are the ones this file knows: the FOR ALL one it replaces,
  --     or (on a second run) the read-only one it creates. Anything else was added or
  --     edited by somebody, and is not dropped or kept here without being read first.
  select string_agg(format('%s (%s)', p.polname, p.polcmd), ', ' order by p.polname)
    into v_bad
    from pg_policy p
   where p.polrelid = v_tbl
     and not (p.polname = 'tenant_company_access'
              and p.polcmd = '*'
              and p.polpermissive
              and p.polroles = array['authenticated'::regrole::oid]
              and regexp_replace(replace(lower(pg_get_expr(p.polqual, p.polrelid)), 'public.', ''), '\s+', '', 'g') = v_rule
              and regexp_replace(replace(lower(pg_get_expr(p.polwithcheck, p.polrelid)), 'public.', ''), '\s+', '', 'g') = v_rule)
     and not (p.polname = 'email_log_tenant_read'
              and p.polcmd = 'r'
              and p.polpermissive
              and p.polroles = array['authenticated'::regrole::oid]
              and regexp_replace(replace(lower(pg_get_expr(p.polqual, p.polrelid)), 'public.', ''), '\s+', '', 'g') = v_rule
              and p.polwithcheck is null);
  if v_bad is not null then
    raise exception 'P2: email_log carries a policy this migration does not know, so it changes nothing: %', v_bad;
  end if;
end
$pre$;

-- 1. Members read the history. They do not write it.
revoke all privileges on table public.email_log from public, anon, authenticated;
grant select on table public.email_log to authenticated;

-- 2. And no policy admits a write, whatever a later grant says.
drop policy if exists tenant_company_access on public.email_log;
drop policy if exists email_log_tenant_read on public.email_log;
create policy email_log_tenant_read
  on public.email_log
  for select
  to authenticated
  using (company_id in (select public.auth_company_ids()));
alter table public.email_log enable row level security;

-- 3. Said where the next person will read it.
comment on table public.email_log is
  'The email history: one row for every email the app sent or tried to send, per address. Members of the company read it. Only log_email() and the server (service_role) write it: since 20261224000002 authenticated holds SELECT alone. Never grant INSERT, UPDATE or DELETE back to authenticated or anon; due dates and the order Activity are read from these rows.';
comment on policy email_log_tenant_read on public.email_log is
  'A member reads their own company''s email history. There is deliberately no INSERT, UPDATE or DELETE policy: rows are written by log_email() and by service_role, which this does not bind.';

-- 4. Postconditions. Catalog reads only, under the lock step 2 took.
do $verify$
declare
  v_tbl  regclass     := 'public.email_log'::regclass;
  v_fn   regprocedure := 'public.log_email(text, text, text, text, text, text, text, text, jsonb, text)'::regprocedure;
  v_rule text         := '(company_idin(selectauth_company_ids()asauth_company_ids))';
  v_bad  text;
  v_n    int;
begin
  -- V1. Nobody signed in as a member, and nobody signed out, can write the table or a
  --     column of it, and nobody signed out can read it. has_table_privilege reads the
  --     grants as Postgres will, public's included; has_any_column_privilege adds a
  --     grant made on a single column.
  select string_agg(w.who || ' ' || w.priv, ', ' order by w.who, w.priv)
    into v_bad
    from (
      select r.who, p.priv
        from (values ('authenticated'), ('anon'), ('public')) r(who)
       cross join (values ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'),
                          ('REFERENCES'), ('TRIGGER'), ('MAINTAIN')) p(priv)
       where has_table_privilege(r.who, v_tbl, p.priv)
          or (p.priv in ('INSERT', 'UPDATE', 'REFERENCES')
              and has_any_column_privilege(r.who, v_tbl, p.priv))
      union all
      select r.who, 'SELECT'
        from (values ('anon'), ('public')) r(who)
       where has_any_column_privilege(r.who, v_tbl, 'SELECT')
    ) w;
  if v_bad is not null then
    raise exception 'V1: the email history can still be written, or read signed out: %', v_bad;
  end if;

  -- V2. A member still reads it, or the order page, the customer page, the bell and the
  --     reminders report all go blank.
  if not has_table_privilege('authenticated', v_tbl, 'SELECT') then
    raise exception 'V2: authenticated can no longer read email_log';
  end if;

  -- V3. Row level security is on, and the one policy is the read.
  if not (select c.relrowsecurity from pg_class c where c.oid = v_tbl) then
    raise exception 'V3: row level security is off on email_log, so every member would read every company''s history';
  end if;
  select count(*),
         string_agg(format('%s (%s)', p.polname, p.polcmd), ', ' order by p.polname)
           filter (where not (p.polname = 'email_log_tenant_read'
                              and p.polcmd = 'r'
                              and p.polpermissive
                              and p.polroles = array['authenticated'::regrole::oid]
                              and regexp_replace(replace(lower(pg_get_expr(p.polqual, p.polrelid)), 'public.', ''), '\s+', '', 'g') = v_rule
                              and p.polwithcheck is null))
    into v_n, v_bad
    from pg_policy p
   where p.polrelid = v_tbl;
  if v_n <> 1 or v_bad is not null then
    raise exception 'V3: email_log must carry exactly one policy, email_log_tenant_read FOR SELECT to authenticated on the company rule. Found % in all; not that one: %', v_n, coalesce(v_bad, 'none');
  end if;

  -- V4. The writers that stay still write, and the sender guard is still there.
  if not exists (
       select 1
         from pg_proc p
         join pg_roles r on r.oid = p.proowner
         join pg_class c on c.oid = v_tbl
        where p.oid = v_fn
          and p.prosecdef
          and has_table_privilege(p.proowner, c.oid, 'INSERT')
          and (r.rolsuper or r.rolbypassrls
               or (c.relowner = p.proowner and not c.relforcerowsecurity))) then
    raise exception 'V4: log_email can no longer write email_log';
  end if;
  if not has_function_privilege('authenticated', v_fn, 'execute')
     or not has_function_privilege('service_role', v_fn, 'execute')
     or has_function_privilege('anon', v_fn, 'execute')
     or has_function_privilege('public', v_fn, 'execute') then
    raise exception 'V4: log_email must be executable by authenticated and service_role, and by neither anon nor public';
  end if;
  if not exists (select 1 from pg_roles r where r.rolname = 'service_role' and r.rolbypassrls)
     or not has_table_privilege('service_role', v_tbl, 'SELECT')
     or not has_table_privilege('service_role', v_tbl, 'INSERT')
     or not has_table_privilege('service_role', v_tbl, 'UPDATE') then
    raise exception 'V4: service_role can no longer read, insert into or update email_log, so the provider''s webhook would stop';
  end if;
  if not exists (select 1 from pg_trigger t
                  where t.tgrelid = v_tbl
                    and t.tgname = 'zzz_guard_email_log_actor'
                    and t.tgenabled = 'O') then
    raise exception 'V4: zzz_guard_email_log_actor is missing or disabled';
  end if;

  raise notice 'email_log: members read it, and only log_email and the service role write it';
end
$verify$;

commit;
