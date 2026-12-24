#!/usr/bin/env bash
# ============================================================
# db-push.sh — apply pending migrations to staging (default) or prod
# ============================================================
#
# DEFAULT: staging. Just run `./scripts/db-push.sh` and it pushes to
# the staging project — safe to iterate against.
#
# PROD: pass `--prod` AND type the project ref to confirm. This makes
# accidentally hitting prod meaningfully harder than the right path.
#
# Both modes REFUSE to run on a dirty tree (uncommitted changes under
# supabase/ or schema.sql). The commit-first rule is non-negotiable.
#
# Both modes then run the migration version gate, the same check the
# db-push workflows run (scripts/migration_version.py check), and REFUSE
# when a version here already means something else on prod, on staging,
# on a branch or in a worktree. Supabase matches migrations by version
# alone, so db push would skip such a file without a word.
#   Other database paused or down:  MIGRATION_GATE_DB=<this target> ./scripts/db-push.sh ...
#   Real emergency, report read:    MIGRATION_GATE=skip ./scripts/db-push.sh ...
#
# Reads passwords from the macOS keychain entries created during
# secret-setup, with env-var fallbacks for CI.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

# Parse args
TARGET=staging
EXTRA_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prod|--production)
      TARGET=prod; shift ;;
    --staging)
      TARGET=staging; shift ;;
    -h|--help)
      sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      EXTRA_ARGS+=("$1"); shift ;;
  esac
done

# Dirty-tree check
if [[ "${FORCE_DIRTY:-}" != "1" ]]; then
  DIRTY=$(git status --porcelain supabase/migrations/ supabase/functions/ schema.sql 2>/dev/null || true)
  if [[ -n "$DIRTY" ]]; then
    echo "✗ db-push refused: uncommitted changes under supabase/ or schema.sql"
    echo ""
    echo "$DIRTY"
    echo ""
    echo "Commit the migration first:"
    echo "  git add supabase/migrations/<file>"
    echo "  git commit -m \"<topic>: <what it does>\""
    echo "  ./scripts/db-push.sh                 # → staging (default)"
    echo "  ./scripts/db-push.sh --prod          # → prod (with confirm)"
    echo ""
    echo "Real emergency? FORCE_DIRTY=1 ./scripts/db-push.sh  (then commit ASAP)"
    exit 1
  fi
fi

# Resolve project ref + password from keychain or env
if [[ "$TARGET" == prod ]]; then
  REF=${SUPABASE_PROD_REF:-$(security find-generic-password -s 'supabase-prod-ref' -w 2>/dev/null || true)}
  PW=${SUPABASE_PROD_DB_PASSWORD:-$(security find-generic-password -s 'supabase-prod-db-pw' -w 2>/dev/null || true)}
  ENV_LABEL="PROD (pwpslalerytymorcodlv)"
else
  REF=${SUPABASE_STAGING_REF:-$(security find-generic-password -s 'supabase-staging-ref' -w 2>/dev/null || true)}
  PW=${SUPABASE_STAGING_DB_PASSWORD:-$(security find-generic-password -s 'supabase-staging-db-pw' -w 2>/dev/null || true)}
  ENV_LABEL="staging ($REF)"
fi

if [[ -z "${REF:-}" || -z "${PW:-}" ]]; then
  echo "✗ Missing project ref or password for $TARGET"
  exit 1
fi

# Version gate, before anything is linked or pushed. The workflows judge a
# commit's tree (--tree HEAD); this judges the working directory, because that
# is what `db push` applies, and FORCE_DIRTY can let an uncommitted file in.
# It reads both ledgers by default, as the workflows do: a version staging
# already recorded under another name must not reach prod as this file either.
# It writes to no database: it fetches, then reads git and the two ledgers.
AGAIN="./scripts/db-push.sh"
if [[ "$TARGET" == prod ]]; then AGAIN="$AGAIN --prod"; fi
if [[ "${MIGRATION_GATE:-}" == "skip" ]]; then
  echo "⚠ MIGRATION_GATE=skip: the migration version gate did NOT run."
  echo "  A file whose version $TARGET already recorded under another name will be"
  echo "  skipped without a word, and db push will still print green."
