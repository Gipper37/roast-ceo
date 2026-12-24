-- the shop only order status email switch is gone
--
-- WHAT WAS WRONG
--  shop_config.order_status_emails_enabled (20261116000002) was the first home of the
--  switch that says whether a customer is emailed when an order is packed, shipped or
--  delivered, or canceled. 20261213000002 moved it to companies.order_status_emails_enabled,
--  because it covers orders typed in as well as shop orders and 3 of 5 companies have no
--  shop_config row, copied every shop that had it on, and left the old column for a later
--  migration to drop once no app read or wrote it. Nothing does now:
--   - The app reads the switch from companies alone (lib/shop/orderStatusEmailSetting.ts,
--     configuration/page.tsx) and writes it only through set_order_status_emails.
--     patchShopConfig refuses the old key by name. The app prod serves (9259ea8d, read off
--     /api/build-id 2026-12-23) has no reader or writer of the shop_config column (git
--     grep); the app stopped writing it in e89bf51e (2026-12-14).
--   - shop_config's select('*') readers (Shop settings, the storefront, the order page)
--     never use the field, so a missing column changes nothing they show.
--   - No function's code names it. The one function naming order_status_emails_enabled at
--     all is set_order_status_emails, which writes companies and mentions shop_config only
--     in a comment. No view, policy, trigger, index or publication depends on the column
--     (pg_depend: its one dependent is its own default), and no cron job names it.
--  Prod, read-only, 2026-12-23: 2 shop_config rows, neither with it on, so no row is on
--  while its company is off. Staging, the same day: 1 row, on, and its company's switch is
--  on too.
--
-- WHAT THIS DOES
--  Drops shop_config.order_status_emails_enabled. Nothing else.
--  It does NOT repeat 20261213000002's copy, which that migration's FOLLOW-UP note planned.
--  The copy was for the days when the old app still wrote this column; it has not since
--  e89bf51e reached prod. Since then the company switch is the only one any screen shows or
--  changes, so a value left here is stale, and copying it could turn customer emails back
--  on for a roaster who turned them off in Configuration. On prod there is nothing to copy
--  anyway. The count of rows that still held true is printed as a NOTICE, for the log.
--  No app change is needed for this; the app commit beside it corrects a comment and a test
--  fixture.
--  Lock: AccessExclusiveLock on shop_config only, taken first and held to the commit so no
--  write lands between the checks and the drop. The drop rewrites no rows. companies is
--  only read.
--
-- HOW IT IS PROVED
--  P1 raises unless the column is there, the company switch and its door are there, no
--  function's code (comments stripped) names both order_status_emails_enabled and
--  shop_config, and nothing depends on the column but its own default. Each of P1's queries
--  was run read-only on prod and on staging on 2026-12-23 and holds on both. Controls, on
--  prod the same day: the function test run on the unstripped text finds
--  set_order_status_emails (by its comment), and the dependency test with the default left
--  in finds that default.
--  The drop has no CASCADE: anything P1 missed that depends on the column stops it.
--  V1 raises unless the column is gone and the company switch, its default and its door
--  are still there.
--  Run whole, 2026-12-23, on a throwaway local Postgres 17 holding shop_config, companies
--  and set_order_status_emails as prod has them (one shop on while its company is off): exit
--  0, one COMMIT, the NOTICE read "1 rows held true, 1 of them while the company switch is
--  off", the company switch was left off, and the column was gone. Controls on the same
--  fixture, each raised in P1 and changed nothing: a function reading
--  s.order_status_emails_enabled from shop_config (named), a view on the column, a policy
--  on it, an UPDATE OF trigger on it, set_order_status_emails dropped, and a second run
--  after the drop. V1 alone, run with the column still there, raised.
--  Not rehearsed on staging itself: this file's begin/commit rule out the include-and-roll-
--  back dry run there.
--
-- ROLLBACK (no down file; never edit this once applied):
--  alter table public.shop_config
--    add column order_status_emails_enabled boolean not null default false;
--  The values do not come back, but every prod row held false on 2026-12-23, nothing reads
--  the column, and the company switch is the one in force.

begin;
set local lock_timeout = '5s';

lock table public.shop_config in access exclusive mode;

-- P1. Preconditions.
do $pre$
declare
  v_fns  text;
  v_deps text;
  v_on   int;
  v_off  int;
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'shop_config'
                    and column_name = 'order_status_emails_enabled' and data_type = 'boolean') then
    raise exception 'P1: shop_config.order_status_emails_enabled is not the boolean 20261116000002 added';
  end if;

  -- The switch's home stays: the column the app reads and the only door that writes it.
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'companies'
                    and column_name = 'order_status_emails_enabled'
                    and is_nullable = 'NO' and column_default = 'false')
     or to_regprocedure('public.set_order_status_emails(text, boolean)') is null then
    raise exception 'P1: companies.order_status_emails_enabled or set_order_status_emails is missing, so this column may still be the switch';
  end if;

  -- No function's code reads or writes it. Comments are stripped: set_order_status_emails
  -- says "when it lived on shop_config" in one. strpos, not like: in a like pattern _ matches
  -- any character, and 'shop.configure' would match.
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text)
    into v_fns
    from pg_proc p
   where strpos(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), 'order_status_emails_enabled') > 0
     and strpos(regexp_replace(p.prosrc, '--[^\n]*', '', 'g'), 'shop_config') > 0;
  if v_fns is not null then
    raise exception 'P1: these functions may still read shop_config.order_status_emails_enabled: %', v_fns;
  end if;

  -- Nothing hangs off the column but its own default. Postgres would refuse the drop
  -- anyway; this names the object.
  select string_agg(pg_describe_object(d.classid, d.objid, d.objsubid), ', ')
    into v_deps
    from pg_depend d
    join pg_attribute a on a.attrelid = d.refobjid and a.attnum = d.refobjsubid
   where d.refclassid = 'pg_class'::regclass
     and d.refobjid = 'public.shop_config'::regclass
     and a.attname = 'order_status_emails_enabled'
     and d.classid <> 'pg_attrdef'::regclass;
  if v_deps is not null then
    raise exception 'P1: these depend on shop_config.order_status_emails_enabled: %', v_deps;
  end if;

  select count(*) filter (where s.order_status_emails_enabled),
         count(*) filter (where s.order_status_emails_enabled and not coalesce(c.order_status_emails_enabled, false))
    into v_on, v_off
    from public.shop_config s
    left join public.companies c on c.company_id = s.company_id;
  raise notice 'shop_config.order_status_emails_enabled: % rows held true, % of them while the company switch is off (that switch is the one in force)',
    v_on, v_off;
end
$pre$;

-- 1. The drop. No CASCADE.
alter table public.shop_config drop column order_status_emails_enabled;

-- V1. Postconditions.
do $verify$
begin
  if exists (select 1 from pg_attribute
              where attrelid = 'public.shop_config'::regclass
                and attname = 'order_status_emails_enabled' and not attisdropped) then
    raise exception 'V1: shop_config.order_status_emails_enabled is still there';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'companies'
                    and column_name = 'order_status_emails_enabled'
                    and is_nullable = 'NO' and column_default = 'false')
     or to_regprocedure('public.set_order_status_emails(text, boolean)') is null then
    raise exception 'V1: the company switch or its door is gone';
  end if;
end
$verify$;

notify pgrst, 'reload schema';

commit;
