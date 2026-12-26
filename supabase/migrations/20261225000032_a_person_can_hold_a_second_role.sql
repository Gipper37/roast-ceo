-- a person can hold a second role (f32)
--
-- WHAT WAS WRONG
--  A person has one row in team, and that row holds one role. So nobody could be, say, a
--  manager at the roastery and a barista at the cafe. An invitation to somebody already on
--  the team is refused, so there was no way round it. The cafe screens wait on this.
--
-- WHY NOT A SECOND TEAM ROW
--  auth_has_permission already adds up every active team row, so a second row would pass
--  the gate. But the app and most of the database take ONE row as the person: seats are
--  counted by row, PINs, shifts and pickers hang off a row, and deactivating one row would
--  leave the other still signing in. Prod, read-only, 2026-12-25: all 14 logins with an
--  active row have exactly one. This keeps that true.
--
-- WHAT THIS DOES
--  1. team_extra_role: the roles a person holds besides the main one on their team row,
--     each at one facility. The facility is there because the cafe is a facility of its
--     own; no permission is narrowed by it, because no permission is per facility today.
--  2. auth_has_permission grants a key when the main role OR an extra role grants it. The
--     same goes for the person PIN'd in at a shared terminal. Plan, module and terminal
--     rules are untouched, and the terminal login's own role is still the ceiling.
--  3. add_team_extra_role and remove_team_extra_role are the only way in or out. Both ask
--     for team.role_edit, the key that already governs changing a role, and refuse:
--       anyone at or above your own role, and any role at or above your own;
--       yourself, unless you are a company admin, who already holds every key;
--       Company Admin and Facility Admin, which are only ever a main role;
--       a role more senior than the person's main role, so the main role stays the one
--       the seniority rules (auth_role_rank, guard_team_privileged_columns) can go by;
--       a shared terminal, which is a machine and not a person.
--  4. Changing the main role removes an extra role it now equals or that outranks it, so
--     moving somebody down cannot leave the stronger role behind. Moving a person to
--     another company, or making the login a terminal, removes all of them.
--  Deactivating the person ends every role at once: the gate still reads the team row first.
--
-- WHAT THIS DOES NOT CHANGE
--  Nobody holds an extra role when this is applied, so nobody gains or loses anything.
--  The cafe roles are not here: they come with the cafe itself. Any role in user_roles
--  works, so they need nothing more from this file. role_rank() reads a role it does not
--  know as the most junior, which is right for them.
--
-- ORDER. This goes first. The app that ships with it reads team_extra_role; the app live
--  today does not know the table and works with this applied.
--
-- HOW IT IS PROVED
--  P1 pins auth_has_permission by md5(pg_get_functiondef), read from prod and from staging
--  2026-12-25, the same on both. No migration waiting to be applied rewrites it.
--  V1 raises unless both pieces are in it exactly once.
--  V2 raises unless taking them out gives the text P1 found, byte for byte.
--  V3 raises unless security, search_path, owner, volatility and grants are unchanged.
--  V4 raises unless the table has row security on, one read policy, no client write, and
--  its triggers, and unless the two functions are closed to anon.
--  Rehearsed 2026-12-25 on a throwaway local Postgres 17 holding prod's exact text of the
--  gate (md5 matched) and of every function it and this file call, prod's own role, plan
--  and permission catalog, and stub tables. With nobody holding an extra role, all 1,192
--  answers (149 keys, 8 logins) were the same before and after. Then, as the authenticated
--  role: an extra role granted its own keys and no others, in that company only; a PIN'd-in
--  person's extra role counted at the terminal; every refusal listed above was refused in
--  its own words; a direct insert or delete was refused; another company saw no rows;
--  deactivating ended it; moving a roastmaster to staff took two extra roles away and kept
--  the accounting one; each change was in config_audit_log. A second run refuses at P1.
--  50,000 gate calls took 1.3 s against 0.9 s, about 0.01 ms more each.
--  Not run on staging: the real column grants on team and the app reading the table
--  through PostgREST are for the rehearsal there.
--
-- ROLLBACK (no down file; never edit this once applied): put back auth_has_permission with
--  the two pieces taken out, then drop trg_trim_extra_roles on team, trim_extra_roles(),
--  the two functions and, once no live app reads it, the table.

begin;
set local lock_timeout = '5s';

