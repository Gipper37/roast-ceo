# roast-ceo: the STRATA backend

Supabase migrations, edge functions and scripts. Workflow, CI and releases:
README.md.

## Migration versions

- Never type a version number. Allocate it:
  `./scripts/migration_version.py new "what it does"` creates
  `supabase/migrations/<version>_<slug>.sql` at the next free version. It reads
  every branch, every worktree on this machine (on disk) and the prod and
  staging ledgers first, and prints what it read.
- Once per clone, install the gates: `./scripts/install-githooks.sh`. It puts
  pre-commit and pre-push in the hooks directory every worktree shares, and they
  refuse a commit or push whose version is already taken elsewhere. Do not set
  `core.hooksPath`: git would then ignore that directory.
- `./scripts/migration_version.py where <version>` names every place a version
  is taken. `--help` has the rules.
- Never edit, rename or delete a migration that a database has run. Write a new
  one.
