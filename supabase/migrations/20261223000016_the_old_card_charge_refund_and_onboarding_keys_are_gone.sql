-- the old card charge, refund and onboarding keys are gone from the permission list
--
-- WHAT WAS WRONG
--  Three permission keys were retired months ago and are still granted:
--
--    payments.charge   'Run card charges (deprecated)'
--    payments.refund   'Refund payments (deprecated)'
--    payments.onboard  'Complete merchant onboarding (KYC) (deprecated)'
--
--  20260728000004 marked them dead ("no callsites ... never wired. Do not grant.") and
--  20260813000002 said not to reuse payments.onboard, but neither removed the grants. On
--  prod, read-only, 2026-12-23, each is granted on all four plans (starter, pro, enterprise,
--  enterprise_plus): 12 plan grants. Role grants: payments.charge and payments.refund to
--  company_admin, facility_admin and manager, payments.onboard to company_admin and
--  facility_admin: 8 role grants.
--  The keys in use are narrower. Charging a card is payment.charge_card and refunding is
--  payment.refund, both Enterprise and up; onboarding is payments.merchant_onboard. Nothing
--  checks the old keys today, so nothing is wrong yet. But each sits one letter from a live
--  key (payments.charge, payment.charge_card), and a future check that named the old one by
--  mistake would let a Starter or Pro roastery charge cards or send refunds.
--  Nothing reads them: on prod, 0 functions, 0 policies and 0 views name any of the three,
--  and the app's only mention is its key list (lib/permissions/constants.ts), which the app
--  commit beside this one removes. Only role_permissions and plan_permissions point at
--  public.permissions, both ON DELETE CASCADE.
--
-- WHAT THIS DOES
--  Deletes the three catalogue rows. The cascade removes their 12 plan grants and 8 role
--  grants, and the config_audit_row trigger on both grant tables records each removed grant
--  in config_audit_log (action 'delete'), so the removal is on the record.
--  After this, a check that names one of these keys can never say yes: auth_has_permission
--  joins public.permissions, and the app's grant snapshot treats a key it does not hold as
--  denied. The live keys (payment.charge_card, payment.refund, payments.merchant_onboard)
--  are not touched.
--  No begin/commit lines: the whole change is one DO block, so it lands whole or not at all.
--
-- ORDER. Either. Nothing in the app or the database reads these keys, so this and the app
--  commit can ship in any order.
--
-- HOW IT IS PROVED
--  P1 raises unless the only foreign keys onto public.permissions are the two grant tables'
--  and both cascade. P2 raises if any function, policy or view in public names one of the
--  three, since deleting a key that something checks would turn its check into a silent no.
--  P3 raises if a key that is present is not the deprecated row (its label no longer ends
--  '(deprecated)'), so a key revived for a real purpose is never deleted by this.
--  V1 raises unless none of the three is left in permissions, role_permissions or
--  plan_permissions. V2 raises unless each table lost exactly the rows of these three keys
--  and nothing else. V3 raises unless the live keys keep every grant they had. V4 raises
--  unless config_audit_log recorded one delete per removed grant.
--  Checked against prod, read-only, 2026-12-23: the two foreign keys onto permissions are
--  role_permissions_permission_id_fkey and plan_permissions_permission_id_fkey, both
--  ON DELETE CASCADE; 0 functions, 0 policies and 0 views name the three keys; all three
--  labels end '(deprecated)'; trg_config_audit on both grant tables calls config_audit_row
--  with row keys role_id,permission_id and plan_id,permission_id joined by ':', and
--  config_audit_log.changed_at defaults to now(), which is what V4 reads. auth_has_permission
--  joins role_permissions (granted) and permissions, so with the rows gone it answers no.
--  Staging, same day: the same foreign keys, triggers and labels; grants 3 role and 4 plan
--  for payments.charge and payments.refund, 2 role and 4 plan for payments.onboard; 0
--  functions name the keys. A begin ... rollback rehearsal on staging passed P1 and was
--  cut off by its 90s statement timeout during P2 under that day's staging load (the
--  same function scan run alone took 1.8s and found nothing); the policy and view scan
--  also timed out on staging that day and is unconfirmed there (prod: 0 of each, in
--  under 0.2s).
--  So the whole file was run on a throwaway local Postgres 17 holding prod's shape: the
--  three tables, prod's config_audit_row text and triggers, prod's 8 role and 12 plan
--  grants on the old keys and its grant counts on the live ones. It removed 3 keys, 8 role
--  and 12 plan grants with 20 audit rows, left the live keys at r6 p2, r3 p2, r1 p4, and a
--  second run passed removing nothing. Controls, each on a fresh copy, each refused with
--  nothing deleted: a plpgsql function naming payments.charge (P2), a policy naming
--  payments.refund (P2), a view naming payments.onboard (P2), payments.charge relabelled
--  without '(deprecated)' (P3), a third table referencing permissions (P1), a grant table's
--  key made non-cascading (P1), and the audit trigger switched off on plan_permissions
--  (V4). A function naming only payments.merchant_onboard, payments.charge_x and
--  payments.refunds did not trip P2.
--
-- ROLLBACK (no down file; never edit this once applied): re-insert the three rows
--  (category 'Payments', is_plan_gated true, sort_order onboard 10, charge 20, refund 30,
--  labels as above, feature_key null, default_deny_message left to its column default,
--  which all three held on prod; the description, the same on all three, is the one
--  20260728000004 section 3 set). permissions has no audit trigger, so nothing else
--  records those rows. Then re-insert the grants from this migration's config_audit_log
--  'delete' rows: row_key is role_id:permission_id or plan_id:permission_id, and old_row
--  holds granted, plus deny_message on a role grant or updated_reason on a plan grant
--  when it was not null. Nothing needs them back.

