-- Every roastery owns its own grind list.
--
-- Owner, 2026-11-28, asked what happens when a roastery does not want to
-- offer one of the global grinds, and chose this over a per-tenant hide list.
--
-- Until now `prep_type` was 12 rows that belong to nobody: platform seed data
-- every tenant shares and none can touch. `is_active` sits on the SHARED row,
-- so switching off "Turkish Grind" would have switched it off for every
-- roastery on the platform, and 20261128000004 made those rows readable but
-- deliberately not writable. There was no answer to "we do not sell that".
--
-- ── THIS IS THE CODEBASE'S OWN MODEL, NOT A NEW IDEA ──────────────────────
--
-- `restock_category` is 24 rows on prod and every one carries a company_id --
-- no globals at all, each roastery's list its own, edited in Configuration
-- with `config.restock_category`. `product_type` is 13 global and 15
-- tenant-owned. So a tenant owning its own lookup rows is the established
-- shape here; prep_type was the odd one out. It is also how Shopify does it:
-- a merchant owns their option values outright rather than inheriting a
-- platform list they cannot edit. [[feedback_shopify_is_the_gold_standard]]
--
-- ── THE GLOBAL ROWS STAY, AS A TEMPLATE AND AS HISTORY'S BACKSTOP ─────────
--
-- 🔴 THEY ARE NOT DELETED AND NOT DEACTIVATED, FOR TWO REASONS.
--
-- First, the trigger below seeds a new company from them, so they are the
-- template every roastery starts from.
--
-- Second, and this is the one that bites: `order_details.coffee_prep` stores
-- the LABEL AS TEXT, not a key -- nothing in the database references
-- prep_type_id at all (checked: zero foreign keys point at this table). So
-- when a roastery renames its "Drip Ground" to "Filter", every order line it
-- has ever written still says "Drip Ground". `prep_class` resolves
-- `company_id is null OR company_id = <the company>`, so the global row still
-- answers for those lines and they keep classifying as ground. Renaming is
-- therefore safe, and history does not get rewritten to match -- which is
-- also what Shopify does when you rename an option value.
--
-- ── WHAT THE SEED COPIES, AND WHY IT IS IDEMPOTENT ────────────────────────
--
-- The 7 ACTIVE global rows, with their sort_order and their is_whole_bean, to
-- each of the companies that exist. `where not exists` on the trimmed,
-- lowercased label means a company that has already added its own "Cold Brew
-- Ground" keeps the one it has instead of getting a duplicate, and re-running
-- this on a database that has already been seeded does nothing.
--
-- ── AND THE OFFER STOPS READING THE GLOBALS ───────────────────────────────
--
-- 🔴 THE SEED ALONE WOULD NOT HAVE WORKED. `fetchPrepTypes` asks for
-- `company_id.eq.X OR company_id.is.null` and filters `is_active`. After
-- seeding, a roastery that switched off its own "Turkish Grind" would still
-- have been offered the GLOBAL "Turkish Grind", which is active and now
-- readable -- the hide would have done nothing and looked broken. The query
-- is changed in the same commit to ask only for the company's own rows, and
-- the hardcoded fallback is kept for a company that somehow has none.
-- [[feedback_filter_the_offer_never_the_label]]

begin;

-- ── 1. Each company's own copy ────────────────────────────────────────────

insert into public.prep_type (prep_type, company_id, is_active, sort_order, is_whole_bean)
select g.prep_type, c.company_id, true, g.sort_order, g.is_whole_bean
  from public.companies c
  cross join (
    select prep_type, sort_order, is_whole_bean
      from public.prep_type
     where company_id is null
       and is_active
  ) g
 where not exists (
   select 1 from public.prep_type p
    where p.company_id = c.company_id
      and lower(btrim(p.prep_type)) = lower(btrim(g.prep_type))
 );

