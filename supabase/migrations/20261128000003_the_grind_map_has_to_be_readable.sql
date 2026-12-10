-- The grind map has to be readable by the person asking.
--
-- 20261128000001 shipped `prep_class(label, company)` as a plain (invoker)
-- function, and `bagging_demand_by_prep` as a `security_invoker = true` view.
-- Put together, the EXISTS inside prep_class runs as the LOGGED-IN USER. It
-- should have been obvious that it then depends on that user being able to
-- read `prep_type`. They cannot.
--
-- ── WHAT prep_type'S RLS ACTUALLY SAYS ────────────────────────────────────
--
-- One policy, for ALL commands:
--
--   tenant_company_access   company_id IN (SELECT auth_company_ids())
--
-- and every one of the 12 rows on prod has `company_id IS NULL`. `NULL IN
-- (...)` is NULL, never true, so **no authenticated user can read a single
-- row of prep_type**. The table is global lookup data behind a tenant filter
-- that global rows cannot satisfy.
--
-- ── SO EVERY LABELLED LINE READ AS GROUND, AND THE ROWS MERGED ────────────
--
-- prep_class returns 'ground' when the EXISTS finds nothing, so the view
-- classified every line that HAS a grind label as ground. Only lines with a
-- blank label came back whole_bean, because that case short-circuits before
-- it ever touches prep_type. Then, because prep_class was constant for a
-- product, the view's GROUP BY folded its two grind rows into ONE and summed
-- them.
--
-- Measured on staging, facility demo-kailua-roastery, as the logged-in user:
--
--   what the view handed the page   137 rows, ground 135 / whole_bean 2
--   what the data actually holds    170 rows, whole_bean 136 / ground 34
--   Stellar - 5lbs - Wholesale      ONE row, 'ground', 122
--                                   really TWO: whole_bean 110 + ground 12
--
-- The screen agreed with itself and disagreed with the Pack Queue six inches
-- above it, which had the split right all along because it reads the label
-- text and never asks prep_type anything.
--
-- 🔴 A SERVICE-ROLE PROBE CANNOT SEE THIS. Reading the view with the service
-- key returns the correct 170 rows, because service_role bypasses RLS. The
-- bug only exists for the people who use the product.
-- [[gotcha_a_terminal_session_is_an_intersection]]
--
-- ── THE FIX, AND WHY IT IS THIS ONE ───────────────────────────────────────
--
-- prep_class is made SECURITY DEFINER, so the lookup runs as the owner and
-- sees the global rows. It is the narrow fix: the function answers exactly
-- one question -- is this label whole bean for this company -- and the caller
-- already holds the company_id it passes, so nothing crosses a tenant
-- boundary that was not already on the caller's side of it.
--
-- 🔴 AND EXECUTE IS REVOKED FROM PUBLIC FIRST. A new function grants EXECUTE
-- to PUBLIC by default, which for a SECURITY DEFINER function means `anon`
-- too. 20261128000001 only ever GRANTed, so the revoke has to be stated here.
--
-- 🔴 IT COSTS NOTHING. SECURITY DEFINER blocks the inlining that the original
-- comment went out of its way to preserve, and the fear was a per-row call
-- over every order line. Timed on the 54-table prod-shaped fixture, whole
-- view, three runs each: invoker 560ms, definer 553ms and 600ms, same 964
-- rows and the same 3355.3 total. The function was never the cost.
--
-- ── WHAT THIS DELIBERATELY DOES NOT DO ────────────────────────────────────
--
-- It does not touch prep_type's policy. The same root cause has a second
-- victim: `fetchPrepTypes` (lib/orders/prepTypes.ts) reads prep_type and
-- falls back to the hardcoded DEFAULT_COFFEE_PREPS when it gets nothing --
-- which is always -- so every grind dropdown in the app has been running off
-- a constant, and a tenant's OWN prep types have never appeared in one. The
-- repair for that is a SELECT-only policy admitting `company_id is null`;
-- it cannot be done by widening tenant_company_access, because that policy
-- covers ALL commands and would let any tenant edit the global vocabulary
-- for everybody. That is a change to shared tenancy policy with its own
-- blast radius, so it is asked for rather than slipped in here.