do $cc369$
declare
  v_keys        text[] := array['payments.charge', 'payments.refund', 'payments.onboard'];
  v_live        text[] := array['payment.charge_card', 'payment.refund', 'payments.merchant_onboard'];
  v_bad         text;
  v_n           int;
  v_perm_before int;  v_perm_after int;  v_perm_mine int;
  v_role_before int;  v_role_after int;  v_role_mine int;
  v_plan_before int;  v_plan_after int;  v_plan_mine int;
  v_live_before text; v_live_after text;
  v_deleted     int;
  v_audited     int;
begin
  perform set_config('lock_timeout', '5s', true);

  -- P1. Only the two grant tables point at public.permissions, and both cascade.
  select string_agg(format('%s.%s (on delete %s)', c.conrelid::regclass, c.conname, c.confdeltype), ', ')
    into v_bad
    from pg_constraint c
   where c.confrelid = 'public.permissions'::regclass
     and c.contype = 'f'
     and not (c.conrelid in ('public.role_permissions'::regclass, 'public.plan_permissions'::regclass)
              and c.confdeltype = 'c');
  if v_bad is not null then
    raise exception 'P1: something else points at public.permissions, so deleting a key would fail or reach further than its grants: %', v_bad;
  end if;
  select count(*) into v_n
    from pg_constraint c
   where c.confrelid = 'public.permissions'::regclass and c.contype = 'f';
  if v_n <> 2 then
    raise exception 'P1: expected the two grant tables'' foreign keys onto public.permissions, found %', v_n;
  end if;

  -- P2. Nothing in the database checks these keys.
  select string_agg(p.oid::regprocedure::text, ', ')
    into v_bad
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname not in ('pg_catalog', 'information_schema')
     and p.prosrc ~ 'payments\.(charge|refund|onboard)\M';
  if v_bad is not null then
    raise exception 'P2: these functions name a key this deletes, and would silently refuse once it is gone: %', v_bad;
  end if;
  select string_agg(format('%s on %s', pol.policyname, pol.tablename), ', ')
    into v_bad
    from pg_policies pol
   where pol.schemaname = 'public'
     and (coalesce(pol.qual, '') ~ 'payments\.(charge|refund|onboard)\M'
          or coalesce(pol.with_check, '') ~ 'payments\.(charge|refund|onboard)\M');
  if v_bad is not null then
    raise exception 'P2: these policies name a key this deletes: %', v_bad;
  end if;
  select string_agg(c.oid::regclass::text, ', ')
    into v_bad
    from pg_class c
   where c.relnamespace = 'public'::regnamespace
     and c.relkind in ('v', 'm')
     and pg_get_viewdef(c.oid) ~ 'payments\.(charge|refund|onboard)\M';
  if v_bad is not null then
    raise exception 'P2: these views name a key this deletes: %', v_bad;
  end if;

  -- P3. A key that is here is still the deprecated row.
  select string_agg(format('%s (%s)', p.permission_id, p.label), ', ')
    into v_bad
    from public.permissions p
   where p.permission_id = any (v_keys)
     and p.label not like '%(deprecated)';
  if v_bad is not null then
    raise exception 'P3: a key this deletes is no longer marked deprecated, so somebody may be using it: %', v_bad;
  end if;

  -- What is there before.
  select count(*), count(*) filter (where permission_id = any (v_keys))
    into v_perm_before, v_perm_mine from public.permissions;
  select count(*), count(*) filter (where permission_id = any (v_keys))
    into v_role_before, v_role_mine from public.role_permissions;
  select count(*), count(*) filter (where permission_id = any (v_keys))
    into v_plan_before, v_plan_mine from public.plan_permissions;
  select string_agg(format('%s r%s p%s', k,
                           (select count(*) from public.role_permissions r where r.permission_id = k and r.granted),
                           (select count(*) from public.plan_permissions x where x.permission_id = k and x.granted)),
                    ', ' order by k)
    into v_live_before
    from unnest(v_live) k;

  -- 1. The delete. The cascade takes the grants with it.
  delete from public.permissions where permission_id = any (v_keys);
  get diagnostics v_deleted = row_count;

  -- V1. None of the three is left anywhere.
  select (select count(*) from public.permissions      where permission_id = any (v_keys))
       + (select count(*) from public.role_permissions where permission_id = any (v_keys))
       + (select count(*) from public.plan_permissions where permission_id = any (v_keys))
    into v_n;
  if v_n <> 0 then
    raise exception 'V1: % rows still name payments.charge, payments.refund or payments.onboard', v_n;
  end if;

  -- V2. Each table lost exactly these keys' rows and nothing else.
  select count(*) into v_perm_after from public.permissions;
  select count(*) into v_role_after from public.role_permissions;
  select count(*) into v_plan_after from public.plan_permissions;
  if v_deleted <> v_perm_mine or v_perm_before - v_perm_after <> v_perm_mine then
    raise exception 'V2: permissions went from % to % (deleted %), expected to lose %',
      v_perm_before, v_perm_after, v_deleted, v_perm_mine;
  end if;
  if v_role_before - v_role_after <> v_role_mine then
    raise exception 'V2: role_permissions went from % to %, expected to lose %',
      v_role_before, v_role_after, v_role_mine;
  end if;
  if v_plan_before - v_plan_after <> v_plan_mine then
    raise exception 'V2: plan_permissions went from % to %, expected to lose %',
      v_plan_before, v_plan_after, v_plan_mine;
  end if;

  -- V3. The live keys keep every grant they had.
  select string_agg(format('%s r%s p%s', k,
                           (select count(*) from public.role_permissions r where r.permission_id = k and r.granted),
                           (select count(*) from public.plan_permissions x where x.permission_id = k and x.granted)),
                    ', ' order by k)
    into v_live_after
    from unnest(v_live) k;
  if v_live_after is distinct from v_live_before then
    raise exception 'V3: the live payment keys'' grants moved (was %, now %)', v_live_before, v_live_after;
  end if;

  -- V4. Every removed grant is on the record.
  select count(*) into v_audited
    from public.config_audit_log l
   where l.changed_at = now()
     and l.action = 'delete'
     and l.table_name in ('role_permissions', 'plan_permissions')
     and split_part(l.row_key, ':', 2) = any (v_keys);
  if v_audited <> v_role_mine + v_plan_mine then
    raise exception 'V4: config_audit_log recorded % removed grants, expected %',
      v_audited, v_role_mine + v_plan_mine;
  end if;

  raise notice 'cc-369: removed % old payment keys with % role grants and % plan grants; the live keys are unchanged (%)',
    v_deleted, v_role_mine, v_plan_mine, v_live_after;
end
$cc369$;
