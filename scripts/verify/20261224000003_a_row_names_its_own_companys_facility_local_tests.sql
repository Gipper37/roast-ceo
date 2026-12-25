-- Local tests for 20261224000003_a_stock_count_or_a_roast_week_setting_can_only_name_its_own_companys_location.
--
-- NOT FOR PROD OR STAGING. This builds its own tables. Run it on a throwaway local
-- Postgres, in an empty database, from the repository root:
--
--   createdb cc2
--   psql -X -d cc2 -v ON_ERROR_STOP=1 \
--     -f scripts/verify/20261224000003_a_row_names_its_own_companys_facility_local_tests.sql
--
-- WHAT IT HOLDS
--  The four guarded tables with prod's columns, constraints, policies and triggers as
--  read on 2026-12-24, plus zzz_guard_demo_readonly on pack_stock_count (20261223000019,
--  not yet on prod). stock_count_attach, handle_new_record, handle_updated_record,
--  guard_demo_readonly and auth_company_ids are prod's text. Stubs: auth.uid() (reads
--  request.jwt.claims as Supabase's does), auth_has_permission (a grants table),
--  auth_is_demo_only (false), roast_plan_touch, pack_stock_count_grind_guard and
--  trg_sync_day_of_week_company (pass the row through). Other tables hold only the
--  columns a foreign key or a policy reads.
--
--  Two roasteries: Alpha (facility fac-alpha, member Ann) and Bravo (facility
--  fac-bravo, member Bob). Ann holds roast_stock.edit, pack.count and config.parameters
--  at Alpha only.
--
-- WHAT IT CHECKS
--  BEFORE the migration (the control: the gap is real)
--   C1  Ann saves a counted bin, a counted bag, a roast week reset day and a snapshot
--       week under Alpha's company and Bravo's facility. All four are saved.
--   C2  Bob cannot see any of them. A SECURITY DEFINER read by facility alone (the way
--       facility_week_starts reads the reset day) returns Ann's row for Bravo's facility.
--   C3  The daily job's upsert for that Bravo week lands on Ann's row, and Ann can then
--       read Bravo's figure.
--   C4  Ann saves a setting naming her own facility and no company (what the app's
--       unused setBackstockBufferPct would send): refused by the insert policy, since
--       no company is nobody's company.
--  The migration is then applied (its own P1 warns about the four rows; V1 to V4 pass).
--  AFTER
--   T1  Ann, the same four saves: each refused, 42501, "That facility is not part of
--       this company."
--   T2  Ann, her own facility: all four saved; the counted bin is attached to Alpha's
--       open count as before.
--   T3  Ann moves one of her own rows to Bravo's facility, on each table: refused.
--   T4  Ann changes a figure on her own rows (ids untouched): allowed.
--   T5  Ann saves a setting naming her facility and no company: saved under Alpha.
--   T6  Ann saves a setting naming Bravo's facility and no company: refused.
--   T7  Ann saves a company-wide setting (no facility): saved.
--   T8  Ann names Bravo's company and Bravo's facility: refused by the table's own
--       policy, as before.
--   T9  Bob, the mirror image: his own facility saved, Alpha's refused.
--   T10 The service role (no row level security): Alpha's company with Bravo's facility
--       refused on all four; a counted bin with no company saved under Bravo.
--   T11 The daily job's upsert for a Bravo week: inserted, then updated in place.
--   T12 The rows planted in C1 are still there, can have a figure changed and can be
--       deleted; moving one to a third pairing that does not match is refused.
--   T13 A snapshot week whose facility no longer exists: a figure can be changed, it
--       cannot be given to another company, and it can be deleted.
--   T14 Clearing the company on a snapshot week puts the facility's company back.
--   T15 Order of triggers on each table: the facility guard runs after every other
--       BEFORE trigger but zzz_guard_demo_readonly.
--
-- It ends with one line: ALL CHECKS PASSED. Any failed check raises and stops.

\set ON_ERROR_STOP on
set client_min_messages = warning;

-- An empty database only. A real one already has these, and this stops here.
do $$
begin
  if to_regclass('public.companies') is not null or to_regnamespace('auth') is not null then
    raise exception 'This is not an empty database. These tests build their own tables: run them on a throwaway local Postgres.';
  end if;
end $$;

-- ── Roles and auth ──────────────────────────────────────────────────────────
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;

create schema auth;
create function auth.uid() returns uuid language sql stable as $$
  select nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', '')::uuid
$$;
grant usage on schema auth to anon, authenticated, service_role;
grant usage on schema public to anon, authenticated, service_role;

-- ── Reference tables (only what a key or a policy reads) ────────────────────
create table public.companies (company_id text primary key, company_name text, is_demo boolean not null default false);
create table public.facilities (
  facility_id text primary key,
  company_id  text references public.companies(company_id) on delete cascade,
  facility_name text, time_zone text,
  constraint facilities_company_id_not_null check (company_id is not null),
  constraint facilities_facility_company_key unique (facility_id, company_id));