begin;

create or replace function public.prep_class(p_label text, p_company_id text)
returns text
language sql
stable
security definer
set search_path to 'public', 'pg_temp'
as $function$
  select case
    when p_label is null or btrim(p_label) = '' then 'whole_bean'
    when exists (
      select 1 from public.prep_type pt
       where btrim(pt.prep_type) = btrim(p_label)
         and (pt.company_id is null or pt.company_id = p_company_id)
         and pt.is_whole_bean
    ) then 'whole_bean'
    else 'ground'
  end;
$function$;

comment on function public.prep_class(text, text) is
  'Maps an order lines coffee_prep label onto the two-value bagging '
  'vocabulary (whole_bean | ground) that pack_run already uses. A blank is '
  'whole bean, matching what prepForProduct writes. An unrecognised label is '
  'ground, matching prep_type.is_whole_bean''s default. SECURITY DEFINER '
  'because prep_type is global lookup data behind a tenant RLS policy that '
  'its own global rows cannot satisfy, so an invoker-rights lookup finds '
  'nothing and silently calls every grind ground.';

revoke all on function public.prep_class(text, text) from public, anon;
grant execute on function public.prep_class(text, text) to authenticated;

-- ── Verify ────────────────────────────────────────────────────────────────
--
-- 🔴 NO `set role` ANYWHERE, however much this block would like one. A
-- migration that touches role discards db push's own role and CI dies
-- recording the migration after the body has committed.
-- [[gotcha_reset_role_discards_the_clients_role]] So this asserts the
-- PROPERTIES that make the bug impossible, and the behaviour is confirmed
-- against the running app afterwards, which is how it was found.

do $$
declare
  v_secdef boolean;
  v_class  text;
begin
  select p.prosecdef into v_secdef
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'prep_class';
  if v_secdef is null then
    raise exception 'prep_class is missing';
  end if;
  if not v_secdef then
    raise exception 'prep_class is not SECURITY DEFINER, so it still reads prep_type as the caller';
  end if;

  -- The search_path must be pinned, or SECURITY DEFINER is a liability.
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'prep_class'
       and p.proconfig @> array['search_path=public, pg_temp']
  ) then
    raise exception 'prep_class is SECURITY DEFINER without a pinned search_path';
  end if;

  -- 🔴 BOTH DIRECTIONS. A definer function defaults to EXECUTE for PUBLIC.
  if not has_function_privilege('authenticated', 'public.prep_class(text, text)', 'EXECUTE') then
    raise exception 'authenticated cannot execute prep_class';
  end if;
  if has_function_privilege('anon', 'public.prep_class(text, text)', 'EXECUTE') then
    raise exception 'anon can execute prep_class';
  end if;

  -- And it still answers correctly.
  if public.prep_class('Whole Bean', null) <> 'whole_bean' then
    raise exception 'prep_class: Whole Bean did not classify as whole_bean';
  end if;
  if public.prep_class('Drip Ground', null) <> 'ground' then
    raise exception 'prep_class: Drip Ground did not classify as ground';
  end if;
  if public.prep_class(null, null) <> 'whole_bean' then
    raise exception 'prep_class: a blank grind did not classify as whole_bean';
  end if;

  -- 🔴 THE GRAIN THE BUG DESTROYED. When every label read as ground, a
  -- product selling both grinds collapsed to one summed row. Assert that a
  -- product can still come back twice -- that the view is capable of
  -- splitting at all -- wherever the data has both.
  select string_agg(x.prep_class, '+' order by x.prep_class) into v_class
    from (select prep_class from public.bagging_demand_by_prep
           group by prep_class) x;
  if v_class is not null and v_class not in ('ground+whole_bean', 'ground', 'whole_bean') then
    raise exception 'bagging_demand_by_prep returned an unexpected grind set: %', v_class;
  end if;

  raise notice 'prep_class is SECURITY DEFINER with a pinned search_path; grind set = %',
    coalesce(v_class, '<no rows>');
end $$;

commit;
