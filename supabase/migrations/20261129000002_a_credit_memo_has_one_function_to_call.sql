-- A credit memo has one function to call.
--
-- "Issue credit memo" on the customer A/R tab has failed at the database
-- every time since 2026-08-29. No credit memo was ever issued through it:
-- credit_memos has 0 rows on prod.
--
-- ── WHY ──────────────────────────────────────────────────────────────────
--
-- 20260728000005 created
--
--   create_credit_memo(p_company_id, p_customer_id, p_amount_cents,
--                      p_applied_to_order_id, p_reason, p_created_by,
--                      p_credit_date default current_date)
--
-- 20260829000003 meant to REPLACE it with the same function plus
-- `p_waived_order_detail_id text default null`, for the late-fee waiver.
-- CREATE OR REPLACE matches on the argument list, and a new argument list is
-- a new function, so it ADDED a second overload and left the first in place.
--
-- Every call that names the 7 original arguments now fits both: the 7-arg
-- one exactly, the 8-arg one through its default. Postgres refuses to pick
-- (42725 "function ... is not unique") and PostgREST refuses before it gets
-- there (HTTP 300, PGRST203 "Could not choose the best candidate function").
-- createCreditMemo (strata-app lib/ar/arActions.ts) sends exactly those 7
-- keys. waiveLateFee sends the 8th, which only the 8-arg one accepts, so the
-- waiver kept working and hid the break.
--
-- ── WHY DROPPING THE 7-ARG ONE IS SAFE ───────────────────────────────────
--
-- The two prod bodies (pg_get_functiondef, 2026-11-29) are identical except
-- that the 8-arg one also writes
--
--   waived_order_detail_id = NULLIF(p_waived_order_detail_id, '')
--
-- With the 8th argument absent that is NULL, and NULL is what the 7-arg one
-- leaves there: the column has no default, guard_credit_memo_valid never
-- reads it, and its partial unique index skips NULLs. Same auth check, same
-- amount check, same gap-free number allocation in the same transaction,
-- same return value, same SECURITY INVOKER, same owner, same EXECUTE grants
-- (authenticated, service_role). So every 7-arg call does exactly what it
-- would have done had it ever resolved.
--
-- Nothing else calls the 7-arg one: no other function body names
-- create_credit_memo, and plpgsql calls leave no pg_depend row anyway. DROP
-- runs without CASCADE, so a dependency we missed stops the release here
-- instead of being dropped with it.
--
-- ── THE SWEEP ────────────────────────────────────────────────────────────
--
-- This was the only overloaded function in `public` on prod (pg_proc,
-- 2026-11-29). After this migration there are none; the verify block below
-- names any it finds as a WARNING in the push log.

begin;

-- ── 1. The survivor must be there before the other one goes ──────────────
do $$
begin
  if to_regprocedure('public.create_credit_memo(text, text, bigint, text, text, text, date, text)') is null then
    raise exception 'the 8-arg create_credit_memo is missing; dropping the 7-arg one would leave no way to issue a credit memo';
  end if;
end $$;

-- ── 2. Drop the 7-arg overload ───────────────────────────────────────────
drop function if exists public.create_credit_memo(text, text, bigint, text, text, text, date);

-- ── 3. The survivor's EXECUTE, stated rather than inherited ──────────────
-- Unchanged from prod: authenticated (the A/R actions run as the signed-in
-- user) and service_role. Never PUBLIC or anon. The function is SECURITY
-- INVOKER, so RLS on credit_memos (invoice.void) still decides the insert.
revoke execute on function public.create_credit_memo(text, text, bigint, text, text, text, date, text) from public, anon;
grant  execute on function public.create_credit_memo(text, text, bigint, text, text, text, date, text) to authenticated, service_role;

-- ── 4. Verify ────────────────────────────────────────────────────────────
do $$
declare
  n   int;
  r   record;
  sig regprocedure := 'public.create_credit_memo(text, text, bigint, text, text, text, date, text)'::regprocedure;
begin
  select count(*) into n
    from pg_proc p join pg_namespace s on s.oid = p.pronamespace
   where s.nspname = 'public' and p.proname = 'create_credit_memo';
  if n <> 1 then
    raise exception 'expected exactly one public.create_credit_memo, found %', n;
  end if;

  -- The Issue credit memo button's call: the 7 named arguments. EXPLAIN
  -- resolves the function without running it (it is VOLATILE, so the planner
  -- will not fold it), and raises 42725 if the call is ambiguous.
  execute $q$explain select public.create_credit_memo(
      p_company_id := 'x'::text, p_customer_id := 'x'::text,
      p_amount_cents := 1::bigint, p_applied_to_order_id := 'x'::text,
      p_reason := null::text, p_created_by := 'x'::text,
      p_credit_date := null::date)$q$;

  -- The late-fee waiver's call: all 8.
  execute $q$explain select public.create_credit_memo(
      p_company_id := 'x'::text, p_customer_id := 'x'::text,
      p_amount_cents := 1::bigint, p_applied_to_order_id := 'x'::text,
      p_reason := null::text, p_created_by := 'x'::text,
      p_credit_date := null::date, p_waived_order_detail_id := 'x'::text)$q$;

  if has_function_privilege('anon', sig, 'execute') then
    raise exception 'anon may execute create_credit_memo';
  end if;
  if not has_function_privilege('authenticated', sig, 'execute') then
    raise exception 'authenticated may not execute create_credit_memo; the A/R tab could not issue a memo';
  end if;
  if not has_function_privilege('service_role', sig, 'execute') then
    raise exception 'service_role may not execute create_credit_memo';
  end if;

  -- Any other overloaded name is reported, not fatal: it is not this fix,
  -- and an unrelated function must not roll back the credit memo repair.
  -- Prod had none besides this one on 2026-11-29.
  for r in
    select p.proname, count(*) as k
      from pg_proc p join pg_namespace s on s.oid = p.pronamespace
     where s.nspname = 'public' and p.prokind in ('f', 'p')
     group by p.proname having count(*) > 1
  loop
    raise warning 'public.% still has % overloads; a call that fits more than one fails with 42725 / PGRST203', r.proname, r.k;
  end loop;
end $$;

-- PostgREST picks the function from its schema cache, which still lists both
-- until it reloads; until then the button keeps getting PGRST203. Delivered
-- on commit.
notify pgrst, 'reload schema';

commit;