create table public.team (
  team_member_id text primary key, auth_user_id uuid, company_id text, facility_id text,
  role text, is_active boolean default true, session_expires_at timestamptz);
create table public.test_grants (auth_user_id uuid, permission_id text, company_id text);
create table public.standard_parameters (parameters_id text primary key, amount numeric, text_value text);
create table public.roast_recipes (recipe_id text primary key, company_id text);
create table public.coffee_inventory (origin_id text primary key, company_id text);
create table public.stock_types (stock_type_id text primary key);
create table public.products (product_id text primary key, company_id text);
create table public.pack_run (pack_run_id text primary key);

create function public.auth_company_ids() returns setof text
language sql stable security definer set search_path to 'public', 'pg_temp' as $function$
  SELECT company_id
  FROM public.team
  WHERE auth_user_id = auth.uid()
    AND COALESCE(is_active, true) = true
    AND company_id IS NOT NULL
    -- A support session stops granting the moment it expires. NULL is every
    -- ordinary membership, which never expires.
    AND (session_expires_at IS NULL OR session_expires_at > now());
$function$;

create function public.auth_has_permission(p_permission_id text, p_company_id text default null) returns boolean
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select exists (select 1 from public.test_grants g
                  where g.auth_user_id = auth.uid() and g.permission_id = p_permission_id
                    and (p_company_id is null or g.company_id = p_company_id));
$$;
create function public.auth_is_demo_only() returns boolean language sql stable as $$ select false $$;

alter table public.facilities enable row level security;
create policy facilities_tenant_read on public.facilities for select to authenticated
  using (company_id in (select public.auth_company_ids()));
grant select on public.facilities, public.companies to authenticated;
grant all on all tables in schema public to service_role;

-- ── Trigger functions: prod's text ──────────────────────────────────────────
create function public.handle_new_record() returns trigger language plpgsql as $function$
BEGIN
    IF NEW.created_at IS NULL THEN NEW.created_at := NOW(); END IF;
    IF NEW.updated_at IS NULL THEN NEW.updated_at := NOW(); END IF;
    -- Protect company_id on UPDATE (AppSheet wipeout fix).
    -- Wrapped in EXCEPTION for tables that don't have company_id.
    IF TG_OP = 'UPDATE' THEN
        BEGIN
            IF NEW.company_id IS NULL THEN
                NEW.company_id := OLD.company_id;
            END IF;
        EXCEPTION WHEN undefined_column THEN
            NULL;
        END;
    END IF;
    RETURN NEW;
END;
$function$;

create function public.handle_updated_record() returns trigger language plpgsql as $function$
BEGIN
    IF current_setting('app.skip_audit', TRUE) = 'true' THEN
        RETURN NEW;
    END IF;
    NEW.updated_at := NOW();
    BEGIN
        IF NEW.company_id IS NULL THEN
            NEW.company_id := OLD.company_id;
        END IF;
    EXCEPTION WHEN undefined_column THEN
        NULL;
    END;
    RETURN NEW;
END;
$function$;

