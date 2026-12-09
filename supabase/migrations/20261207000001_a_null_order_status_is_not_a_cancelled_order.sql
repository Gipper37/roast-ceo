-- THIS VERSION NUMBER IS A TOMBSTONE. THE MIGRATION THAT WAS HERE IS 20261208000001.
--
-- Two sessions took version 20261207000001 on the same day. This file was "a
-- null order status is not a cancelled order" (the eight money views), and the
-- branch claude/shopify-strata-linking-318f77 carries
-- 20261207000001_a_dropped_shopify_order_is_a_parked_one.sql: two new tables, a
-- function, bare CREATEs. That branch was pushed to STAGING by hand -- a
-- workflow_dispatch of db-push-staging on 2026-12-08 at 07:28Z -- without ever
-- reaching main, so staging's history records version 20261207000001 as applied,
-- meaning the Shopify tables. When main was pushed to staging later that day
-- carrying the money views under the same number, the CLI matched on version and
-- SKIPPED them. Silently: `db push` prints only the versions it does not already
-- have, and the run went green.
--
-- WHY THIS FILE EXISTS INSTEAD OF SIMPLY DELETING THE OLD ONE.
-- FindPendingMigrations (supabase/cli v2.75.0, pkg/migration/apply.go:32-46)
-- puts any remote version that has no local file into `missing` and returns
-- ErrMissingLocal; --include-all only ever reaches the ErrMissingRemote branch.
-- Remove the local file at this version and EVERY later push to staging fails
-- with "Remote migration versions not found in local migrations directory" until
-- someone runs `supabase migration repair --status reverted 20261207000001`
-- there. A file at this version keeps CI green. It also makes migration-lint's
-- duplicate-timestamp check refuse the sibling branch under this number, which
-- is the right outcome: on staging this version already means their tables, and
-- on prod it means this no-op, so their migration has to take a fresh number.
--
-- WHAT IT DOES. On prod: records the version and nothing else. On staging: never
-- runs, the version is already recorded. Neither database changes.
--
-- FOR THE SIBLING BRANCH, NOT DONE HERE: renumber, and because the tables already
-- exist on staging and the file is not re-runnable, either add IF NOT EXISTS to
-- both CREATE TABLEs and the function, or run
-- `supabase migration repair --status applied <new version>` on staging first.

do $$
begin
  raise notice '20261207000001 is a tombstone: the money-views migration is 20261208000001 (see this file''s header)';
end $$;