-- P1. The gate is the text this derives from. Records its attributes.
do $pre$
declare
  v_fn  constant regprocedure := to_regprocedure('public.auth_has_permission(text,text)');
  v_md5 text;
begin
  if v_fn is null then
    raise exception 'P1: auth_has_permission(text,text) is missing';
  end if;
  v_md5 := md5(pg_get_functiondef(v_fn));
  if v_md5 is distinct from '90b7302452fd831824dd073b0a7f7aa2' then
    raise exception 'P1: auth_has_permission is not the text this migration derives from (md5 %)', v_md5;
  end if;
  if to_regclass('public.team_extra_role') is not null then
    raise exception 'P1: team_extra_role already exists';
  end if;
  perform set_config('strata.f32_attrs',
                     (select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                                       p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
                        from pg_proc p where p.oid = v_fn),
                     true);
end
$pre$;

-- 1. The roles a person holds besides the main one.
create table public.team_extra_role (
  team_member_id text not null references public.team(team_member_id) on delete cascade,
  role_id        text not null references public.user_roles(role_id),
  facility_id    text not null references public.facilities(facility_id),
  company_id     text not null references public.companies(company_id),
  created_at     timestamp with time zone not null default now(),
  created_by     text,
  primary key (team_member_id, role_id)
);

create index idx_team_extra_role_company on public.team_extra_role (company_id);

comment on table public.team_extra_role is
  'Roles a person holds besides the main one in team.role, each at one facility. A person keeps ONE team row; auth_has_permission adds these to it. Written only by add_team_extra_role and remove_team_extra_role.';
comment on column public.team_extra_role.facility_id is
  'Where the person does this job. It says which facility the role is for; it does not narrow what the role may do.';

alter table public.team_extra_role enable row level security;
revoke all on public.team_extra_role from public, anon, authenticated;
grant select on public.team_extra_role to authenticated;
grant all on public.team_extra_role to service_role;

create policy team_extra_role_read on public.team_extra_role
  for select to authenticated
  using (company_id in (select public.auth_company_ids()));

create trigger trg_config_audit
  after insert or delete or update on public.team_extra_role
  for each row execute function public.config_audit_row('role_id,facility_id', 'team_member_id,role_id', '');

create trigger zzz_guard_demo_readonly
  before insert or delete or update on public.team_extra_role
  for each row execute function public.guard_demo_readonly();

-- 2. The permission gate counts them. Nothing else in it moves.
do $derive$
declare
  v_marks text[] := array[
    'on rp.role_id = t.role and rp.permission_id = p_permission_id and rp.granted',
    'on rp2.role_id = pinned.role' || chr(10)];
  v_adds  text[] := array[
    'on rp.role_id = any (array[t.role] || array('
      || 'select x.role_id from public.team_extra_role x where x.team_member_id = t.team_member_id))'
      || ' and rp.permission_id = p_permission_id and rp.granted',
    'on rp2.role_id = any (array[pinned.role] || array('
      || 'select x2.role_id from public.team_extra_role x2 where x2.team_member_id = pinned.team_member_id))'
      || chr(10)];
  v_def   text := pg_get_functiondef('public.auth_has_permission(text,text)'::regprocedure);
  v_hits  int;
  j       int;
begin
  for j in 1 .. 2 loop
    v_hits := (length(v_def) - length(replace(v_def, v_marks[j], ''))) / length(v_marks[j]);
    if v_hits <> 1 then
      raise exception 'auth_has_permission: marker % was found % times, expected exactly 1', j, v_hits;
    end if;
    v_def := replace(v_def, v_marks[j], v_adds[j]);
    -- the verify block takes exactly this text back out
    perform set_config('strata.f32_add' || j, v_adds[j], true);
    perform set_config('strata.f32_mark' || j, v_marks[j], true);
  end loop;
  execute v_def;
end
$derive$;

-- 3. The way in and the way out.
create function public.add_team_extra_role(p_team_member_id text, p_role text, p_facility_id text)
returns void
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_member public.team;
  v_actor  text;
  v_rank   int;