create function public.stock_count_attach() returns trigger language plpgsql
set search_path to 'public', 'pg_temp' as $function$
begin
  -- Only a facility of the row's own company, read as the caller: a row
  -- naming another tenant's facility (which RLS lets through on company_id
  -- alone) must not hold that tenant's count lock (review, 2026-12-06).
  if new.facility_id is not null
     and exists (select 1 from public.facilities f
                  where f.facility_id = new.facility_id and f.company_id = new.company_id) then
    perform pg_advisory_xact_lock(hashtextextended('stock_count:' || new.facility_id, 0));
  end if;
  select sc.stock_count_id into new.stock_count_id
    from public.stock_count sc
   where sc.facility_id = new.facility_id
     and sc.company_id = new.company_id
     and sc.finished_at is null
     and sc.lapsed_at is null;
  -- Only a time the database defaulted (the transaction's start); a writer
  -- that gave its own time keeps it.
  if not coalesce(new.left_blank, false) then
    if tg_table_name = 'roast_stock_log' then
      if new.created_at = now() then
        new.created_at := clock_timestamp();
      end if;
    elsif new.counted_at = now() then
      new.counted_at := clock_timestamp();
    end if;
  end if;
  return new;
end
$function$;

create function public.guard_demo_readonly() returns trigger language plpgsql security definer
set search_path to 'public', 'pg_temp' as $function$
declare
  v_row     jsonb;
  v_company text;
  v_old     text;
begin
  -- No JWT: service role, cron, migrations. Already trusted; the reseed lives here.
  if auth.uid() is null then
    return case when tg_op = 'DELETE' then old else new end;
  end if;

  v_row     := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  v_company := v_row->>'company_id';
  v_old     := case when tg_op = 'UPDATE' then to_jsonb(old)->>'company_id' else null end;

  if tg_table_name = 'team' and tg_op = 'UPDATE'
     and (v_row->>'auth_user_id') = auth.uid()::text
     and not exists (
       select 1
         from jsonb_each(to_jsonb(new)) n
         join jsonb_each(to_jsonb(old)) o using (key)
        where n.value is distinct from o.value
          and key not in ('activity_last_seen_at', 'first_app_open_at', 'onboarding_completed',
                          'ui_hide_help', 'updated_at', 'updated_by')) then
    return new;
  end if;

  -- The caller: a person who belongs only to demo companies writes nothing.
  if public.auth_is_demo_only() then
    raise exception 'The demo is read-only. Start a free trial to make it yours.'
      using errcode = 'insufficient_privilege';
  end if;

  -- The row: a demo company's row is not written by anyone with a JWT.
  if (v_company is not null or v_old is not null) and exists (
    select 1 from public.companies c
     where c.is_demo
       and (c.company_id = v_company or c.company_id = v_old)
  ) then
    raise exception 'The demo is read-only. Start a free trial to make it yours.'
      using errcode = 'insufficient_privilege';
  end if;

  return case when tg_op = 'DELETE' then old else new end;
end;
$function$;

-- Stubs: these do not read or change the two ids.
create function public.roast_plan_touch() returns trigger language plpgsql as $$ begin return null; end $$;
create function public.pack_stock_count_grind_guard() returns trigger language plpgsql as $$ begin return new; end $$;
create function public.trg_sync_day_of_week_company() returns trigger language plpgsql as $$ begin return new; end $$;

-- ── stock_count (the count a typed row attaches to) ─────────────────────────
create table public.stock_count (
  stock_count_id uuid primary key default gen_random_uuid(),
  company_id  text not null references public.companies(company_id) on delete cascade,
  facility_id text not null references public.facilities(facility_id) on delete cascade,
  started_at timestamptz not null default now(), started_by text,
  finished_at timestamptz, finished_by text, reopened_at timestamptz, reopened_by text, lapsed_at timestamptz,
  constraint stock_count_finished_or_lapsed check (finished_at is null or lapsed_at is null));
alter table public.stock_count enable row level security;
create policy stock_count_read on public.stock_count for select to authenticated
  using (company_id in (select public.auth_company_ids()));
grant select on public.stock_count to authenticated;

-- ── The four tables, as on prod ─────────────────────────────────────────────
create table public.roast_stock_log (
  stock_log_id text primary key default (gen_random_uuid())::text,
  stock_type text not null references public.stock_types(stock_type_id),
  blend_id text references public.roast_recipes(recipe_id),
  origin_id text references public.coffee_inventory(origin_id),
  facility_id text not null,
  company_id text,
  lbs_in_stock numeric not null default 0,
  created_at timestamptz not null default now(), created_by text,
  updated_at timestamptz not null default now(), updated_by text,
  stock_count_id uuid references public.stock_count(stock_count_id) on delete set null,
  left_blank boolean not null default false,
  constraint roast_stock_log_ids_check check (
    (stock_type = 'blend' and blend_id is not null and origin_id is null)
    or (stock_type = 'origin' and origin_id is not null and blend_id is null)
    or (stock_type = 'component' and blend_id is not null and origin_id is not null)));
alter table public.roast_stock_log enable row level security;
create policy roast_stock_log_tenant_read on public.roast_stock_log for select to authenticated
  using (company_id in (select public.auth_company_ids()));
create policy roast_stock_log_write_insert on public.roast_stock_log for insert to authenticated
  with check ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('roast_stock.edit', company_id));
create policy roast_stock_log_write_update on public.roast_stock_log for update to authenticated
  using ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('roast_stock.edit', company_id))
  with check ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('roast_stock.edit', company_id));
create policy roast_stock_log_write_delete on public.roast_stock_log for delete to authenticated
  using ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('roast_stock.delete', company_id));
create trigger trg_audit_insert before insert on public.roast_stock_log for each row execute function public.handle_new_record();
create trigger trg_audit_update before update on public.roast_stock_log for each row execute function public.handle_updated_record();
create trigger trg_roast_stock_log_attach_count before insert on public.roast_stock_log for each row execute function public.stock_count_attach();
create trigger trg_roast_stock_log_roast_plan_dirty after insert or delete or update on public.roast_stock_log for each row execute function public.roast_plan_touch();
create trigger zzz_guard_demo_readonly before insert or delete or update on public.roast_stock_log for each row execute function public.guard_demo_readonly();

