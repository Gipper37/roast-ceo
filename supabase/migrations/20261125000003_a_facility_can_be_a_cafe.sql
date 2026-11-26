-- A facility can be a cafe.
--
-- The owner's ask: "We need to create the Cafe side of STRATA now. So there
-- will be a new set up permissions or integrated into the current plan
-- permissions, a new set of cafe roles (cafe admin, cafe manager, barista,
-- kitchen manager)".
--
-- Asked whether the cafe is a separate facility or the same one, he chose
-- SEPARATE: its own stock on its own shelves, its own staff, its own
-- close-out. Asked which plans get it, he chose ENTERPRISE AND ABOVE.
--
-- ── Why a capability and not a facility_type column ─────────────────────────
-- A `facility_type` of 'roastery' or 'cafe' forces a third value for the
-- tenant who runs ONE building as both, and then every check in the codebase
-- becomes `in ('cafe','roastery_cafe')` -- an in-list that is easy to get
-- right in two call sites and miss in the third. That is how a lock ended up
-- on one of three callers here once before.
--
-- So a facility HAS capabilities, Shopify-style, and "is there a cafe here?"
-- is one existence check with nothing to forget. A roastery with a counter is
-- two rows, not a new enum value. The owner's own choice -- two facilities --
-- is then just the common case rather than the only shape the schema admits.
-- (MCR is the test case, not the spec.)
--
-- ── How the gating actually works, read from the live function ──────────────
-- auth_has_permission has TWO separate clauses and they are often confused:
--   * the MODULE clause checks `company_feature.enabled` and nothing else. It
--     does NOT read feature_catalog.is_active and does NOT read
--     feature_catalog.plans. So `plans` on the catalog row is a display hint;
--     it is not enforcement.
--   * the PLAN clause is `is_plan_gated` + plan_permissions, and that IS
--     enforced server-side.
-- Therefore "enterprise and above" is delivered by setting is_plan_gated and
-- granting plan_permissions to enterprise/enterprise_plus only -- exactly what
-- pack.run does. The catalog `plans` array is set to match so the two agree,
-- but the grants are what bite.
--
-- ── The module ships INERT, on purpose ──────────────────────────────────────
-- feature_catalog.is_active = false, the same way `payments` shipped. There
-- are no cafe screens yet, and a tenant must not be able to switch on a
-- half-built section. Note honestly what that does and does not do: the config
-- UI filters on is_active, but the DATABASE does not -- company_feature_write
-- only needs `config.features`. The enterprise-only plan grants are the second
-- lock, and they do hold in the database.
--
-- ── The new roles are deliberately almost empty, and here is why ────────────
-- They get two existing keys -- time.clock, so a barista can clock in, and
-- config.view, which the app shell reads -- plus the cafe keys. Nothing else.
-- It would be natural to hand a kitchen manager `inventory.count`, but
-- inventory keys are not facility-scoped in any meaningful way today:
-- facility_id is NULLABLE on every table that has it, and 4 of 468 RLS
-- policies scope on auth_facility_ids() against 396 on auth_company_ids(). So
-- granting a roastery key to a cafe role would show that cafe worker the
-- roastery's green coffee. The grants widen when facility scoping is real, and
-- not before. This is a stated constraint, not an oversight.
--
-- Each later cafe feature brings its OWN key, role grants and plan grants in
-- its own migration, because an unknown key is denied silently and that makes
-- the key the deploy interlock.

begin;

-- ── What a facility does ────────────────────────────────────────────────────
-- Adding a capability kind is a migration on purpose: a new capability needs
-- code to mean anything, so it should not be tenant-editable data.
create table public.facility_capability (
  facility_id text not null references public.facilities(facility_id) on delete cascade,
  capability  text not null check (capability in ('roasting', 'cafe')),
  created_at  timestamp with time zone not null default now(),
  created_by  text,
  primary key (facility_id, capability)
);

