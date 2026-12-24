-- the data quality list that no screen shows is dropped
--
-- WHAT WAS WRONG
--  public.data_quality_issues is a view that builds a list of cost and price problems
--  (selling below cost, a suspiciously high margin, a coffee or consumable with no cost,
--  a fallback cost only, a product with no price log row). Nothing reads it. In the app
--  its only references are the two generated type files (lib/types/database.ts and
--  lib/supabase/database.types.ts); 20261114000004 recorded the same grep. No view,
--  function or cron job names it.
--  One outside reader did exist: the old AppSheet app, connected as postgres, selected
--  seven columns from this view on every sync (813 calls in pg_stat_statements, entry
--  made 2026-04-02). Its reads stopped in April 2026 (its newest statement entry was
--  made 2026-04-11, its last insert was 2026-04-06), and Ryan said on 2026-12-24 that
--  AppSheet is retired. If that app were ever opened again, its sync would fail on this
--  view; it already fails on three other reads whose columns are gone.
--  The screen that does this job is Cost Center > Data
--  Health (cost-center/tabs/ItemCostTab.tsx), which computes its own checks from its own
--  reads.
--  An unread view still costs something:
--   * It is wrong and nobody sees it be wrong: its "Missing product price" arm counts a
--     product with no price log row, not a product with no price (docs/NEXT.md, the
--     price-log fix's leftovers).
--   * It pins product_margins. CREATE OR REPLACE on product_margins must keep every
--     column's name, type and order while this view depends on it (20261114000004).
--   * It is the view that leaked every tenant once already (20260924000008's first
--     version dropped its security_invoker; 766 rows on staging across every tenant).
--
-- WHAT THIS DOES
--  Drops the view. RESTRICT (the default, said out loud): if anything has come to depend
--  on it, the drop is refused rather than taking that thing with it. No table, no row, no
--  data is touched; a view stores nothing.
--  The app side of the same to-do (cc-294) removes its entry from both generated type
--  files. No screen changes, because none read it.
--  Release order is safe either way round: the prod app never reads the view.
--  No begin/commit in this file, as 20261210000002: one statement between two checks.
--
-- HOW IT IS PROVED
--  P1 pins the definition by md5 of pg_get_viewdef(view, true), and refuses if anything
--  depends on the view. Read 2026-12-23: prod 9e162ebd6374d2db05384e7031732503,
--  security_invoker=true, 0 dependent views, 0 functions or cron jobs naming it;
--  staging 9e162ebd6374d2db05384e7031732503, 0 dependent views. If the view is already
--  gone, P1 says so and the drop is a no-op.
--  V1 raises unless the view is gone, and unless product_margins (the view it read) is
--  still there, still plans, and is still security_invoker.
--  Dry run on staging 2026-12-23 inside begin ... rollback with ON_ERROR_STOP.
--
-- ROLLBACK (no down file; never edit this once applied):
--  Re-create it from 20260924000008_a_retired_product_is_not_a_data_quality_issue.sql,
--  which holds its last definition. Keep `with (security_invoker = true)` on the same
--  statement: without it the view runs as its owner and shows every tenant's rows.
--  Then grant select on it to authenticated, as it had.

-- P1. Preconditions: the view is the one described above and nothing depends on it.
do $pre$
declare
  v_md5        text;
  v_dependents int;
begin
  if to_regclass('public.data_quality_issues') is null then
    raise notice 'P1: public.data_quality_issues is already gone; nothing to drop';
    return;
  end if;

  select md5(pg_get_viewdef('public.data_quality_issues'::regclass, true)) into v_md5;
  if v_md5 is distinct from '9e162ebd6374d2db05384e7031732503' then
    raise exception 'P1: data_quality_issues is not the definition this migration was written against (md5 %). Something changed it; check whether anything reads it before dropping it.', v_md5;
  end if;

  select count(*) into v_dependents
    from pg_depend d
    join pg_rewrite r on r.oid = d.objid
   where d.refobjid = 'public.data_quality_issues'::regclass
     and r.ev_class <> 'public.data_quality_issues'::regclass;
  if v_dependents > 0 then
    raise exception 'P1: % view(s) now read data_quality_issues; it is no longer unread', v_dependents;
  end if;
end
$pre$;

drop view if exists public.data_quality_issues restrict;

-- V1. The view is gone, and the one it read is untouched.
do $verify$
declare
  v_opts text;
begin
  if to_regclass('public.data_quality_issues') is not null then
    raise exception 'V1: data_quality_issues still exists';
  end if;

  if to_regclass('public.product_margins') is null then
    raise exception 'V1: product_margins is missing';
  end if;
  select array_to_string(reloptions, ',') into v_opts
    from pg_class where oid = 'public.product_margins'::regclass;
  if coalesce(v_opts, '') not like '%security_invoker=true%' then
    raise exception 'V1: product_margins must stay security_invoker (reloptions: %)', coalesce(v_opts, 'none');
  end if;
  perform 1 from public.product_margins where false;
end
$verify$;