create table public.pack_stock_count (
  pack_stock_count_id uuid primary key default gen_random_uuid(),
  company_id text not null references public.companies(company_id) on delete cascade,
  facility_id text not null references public.facilities(facility_id) on delete cascade,
  pack_run_id text references public.pack_run(pack_run_id) on delete set null,
  counted_at timestamptz not null default now(),
  counted_bags numeric not null check (counted_bags >= 0),
  system_bags numeric not null,
  variance numeric generated always as (counted_bags - system_bags) stored,
  reason text, counted_by text,
  created_at timestamptz not null default now(),
  product_id text not null references public.products(product_id) on delete cascade,
  coffee_prep text,
  stock_count_id uuid references public.stock_count(stock_count_id) on delete set null,
  left_blank boolean not null default false,
  constraint pack_stock_count_reason_when_variance check (counted_bags = system_bags or (reason is not null and length(btrim(reason)) > 0)));
alter table public.pack_stock_count enable row level security;
create policy pack_stock_count_read on public.pack_stock_count for select
  using (company_id in (select public.auth_company_ids()));
create policy pack_stock_count_write on public.pack_stock_count for all
  using ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('pack.count', company_id))
  with check ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('pack.count', company_id));
create trigger trg_pack_stock_count_attach_count before insert on public.pack_stock_count for each row execute function public.stock_count_attach();
create trigger trg_pack_stock_count_grind_guard before insert or update of coffee_prep on public.pack_stock_count for each row execute function public.pack_stock_count_grind_guard();
create trigger trg_pack_stock_count_roast_plan_dirty after insert or delete or update on public.pack_stock_count for each row execute function public.roast_plan_touch();
create trigger zzz_guard_demo_readonly before insert or delete or update on public.pack_stock_count for each row execute function public.guard_demo_readonly();

create table public.company_parameters (
  id uuid primary key default gen_random_uuid(),
  company_id text not null references public.companies(company_id),
  parameter_id text references public.standard_parameters(parameters_id),
  value text, value_number numeric,
  created_at timestamptz default now(), updated_at timestamptz default now(),
  created_by text, updated_by text,
  facility_id text references public.facilities(facility_id),
  display_name text, day_of_week text,
  constraint company_parameters_company_facility_parameter_key unique (company_id, facility_id, parameter_id));
alter table public.company_parameters enable row level security;
create policy company_parameters_read on public.company_parameters for select to authenticated
  using (company_id in (select public.auth_company_ids()));
create policy company_parameters_insert on public.company_parameters for insert to authenticated
  with check ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('config.parameters', company_id));
create policy company_parameters_update on public.company_parameters for update to authenticated
  using ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('config.parameters', company_id))
  with check ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('config.parameters', company_id));
create policy company_parameters_delete on public.company_parameters for delete to authenticated
  using ((company_id in (select public.auth_company_ids())) and public.auth_has_permission('config.parameters', company_id));
create trigger trg_audit_insert before insert on public.company_parameters for each row execute function public.handle_new_record();
create trigger trg_audit_update before update on public.company_parameters for each row execute function public.handle_updated_record();
create trigger trg_company_parameters_roast_plan_dirty after insert or delete or update on public.company_parameters for each row execute function public.roast_plan_touch();
create trigger trg_sync_day_of_week_company before insert or update of day_of_week on public.company_parameters for each row execute function public.trg_sync_day_of_week_company();
create trigger zzz_guard_demo_readonly before insert or delete or update on public.company_parameters for each row execute function public.guard_demo_readonly();

create table public.weekly_roast_snapshot (
  snapshot_id uuid primary key default gen_random_uuid(),
  facility_id text not null,
  company_id text,
  week_start date not null,
  total_roasted numeric, total_roasted_green numeric, total_ordered_roasted numeric, total_ordered_green numeric,
  order_count integer, products_sold numeric, roast_count integer, roasting_hours numeric, capacity_pct numeric,
  batches_since_chaff integer,
  snapshotted_at timestamptz default now(), created_at timestamptz default now(),
  constraint weekly_roast_snapshot_facility_id_week_start_key unique (facility_id, week_start));
alter table public.weekly_roast_snapshot enable row level security;
create policy tenant_company_access on public.weekly_roast_snapshot for all to authenticated
  using (company_id in (select public.auth_company_ids()))
  with check (company_id in (select public.auth_company_ids()));
create trigger zzz_guard_demo_readonly before insert or delete or update on public.weekly_roast_snapshot for each row execute function public.guard_demo_readonly();

grant select, insert, update, delete on public.roast_stock_log, public.pack_stock_count,
  public.company_parameters, public.weekly_roast_snapshot to authenticated, service_role;

-- The way facility_week_starts reads the reset day: SECURITY DEFINER, by facility alone.
create function public.test_reset_days(p_facility_id text) returns setof integer
language sql stable security definer set search_path to 'public', 'pg_temp' as $$
  select cp.value_number::integer from company_parameters cp
   where cp.parameter_id = 'RF1iFWjOh7' and cp.facility_id = p_facility_id
   order by cp.value_number;
$$;
-- The daily job's save, as snapshot_roast_week writes it.
create function public.test_snapshot_week(p_facility_id text, p_company_id text, p_week_start date, p_total numeric)
returns void language plpgsql as $$
begin
  insert into public.weekly_roast_snapshot (facility_id, company_id, week_start, total_ordered_roasted)
  values (p_facility_id, p_company_id, p_week_start, p_total)
  on conflict (facility_id, week_start) do update set total_ordered_roasted = excluded.total_ordered_roasted;
