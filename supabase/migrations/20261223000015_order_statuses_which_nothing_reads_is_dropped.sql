-- order_statuses, a table nothing reads, is dropped (sales_city stays: the old app reads it)
--
-- WHAT WAS WRONG
--  order_statuses is left over from the app's first months and nothing has used it since.
--  It costs nothing to keep, but every audit has to stop and decide it is dead (the RLS
--  sweep behind 20261128000004 counted its 5 rows among the "unreadable" ones, and the
--  app's docs/NEXT.md grades it a dead table), and it misleads: a comment in the shop said
--  order status was driven by order_statuses. It is not. orders.order_status is free text
--  and nothing looks it up. Its only policy is tenant_company_access, and all 5 rows have
--  company_id null, so no signed-in user could ever read a row of it through the API.
--
--  Prod, read-only, 2026-12-23 and 2026-12-24:
--   5 rows, all global (company_id null), last written 2026-05-15.
--   No foreign key points at it. No view, rule or policy elsewhere depends on it. No
--   function body names it. No cron job names it. It is in no publication. What depends
--   on it is only its own: primary key, defaults, audit triggers, the demo read-only
--   trigger and the tenant policy. All of that goes with it.
--   pg_stat_statements (reset 2026-04-02) holds no read of it but postgres's own: hand-run
--   audits and pg_dump. The old app's client (below) never reads it.
--   The app names it only in its two generated type files and that one comment; the app
--   change that goes with this removes all three. The prod app (origin/main) reads it
--   nowhere, so this is safe to release before the app.
--  Staging, 2026-12-23: it exists and is empty. Nothing else there depends on it.
--
-- WHY sales_city IS NOT DROPPED HERE
--  The to-do named it too, and STRATA never reads it, but something else does. A client
--  that connects as postgres reads 79 tables and views (60 tables, 19 views, through 91
--  distinct quoted-column SELECTs), many with a per-user filter (WHERE "user_email" = $1
--  AND "company_id" = $2 AND "facility_id" = $3), and its list includes tables nothing in
--  STRATA reads (app_menu, onboarding_slides, sales_region, sales_city). That is the
--  shape of the old AppSheet app. order_statuses is not on its list. It has read
--  sales_city 1,233 times since 2026-04-02. Its reads stopped in April 2026: the newest
--  of its statement entries in pg_stat_statements was made 2026-04-11, and none exists
--  for the order graph views as re-created on 2026-09-21 and 2026-12-09, which a sync
--  would have read. Its last insert was 2026-04-06. (The reads of app_menu,
--  onboarding_slides and sales_region on 2026-12-16 08:33-08:37 UTC were not a sync:
--  80 tables were read in alphabetical order that morning, 66 of them tables the old
--  app never names.) Ryan said on 2026-12-24 that AppSheet is retired. sales_city is
--  still left for its own later migration, so that this one stays a single drop.
--
-- WHAT THIS DOES
--  G1 refuses, and drops nothing, if the table has started to matter since it was
--  measured: a row that is not one recorded below, a row written after 2026-12-23,
--  anything outside the table depending on it or on its row type, a function or cron job
--  naming it, or a publication carrying it. Then one DROP, without CASCADE, so Postgres
--  itself also refuses if anything depends on it. V1 checks it and its row type are gone.
--  Then PostgREST is told to reload, so the API stops listing it.
--  All of it is one transaction, so a refusal from G1 or V1 leaves the table as it was
--  however the file is run. If it cannot get the table's lock in 5s it gives up and
--  changes nothing, instead of waiting.
--
-- RESTORE RECORD (dropping a table cannot be undone, so here is what was in it)
--  Rows (status_id = display_name, sort_order, company_id null):
--    Draft 0 (written 2026-05-15), Open 1, Packed 2, Delivered 3, Canceled 4 (written
--    2026-02-24, last updated 2026-02-25).
--  Definition, as prod held it on 2026-12-24 (matches 00000000000000_baseline.sql, plus
--  the demo trigger every tenant table carries):
--    status_id text not null primary key, display_name text not null,
--    sort_order integer default 0, company_id text,
--    created_at timestamptz default now(), updated_at timestamptz not null default now();
--    RLS on, policy tenant_company_access to authenticated (company_id in
--    auth_company_ids(), both ways); triggers trg_audit_insert (handle_new_record),
--    trg_audit_update (handle_updated_record), zzz_guard_demo_readonly
--    (guard_demo_readonly).
--    Grants were only the defaults a table made by postgres in public gets (authenticated
--    and service_role, nothing for anon), so a rebuild needs no grant statement.
--
-- ROLLBACK (no down file; never edit this once applied): recreate the table from the
--  definition above and insert the five rows.

begin;

set local lock_timeout = '5s';

-- G1. Nothing has come to depend on order_statuses since 2026-12-23.
do $guard$
declare
  v_rel     regclass := to_regclass('public.order_statuses');
  v_type    oid;
  v_n       bigint;
  v_cutoff  timestamptz := '2026-12-24 00:00:00+00';
begin
  if v_rel is null then
    return;  -- already gone: nothing to guard
  end if;

  -- Anything outside the table that depends on it: a foreign key from another table, a
  -- view or rule, a policy on another table. Its own key, triggers, policy, defaults,
  -- indexes, toast table and row type are allowed; they go with it.
  select count(*) into v_n
    from pg_depend d
   where d.refclassid = 'pg_class'::regclass
     and d.refobjid = v_rel
     and d.objid <> v_rel
     and not (
          (d.classid = 'pg_type'::regclass and d.deptype = 'i')
       or (d.classid = 'pg_constraint'::regclass
           and exists (select 1 from pg_constraint c where c.oid = d.objid and c.conrelid = v_rel))
       or (d.classid = 'pg_trigger'::regclass
           and exists (select 1 from pg_trigger t where t.oid = d.objid and t.tgrelid = v_rel))
       or (d.classid = 'pg_policy'::regclass
           and exists (select 1 from pg_policy p where p.oid = d.objid and p.polrelid = v_rel))
       or (d.classid = 'pg_attrdef'::regclass
           and exists (select 1 from pg_attrdef a where a.oid = d.objid and a.adrelid = v_rel))
       or (d.classid = 'pg_class'::regclass
           and (exists (select 1 from pg_index i where i.indexrelid = d.objid and i.indrelid = v_rel)
                or exists (select 1 from pg_class t where t.oid = d.objid and t.relkind in ('t', 'S'))))
     );
  if v_n > 0 then
    raise exception 'G1: order_statuses has % dependent object(s) outside itself, so something uses it now. Not dropping it.', v_n;
  end if;

  -- The row type used anywhere else: a column of another table, a function argument.
  select c.reltype into v_type from pg_class c where c.oid = v_rel;
  select count(*) into v_n
    from pg_depend d
   where d.refclassid = 'pg_type'::regclass
     and d.refobjid = v_type
     and not (d.classid = 'pg_type'::regclass and d.deptype = 'i')   -- its own array type
     and not (d.classid = 'pg_class'::regclass and d.objid = v_rel);
  if v_n > 0 then
    raise exception 'G1: the row type of order_statuses is used by % other object(s). Not dropping it.', v_n;
  end if;

  -- A function that names it. plpgsql bodies are not tracked by pg_depend.
  select count(*) into v_n
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname not in ('pg_catalog', 'information_schema')
     and p.prosrc ~* '\morder_statuses\M';
  if v_n > 0 then
    raise exception 'G1: % function(s) name order_statuses. Not dropping it.', v_n;
  end if;

  select count(*) into v_n from pg_publication_rel pr where pr.prrelid = v_rel;
  if v_n > 0 then
    raise exception 'G1: order_statuses is in % publication(s). Not dropping it.', v_n;
  end if;

  -- Staging has no pg_cron, so cron.job is read only where it exists.
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    execute 'select count(*) from cron.job where command ~* $1'
       into v_n
      using '\morder_statuses\M';
    if v_n > 0 then
      raise exception 'G1: % cron job(s) name order_statuses. Not dropping it.', v_n;
    end if;
  end if;

  -- The rows. Every row must be one in the restore record above and none written since.
  execute 'select count(*) from public.order_statuses
            where status_id not in (''Draft'', ''Open'', ''Packed'', ''Delivered'', ''Canceled'')
               or company_id is not null
               or greatest(created_at, updated_at) >= $1'
     into v_n using v_cutoff;
  if v_n > 0 then
    raise exception 'G1: order_statuses has % row(s) that are not in this migration''s restore record or were written after 2026-12-23. Not dropping it.', v_n;
  end if;
end
$guard$;

-- No CASCADE: Postgres refuses if anything still depends on it.
drop table if exists public.order_statuses;

-- V1. It is gone, row type and all, and sales_city is still there.
do $verify$
begin
  if to_regclass('public.order_statuses') is not null then
    raise exception 'V1: order_statuses is still there';
  end if;
  if to_regtype('public.order_statuses') is not null then
    raise exception 'V1: the row type of order_statuses is still there';
  end if;
  if to_regclass('public.sales_city') is null then
    raise exception 'V1: sales_city is gone, and only order_statuses was meant to go';
  end if;
end
$verify$;

notify pgrst, 'reload schema';

commit;