-- ── 2. One label per roastery ─────────────────────────────────────────────
--
-- 🔴 PARTIAL, so it never touches the global rows. Two of those carry the
-- label 'Whole Bean' (the live one and a 2026-04-09 retirement) and a unique
-- index over all rows would refuse to build. A tenant having two "Drip
-- Ground"s is a different thing: it is a list they edit, and two identical
-- options in a dropdown is the bug.

create unique index if not exists prep_type_one_label_per_company
  on public.prep_type (company_id, lower(btrim(prep_type)))
  where company_id is not null;

-- ── 3. A new roastery starts with the same list ───────────────────────────
--
-- 🔴 SECURITY DEFINER. Whoever creates a company is not necessarily able to
-- write prep_type rows for it -- their own company context does not include
-- a company that did not exist a moment ago, and tenant_company_access reads
-- `company_id IN (SELECT auth_company_ids())`. An invoker-rights trigger
-- would be refused by RLS and the new roastery would start with no grinds at
-- all, falling back to the hardcoded list and unable to edit any of it.

create or replace function public.seed_prep_types_for_company()
returns trigger
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
begin
  insert into public.prep_type (prep_type, company_id, is_active, sort_order, is_whole_bean)
  select g.prep_type, new.company_id, true, g.sort_order, g.is_whole_bean
    from public.prep_type g
   where g.company_id is null
     and g.is_active
     and not exists (
       select 1 from public.prep_type p
        where p.company_id = new.company_id
          and lower(btrim(p.prep_type)) = lower(btrim(g.prep_type))
     );
  return null;
end
$function$;

comment on function public.seed_prep_types_for_company() is
  'Gives a brand-new company its own copy of the active global prep types, so '
  'every roastery owns an editable grind list from the first day. SECURITY '
  'DEFINER because the creator has no tenant context for a company that did '
  'not exist yet, and RLS would refuse the insert.';

drop trigger if exists seed_prep_types_after_company_insert on public.companies;
create trigger seed_prep_types_after_company_insert
  after insert on public.companies
  for each row
  execute function public.seed_prep_types_for_company();

-- ── 4. The key ────────────────────────────────────────────────────────────
--
-- Mirrors `config.restock_category` exactly: the same Configuration tab, the
-- same four roles, the same four plans. A roastery that may rename its
-- restock categories may rename its grinds.
--
-- 🔴 `role_permissions` AND `plan_permissions` DO NOT HAVE THE SAME COLUMNS.
-- role_permissions carries `deny_message`; plan_permissions carries
-- `updated_reason` and `updated_by` and has no deny_message at all. The first
-- version of this file wrote deny_message to both -- the shape of the one
-- read off as the shape of the other -- and db push (staging) died on
-- 42703 at statement 9. Read each table, never infer one from its neighbour.
-- `sort_order` and `is_plan_gated` are taken from the model row too, so the
-- new key sorts next to it in the permissions screen instead of jumping to 0.

insert into public.permissions
  (permission_id, category, label, description, is_plan_gated, sort_order)
select 'config.prep_type', m.category, 'Manage grinds',
       'Add, rename, hide and classify the grind options this roastery offers.',
       m.is_plan_gated, m.sort_order
  from public.permissions m
 where m.permission_id = 'config.restock_category'
on conflict (permission_id) do nothing;

insert into public.role_permissions (role_id, permission_id, granted, deny_message)
select rp.role_id, 'config.prep_type', rp.granted, rp.deny_message
  from public.role_permissions rp
 where rp.permission_id = 'config.restock_category'
on conflict (role_id, permission_id) do nothing;

insert into public.plan_permissions (plan_id, permission_id, granted, updated_reason)
select pp.plan_id, 'config.prep_type', pp.granted,
       'Mirrors config.restock_category: a roastery that can edit its restock categories can edit its grinds.'
  from public.plan_permissions pp
 where pp.permission_id = 'config.restock_category'
on conflict (plan_id, permission_id) do nothing;

-- ── 5. Verify ─────────────────────────────────────────────────────────────