end $$;

-- A check that a statement is refused the way the guard refuses.
create function public.test_refused(p_sql text, p_what text) returns void language plpgsql as $$
declare v_state text; v_msg text; v_ok boolean := false;
begin
  begin
    execute p_sql;
    v_ok := true;
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  end;
  if v_ok then raise exception 'FAILED %: it was saved', p_what; end if;
  if v_state is distinct from '42501' or v_msg is distinct from 'That facility is not part of this company.' then
    raise exception 'FAILED %: refused by something else (% %)', p_what, v_state, v_msg;
  end if;
end $$;
create function public.test_true(p_ok boolean, p_what text) returns void language plpgsql as $$
begin
  if p_ok is not true then raise exception 'FAILED %', p_what; end if;
end $$;
grant execute on all functions in schema public to authenticated, service_role;
grant all on all tables in schema public to service_role;

-- ── Two roasteries ──────────────────────────────────────────────────────────
insert into public.companies values ('co-alpha', 'Alpha Roasters'), ('co-bravo', 'Bravo Coffee');
insert into public.facilities values ('fac-alpha', 'co-alpha', 'Alpha', 'Pacific/Honolulu'), ('fac-bravo', 'co-bravo', 'Bravo', 'Pacific/Honolulu');
insert into public.team values
  ('tm-ann', '00000000-0000-0000-0000-00000000000a', 'co-alpha', 'fac-alpha', 'company_admin'),
  ('tm-bob', '00000000-0000-0000-0000-00000000000b', 'co-bravo', 'fac-bravo', 'company_admin');
insert into public.test_grants
  select u, k, c from (values ('00000000-0000-0000-0000-00000000000a'::uuid, 'co-alpha'), ('00000000-0000-0000-0000-00000000000b'::uuid, 'co-bravo')) m(u, c),
       unnest(array['roast_stock.edit', 'roast_stock.delete', 'pack.count', 'config.parameters']) k;
insert into public.standard_parameters values ('RF1iFWjOh7', 4, null), ('backstock_buffer_pct', 30, null);
insert into public.stock_types values ('blend'), ('origin'), ('component');
insert into public.roast_recipes values ('rec-alpha', 'co-alpha'), ('rec-bravo', 'co-bravo');
insert into public.products values ('prod-alpha', 'co-alpha'), ('prod-bravo', 'co-bravo');
insert into public.stock_count (company_id, facility_id, started_by) values ('co-alpha', 'fac-alpha', 'ann');
-- Bravo's own reset day (Thursday) and one of its finished weeks are already there.
insert into public.company_parameters (company_id, facility_id, parameter_id, value_number) values ('co-bravo', 'fac-bravo', 'RF1iFWjOh7', 4);

-- ════════════════════════════════════════════════════════════════════════════
-- BEFORE THE MIGRATION: the control
-- ════════════════════════════════════════════════════════════════════════════
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a","role":"authenticated"}', false);

-- C1. Ann, Alpha's company, Bravo's facility. All four are saved.
insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock, created_by) values ('blend', 'rec-bravo', 'fac-bravo', 'co-alpha', 999, 'ann before');
insert into public.pack_stock_count (company_id, facility_id, product_id, counted_bags, system_bags, counted_by) values ('co-alpha', 'fac-bravo', 'prod-bravo', 0, 0, 'ann before');
insert into public.company_parameters (company_id, facility_id, parameter_id, value_number, created_by) values ('co-alpha', 'fac-bravo', 'RF1iFWjOh7', 1, 'ann before');
insert into public.weekly_roast_snapshot (facility_id, company_id, week_start) values ('fac-bravo', 'co-alpha', date '2026-12-10');
select public.test_true((select count(*) from public.roast_stock_log where facility_id = 'fac-bravo') = 1
                    and (select count(*) from public.pack_stock_count where facility_id = 'fac-bravo') = 1
                    and (select count(*) from public.company_parameters where facility_id = 'fac-bravo') = 1
                    and (select count(*) from public.weekly_roast_snapshot where facility_id = 'fac-bravo') = 1,
                   'C1 control: before the migration all four rows against Bravo''s facility are saved');

-- C4. A setting with a facility and no company: the insert policy refuses it today.
do $$
declare v_state text; v_msg text;
begin
  begin
    insert into public.company_parameters (parameter_id, facility_id, value_number) values ('backstock_buffer_pct', 'fac-alpha', 25);
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  end;
  perform public.test_true(v_state = '42501' and v_msg like 'new row violates row-level security policy%',
                           'C4 control: before the migration a setting with no company is refused by the insert policy');
end $$;

