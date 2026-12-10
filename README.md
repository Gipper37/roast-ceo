# STRATA backend

Supabase project backing [strataroast.com](https://strataroast.com).
Frontend lives at [Gipper37/strata-app](https://github.com/Gipper37/strata-app).

## Repo layout

```
supabase/migrations/  — every schema change, ordered by timestamp
supabase/functions/   — edge functions (Stripe webhook, signup, etc.)
supabase/templates/   — Supabase Auth email templates
schema.sql            — derived snapshot of live DB (do NOT edit by hand)
scripts/              — one-off + recurring data tools
onboarding/           — legacy HTML served by *-page edge functions
```

## Migration workflow

**The rule: commit before push. Always.** And the version number comes from
the allocator, never from your head: it reads every branch, every worktree on
this machine and the migration ledgers of prod and staging before it hands
one out.

```bash
# 0. once per clone: the pre-push hook that refuses a clashing version
./scripts/install-githooks.sh

# 1. write the migration (allocates the next free version, creates the file)
./scripts/migration_version.py new "my change"

# 2. commit it
git add supabase/migrations/<file>
git commit -m "Add my_change: <what + why>"

# 3. apply to STAGING (default) and verify
./scripts/db-push.sh

# 4. push the commit so CI replays from scratch and confirms
git push      # the hook judges the versions you add; a clash is refused
```

### Version numbers

A version is `YYYYMMDD` plus a six-digit sequence (`20261209000011`). Supabase
matches a migration to its ledger by version alone, so when two files share a
version the second to reach a database is skipped, silently, under a green
run. That happened three times on 2026-12-09. `scripts/migration_version.py`
is the one place a number comes from:

- `next` prints the next free version for today; `new "slug"` creates the file.
- `check` judges the working tree; `check --range A..B` the migrations a range
  adds; `check --tree REV` a commit's whole tree. A version means what prod or
  staging says it means, failing that what `origin/main` says. A file that
  disagrees must renumber; two files with no authority between them are a
  clash; a file whose first line says TOMBSTONE marks a burned version and is
  exempt. Editing, renaming or deleting an applied migration fails as well.
- The pre-push hook runs `check --pushing`. CI runs the check on every PR and
  push, and both db-push workflows run it before touching a database.
- Credentials: the same env vars and keychain items as `db-push.sh`. A ledger
  that cannot be read is an error, not a pass; `--db none` skips it loudly.

When staging looks good, promote to prod with the release helper:
```bash
./scripts/release.sh
```

Which tags the current `main` as `release-YYYY-MM-DD` and pushes the tag.
CI picks up the tag and applies migrations + deploys edge functions to prod.

`scripts/db-push.sh`:
- DEFAULT: targets **staging**. Safe to iterate.
- `--prod` flag targets prod and requires typing the project ref to confirm.
  Reserved for emergencies; the canonical prod path is the release tag above.
- REFUSES to run on a dirty tree (uncommitted changes under `supabase/`
  or `schema.sql`). This stops the drift that produced 349 untracked
  migrations between Feb and May 2026.

Emergency override for dirty tree: `FORCE_DIRTY=1 ./scripts/db-push.sh`,
then commit immediately.

## CI

| Workflow | Trigger | Effect |
|---|---|---|
| `migration-lint.yml` | every PR + push | Validates filename pattern, no duplicate timestamps, no empty migrations, `security_invoker` on new views; the version gate against every branch and both ledgers |
| `db-push-staging.yml` | push to `main` | Version gate, then applies migrations + deploys edge functions to STAGING |
| `db-push-prod.yml` | tag `release-*` | Applies migrations + deploys edge functions to PROD |

### Required GitHub secrets

| Secret | Where to get it |
|---|---|
| `SUPABASE_ACCESS_TOKEN` | https://supabase.com/dashboard/account/tokens |
| `SUPABASE_STAGING_REF` | Staging project settings → General |
| `SUPABASE_STAGING_DB_PASSWORD` | Staging project settings → Database |
| `SUPABASE_PROD_REF` | `pwpslalerytymorcodlv` |
| `SUPABASE_PROD_DB_PASSWORD` | Prod project settings → Database |

CI is dormant until staging is created and secrets are added.

## Release process (once CI is live)

1. Develop on `main` (PRs welcome).
2. Merge to `main` → staging gets the changes automatically.
3. Verify in staging.
4. **Pre-release RLS check** (read-only, safe to run against prod):
   ```bash
   ./scripts/rls-cross-tenant-test.sh prod   # no policy errors / leaks
   ./scripts/rls-two-tenant-test.sh prod     # 2 real users, no overlap
   ```
   Both must pass before tagging a release.
5. `git tag release-YYYY-MM-DD && git push --tags` → prod gets the changes.
   The pre-push hook judges a `release-*` tag's whole tree against prod first,
   and the prod workflow does the same before it pushes.

## Local development

```bash
supabase start                    # spin up local DB on Docker
supabase db reset                 # replay all migrations from scratch
```

If the local DB doesn't come up clean, the migration history is broken.
That's a stop-the-line bug.

## Schema reference

`schema.sql` is regenerated by `supabase db pull --linked`. It reflects
the live prod state, **not** the union of migration files (those may
differ if something was applied out of band — which should now be
impossible thanks to the push guard).