begin
  select * into v_member from public.team where team_member_id = p_team_member_id for update;
  -- The same answer for "no such person" and "not your company", so it tells nobody which.
  if v_member.team_member_id is null
     or not public.auth_has_permission('team.role_edit', v_member.company_id) then
    raise exception 'You do not have permission to change this person''s roles.'
      using errcode = 'insufficient_privilege';
  end if;
  if not coalesce(v_member.is_active, true) then
    raise exception 'This person is not active. Reactivate them first, then add the role.';
  end if;
  if v_member.is_terminal then
    raise exception 'This login is a shared terminal, not a person, so it cannot hold a second role.';
  end if;
  if v_member.login_kind = 'dev_session' then
    raise exception 'This is a STRATA support session, so it cannot hold a second role.';
  end if;
  if not exists (select 1 from public.user_roles r where r.role_id = p_role) then
    raise exception 'That role does not exist.';
  end if;
  if p_role in ('company_admin', 'facility_admin') then
    raise exception 'An admin role can only be somebody''s main role.';
  end if;
  if p_role = v_member.role then
    raise exception 'That is already this person''s main role.';
  end if;
  if exists (select 1 from public.team_extra_role x
              where x.team_member_id = p_team_member_id and x.role_id = p_role) then
    raise exception 'This person already has that role.';
  end if;
  if not exists (select 1 from public.facilities f
                  where f.facility_id = p_facility_id
                    and f.company_id = v_member.company_id
                    and coalesce(f.is_active, true)) then
    raise exception 'Pick one of your company''s active facilities for this role.';
  end if;

  -- Whom. A company admin already holds every key, so an extra role hands them nothing
  -- new; anybody else could use one to reach a key their own role was never given.
  -- At a terminal "yourself" is the person PIN'd in, not the login.
  v_rank := public.auth_role_rank(v_member.company_id);
  select a.team_member_id into v_actor from public.actor_at(now()) a limit 1;
  if v_rank > 0 then
    if v_member.auth_user_id = auth.uid() or v_member.team_member_id = v_actor then
      raise exception 'You cannot change your own roles. Ask a company admin.'
        using errcode = 'insufficient_privilege';
    end if;
    if public.role_rank(v_member.role) <= v_rank then
      raise exception 'You can only change the roles of someone below your own role.'
        using errcode = 'insufficient_privilege';
    end if;
  end if;
  if public.role_rank(p_role) <= v_rank then
    raise exception 'You can only give someone a role below your own.'
      using errcode = 'insufficient_privilege';
  end if;
  if public.role_rank(p_role) < public.role_rank(v_member.role) then
    raise exception 'That role is more senior than this person''s main role. Make it their main role, then add the other one here.';
  end if;

  insert into public.team_extra_role (team_member_id, role_id, facility_id, company_id, created_by)
  values (p_team_member_id, p_role, p_facility_id, v_member.company_id, coalesce(v_actor, auth.uid()::text));
end;
$function$;

create function public.remove_team_extra_role(p_team_member_id text, p_role text)
returns void
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  v_member public.team;
  v_rank   int;
begin
  select * into v_member from public.team where team_member_id = p_team_member_id for update;
  if v_member.team_member_id is null
     or not public.auth_has_permission('team.role_edit', v_member.company_id) then
    raise exception 'You do not have permission to change this person''s roles.'
      using errcode = 'insufficient_privilege';
  end if;
  v_rank := public.auth_role_rank(v_member.company_id);
  if v_rank > 0 and public.role_rank(v_member.role) <= v_rank then
    raise exception 'You can only change the roles of someone below your own role.'
      using errcode = 'insufficient_privilege';
  end if;
  delete from public.team_extra_role
   where team_member_id = p_team_member_id and role_id = p_role;
end;
$function$;

comment on function public.add_team_extra_role(text, text, text) is
  'Gives a person a second role at one facility. Needs team.role_edit, and follows the same seniority rules as changing a role.';
comment on function public.remove_team_extra_role(text, text) is
  'Takes a second role away. Needs team.role_edit.';

revoke all on function public.add_team_extra_role(text, text, text) from public, anon;
revoke all on function public.remove_team_extra_role(text, text) from public, anon;
grant execute on function public.add_team_extra_role(text, text, text) to authenticated, service_role;
grant execute on function public.remove_team_extra_role(text, text) to authenticated, service_role;

-- 4. The extra roles follow the main one. Definer, because a client cannot write the table.
create function public.trim_extra_roles()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
begin
  delete from public.team_extra_role x
   where x.team_member_id = new.team_member_id
     and (new.is_terminal
          or new.company_id is distinct from old.company_id
          or x.role_id = new.role
          or public.role_rank(x.role_id) < public.role_rank(new.role));
  return null;