comment on table public.facility_capability is
  'What a facility does. A facility may hold more than one row: a roastery with a cafe counter is both, and a tenant who separates them has one facility per capability. Ask "does this facility do X" with an existence check -- never with an equality test against a type column, which is what this table exists to avoid.';

alter table public.facility_capability enable row level security;

create policy facility_capability_read on public.facility_capability
  for select to authenticated
  using (facility_id in (
    select f.facility_id from public.facilities f
     where f.company_id in (select public.auth_company_ids())));

-- Writing this is editing a facility, which is already company.facilities.
create policy facility_capability_write on public.facility_capability
  for all to authenticated
  using (facility_id in (
    select f.facility_id from public.facilities f
     where f.company_id in (select public.auth_company_ids())
       and public.auth_has_permission('company.facilities', f.company_id)))
  with check (facility_id in (
    select f.facility_id from public.facilities f
     where f.company_id in (select public.auth_company_ids())
       and public.auth_has_permission('company.facilities', f.company_id)));

grant select, insert, update, delete on public.facility_capability to authenticated;

-- Every facility that exists today roasts. Nothing is a cafe until someone
-- says so, so there is no guessing here.
insert into public.facility_capability (facility_id, capability)
select f.facility_id, 'roasting' from public.facilities f
on conflict do nothing;

-- ── The cafe roles ──────────────────────────────────────────────────────────
-- Slotted after the accounting roles. equipment_tech's NULL sort_order is left
-- alone: it is not this migration's business.
insert into public.user_roles (role_id, role_name, sort_order) values
  ('cafe_admin',      'Cafe Admin',      11),
  ('cafe_manager',    'Cafe Manager',    12),
  ('kitchen_manager', 'Kitchen Manager', 13),
  ('barista',         'Barista',         14)
on conflict (role_id) do update
  set role_name = excluded.role_name, sort_order = excluded.sort_order;

-- ── The module ──────────────────────────────────────────────────────────────
insert into public.feature_catalog (feature_key, label, description, plans, sort_order, is_active)
values (
  'cafe',
  'Cafe',
  'Run a cafe alongside the roastery: food and dry-goods inventory, recipes that take ingredients off the shelf when a drink sells, and sales pulled in from your till. Turn this on for a location that serves customers rather than shipping to them.',
  array['enterprise', 'enterprise_plus'],
  30,
  false
)
on conflict (feature_key) do update
  set label = excluded.label, description = excluded.description,
      plans = excluded.plans, sort_order = excluded.sort_order;

-- ── The two keys the foundation itself needs ────────────────────────────────
insert into public.permissions
  (permission_id, category, label, description, default_deny_message, is_plan_gated, sort_order, feature_key)
values
  ('cafe.view', 'Cafe', 'Open the Cafe workspace',
   'See the cafe: its ingredients, its recipes and what it has sold.',
   'You don''t have permission to do that. Contact your administrator if you need access.',
   true, 600, 'cafe'),
  ('cafe.configure', 'Cafe', 'Set up the cafe',
   'Say which locations are cafes, and set how a cafe counts its day.',
   'You don''t have permission to do that. Contact your administrator if you need access.',
   true, 610, 'cafe')
on conflict (permission_id) do update
  set category = excluded.category, label = excluded.label,
      description = excluded.description, is_plan_gated = excluded.is_plan_gated,
      sort_order = excluded.sort_order, feature_key = excluded.feature_key;

-- Enterprise and above, his choice. This is the clause that is actually
-- enforced in the database, so it is the one that has to be right.
insert into public.plan_permissions (plan_id, permission_id, granted, updated_reason)
select p.plan_id, k.permission_id,
       p.plan_id in ('enterprise', 'enterprise_plus'),
       'The cafe is an enterprise module'
  from (values ('starter'), ('pro'), ('enterprise'), ('enterprise_plus')) p(plan_id)
 cross join (values ('cafe.view'), ('cafe.configure')) k(permission_id)
on conflict (plan_id, permission_id) do update
  set granted = excluded.granted, updated_reason = excluded.updated_reason;

