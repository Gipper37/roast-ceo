-- an email in the history names who sent it
--
-- WHAT WAS WRONG
--  email_log says what was emailed, to whom and how it went, but not who sent it. Its rows
--  are written two ways: by the member's own client, which RLS admits for any company the
--  member belongs to, and by the server on the service role. Neither names a person, so
--  an order's email history cannot say who emailed the invoice, and at a terminal the
--  JWT is the machine's, not the person PIN'd in.
--
-- WHAT THIS DOES
--  1. email_log gains actor_team_member_id, actor_label and actor_via, the three columns
--     order_activity names its actor with, nullable with no default. Every row already
--     there keeps NULL: who sent it was never recorded, and nothing here guesses.
--  2. log_email(company, event type, to, status, customer, subject, provider id, error,
--     metadata, on behalf of) inserts one email_log row and returns its id. It is
--     security definer with its search_path pinned, so email_log's RLS policy does not
--     apply inside it, and it checks the company itself:
--     - A person (a JWT that names a user): only for a company they belong to
--       (auth_company_ids(), the policy's own rule), else 42501. A shop customer's session
--       has no team row, so it is refused. The sender is order_activity_actor(): the
--       person PIN'd in at a terminal first, else the signed-in team member, exactly as an
--       order's Activity names them. That names a login by its earliest team row in any
--       company, so where the row it names is not in p_company_id (a person in two
--       companies, a support session) the sender is the caller's own row in
--       p_company_id, via login. p_on_behalf_of is ignored: a person cannot name
--       someone else.
--     - A session on the authenticated role that names no user is refused 42501.
--     - The server (the service role, or no JWT at all, as cron and migrations run): any
--       company. The sender is p_on_behalf_of when it is given, which must be a team
--       member of p_company_id (else 22023), named as they are now, with via 'server';
--       otherwise what order_activity_actor() answers with no JWT, System.
--     status must pass email_log_status_check (23514) and sent_at takes its default,
--     now(). email_log's own triggers still run on the insert: the demo guard reads the
--     JWT, so a demo company's row is still refused to a person.
--  3. EXECUTE is revoked from public and anon and granted to authenticated and
--     service_role. email_log's table privileges and email_log_status_check are not
--     touched: members keep inserting directly until the app writes only through
--     log_email, and the revoke ships in a later release.
--  4. Until that revoke, the table grant would let a member write the three columns
--     themselves: insert a row naming someone else, or rewrite who sent an email already
--     in the history. zzz_guard_email_log_actor, a security invoker trigger before an
--     insert or an update of any of the three, refuses that (42501) when the writer's role
--     is authenticated or anon and an insert sets one non-null or an update changes one.
--     Inside log_email the writer is its owner, postgres, so log_email still names the
--     sender; the service role (the provider webhook's status update) is not a member's
--     role. A member's direct insert naming no one, and an update leaving the three as they
--     were, still work.
--  ADD COLUMN holds ACCESS EXCLUSIVE on email_log until COMMIT; what follows it is the
--  functions, the trigger, grants, comments and catalog reads. No statement reads or
--  writes a row.
--
-- HOW IT IS PROVED
--  E1 below: the three columns, text and nullable with no default; log_email security
--  definer, returning uuid, with its search_path pinned; EXECUTE for authenticated and
--  service_role and none for public or anon, read from the function's own grants; and
--  email_log's grants and email_log_status_check as step 0 recorded them before any
--  change, so it never asserts a grant this file does not make; and the actor guard, an
--  enabled BEFORE INSERT OR UPDATE OF the three columns FOR EACH ROW trigger whose
--  function is security invoker. Each of these 13 edits raises E1: the function made
--  invoker; its search_path removed; EXECUTE granted to public, or to anon; service_role's
--  revoked; a column given a default, or typed varchar; INSERT on email_log revoked from
--  authenticated; the status rule widened; the guard made security definer (it would read
--  postgres for every writer and refuse no one); the guard on INSERT only; the guard
--  AFTER; the guard created under another name.
--  On prod's schema the default privileges already give a new function EXECUTE for
--  authenticated and service_role and none for public or anon, so the revokes and the
--  grant restate them and the file does not depend on them. Step 0 refuses to run before
--  20261213000002, which made order_activity_actor read the service role as System.
--  Tested 2026-12-14 on a copy of the prod-schema template with 20261213000001-04 and
--  20261214000002 before it, each case in a transaction that rolled back: a manager of A
--  logs for A and is named, login, sent now; the same manager logging for B is refused
--  42501 and nothing is written for B; a shop customer's session (a user with no team
--  row) is refused 42501; the authenticated role with no user is refused 42501; the
--  service role naming no one logs System, and naming AR A of A logs AR A via server; the
--  service role naming B's manager on an email for A is refused 22023 (for B it names
--  him); no JWT at all logs System; at company A's terminal with AR A PIN'd in, AR A is
--  named via terminal (signed out, the terminal's own login is); a manager passing
--  p_on_behalf_of is still named as themselves; a status outside the rule is refused
--  23514; a member's direct insert still works, naming no one. 14 checks and 2 controls,
--  all as expected. Each of these edits fails its case: the company check removed (A logs
--  for B, and the shop customer logs), the on-behalf company check removed, the sender
--  read from the login alone (the terminal's machine is named, not AR A), a person's
--  p_on_behalf_of honoured, the authenticated-without-user refusal removed.
--  The actor guard, same copy: a manager's direct insert naming Admin A is refused 42501
--  and writes nothing; one naming no one still works; a manager's update of the sender on
--  an email log_email logged is refused 42501 and the row still names the sender; an
--  update that sets the three to what they were, and one of the status alone, still work;
--  the service role's status update (the provider webhook) works; log_email still names
--  the manager, the terminal's PIN'd-in person and the server's named person. Without the
--  trigger the insert and the update both succeed, so both cases fail.
--  A manager of A given a later team row in B, logging for B, is named by the B row
--  (before this check, by A's team member id on B's email); logging for A still names
--  the A row; the terminal still names AR A. Without the check B's case fails. With
--  these, 21 checks and 4 controls, all as expected, after all six files in version order.
--  Rehearsed 2026-12-14 twice from scratch on copies of the prod-schema template, last in
--  version order after the other five, as postgres with ON_ERROR_STOP: exit 0 and one
--  COMMIT on each file. Locks, read per statement: ACCESS EXCLUSIVE on email_log from the
--  ALTER to COMMIT, and no statement under it reads or writes a row.
--
-- ROLLBACK (no down file; never edit this once applied):
--  After the app stops calling it and reading the columns:
--    drop function public.log_email(text, text, text, text, text, text, text, text, jsonb, text);
--    drop trigger zzz_guard_email_log_actor on public.email_log;
--    drop function public.guard_email_log_actor();
--    alter table public.email_log drop column actor_via, drop column actor_label,
--      drop column actor_team_member_id;

begin;
set local lock_timeout = '3s';

-- 0. Preconditions, and email_log's grants and status rule as they stand, so E1 can prove
--    this file left both alone.
do $pre$
begin
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'email_log'
                and column_name in ('actor_team_member_id', 'actor_label', 'actor_via')) then
    raise exception 'a column this migration adds already exists';
  end if;
  if to_regprocedure('public.log_email(text, text, text, text, text, text, text, text, jsonb, text)') is not null then
    raise exception 'log_email already exists';
  end if;
  if to_regprocedure('public.order_activity_actor()') is null
     or to_regprocedure('public.auth_company_ids()') is null then
    raise exception 'log_email names its sender with order_activity_actor() and checks the company with auth_company_ids()';
  end if;
  -- The service role reads System only after 20261213000002 set it aside; before it, a
  -- server call naming no one would be logged as a signed-in user.
  if (select (length(p.prosrc) - length(replace(p.prosrc, v.anchor, ''))) / length(v.anchor)
        from pg_proc p,
             (values ('if v_claims is not null and coalesce(v_claims ->> ''role'', '''') <> ''service_role'' then')) v(anchor)
       where p.oid = 'public.order_activity_actor()'::regprocedure) is distinct from 1 then
    raise exception 'order_activity_actor does not read the service role as System: 20261213000002 first';
  end if;
  perform set_config('strata.f3_email_log_acl',
                     coalesce((select c.relacl::text from pg_class c where c.oid = 'public.email_log'::regclass), 'default'),
                     true);
  perform set_config('strata.f3_status_check',
                     coalesce((select pg_get_constraintdef(c.oid) from pg_constraint c
                                where c.conrelid = 'public.email_log'::regclass
                                  and c.conname = 'email_log_status_check'), 'missing'),
                     true);
end
$pre$;

-- 1. Who sent it. Metadata only: no default, so no row is rewritten or read.
alter table public.email_log
  add column actor_team_member_id text,
  add column actor_label          text,
  add column actor_via            text;
comment on column public.email_log.actor_team_member_id is
  'The team member who sent this email, as log_email named them: the person PIN''d in at a terminal, the signed-in member, or the person the server sent it for. NULL: the system sent it, or the row was logged before 20261214000003.';
comment on column public.email_log.actor_label is
  'The sender''s name as it was when the email was logged. Never recomputed. NULL on rows logged before 20261214000003.';
comment on column public.email_log.actor_via is
  'terminal = the person PIN''d in at a terminal, login = a signed-in member, server = the server''s own connection naming the person it sent this for, system = no JWT and no person named (cron, imports, psql), unknown = the sender lookup failed and the email was logged anyway. NULL on rows logged before 20261214000003.';

-- 1b. Only log_email and the server name a sender. Security invoker on purpose: inside
--     log_email (a definer owned by postgres) current_user is postgres, and the service
--     role is not a member's role, so only a member's own insert or update reaches the raise.
create function public.guard_email_log_actor()
returns trigger
language plpgsql
security invoker
set search_path to 'public', 'pg_temp'
as $$
begin
  -- Reads: current_user and the row's three actor columns. Writes: nothing.
  if current_user in ('authenticated', 'anon') then
    if tg_op = 'INSERT' then
      if new.actor_team_member_id is not null or new.actor_label is not null or new.actor_via is not null then
        raise exception 'Who sent an email is recorded by the app, not written directly.'
          using errcode = '42501';
      end if;
    elsif (new.actor_team_member_id, new.actor_label, new.actor_via)
          is distinct from (old.actor_team_member_id, old.actor_label, old.actor_via) then
      raise exception 'Who sent an email cannot be changed.'
        using errcode = '42501';
    end if;
  end if;
  return new;
end
$$;
revoke all on function public.guard_email_log_actor() from public;
revoke all on function public.guard_email_log_actor() from anon;
comment on function public.guard_email_log_actor() is
  'zzz_guard_email_log_actor: refuses (42501) a member''s or anon''s insert into email_log that names a sender, or update that changes one. log_email (a definer) and the service role pass.';
create trigger zzz_guard_email_log_actor
  before insert or update of actor_team_member_id, actor_label, actor_via on public.email_log
  for each row execute function public.guard_email_log_actor();

-- 2. The writer that names the sender.
create function public.log_email(
  p_company_id        text,
  p_event_type        text,
  p_to_email          text,
  p_status            text,
  p_customer_id       text  default null,
  p_subject           text  default null,
  p_resend_message_id text  default null,
  p_error_message     text  default null,
  p_metadata          jsonb default '{}'::jsonb,
  p_on_behalf_of      text  default null
)
returns uuid
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $$
declare
  -- Reads: auth.uid(), the session's role, auth_company_ids(), order_activity_actor();
  --   with no person, the team row named by p_on_behalf_of in p_company_id.
  -- Writes: one email_log row.
  v_uid   uuid := auth.uid();
  v_actor record;
  v_id    uuid;
begin
  if v_uid is not null then
    -- A person. RLS does not apply inside a definer, so this is email_log's policy, here.
    if p_company_id is null
       or not exists (select 1 from public.auth_company_ids() c(company_id)
                       where c.company_id = p_company_id) then
      raise exception 'An email can only be logged for your own company.'
        using errcode = '42501';
    end if;
    select a.team_member_id, a.label, a.via into v_actor
      from public.order_activity_actor() a
     limit 1;
    -- order_activity_actor() names a login by its earliest team row in any company. A
    -- person in two companies (or a support session in a client's) is named on this
    -- company's email by their own row here, the one auth_company_ids() admitted, never by
    -- another company's id, which this company cannot see.
    if v_actor.team_member_id is not null
       and not exists (select 1 from public.team t
                        where t.team_member_id = v_actor.team_member_id
                          and t.company_id = p_company_id) then
      select t.team_member_id,
             coalesce(nullif(t.name, ''), 'Someone at a terminal') as label,
             'login'::text as via
        into v_actor
        from public.team t
       where t.auth_user_id = v_uid
         and t.company_id = p_company_id
         and coalesce(t.is_active, true)
         and (t.session_expires_at is null or t.session_expires_at > now())
       order by t.created_at
       limit 1;
      if not found then
        raise exception 'An email can only be logged for your own company.'
          using errcode = '42501';
      end if;
    end if;
  elsif current_setting('role', true) in ('authenticated', 'anon') then
    -- A member's role with no user in its JWT is no one this can name or scope.
    raise exception 'An email can only be logged by a signed-in team member or the server.'
      using errcode = '42501';
  elsif p_on_behalf_of is not null then
    -- The server, sending for a person it names.
    select t.team_member_id,
           coalesce(nullif(t.name, ''), nullif(t.email, ''), 'A team member') as label,
           'server'::text as via
      into v_actor
      from public.team t
     where t.team_member_id = p_on_behalf_of
       and t.company_id = p_company_id;
    if not found then
      raise exception 'log_email: % is not a team member of %', p_on_behalf_of, coalesce(p_company_id, 'no company')
        using errcode = '22023';
    end if;
  else
    -- The server, for no one in particular: System.
    select a.team_member_id, a.label, a.via into v_actor
      from public.order_activity_actor() a
     limit 1;
  end if;

  insert into public.email_log (company_id, customer_id, event_type, to_email, subject,
                                resend_message_id, status, error_message, metadata,
                                actor_team_member_id, actor_label, actor_via)
  values (p_company_id, p_customer_id, p_event_type, p_to_email, p_subject,
          p_resend_message_id, p_status, p_error_message, p_metadata,
          v_actor.team_member_id, v_actor.label, v_actor.via)
  returning email_log_id into v_id;
  return v_id;
end
$$;
revoke all on function public.log_email(text, text, text, text, text, text, text, text, jsonb, text) from public;
revoke all on function public.log_email(text, text, text, text, text, text, text, text, jsonb, text) from anon;
grant execute on function public.log_email(text, text, text, text, text, text, text, text, jsonb, text)
  to authenticated, service_role;
comment on function public.log_email(text, text, text, text, text, text, text, text, jsonb, text) is
  'Logs one email in email_log and returns its id, naming who sent it. A person only for their own company (42501), named by order_activity_actor() (the PIN''d-in person first). The server for any company, naming p_on_behalf_of (a team member of that company, else 22023) or System.';

-- 3. Postconditions. Catalog reads only, under the lock step 1 took.
do $verify_catalog$
declare
  v_fn regprocedure := 'public.log_email(text, text, text, text, text, text, text, text, jsonb, text)'::regprocedure;
begin
  -- E1. The three columns, text and nullable with no default (so every row already there
  --     reads NULL); the function, security definer with its search_path pinned,
  --     returning uuid; EXECUTE for authenticated and service_role and no grant to public
  --     or anon; and email_log's own grants and status rule exactly as step 0 recorded
  --     them. Raises if a column is missing, mistyped or given a default, if the function
  --     is made invoker or loses its search_path, if its revokes or grants are dropped,
  --     or if this file changes a privilege on email_log or its status rule.
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'email_log'
         and column_name in ('actor_team_member_id', 'actor_label', 'actor_via')
         and data_type = 'text' and is_nullable = 'YES' and column_default is null) <> 3 then
    raise exception 'E1: the email_log actor columns are missing, mistyped or defaulted';
  end if;
  if not exists (select 1 from pg_proc p
                  where p.oid = v_fn
                    and p.prosecdef
                    and p.prorettype = 'uuid'::regtype
                    and p.proconfig = array['search_path=public, pg_temp']) then
    raise exception 'E1: log_email is not a security definer returning uuid with its search_path pinned';
  end if;
  if exists (select 1 from pg_proc p, aclexplode(p.proacl) a
              where p.oid = v_fn
                and a.privilege_type = 'EXECUTE'
                and (a.grantee = 0 or a.grantee = 'anon'::regrole))
     or (select p.proacl from pg_proc p where p.oid = v_fn) is null
     or not has_function_privilege('authenticated', v_fn, 'execute')
     or not has_function_privilege('service_role', v_fn, 'execute') then
    raise exception 'E1: log_email is executable by public or anon, or not by authenticated and service_role';
  end if;
  if coalesce((select c.relacl::text from pg_class c where c.oid = 'public.email_log'::regclass), 'default')
       is distinct from current_setting('strata.f3_email_log_acl', true)
     or coalesce((select pg_get_constraintdef(c.oid) from pg_constraint c
                   where c.conrelid = 'public.email_log'::regclass
                     and c.conname = 'email_log_status_check'), 'missing')
       is distinct from current_setting('strata.f3_status_check', true)
     or current_setting('strata.f3_email_log_acl', true) is null then
    raise exception 'E1: this file changed email_log''s grants or its status rule, which ship in a later release';
  end if;
  -- The actor guard: enabled, BEFORE, FOR EACH ROW, on INSERT and on UPDATE OF exactly the
  -- three columns, its function security invoker (a definer reads postgres for every
  -- writer and refuses no one).
  if not exists (
       select 1 from pg_trigger t join pg_proc p on p.oid = t.tgfoid
        where t.tgrelid = 'public.email_log'::regclass
          and t.tgname = 'zzz_guard_email_log_actor'
          and t.tgenabled = 'O'
          and p.oid = 'public.guard_email_log_actor()'::regprocedure
          and not p.prosecdef
          -- row (1), before (2), insert (4), update (16); not delete (8), truncate (32), instead (64)
          and (t.tgtype & 127) = (1 | 2 | 4 | 16)
          and (select array_agg(a.attname::text order by a.attname::text)
                 from unnest(t.tgattr::int2[]) k(attnum)
                 join pg_attribute a on a.attrelid = t.tgrelid and a.attnum = k.attnum)
              = array['actor_label', 'actor_team_member_id', 'actor_via']) then
    raise exception 'E1: zzz_guard_email_log_actor is missing, disabled, not BEFORE INSERT OR UPDATE OF the three actor columns, or its function is a definer';
  end if;
end
$verify_catalog$;

notify pgrst, 'reload schema';

commit;