end;
$function$;

comment on function public.trim_extra_roles() is
  'Removes an extra role the person''s main role now equals or no longer covers, and all of them when the login becomes a terminal or changes company.';

revoke all on function public.trim_extra_roles() from public, anon, authenticated;

create trigger trg_trim_extra_roles
  after update of role, company_id, is_terminal on public.team
  for each row
  when (new.role is distinct from old.role
        or new.company_id is distinct from old.company_id
        or new.is_terminal is distinct from old.is_terminal)
  execute function public.trim_extra_roles();

-- Verify, against the objects as they now stand.
do $verify$
declare
  v_fn     constant regprocedure := 'public.auth_has_permission(text,text)'::regprocedure;
  v_def    text := pg_get_functiondef(v_fn);
  v_add    text;
  v_before text := current_setting('strata.f32_attrs', true);
  v_after  text;
  v_n      int;
  j        int;
begin
  -- V1. Each piece is there once.
  for j in 1 .. 2 loop
    v_add := current_setting('strata.f32_add' || j, true);
    if coalesce(v_add, '') = '' then
      raise exception 'V1 control: piece % was never recorded, so V1 and V2 prove nothing', j;
    end if;
    v_n := (length(v_def) - length(replace(v_def, v_add, ''))) / length(v_add);
    if v_n <> 1 then
      raise exception 'V1: piece % is in auth_has_permission % times, expected 1', j, v_n;
    end if;
    v_def := replace(v_def, v_add, current_setting('strata.f32_mark' || j, true));
  end loop;

  -- V2. Nothing else moved.
  if md5(v_def) is distinct from '90b7302452fd831824dd073b0a7f7aa2' then
    raise exception 'V2: more than the two pieces changed in auth_has_permission';
  end if;

  -- V3. Attributes and grants unchanged.
  if coalesce(v_before, '') = '' then
    raise exception 'V3 control: the attributes were never recorded, so V3 proves nothing';
  end if;
  select concat_ws('|', p.prosecdef, coalesce(p.proconfig::text, 'null'),
                   p.proowner::regrole, p.provolatile, coalesce(p.proacl::text, 'default'))
    into v_after from pg_proc p where p.oid = v_fn;
  if v_after is distinct from v_before then
    raise exception 'V3: the rewrite changed security, search_path, owner, volatility or grants (was %, now %)',
      v_before, v_after;
  end if;

  -- V4. The table is read-only to clients, and the ways in are closed to anon.
  if not (select relrowsecurity from pg_class where oid = 'public.team_extra_role'::regclass) then
    raise exception 'V4: team_extra_role has no row security';
  end if;
  select count(*) into v_n from pg_policy where polrelid = 'public.team_extra_role'::regclass;
  if v_n <> 1 then
    raise exception 'V4: team_extra_role has % policies, expected 1', v_n;
  end if;
  if has_table_privilege('authenticated', 'public.team_extra_role', 'insert, update, delete, truncate')
     or has_table_privilege('anon', 'public.team_extra_role', 'select, insert, update, delete')
     or not has_table_privilege('authenticated', 'public.team_extra_role', 'select') then
    raise exception 'V4: the client grants on team_extra_role are not read-only for signed-in users and nothing for anon';
  end if;
  if has_function_privilege('anon', 'public.add_team_extra_role(text,text,text)', 'execute')
     or has_function_privilege('anon', 'public.remove_team_extra_role(text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.add_team_extra_role(text,text,text)', 'execute')
     or not has_function_privilege('authenticated', 'public.remove_team_extra_role(text,text)', 'execute') then
    raise exception 'V4: the grants on the two extra role functions are wrong';
  end if;
  select count(*) into v_n from pg_trigger
   where not tgisinternal and tgenabled = 'O'
     and ((tgrelid = 'public.team_extra_role'::regclass
           and tgname in ('trg_config_audit', 'zzz_guard_demo_readonly'))
          or (tgrelid = 'public.team'::regclass and tgname = 'trg_trim_extra_roles'));
  if v_n <> 3 then
    raise exception 'V4: % of the 3 triggers are in place', v_n;
  end if;

  raise notice 'a person can hold a second role; nobody holds one yet';
end
$verify$;

notify pgrst, 'reload schema';

commit;