-- C2. Bob sees none of them, but a read by facility alone does.
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b","role":"authenticated"}', false);
select public.test_true((select count(*) from public.roast_stock_log) = 0
                    and (select count(*) from public.pack_stock_count) = 0
                    and (select count(*) from public.company_parameters) = 1
                    and (select count(*) from public.weekly_roast_snapshot) = 0,
                   'C2 control: Bob cannot see the rows planted on his facility');
select public.test_true((select array_agg(d) from public.test_reset_days('fac-bravo') d) = array[1, 4],
                   'C2 control: a definer read by facility returns Ann''s reset day beside Bravo''s own');

-- C3. The daily job saves that Bravo week: it lands on Ann's row, and Ann reads it.
reset role;
select set_config('request.jwt.claims', '', false);
select public.test_snapshot_week('fac-bravo', 'co-bravo', date '2026-12-10', 4321);
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a","role":"authenticated"}', false);
select public.test_true((select total_ordered_roasted from public.weekly_roast_snapshot where facility_id = 'fac-bravo' and week_start = date '2026-12-10') = 4321,
                   'C3 control: Ann reads Bravo''s weekly figure from the row she planted');
reset role;
select set_config('request.jwt.claims', '', false);

-- A snapshot week whose facility has since been deleted, as 24 of prod's are.
insert into public.weekly_roast_snapshot (facility_id, company_id, week_start, roast_count) values ('fac-gone', 'co-alpha', date '2025-01-02', 3);

-- ════════════════════════════════════════════════════════════════════════════
-- THE MIGRATION
-- ════════════════════════════════════════════════════════════════════════════
\i supabase/migrations/20261224000003_a_stock_count_or_a_roast_week_setting_can_only_name_its_own_companys_location.sql

-- ════════════════════════════════════════════════════════════════════════════
-- AFTER
-- ════════════════════════════════════════════════════════════════════════════
set role authenticated;
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000a","role":"authenticated"}', false);

-- T1. Ann, the same four saves.
select public.test_refused($q$insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock) values ('blend', 'rec-bravo', 'fac-bravo', 'co-alpha', 999)$q$, 'T1 counted bin on Bravo''s facility');
select public.test_refused($q$insert into public.pack_stock_count (company_id, facility_id, product_id, counted_bags, system_bags) values ('co-alpha', 'fac-bravo', 'prod-bravo', 0, 0)$q$, 'T1 counted bag on Bravo''s facility');
select public.test_refused($q$insert into public.company_parameters (company_id, facility_id, parameter_id, value_number) values ('co-alpha', 'fac-bravo', 'backstock_buffer_pct', 1)$q$, 'T1 setting on Bravo''s facility');
select public.test_refused($q$insert into public.weekly_roast_snapshot (facility_id, company_id, week_start) values ('fac-bravo', 'co-alpha', date '2026-12-17')$q$, 'T1 snapshot week on Bravo''s facility');

-- T2. Ann, her own facility.
insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock, created_by) values ('blend', 'rec-alpha', 'fac-alpha', 'co-alpha', 40, 'ann');
insert into public.pack_stock_count (company_id, facility_id, product_id, counted_bags, system_bags, counted_by) values ('co-alpha', 'fac-alpha', 'prod-alpha', 5, 5, 'ann');
insert into public.company_parameters (company_id, facility_id, parameter_id, value_number, created_by) values ('co-alpha', 'fac-alpha', 'RF1iFWjOh7', 2, 'ann');
insert into public.weekly_roast_snapshot (facility_id, company_id, week_start, roast_count) values ('fac-alpha', 'co-alpha', date '2026-12-10', 7);
select public.test_true((select count(*) from public.roast_stock_log where facility_id = 'fac-alpha' and company_id = 'co-alpha') = 1
                    and (select count(*) from public.pack_stock_count where facility_id = 'fac-alpha' and company_id = 'co-alpha') = 1
                    and (select count(*) from public.company_parameters where facility_id = 'fac-alpha' and company_id = 'co-alpha') = 1
                    and (select count(*) from public.weekly_roast_snapshot where facility_id = 'fac-alpha' and company_id = 'co-alpha') = 1,
                   'T2 Ann''s own four rows are saved');
select public.test_true((select l.stock_count_id from public.roast_stock_log l where l.facility_id = 'fac-alpha')
                        = (select sc.stock_count_id from public.stock_count sc where sc.facility_id = 'fac-alpha')
                    and (select c.stock_count_id from public.pack_stock_count c where c.facility_id = 'fac-alpha')
                        = (select sc.stock_count_id from public.stock_count sc where sc.facility_id = 'fac-alpha'),
                   'T2 the typed rows are still attached to Alpha''s open count');

