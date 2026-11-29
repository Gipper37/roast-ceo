-- The global grind vocabulary becomes readable. Reading only.
--
-- `prep_type` holds the grind vocabulary. All 12 rows on prod are GLOBAL
-- (`company_id is null`), and the table's only policy is
--
--   tenant_company_access   FOR ALL   company_id IN (SELECT auth_company_ids())
--
-- `NULL IN (...)` is NULL, never true, so no authenticated user can read one
-- row of it. 20261128000003 worked around that inside the bagging plan by
-- making `prep_class` SECURITY DEFINER. This is the root cause itself.
--
-- ── THE SECOND VICTIM, AND IT IS WORSE THAN IT LOOKS ──────────────────────
--
-- `fetchPrepTypes` (lib/orders/prepTypes.ts) asks for the company's rows OR
-- the global ones, then falls back to the hardcoded DEFAULT_COFFEE_PREPS when
-- the result is EMPTY. Today it is always empty, so every grind dropdown in
-- the app runs off a constant and nobody has noticed, because that constant
-- happens to match the seeded rows exactly -- checked on prod: the 7 active
-- global rows in sort_order are Whole Bean, Drip Ground, Cold Brew Ground,
-- Espresso Ground, Cafetiere, Turkish Grind, Other Ground, which is
-- DEFAULT_COFFEE_PREPS in the same order.
--
-- 🔴 BUT THE FALLBACK IS ALL-OR-NOTHING, SO A TENANT'S OWN PREP TYPE DELETES
-- THE STANDARD SEVEN. Their own row IS visible to them (it carries their
-- company_id, which the policy admits); the global ones are not. So the
-- moment a tenant has one prep type of their own the result is no longer
-- empty, the fallback does not fire, and every grind dropdown in the app
-- shows that ONE option instead of eight. This policy is what makes "add your
-- own grind" behave like adding rather than replacing.
--
-- ── WHY A SECOND POLICY AND NOT A WIDER ONE ───────────────────────────────
--
-- 🔴 `tenant_company_access` IS `FOR ALL`. Adding `or company_id is null` to
-- IT would admit global rows to UPDATE and DELETE as well, and its WITH CHECK
-- defaults to the same expression, so INSERT too -- any tenant could then
-- rewrite or delete the grind vocabulary for every other tenant on the
-- platform. The read is the only part that should widen, so the widening gets
-- its own SELECT-only policy and the write path is left exactly as it was.
--
-- Permissive policies are OR'd within a command and the commands are
-- separate, so this adds global rows to SELECT and touches nothing else.
-- UPDATE and DELETE still have to satisfy tenant_company_access to find a
-- row, and global rows still fail it. The verify block asserts that rather
-- than trusting the reasoning. [[feedback_key_and_policy_must_agree]]
--
-- ── NOT A PERMISSION KEY ──────────────────────────────────────────────────
--
-- Nothing new can be DONE here. This is the vocabulary the grind dropdowns
-- have always offered, read from the table instead of from a constant, on
-- screens that already have their own gates.
--
-- ── WHAT THIS DOES NOT FIX ────────────────────────────────────────────────
--
-- No screen writes `prep_type` -- there is no insert, update or delete path
-- for it anywhere in the app, so adding your own grind is still a SQL job.
-- And `is_whole_bean` has no UI, so a prep type a tenant adds is ground (the
-- column default) with no way to say otherwise. Both are their own work.
--
-- 🔴 AND prep_type IS NOT ALONE. A generated sweep of prod -- every table
-- with RLS on, a company_id column and a policy filtering on it that does not
-- admit nulls -- found 12 tables where EVERY row is unreadable
-- (maintenance_template 67, parts_catalog 60, equipment_tech_contact 22,
-- prep_type 12, payment_terms 11, customer_category 8, management_type 7,
-- maintenance_program 6, consumable_type 6, order_statuses 5,
-- supplier_category 3, tax_jurisdiction 3) and 8 more where some are. This
-- file fixes the one that was asked for. [[gotcha_a_hand_listed_sweep_misses_most_of_it]]