else
  GATE_DB=${MIGRATION_GATE_DB:-prod,staging}
  GATE_DB=${GATE_DB// /}
  case ",$GATE_DB," in
    *",$TARGET,"*) ;;
    *)
      echo "✗ db-push refused: MIGRATION_GATE_DB=$GATE_DB does not include $TARGET,"
      echo "  the database this push writes to. Its ledger is the one that must be read."
      exit 1 ;;
  esac
  NARROWED=0
  if [[ "$GATE_DB" != "prod,staging" && "$GATE_DB" != "staging,prod" ]]; then
    NARROWED=1
    echo "⚠ MIGRATION_GATE_DB=$GATE_DB: only that ledger is read. A version recorded"
    echo "  only on the other database is invisible to this check."
  fi
  echo "→ version gate: scripts/migration_version.py check --db $GATE_DB"
  GATE_RC=0
  python3 scripts/migration_version.py check --db "$GATE_DB" || GATE_RC=$?
  if [[ $GATE_RC -ne 0 ]]; then
    echo ""
    if [[ $GATE_RC -eq 1 ]]; then
      echo "✗ db-push refused: the version gate failed. A migration version here already"
      echo "  means something else (on prod, on staging, on a branch or in a worktree),"
      echo "  two files share one, or a ledger records a version this tree has no file for."
      echo "  Nothing was linked or pushed. The report above names each problem."
      echo "    python3 scripts/migration_version.py where <version>   every place it is taken"
      echo "    python3 scripts/migration_version.py next              a free version"
      if [[ $NARROWED -eq 0 ]]; then
        echo "  If the only problem is a 'missing' line for the OTHER database, it does not"
        echo "  touch this push:"
        echo "    MIGRATION_GATE_DB=$TARGET $AGAIN"
      fi
    else
      echo "✗ db-push refused: the version gate could not run (exit $GATE_RC); the lines"
      echo "  above say why. A ledger that cannot be read is not a pass."
      echo "  Nothing was linked or pushed."
      if [[ $NARROWED -eq 0 ]]; then
        echo "  If the OTHER database is paused or down:"
        echo "    MIGRATION_GATE_DB=$TARGET $AGAIN"
      fi
    fi
    echo "  Only after reading the report, and meaning it:"
    echo "    MIGRATION_GATE=skip $AGAIN"
    exit 1
  fi
fi

# Prod confirmation
if [[ "$TARGET" == prod ]]; then
  echo ""
  echo "⚠️  You are about to push migrations DIRECTLY TO PROD."
  echo "    Project: $REF"
  echo ""
  echo "    The canonical path is: tag a release (release-YYYY-MM-DD)"
  echo "    and let CI apply to prod after staging has been verified."
  echo "    Use this manual path only for emergencies."
  echo ""
  echo -n "    Type the project ref ($REF) to confirm: "
  read -r CONFIRM
  if [[ "$CONFIRM" != "$REF" ]]; then
    echo "✗ Confirmation did not match. Aborting."
    exit 1
  fi
fi

# Link + push
SUPABASE="$(brew --prefix 2>/dev/null)/bin/supabase"
[[ -x "$SUPABASE" ]] || SUPABASE="supabase"

echo "→ linking $ENV_LABEL"
"$SUPABASE" link --project-ref "$REF" --password "$PW" >/dev/null

echo "→ $SUPABASE db push --linked ${EXTRA_ARGS[*]:-}"
"$SUPABASE" db push --linked --password "$PW" "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}"

# Force PostgREST to refresh its schema cache. Without this, new
# tables / columns added in the migration take up to ~10 minutes to
# show up via the REST endpoint — long enough to silently break the
# app for any user who hits a fresh query. Bit me twice (equipment +
# delivery rollouts) before adding this step.
#
# Hosts are tried in the same order as DATABASES in
# scripts/migration_version.py. Staging's direct host is IPv6-only on the
# free tier and cannot be reached from this Mac, so staging goes through the
# session pooler first; that used to fail on every staging push. Prod's
# direct host answers over IPv4 and comes first. A NOTIFY reaches every
# listener on the database whichever connection sends it.
echo "→ reloading PostgREST schema cache"
PSQL="$(brew --prefix 2>/dev/null)/Cellar/postgresql@17/17.8/bin/psql"
[[ -x "$PSQL" ]] || PSQL="psql"
DIRECT_DSN="postgresql://postgres@db.${REF}.supabase.co:5432/postgres"
if [[ "$TARGET" == prod ]]; then
  RELOAD_DSNS=("$DIRECT_DSN" "postgresql://postgres.${REF}@aws-1-us-east-1.pooler.supabase.com:5432/postgres")
else
  RELOAD_DSNS=("postgresql://postgres.${REF}@aws-1-us-west-1.pooler.supabase.com:5432/postgres" "$DIRECT_DSN")
fi
RELOADED=""
RELOAD_ERRORS=""
for DSN in "${RELOAD_DSNS[@]}"; do
  HOST="${DSN#*@}"; HOST="${HOST%%:*}"
  if ERR=$(PGPASSWORD="$PW" PGCONNECT_TIMEOUT=15 "$PSQL" "$DSN" -X -q \
             -c "NOTIFY pgrst, 'reload schema';" 2>&1 >/dev/null); then
    RELOADED="$HOST"
    break
  fi
  RELOAD_ERRORS="${RELOAD_ERRORS}    ${HOST}: ${ERR}"$'\n'
done
if [[ -n "$RELOADED" ]]; then
  echo "  ✓ schema reload notified (via $RELOADED)"
else
  echo "  ⚠ schema reload FAILED on every host (non-fatal: PostgREST will pick up the changes within 10 minutes)"
  printf '%s' "$RELOAD_ERRORS"
fi