-- T3. Ann moves her own rows to Bravo's facility.
select public.test_refused($q$update public.roast_stock_log set facility_id = 'fac-bravo' where facility_id = 'fac-alpha'$q$, 'T3 moving a counted bin to Bravo''s facility');
select public.test_refused($q$update public.pack_stock_count set facility_id = 'fac-bravo' where facility_id = 'fac-alpha'$q$, 'T3 moving a counted bag to Bravo''s facility');
select public.test_refused($q$update public.company_parameters set facility_id = 'fac-bravo' where facility_id = 'fac-alpha'$q$, 'T3 moving a setting to Bravo''s facility');
select public.test_refused($q$update public.weekly_roast_snapshot set facility_id = 'fac-bravo' where facility_id = 'fac-alpha'$q$, 'T3 moving a snapshot week to Bravo''s facility');

-- T4. Ann changes a figure on her own rows.
update public.roast_stock_log set lbs_in_stock = 41 where facility_id = 'fac-alpha';
update public.pack_stock_count set counted_bags = 6, reason = 'recount' where facility_id = 'fac-alpha';
update public.company_parameters set value_number = 3 where facility_id = 'fac-alpha' and parameter_id = 'RF1iFWjOh7';
update public.weekly_roast_snapshot set roast_count = 8 where facility_id = 'fac-alpha';
select public.test_true((select lbs_in_stock from public.roast_stock_log where facility_id = 'fac-alpha') = 41
                    and (select counted_bags from public.pack_stock_count where facility_id = 'fac-alpha') = 6
                    and (select value_number from public.company_parameters where facility_id = 'fac-alpha' and parameter_id = 'RF1iFWjOh7') = 3
                    and (select roast_count from public.weekly_roast_snapshot where facility_id = 'fac-alpha') = 8,
                   'T4 a figure on each of Ann''s own rows can be changed');

-- T5. A setting with a facility and no company takes the facility's.
insert into public.company_parameters (parameter_id, facility_id, value_number) values ('backstock_buffer_pct', 'fac-alpha', 25);
select public.test_true((select company_id from public.company_parameters where parameter_id = 'backstock_buffer_pct' and facility_id = 'fac-alpha') = 'co-alpha',
                   'T5 a setting with no company is saved under its facility''s company');

-- T6. The same for Bravo's facility: not there for Ann.
select public.test_refused($q$insert into public.company_parameters (parameter_id, facility_id, value_number) values ('backstock_buffer_pct', 'fac-bravo', 25)$q$, 'T6 a setting with no company on Bravo''s facility');

-- T7. A company-wide setting.
insert into public.company_parameters (company_id, facility_id, parameter_id, value) values ('co-alpha', null, null, 'company wide');
select public.test_true((select count(*) from public.company_parameters where company_id = 'co-alpha' and facility_id is null) = 1,
                   'T7 a company-wide setting with no facility is saved');

-- T8. Bravo's company and Bravo's facility: the table's own policy, as before.
do $$
declare v_state text; v_msg text; v_ok boolean := false;
begin
  begin
    insert into public.company_parameters (company_id, facility_id, parameter_id, value_number) values ('co-bravo', 'fac-bravo', 'backstock_buffer_pct', 9);
    v_ok := true;
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  end;
  perform public.test_true(not v_ok and v_state = '42501', 'T8 Ann writing Bravo''s own row is refused (' || coalesce(v_msg, 'saved') || ')');
end $$;

-- T9. Bob, the mirror image.
select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-00000000000b","role":"authenticated"}', false);
insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock, created_by) values ('blend', 'rec-bravo', 'fac-bravo', 'co-bravo', 12, 'bob');
insert into public.company_parameters (company_id, facility_id, parameter_id, value_number, created_by) values ('co-bravo', 'fac-bravo', 'backstock_buffer_pct', 10, 'bob');
select public.test_true((select count(*) from public.roast_stock_log where company_id = 'co-bravo' and facility_id = 'fac-bravo') = 1
                    and (select count(*) from public.company_parameters where company_id = 'co-bravo' and facility_id = 'fac-bravo') = 2,
                   'T9 Bob''s own rows are saved');
select public.test_refused($q$insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock) values ('blend', 'rec-alpha', 'fac-alpha', 'co-bravo', 1)$q$, 'T9 Bob''s counted bin on Alpha''s facility');
select public.test_refused($q$insert into public.company_parameters (company_id, facility_id, parameter_id, value_number) values ('co-bravo', 'fac-alpha', 'RF1iFWjOh7', 6)$q$, 'T9 Bob''s reset day on Alpha''s facility');

