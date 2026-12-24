-- a terminal or floor staff reason names the plan, not the food safety module
--
-- WHAT WAS WRONG
--  plan_permissions.updated_reason is the note kept beside each plan's yes or no for a
--  permission: the dev portal's Plans page reads it, and trg_config_audit copies it into
--  config_audit_log on every change. On starter, pro and enterprise the two keys still say
--    terminal.manage   'Shared terminals are part of the enterprise_plus food-safety module'
--    team.floor_staff  'Floor staff is part of the enterprise_plus food-safety module'
--  as seeded by 20260907000007 and 20260907000005. 20261023000004 took both keys out of the
--  food-safety module (permissions.feature_key = null), so neither needs that module switched
--  on any more; only the plan gate is left. The note has been false since.
--  Prod, read-only, 2026-12-23: exactly those six rows, all denied, carry the old note. The
--  two enterprise_plus rows are granted and already name the plan alone ('Shared terminals
--  - enterprise_plus', 'Floor staff - enterprise_plus only (owner, 2026-09-07)'). Both keys
--  have feature_key null and is_plan_gated true.
--
-- WHAT THIS DOES
--  Rewrites the note on those six rows so it names the plan and no module. Only a denied row
--  on these two keys whose note still mentions food safety is touched, so a note somebody has
--  already put right by hand is kept. Grants are not touched, nor the enterprise_plus rows,
--  nor the five permissions that really are food safety and keep their notes (pack.configure,
--  pack.run, pack.void, recall.manage, recall.exercise). updated_at moves with the note, and
--  trg_config_audit logs each change as made by the migration (db:<session user>).
--  Data only: no table, function, policy or grant changes. No app change: the dev portal
--  reads the column as it is.
--
-- HOW IT IS PROVED
--  P1 raises unless both keys are free of any module, plan-gated and granted on
--  enterprise_plus alone, because the new note says exactly that and would be false
--  otherwise. It records every grant on the two keys, how many of their notes mention food
--  safety, and how many other notes do.
--  The rewrite raises unless it changed exactly the rows P1 counted.
--  V1 raises if any note on the two keys still mentions food safety; V2 unless every row it
--  changed carries the new wording on a denied, non-enterprise_plus row; V3 unless every
--  grant on the two keys is what it was and the other food-safety notes are all still there.
--  Prod, read-only, 2026-12-23: P1's questions answer as this expects (both keys granted on
--  enterprise_plus alone, 6 stale notes, all denied, 21 food-safety notes on other keys).
--  Staging, read-only, the same day: the same eight rows with the same notes.
--  Not rehearsed on staging: the file carries its own begin/commit. Run instead on a
--  throwaway local Postgres holding the two tables with prod's rows: 6 rewritten and
--  nothing else moved; run again, 0 rewritten; a hand-corrected note kept (5 rewritten);
--  P1 raised when terminal.manage was granted on enterprise and when team.floor_staff was
--  tied to a module; V1's query counts 6 on the unchanged table (control).
--
-- ROLLBACK (no down file; never edit this once applied): set the six notes back to the two
--  sentences quoted above, on plan_id in (starter, pro, enterprise).

begin;
set local lock_timeout = '5s';

-- P1. Preconditions, and what the verify compares against.
do $pre$
declare
  v_plans text;
  v_key   text;
begin
  foreach v_key in array array['terminal.manage', 'team.floor_staff'] loop
    if not exists (select 1 from public.permissions
                    where permission_id = v_key
                      and feature_key is null
                      and is_plan_gated) then
      raise exception 'P1: % is missing, tied to a module, or not plan-gated, so a note naming the plan alone would be false', v_key;
    end if;
    select string_agg(plan_id, ',' order by plan_id) into v_plans
      from public.plan_permissions
     where permission_id = v_key and granted;
    if v_plans is distinct from 'enterprise_plus' then
      raise exception 'P1: % is granted on % (expected enterprise_plus alone), so the new note would be false',
        v_key, coalesce(v_plans, '(no plan)');
    end if;
  end loop;

  perform set_config('strata.cc341_grants',
                     (select string_agg(plan_id || ':' || permission_id || ':' || granted::text, ','
                                        order by permission_id, plan_id)
                        from public.plan_permissions
                       where permission_id in ('terminal.manage', 'team.floor_staff')),
                     true);
  perform set_config('strata.cc341_stale',
                     (select count(*)::text
                        from public.plan_permissions
                       where permission_id in ('terminal.manage', 'team.floor_staff')
                         and updated_reason ~* 'food[- ]safety'),
                     true);
  perform set_config('strata.cc341_others',
                     (select count(*)::text
                        from public.plan_permissions
                       where permission_id not in ('terminal.manage', 'team.floor_staff')
                         and updated_reason ~* 'food[- ]safety'),
                     true);
