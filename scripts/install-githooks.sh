#!/usr/bin/env bash
# ============================================================
# install-githooks.sh — put .githooks/* where every worktree runs them
# ============================================================
#
# Git reads hooks from the directory all worktrees of a repository share
# ($GIT_COMMON_DIR/hooks), so one install covers the main checkout and every
# worktree under .claude/worktrees/, whatever branch each has checked out. Run
# once per clone; re-run after a hook changes. Two hooks, both the migration
# version gate (scripts/migration_version.py): pre-commit judges the migrations
# a commit adds, pre-push the ones a push carries.
#
# Not core.hooksPath: git then ignores this shared directory, and a relative
# path (.githooks) resolves inside each worktree, so a worktree whose branch
# predates .githooks/ would run no gate at all.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

HOOKS_DIR="$(cd "$(git rev-parse --git-common-dir)" && pwd)/hooks"
mkdir -p "$HOOKS_DIR"

for hook in .githooks/*; do
  name=$(basename "$hook")
  install -m 755 "$hook" "$HOOKS_DIR/$name"
  echo "✓ $name -> $HOOKS_DIR/$name"
done

# A copy of the gate beside the hook, for a push from a worktree whose branch
# predates the script. The worktree's own copy wins whenever it has one.
install -m 755 scripts/migration_version.py "$HOOKS_DIR/migration_version.py"
echo "✓ migration_version.py -> $HOOKS_DIR/migration_version.py (fallback copy)"

if hp=$(git config --get core.hooksPath); then
  echo "⚠ core.hooksPath=$hp is set, so git ignores $HOOKS_DIR. Unset it (git config --unset core.hooksPath) or point it here."
fi