-- T10. The service role sees every facility and is held to the same rule.
reset role;
select set_config('request.jwt.claims', '', false);
set role service_role;
select public.test_refused($q$insert into public.roast_stock_log (stock_type, blend_id, facility_id, company_id, lbs_in_stock) values ('blend', 'rec-bravo', 'fac-bravo', 'co-alpha', 1)$q$, 'T10 service role, counted bin across two companies');
select public.test_refused($q$insert into public.pack_stock_count (company_id, facility_id, product_id, counted_bags, system_bags) values ('co-alpha', 'fac-bravo', 'prod-bravo', 0, 0)$q$, 'T10 service role, counted bag across two companies');
select public.test_refused($q$insert into public.company_parameters (company_id, facility_id, parameter_id, value_number) values ('co-alpha', 'fac-bravo', 'backstock_buffer_pct', 1)$q$, 'T10 service role, setting across two companies');
select public.test_refused($q$insert into public.weekly_roast_snapshot (facility_id, company_id, week_start) values ('fac-bravo', 'co-alpha', date '2026-12-17')$q$, 'T10 service role, snapshot week across two companies');
insert into public.roast_stock_log (stock_type, blend_id, facility_id, lbs_in_stock, created_by) values ('blend', 'rec-bravo', 'fac-bravo', 3, 'service');
select public.test_true((select company_id from public.roast_stock_log where created_by = 'service') = 'co-bravo',
                   'T10 service role, a counted bin with no company is saved under its facility''s company');
reset role;

-- T11. The daily job's save for a new Bravo week: inserted, then updated in place.
select public.test_snapshot_week('fac-bravo', 'co-bravo', date '2026-12-17', 100);
select public.test_snapshot_week('fac-bravo', 'co-bravo', date '2026-12-17', 150);
select public.test_true((select count(*) from public.weekly_roast_snapshot where facility_id = 'fac-bravo' and week_start = date '2026-12-17' and company_id = 'co-bravo' and total_ordered_roasted = 150) = 1,
                   'T11 the daily job saves and then updates a Bravo week under Bravo');

-- T12. The rows planted before the migration: still there, editable, deletable, not movable.
select public.test_true((select count(*) from public.roast_stock_log where created_by = 'ann before') = 1
                    and (select count(*) from public.pack_stock_count where counted_by = 'ann before') = 1
                    and (select count(*) from public.company_parameters where created_by = 'ann before') = 1
                    and (select count(*) from public.weekly_roast_snapshot where facility_id = 'fac-bravo' and company_id = 'co-alpha') = 1,
                   'T12 the migration rewrote none of the rows already there');
update public.roast_stock_log set lbs_in_stock = 1 where created_by = 'ann before';
select public.test_refused($q$update public.roast_stock_log set company_id = 'co-nobody' where created_by = 'ann before'$q$, 'T12 moving an old mismatched row to a third company');
update public.roast_stock_log set company_id = 'co-bravo' where created_by = 'ann before';
select public.test_true((select company_id from public.roast_stock_log where created_by = 'ann before') = 'co-bravo',
                   'T12 an old mismatched row can be put right (given its facility''s company)');
delete from public.pack_stock_count where counted_by = 'ann before';
delete from public.company_parameters where created_by = 'ann before';
delete from public.weekly_roast_snapshot where facility_id = 'fac-bravo' and company_id = 'co-alpha';
select public.test_true((select count(*) from public.pack_stock_count where counted_by = 'ann before') = 0
                    and (select count(*) from public.company_parameters where created_by = 'ann before') = 0
                    and (select array_agg(d) from public.test_reset_days('fac-bravo') d) = array[4],
                   'T12 old mismatched rows can be deleted, and Bravo''s reset day is its own again');

-- T13. A snapshot week whose facility no longer exists.
update public.weekly_roast_snapshot set roast_count = 4 where facility_id = 'fac-gone';
select public.test_refused($q$update public.weekly_roast_snapshot set company_id = 'co-bravo' where facility_id = 'fac-gone'$q$, 'T13 giving a week of a deleted facility to another company');
select public.test_true((select roast_count from public.weekly_roast_snapshot where facility_id = 'fac-gone') = 4,
                   'T13 a week of a deleted facility can still have a figure changed');
delete from public.weekly_roast_snapshot where facility_id = 'fac-gone';

-- T14. Clearing the company on a snapshot week puts the facility's company back.
update public.weekly_roast_snapshot set company_id = null where facility_id = 'fac-alpha';
select public.test_true((select company_id from public.weekly_roast_snapshot where facility_id = 'fac-alpha') = 'co-alpha',
                   'T14 a cleared company is put back from the facility');

-- T15. Order of BEFORE row triggers on each table.
select public.test_true(
  (select bool_and(ok) from (
     select c.relname,
            (array_agg(t.tgname::text order by t.tgname::text collate "C" desc))[1] = 'zzz_guard_demo_readonly'
            and (array_agg(t.tgname::text order by t.tgname::text collate "C" desc))[2] = 'zz_guard_facility_in_company' as ok
       from pg_trigger t join pg_class c on c.oid = t.tgrelid
      where c.relname in ('roast_stock_log', 'pack_stock_count', 'company_parameters', 'weekly_roast_snapshot')
        and not t.tgisinternal and (t.tgtype & 2) <> 0 and (t.tgtype & 1) <> 0
      group by c.relname) x),
  'T15 on all four tables the facility guard is the last BEFORE trigger but the demo guard');

select 'ALL CHECKS PASSED' as result;