-- Opening the cafe: the cafe roles, and the roastery roles that already see
-- everything. company_admin holds every key in the catalog and must keep
-- doing so, or adding a key would quietly narrow them.
insert into public.role_permissions (role_id, permission_id, granted) values
  ('company_admin',   'cafe.view', true),
  ('facility_admin',  'cafe.view', true),
  ('manager',         'cafe.view', true),
  ('cafe_admin',      'cafe.view', true),
  ('cafe_manager',    'cafe.view', true),
  ('kitchen_manager', 'cafe.view', true),
  ('barista',         'cafe.view', true),
  ('company_admin',   'cafe.configure', true),
  ('facility_admin',  'cafe.configure', true),
  ('cafe_admin',      'cafe.configure', true)
on conflict (role_id, permission_id) do update set granted = excluded.granted;

-- The floor minimum: clock in, and whatever the shell reads. See the header
-- for why nothing from the roastery is granted here.
insert into public.role_permissions (role_id, permission_id, granted)
select r.role_id, k.permission_id, true
  from (values ('cafe_admin'), ('cafe_manager'), ('kitchen_manager'), ('barista')) r(role_id)
 cross join (values ('time.clock'), ('config.view')) k(permission_id)
on conflict (role_id, permission_id) do update set granted = excluded.granted;

-- ── Verify ──────────────────────────────────────────────────────────────────
-- Everything asserted here is something this migration just did, so it can
-- only pass. It is here because an unknown key denies silently: a seed that
-- half-landed would look exactly like a feature nobody has built yet.
do $$
declare
  v_roles       integer;
  v_keys        integer;
  v_plan_yes    integer;
  v_plan_no     integer;
  v_facilities  integer;
  v_roasting    integer;
  v_floor       integer;
begin
  select count(*) into v_roles from public.user_roles
   where role_id in ('cafe_admin', 'cafe_manager', 'kitchen_manager', 'barista');
  if v_roles <> 4 then
    raise exception 'Expected 4 cafe roles, found %.', v_roles;
  end if;

  select count(*) into v_keys from public.permissions
   where permission_id in ('cafe.view', 'cafe.configure')
     and is_plan_gated and feature_key = 'cafe' and category = 'Cafe';
  if v_keys <> 2 then
    raise exception 'Expected 2 plan-gated cafe keys tagged to the cafe module, found %.', v_keys;
  end if;

  select count(*) filter (where granted), count(*) filter (where not granted)
    into v_plan_yes, v_plan_no
    from public.plan_permissions
   where permission_id in ('cafe.view', 'cafe.configure');
  if v_plan_yes <> 4 or v_plan_no <> 4 then
    raise exception 'Plan grants wrong: % granted, % denied; expected 4 and 4 (enterprise + enterprise_plus across 2 keys).',
      v_plan_yes, v_plan_no;
  end if;

  if exists (select 1 from public.plan_permissions
              where permission_id in ('cafe.view', 'cafe.configure')
                and granted and plan_id not in ('enterprise', 'enterprise_plus')) then
    raise exception 'A cafe key is granted to a plan below enterprise.';
  end if;

  select count(*) into v_facilities from public.facilities;
  select count(*) into v_roasting from public.facility_capability where capability = 'roasting';
  if v_roasting <> v_facilities then
    raise exception 'Backfill missed a facility: % facilities, % marked as roasting.', v_facilities, v_roasting;
  end if;

  select count(*) into v_floor from public.role_permissions
   where role_id in ('cafe_admin', 'cafe_manager', 'kitchen_manager', 'barista')
     and permission_id in ('time.clock', 'config.view') and granted;
  if v_floor <> 8 then
    raise exception 'Expected 8 floor grants (4 roles x 2 keys), found %.', v_floor;
  end if;

  raise notice 'cafe module seeded inert; 4 roles, 2 keys, % facilities marked as roasting.', v_roasting;
end;
$$;

commit;