do $$
declare
  n        integer;
  n_global integer;
  bad      text;
begin
  select count(*) into n_global
    from public.prep_type where company_id is null and is_active;
  if n_global = 0 then
    raise exception 'there are no active global prep types to seed from';
  end if;

  -- 🔴 EVERY company, not "most". A company seeded short would silently offer
  -- a shorter grind list than the one next door.
  select string_agg(c.company_id || ' (' || x.have || '/' || n_global || ')', ', ' order by c.company_id)
    into bad
    from public.companies c
    cross join lateral (
      select count(*) as have
        from public.prep_type p
        join public.prep_type g
          on g.company_id is null and g.is_active
         and lower(btrim(g.prep_type)) = lower(btrim(p.prep_type))
       where p.company_id = c.company_id
    ) x
   where x.have < n_global;
  if bad is not null then
    raise exception 'these companies did not get the full grind list: %', bad;
  end if;

  -- The globals are untouched: still there, still active, still the template.
  select count(*) into n from public.prep_type where company_id is null and is_active;
  if n <> n_global then
    raise exception 'the seed changed the global rows';
  end if;

  -- 🔴 AND NO COMPANY GOT A DUPLICATE. The index would have refused, but a
  -- refusal is the thing this is here to prove did not happen quietly.
  select string_agg(company_id || ' ' || lower(btrim(prep_type)), ', ')
    into bad
    from public.prep_type
   where company_id is not null
   group by company_id, lower(btrim(prep_type))
  having count(*) > 1;
  if bad is not null then
    raise exception 'duplicate labels within a company: %', bad;
  end if;

  if not exists (
    select 1 from pg_trigger
     where tgrelid = 'public.companies'::regclass
       and tgname = 'seed_prep_types_after_company_insert'
       and not tgisinternal
  ) then
    raise exception 'the new-company seed trigger is missing';
  end if;

  if not exists (select 1 from public.permissions where permission_id = 'config.prep_type') then
    raise exception 'config.prep_type was not created';
  end if;

  -- 🔴 THE KEY AND THE POLICY MUST ADMIT THE SAME ROLES, BOTH DIRECTIONS.
  -- [[feedback_key_and_policy_must_agree]]
  select string_agg(d.role_id, ', ' order by d.role_id) into bad
    from (
      (select role_id from public.role_permissions where permission_id = 'config.prep_type' and granted
       except
       select role_id from public.role_permissions where permission_id = 'config.restock_category' and granted)
      union all
      (select role_id from public.role_permissions where permission_id = 'config.restock_category' and granted
       except
       select role_id from public.role_permissions where permission_id = 'config.prep_type' and granted)
    ) d(role_id);
  if bad is not null then
    raise exception 'config.prep_type and config.restock_category differ on roles: %', bad;
  end if;

  select string_agg(d.plan_id, ', ' order by d.plan_id) into bad
    from (
      (select plan_id from public.plan_permissions where permission_id = 'config.prep_type' and granted
       except
       select plan_id from public.plan_permissions where permission_id = 'config.restock_category' and granted)
      union all
      (select plan_id from public.plan_permissions where permission_id = 'config.restock_category' and granted
       except
       select plan_id from public.plan_permissions where permission_id = 'config.prep_type' and granted)
    ) d(plan_id);
  if bad is not null then
    raise exception 'config.prep_type and config.restock_category differ on plans: %', bad;
  end if;

  -- 🔴 THIS IS THE TOTAL, NOT THE NUMBER INSERTED. A roastery that already
  -- had grinds of its own keeps them, so the two differ, and a log line that
  -- said "seeded 36" when it inserted 34 would be a number nobody could
  -- reconcile against companies x globals.
  select count(*) into n from public.prep_type where company_id is not null;
  raise notice 'prep_type now holds % tenant-owned grind rows across % companies, from % active global ones',
    n, (select count(*) from public.companies), n_global;
end $$;

commit;