end
$pre$;

-- 1. The rewrite.
do $apply$
declare
  v_want    int := current_setting('strata.cc341_stale')::int;
  v_changed int;
begin
  update public.plan_permissions
     set updated_reason = case permission_id
           when 'terminal.manage'  then 'Shared terminals come with the enterprise_plus plan only. No module needs switching on (since 20261023000004).'
           when 'team.floor_staff' then 'Floor staff comes with the enterprise_plus plan only. No module needs switching on (since 20261023000004).'
         end,
         updated_at = now()
   where permission_id in ('terminal.manage', 'team.floor_staff')
     and not granted
     and updated_reason ~* 'food[- ]safety';
  get diagnostics v_changed = row_count;
  if v_changed <> v_want then
    raise exception 'rewrite: changed % notes, expected the % that mentioned food safety', v_changed, v_want;
  end if;
  perform set_config('strata.cc341_changed', v_changed::text, true);
end
$apply$;

-- Verify, against the table as it now stands.
do $verify$
declare
  v_n      int;
  v_grants text;
begin
  -- V1. No note on the two keys still mentions food safety. Raises on the table before the
  --     rewrite, where six do.
  select count(*) into v_n
    from public.plan_permissions
   where permission_id in ('terminal.manage', 'team.floor_staff')
     and updated_reason ~* 'food[- ]safety';
  if v_n <> 0 then
    raise exception 'V1: % terminal or floor-staff notes still mention food safety', v_n;
  end if;

  -- V2. The new wording sits only on denied rows below enterprise_plus, at least once for
  --     every row the rewrite changed.
  select count(*) into v_n
    from public.plan_permissions
   where permission_id in ('terminal.manage', 'team.floor_staff')
     and updated_reason like '% with the enterprise_plus plan only. No module needs switching on (since 20261023000004).';
  if v_n < current_setting('strata.cc341_changed')::int then
    raise exception 'V2: % rows carry the new note, but the rewrite changed %', v_n, current_setting('strata.cc341_changed');
  end if;
  if exists (select 1 from public.plan_permissions
              where permission_id in ('terminal.manage', 'team.floor_staff')
                and updated_reason like '% with the enterprise_plus plan only. No module needs switching on%'
                and (granted or plan_id = 'enterprise_plus')) then
    raise exception 'V2: the new note landed on a granted or enterprise_plus row';
  end if;

  -- V3. Every grant on the two keys is what it was, and the genuine food-safety notes on the
  --     other permissions are all still there.
  select string_agg(plan_id || ':' || permission_id || ':' || granted::text, ','
                    order by permission_id, plan_id)
    into v_grants
    from public.plan_permissions
   where permission_id in ('terminal.manage', 'team.floor_staff');
  if coalesce(current_setting('strata.cc341_grants', true), '') = '' then
    raise exception 'V3 control: the grants were never recorded, so V3 proves nothing';
  end if;
  if v_grants is distinct from current_setting('strata.cc341_grants') then
    raise exception 'V3: grants on the two keys changed (was %, now %)', current_setting('strata.cc341_grants'), v_grants;
  end if;
  select count(*) into v_n
    from public.plan_permissions
   where permission_id not in ('terminal.manage', 'team.floor_staff')
     and updated_reason ~* 'food[- ]safety';
  if v_n <> current_setting('strata.cc341_others')::int then
    raise exception 'V3: other food-safety notes went from % to %', current_setting('strata.cc341_others'), v_n;
  end if;

  raise notice 'terminal and floor-staff notes now name the plan, not the food-safety module (% rewritten)',
    current_setting('strata.cc341_changed');
end
$verify$;

commit;
