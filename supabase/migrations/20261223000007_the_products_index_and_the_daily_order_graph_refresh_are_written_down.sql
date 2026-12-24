-- the products index and the daily order graph refresh are written down
--
-- WHAT WAS WRONG
--  Two settings were made by hand on prod on 2026-10-26, when the database saturated and
--  pages stopped loading for two roasteries, and neither was ever written into a migration:
--   1. idx_products_company_active_weight ON products (company_id, is_active, weight_lbs).
--      products had no index on company_id at all, so a query called ~45,000 times read and
--      sorted the whole table every time (normally 69 ms, 13-18 s each under that load).
--   2. The pg_cron job refresh-order-graphs, which refreshes mv_order_graphs_week through
--      refresh_order_graphs(). It ran every hour at :05 ('5 * * * *'), through the working
--      day, mean 11.5 s, worst 105 s. It was moved to once a day at 13:10 UTC
--      ('10 13 * * *', 03:10 in Hawaii, off shift).
--  No migration creates the index (git grep, every branch: nothing). The only file that
--  schedules the job is _archive/20260409160000_materialize_order_graphs.sql, at the old
--  hourly time, and _archive is not replayed. So a database rebuilt from the migrations gets
--  neither and brings the slowdown back. Staging shows it today: no such index there
--  (to_regclass NULL, 2026-12-23).
--  Prod runs other cron jobs that are in no live migration either. They are not covered here.
--
-- WHAT THIS DOES
--  1. create index if not exists, with prod's definition exactly. On prod the name exists,
--     so nothing is built (the statement takes products' write lock for an instant, hence
--     the lock_timeout). On staging (720 products, 544 kB) and on any rebuild it builds the
--     index.
--  2. Where pg_cron is installed, schedules refresh-order-graphs at '10 13 * * *' with
--     prod's command exactly, and only when no job of that name already has that schedule
--     and that command. On prod one does (job 6), so it is not touched: same id, same run
--     history. Had it differed, cron.schedule with an existing name updates that job in
--     place rather than adding a second (pg_cron 1.3 and later; prod runs 1.6.4).
--     Staging has no pg_cron, so this is skipped there with a notice. Through EXECUTE,
--     because plpgsql would plan a direct reference to cron.job and fail where it does not
--     exist (20261026000013).
--  No app change. Nothing a person sees changes.
--
-- HOW IT IS PROVED
--  V1 raises unless the index exists, is valid and ready, and pg_get_indexdef reads exactly
--  prod's text. CREATE INDEX IF NOT EXISTS skips on the name alone, so V1 is what catches a
--  same-named index on other columns.
--  V2, where pg_cron is installed, raises unless exactly one job has this name, and it has
--  this schedule and this command and is active.
--  Prod, read-only, 2026-12-23: the index reads exactly as V1 expects, valid and ready; job 6
--  is the only job of that name, '10 13 * * *', 'SELECT refresh_order_graphs()', active, and
--  cron.timezone is GMT. V1's and V2's checks, run there as SELECTs, pass, and the job counts
--  as already right, so on prod this migration changes nothing. Its last 30 runs all
--  succeeded, 12.8 s on average.
--  Run on a scratch Postgres 17.8 with a stand-in products table, no pg_cron and no cron
--  schema: builds the index and passes V1; a second run skips and passes; V1 raised on a
--  same-named index over (company_id, is_active) (control). The cron branch, run from a copy
--  with its pg_cron test pointed at an extension that exists and a stand-in cron.job whose
--  schedule() upserts on (jobname, username) as pg_cron's does: a missing job is created; a
--  right job is left alone; a job at the old '5 * * * *' is corrected in place, same jobid;
--  V2 raised on a second job of that name and on an inactive job (controls).
--  Not rehearsed on staging: this file has its own begin and commit, as the house style does.
--
-- ROLLBACK (no down file; never edit this once applied): there is nothing to undo on prod,
--  where both settings were there before this. Elsewhere:
--   drop index if exists public.idx_products_company_active_weight;
--   and, where pg_cron is installed, select cron.unschedule('refresh-order-graphs');

begin;
set local lock_timeout = '5s';

-- 1. The products index, as prod has it.
create index if not exists idx_products_company_active_weight
  on public.products using btree (company_id, is_active, weight_lbs);

-- 2. The daily order graph refresh, as prod has it. Only where pg_cron is installed.
do $cron$
declare
  v_same int;
begin
  if not exists (select 1 from pg_extension where extname = 'pg_cron') then
    raise notice 'pg_cron absent (staging): refresh-order-graphs not scheduled here';
    return;
  end if;

  execute $q$ select count(*)::int from cron.job
               where jobname = 'refresh-order-graphs'
                 and schedule = '10 13 * * *'
                 and command = 'SELECT refresh_order_graphs()' $q$
     into v_same;

  if v_same = 0 then
    execute $q$ select cron.schedule('refresh-order-graphs', '10 13 * * *',
                                     'SELECT refresh_order_graphs()') $q$;
    raise notice 'refresh-order-graphs scheduled daily at 13:10 UTC';
  else
    raise notice 'refresh-order-graphs already daily at 13:10 UTC: left as it is';
  end if;
end
$cron$;

-- Verify, against the database as it now stands.
do $verify$
declare
  v_def     text;
  v_valid   boolean;
  v_ready   boolean;
  v_jobs    int;
  v_match   int;
begin
  -- V1. The index is there, usable, and exactly prod's.
  select pg_get_indexdef(i.indexrelid), i.indisvalid, i.indisready
    into v_def, v_valid, v_ready
    from pg_index i
   where i.indexrelid = to_regclass('public.idx_products_company_active_weight');
  if v_def is null then
    raise exception 'V1: idx_products_company_active_weight is missing';
  end if;
  if v_def is distinct from 'CREATE INDEX idx_products_company_active_weight ON public.products USING btree (company_id, is_active, weight_lbs)' then
    raise exception 'V1: idx_products_company_active_weight is not prod''s index; it reads: %', v_def;
  end if;
  if not (v_valid and v_ready) then
    raise exception 'V1: idx_products_company_active_weight exists but is not valid and ready';
  end if;

  -- V2. Where pg_cron is installed: one job of this name, daily at 13:10 UTC, active.
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    execute $q$ select count(*)::int,
                       count(*) filter (where schedule = '10 13 * * *'
                                          and command = 'SELECT refresh_order_graphs()'
                                          and active)::int
                  from cron.job
                 where jobname = 'refresh-order-graphs' $q$
       into v_jobs, v_match;
    if v_jobs <> 1 or v_match <> 1 then
      raise exception 'V2: expected one active refresh-order-graphs job at 10 13 * * *, found % jobs of that name, % matching',
        v_jobs, v_match;
    end if;
    raise notice 'idx_products_company_active_weight and refresh-order-graphs match prod';
  else
    raise notice 'idx_products_company_active_weight matches prod (no pg_cron here, so no job to check)';
  end if;
end
$verify$;

commit;