begin;

drop policy if exists prep_type_global_read on public.prep_type;

create policy prep_type_global_read
  on public.prep_type
  for select
  to authenticated
  using (company_id is null);

comment on policy prep_type_global_read on public.prep_type is
  'Lets any signed-in user READ the global grind vocabulary. The rows are '
  'platform seed data with no company_id, which tenant_company_access cannot '
  'admit because NULL IN (...) is never true. SELECT only and deliberately '
  'so: that policy is FOR ALL, and widening it instead would let any tenant '
  'edit or delete the vocabulary for every other tenant.';

-- ── Verify ────────────────────────────────────────────────────────────────
--
-- 🔴 NO `set role`. A migration that touches role discards db push's own role
-- and CI dies recording the migration after the body has committed
-- ([[gotcha_reset_role_discards_the_clients_role]]), so this asserts the
-- SHAPE that makes the write path impossible to widen by accident. The
-- behaviour -- read opens, write stays shut -- is proved on a local fixture
-- where the role CAN be changed, and on the app afterwards.

do $$
declare
  v_cmd  "char";
  v_perm boolean;
  v_qual text;
  v_roles text;
  v_bad  text;
begin
  select pol.polcmd, pol.polpermissive, pg_get_expr(pol.polqual, pol.polrelid),
         (select string_agg(r.rolname, ',' order by r.rolname)
            from unnest(pol.polroles) x join pg_roles r on r.oid = x)
    into v_cmd, v_perm, v_qual, v_roles
    from pg_policy pol
   where pol.polrelid = 'public.prep_type'::regclass
     and pol.polname = 'prep_type_global_read';

  if v_cmd is null then
    raise exception 'prep_type_global_read was not created';
  end if;
  -- 'r' is SELECT. Anything else would widen a write path.
  if v_cmd <> 'r' then
    raise exception 'prep_type_global_read is not SELECT-only (polcmd=%)', v_cmd;
  end if;
  if not v_perm then
    raise exception 'prep_type_global_read is RESTRICTIVE, so it would NARROW reads instead of widening them';
  end if;
  if v_roles is distinct from 'authenticated' then
    raise exception 'prep_type_global_read applies to % rather than authenticated alone', coalesce(v_roles, '<public>');
  end if;
  if v_qual is distinct from '(company_id IS NULL)' then
    raise exception 'prep_type_global_read admits more than the global rows: %', v_qual;
  end if;

  -- 🔴 THE SAFETY PROPERTY. No policy other than a SELECT one may admit a
  -- null company_id, on either side -- USING finds rows for UPDATE/DELETE,
  -- WITH CHECK admits them on INSERT/UPDATE.
  select string_agg(pol.polname || ' (' || pol.polcmd::text || ')', ', ' order by pol.polname)
    into v_bad
    from pg_policy pol
   where pol.polrelid = 'public.prep_type'::regclass
     and pol.polcmd <> 'r'
     and (coalesce(pg_get_expr(pol.polqual, pol.polrelid), '') ilike '%company_id is null%'
       or coalesce(pg_get_expr(pol.polwithcheck, pol.polrelid), '') ilike '%company_id is null%');
  if v_bad is not null then
    raise exception 'a non-SELECT policy now admits global rows, so a tenant could edit the shared vocabulary: %', v_bad;
  end if;

  -- And the policy it sits beside is untouched.
  if not exists (
    select 1 from pg_policy
     where polrelid = 'public.prep_type'::regclass
       and polname = 'tenant_company_access'
       and polcmd = '*'
  ) then
    raise exception 'tenant_company_access is missing or no longer FOR ALL';
  end if;

  if not (select relrowsecurity from pg_class where oid = 'public.prep_type'::regclass) then
    raise exception 'RLS is not enabled on prep_type';
  end if;

  raise notice 'prep_type_global_read: SELECT-only, authenticated, (company_id IS NULL); write path unchanged';
end $$;

commit;
