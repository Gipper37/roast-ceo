#!/usr/bin/env python3
"""
migration_version.py -- the one place a migration version number comes from.

  scripts/migration_version.py next                        print the next free version for today
  scripts/migration_version.py new "cod is due on delivery"  allocate it and create the file
  scripts/migration_version.py check                       the gate on this working tree
  scripts/migration_version.py check --range origin/main..HEAD
  scripts/migration_version.py check --tree release-2026-12-09-1
  scripts/migration_version.py check --pushing             (the pre-push hook; ranges on stdin)

WHY THIS EXISTS. Every session used to type <today>000001 by hand, and the check
that would catch a clash lived in prose. Three collisions on 2026-12-09 alone.
Supabase matches a migration to the ledger by VERSION ONLY: when two files share
a version, whichever reaches a database second is skipped, silently, and
`db push` prints green.

WHAT IS SWEPT, every run:
  1. the subject tree (the working directory, or a commit's tree)
  2. every local branch and every remote branch (after `git fetch --prune origin`)
  3. every worktree registered to this repository, as it is on disk
     (an uncommitted file counts)
  4. the migration ledgers of prod and staging:
     supabase_migrations.schema_migrations (version, name)

WHAT A VERSION MEANS. A version means what the databases say it means; failing
that, what origin/main says; failing that, nothing yet.
  - A subject file that disagrees with the authority must renumber (FAIL).
  - A branch or worktree that disagrees with an authority the subject agrees
    with is told to renumber (WARN: not the subject's fault).
  - Two files with no authority between them are a clash (FAIL): whoever pushes
    second loses, so renumber now.
  - A subject file whose first line says TOMBSTONE is exempt from clash: it
    exists because a database already recorded that version as something else.
    Its holders are listed as warnings.

WHAT ELSE FAILS:
  dup      two files in the subject tree share a version
  missing  (tree mode) a ledger records a version this tree has no file for:
           `db push` to that database dies with ErrMissingLocal until a file
           exists at that version (a TOMBSTONE, if the version was burned)
  edited   (range mode) a file whose version a ledger records was modified,
           renamed or deleted in the range. Never edit an applied migration.

CREDENTIALS, same as scripts/db-push.sh: env first, then the macOS keychain.
  SUPABASE_PROD_REF / supabase-prod-ref           SUPABASE_PROD_DB_PASSWORD / supabase-prod-db-pw
  SUPABASE_STAGING_REF / supabase-staging-ref     SUPABASE_STAGING_DB_PASSWORD / supabase-staging-db-pw
A ledger that cannot be read is an error (exit 2), not a pass. `--db none`
skips both and says so loudly; use it only when you have read what that means.

Exit codes: 0 clean, 1 at least one FAIL, 2 could not run (usage, git, ledger).
"""

import argparse
import datetime
import glob
import os
import re
import shutil
import subprocess
import sys
from collections import defaultdict

MIG_DIR = "supabase/migrations"
FILE_RE = re.compile(r"^(\d{14})_(.+)\.sql$")
SLUG_RE = re.compile(r"^[a-z0-9_]+$")
ZERO_SHA = "0" * 40

# One row per database. The direct host is IPv6-only on the free tier (staging
# cannot be reached from this Mac nor from a GitHub runner that way), so the
# pooler comes first there; prod's direct host answers over IPv4 and comes first.
DATABASES = {
    "prod": {
        "ref_env": "SUPABASE_PROD_REF", "ref_kc": "supabase-prod-ref",
        "pw_env": "SUPABASE_PROD_DB_PASSWORD", "pw_kc": "supabase-prod-db-pw",
        "hosts": ["direct", "aws-1-us-east-1.pooler.supabase.com"],
    },
    "staging": {
        "ref_env": "SUPABASE_STAGING_REF", "ref_kc": "supabase-staging-ref",
        "pw_env": "SUPABASE_STAGING_DB_PASSWORD", "pw_kc": "supabase-staging-db-pw",
        "hosts": ["aws-1-us-west-1.pooler.supabase.com", "direct"],
    },
}

LEDGER_SQL = ("select version, coalesce(name, '') from "
              "supabase_migrations.schema_migrations order by version")


class Fatal(Exception):
    pass


# ----------------------------------------------------------------- plumbing

def git(*args, cwd=None, ok_codes=(0,)):
    p = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if p.returncode not in ok_codes:
        raise Fatal("git %s failed: %s" % (" ".join(args), p.stderr.strip()))
    return p.stdout


def repo_root():
    return git("rev-parse", "--show-toplevel").strip()


def rev_exists(rev):
    return subprocess.run(["git", "cat-file", "-e", rev + "^{commit}"],
                          capture_output=True).returncode == 0


def parse_names(names):
    """filenames -> list of (version, name). Anything not <14 digits>_<name>.sql is
    somebody else's problem (migration-lint names it)."""
    out = []
    for n in names:
        n = n.strip().split("/")[-1]
        m = FILE_RE.match(n)
        if m:
            out.append((m.group(1), m.group(2)))
    return out


def keychain(service):
    if sys.platform != "darwin":
        return ""
    p = subprocess.run(["security", "find-generic-password", "-s", service, "-w"],
                       capture_output=True, text=True)
    return p.stdout.strip() if p.returncode == 0 else ""


def find_psql():
    for c in [shutil.which("psql"), "/opt/homebrew/opt/postgresql@17/bin/psql",
              *sorted(glob.glob("/opt/homebrew/Cellar/postgresql@*/*/bin/psql"), reverse=True),
              "/usr/lib/postgresql/*/bin/psql"]:
        if c and os.path.exists(c):
            return c
        if c and "*" in c:
            hits = sorted(glob.glob(c), reverse=True)
            if hits:
                return hits[0]
    raise Fatal("psql not found (brew install postgresql@17, or apt-get install postgresql-client)")


# ------------------------------------------------------------------ sources

class Holder:
    """Where a version is held and what it is called there."""
    __slots__ = ("kind", "label", "name")

    def __init__(self, kind, label, name):
        self.kind, self.label, self.name = kind, label, name

    def __repr__(self):
        return "%s %s" % (self.kind, self.label)


def subject_from_workdir(root):
    files = parse_names(os.listdir(os.path.join(root, MIG_DIR)))

    def first_line(version, name):
        with open(os.path.join(root, MIG_DIR, "%s_%s.sql" % (version, name)), errors="replace") as f:
            return f.readline()
    return files, first_line, "this tree"


def subject_from_rev(rev):
    listing = git("ls-tree", "--name-only", "%s:%s/" % (rev, MIG_DIR))
    files = parse_names(listing.splitlines())

    def first_line(version, name):
        out = git("show", "%s:%s/%s_%s.sql" % (rev, MIG_DIR, version, name))
        return out.split("\n", 1)[0]
    return files, first_line, "tree of %s" % rev


def sweep_refs(fetch):
    """version -> [Holder(branch, ...)] over every local and remote branch."""
    if fetch:
        p = subprocess.run(["git", "fetch", "--prune", "--quiet", "origin"],
                           capture_output=True, text=True)
        if p.returncode != 0:
            why = (p.stderr.strip().splitlines() or ["?"])[-1]
            print("⚠ git fetch failed (%s); remote branches are as last fetched" % why, file=sys.stderr)
    held = defaultdict(list)
    refs = git("for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes").split()
    n = 0
    for ref in refs:
        if ref.endswith("/HEAD"):
            continue
        n += 1
        listing = subprocess.run(["git", "ls-tree", "--name-only", "%s:%s/" % (ref, MIG_DIR)],
                                 capture_output=True, text=True).stdout
        short = ref.replace("refs/heads/", "").replace("refs/remotes/", "")
        for v, name in parse_names(listing.splitlines()):
            held[v].append(Holder("branch", short, name))
    return held, n


def sweep_worktrees(skip_path=None):
    """version -> [Holder(worktree, ...)] over every worktree's on-disk directory."""
    held = defaultdict(list)
    porcelain = git("worktree", "list", "--porcelain")
    path, branch, n = None, None, 0
    entries = []
    for line in porcelain.splitlines() + [""]:
        if line.startswith("worktree "):
            path = line[len("worktree "):]
        elif line.startswith("branch "):
            branch = line[len("branch "):].replace("refs/heads/", "")
        elif line == "" and path:
            entries.append((path, branch or "detached"))
            path, branch = None, None
    for path, branch in entries:
        if skip_path and os.path.realpath(path) == os.path.realpath(skip_path):
            continue
        d = os.path.join(path, MIG_DIR)
        if not os.path.isdir(d):
            continue
        n += 1
        label = "%s (%s)" % (os.path.basename(path), branch)
        for v, name in parse_names(os.listdir(d)):
            held[v].append(Holder("worktree", label, name))
    return held, n


def read_ledger(db):
    """version -> name from one database's supabase_migrations.schema_migrations."""
    cfg = DATABASES[db]
    ref = os.environ.get(cfg["ref_env"]) or keychain(cfg["ref_kc"])
    pw = os.environ.get(cfg["pw_env"]) or keychain(cfg["pw_kc"])
    if not ref or not pw:
        raise Fatal("%s: no project ref or password (%s / keychain %s, %s / keychain %s)"
                    % (db, cfg["ref_env"], cfg["ref_kc"], cfg["pw_env"], cfg["pw_kc"]))
    psql = find_psql()
    env = dict(os.environ, PGPASSWORD=pw, PGCONNECT_TIMEOUT="8")
    errors = []
    for host in cfg["hosts"]:
        if host == "direct":
            dsn = "postgresql://postgres@db.%s.supabase.co:5432/postgres" % ref
        else:
            dsn = "postgresql://postgres.%s@%s:5432/postgres" % (ref, host)
        p = subprocess.run([psql, dsn, "-X", "-At", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-c", LEDGER_SQL],
                           capture_output=True, text=True, env=env)
        if p.returncode == 0:
            rows = {}
            for line in p.stdout.splitlines():
                if "\t" in line:
                    v, name = line.split("\t", 1)
                    rows[v] = name
            return rows, dsn
        errors.append("%s: %s" % (dsn, (p.stderr.strip().splitlines() or ["?"])[-1]))
    other = [d for d in DATABASES if d != db]
    raise Fatal("%s ledger unreachable:\n    " % db + "\n    ".join(errors)
                + "\n  A version recorded there is invisible to this run, so it is not a pass."
                  "\n  If %s is paused or down and you must go on: --db %s, and say so in the commit."
                % (db, ",".join(other)))


def all_sources(args, skip_worktree=None):
    refs, nrefs = sweep_refs(fetch=not args.no_fetch)
    wts, nwts = sweep_worktrees(skip_path=skip_worktree)
    ledgers = {}
    for db in args.dbs:
        rows, dsn = read_ledger(db)
        ledgers[db] = rows
    summary = "swept %d branches, %d worktrees" % (nrefs, nwts)
    for db in args.dbs:
        summary += ", %s (%d versions)" % (db, len(ledgers[db]))
    if not args.dbs:
        summary += ", NO DATABASE LEDGER (--db none): a version recorded there is invisible to this run"
    return refs, wts, ledgers, summary


# ------------------------------------------------------------------- next

def next_version(args, root, date):
    files, _, _ = subject_from_workdir(root)
    refs, wts, ledgers, summary = all_sources(args)
    taken = set(v for v, _ in files) | set(refs) | set(wts)
    for rows in ledgers.values():
        taken |= set(rows)
    same_day = sorted(v for v in taken if v.startswith(date))
    seq = (int(same_day[-1][8:]) + 1) if same_day else 1
    version = "%s%06d" % (date, seq)
    print(summary, file=sys.stderr)
    if same_day:
        print("%s: %d taken, last %s" % (date, len(same_day), same_day[-1]), file=sys.stderr)
    return version


def slugify(text):
    slug = re.sub(r"[\s\-]+", "_", text.strip().lower())
    slug = re.sub(r"[^a-z0-9_]", "", slug).strip("_")
    if not slug or not SLUG_RE.match(slug):
        raise Fatal("cannot make a slug out of %r (lowercase letters, digits, underscores)" % text)
    return slug


def new_file(args, root, date):
    slug = slugify(args.slug)
    version = next_version(args, root, date)
    path = os.path.join(root, MIG_DIR, "%s_%s.sql" % (version, slug))
    if os.path.exists(path):
        raise Fatal("%s already exists" % path)
    title = slug.replace("_", " ")
    with open(path, "w") as f:
        f.write("-- %s\n--\n-- <what was wrong, what this does, how it is proved>\n\nbegin;\n\n\n\ncommit;\n" % title)
    print(os.path.relpath(path, os.getcwd()))
    print("  then: git add %s/%s" % (MIG_DIR, os.path.basename(path)), file=sys.stderr)


# ------------------------------------------------------------------- check

class Report:
    def __init__(self):
        self.fails, self.warns = [], []

    def fail(self, msg):
        self.fails.append(msg)

    def warn(self, msg):
        self.warns.append(msg)

    def dump(self, summary):
        for m in self.warns:
            print("⚠ " + m)
        for m in self.fails:
            print("✗ " + m)
        if self.fails:
            print("\n✗ %d problem%s. %s" % (len(self.fails), "" if len(self.fails) == 1 else "s", summary))
            print(REMEDY)
            return 1
        print("✓ no version means something else anywhere. %s" % summary)
        return 0


REMEDY = """
A version recorded on prod or staging is final: the file the ledger names stays,
every other file at that version moves to a free number:
    scripts/migration_version.py next
A version held only by branches: the one on origin/main stays. If a database
recorded a version that no file on main carries, leave a file at that version
whose first line says TOMBSTONE (a `do $$ begin raise notice ... end $$;` no-op),
or every db push to that database fails with ErrMissingLocal."""


def judge(report, files, first_line, subject_label, judged, refs, wts, ledgers):
    """The clash and dup rules over `judged` versions of the subject."""
    by_version = defaultdict(list)
    for v, name in files:
        by_version[v].append(name)
    main_names = {}
    for v, holders in refs.items():
        for h in holders:
            if h.label == "origin/main":
                main_names[v] = h.name

    for v in sorted(judged):
        names = by_version.get(v, [])
        if len(names) > 1:
            report.fail("dup     %s is two files in %s: %s" % (v, subject_label, ", ".join(sorted(names))))
            continue
        if not names:
            continue
        name = names[0]
        others = [h for h in refs.get(v, []) + wts.get(v, []) if h.name != name]
        ledger_names = {db: rows[v] for db, rows in ledgers.items() if v in rows}
        ledger_other = {db: n for db, n in ledger_names.items() if n != name}
        if not others and not ledger_other:
            continue

        authority = None
        if ledger_names:
            authority = sorted(set(ledger_names.values()))
        elif v in main_names:
            authority = [main_names[v]]

        holder_lines = []
        for db, n in sorted(ledger_other.items()):
            holder_lines.append("        means  %s  on %s (RECORDED: final)" % (n, db))
        agreeing = [h for h in others if authority and h.name in authority]
        for h in others:
            if h not in agreeing:
                holder_lines.append("        means  %s  on %s %s" % (h.name, h.kind, h.label))
        if agreeing:
            holder_lines.append("        (%d branch%s/worktree%s carry it under that recorded name)"
                                % (len(agreeing), "es" if len(agreeing) != 1 else "", "s" if len(agreeing) != 1 else ""))
        where = "\n".join(holder_lines)
        is_tomb = "TOMBSTONE" in first_line(v, name).upper()

        if authority and name in authority and not ledger_other:
            # The subject agrees with the database (or with main); the others are wrong.
            report.warn("clash   %s  %s  (%s, agrees with %s) -- the other holder must renumber:\n%s"
                        % (v, name, subject_label, ", ".join(sorted(ledger_names) or ["origin/main"]), where))
        elif is_tomb:
            report.warn("tomb    %s  %s  (%s) is a TOMBSTONE; its version also:\n%s"
                        % (v, name, subject_label, where))
        elif authority:
            report.fail("clash   %s  %s  (%s) must renumber; the version already means:\n%s"
                        % (v, name, subject_label, where))
        else:
            report.fail("clash   %s  %s  (%s) is also held, and no database or origin/main has settled it;"
                        " whoever pushes second loses. Renumber now:\n%s" % (v, name, subject_label, where))


def missing_locals(report, files, subject_label, ledgers):
    have = set(v for v, _ in files)
    for db, rows in sorted(ledgers.items()):
        missing = sorted(v for v in rows if v not in have)
        if missing:
            shown = ", ".join("%s (%s)" % (v, rows[v]) for v in missing[:6])
            more = "" if len(missing) <= 6 else " and %d more" % (len(missing) - 6)
            report.fail("missing %s records %d version%s that %s has no file for: %s%s\n"
                        "        db push to %s dies with ErrMissingLocal until a file exists at each"
                        % (db, len(missing), "" if len(missing) == 1 else "s", subject_label, shown, more, db))


def range_changes(base, head):
    """(added, touched_applied) from base..head under supabase/migrations/.
    added: [(version, name)]; touched: [(status, version, name)] for M/D/R-from."""
    out = git("diff", "--name-status", "-M", "--diff-filter=AMDR", base, head, "--", MIG_DIR + "/")
    added, touched = [], []
    for line in out.splitlines():
        parts = line.split("\t")
        status = parts[0][0]
        if status == "R":
            old, new = parse_names([parts[1]]), parse_names([parts[2]])
            touched += [("renamed away", v, n) for v, n in old]
            added += new
        elif status == "A":
            added += parse_names([parts[1]])
        elif status == "M":
            touched += [("modified", v, n) for v, n in parse_names([parts[1]])]
        elif status == "D":
            touched += [("deleted", v, n) for v, n in parse_names([parts[1]])]
    return added, touched


def check_tree(args, rev, root):
    """Full mode: every file of the tree is judged; missing-local is checked."""
    if rev is None:
        files, first_line, label = subject_from_workdir(root)
        refs, wts, ledgers, summary = all_sources(args, skip_worktree=root)
    else:
        if not rev_exists(rev):
            raise Fatal("no such commit: %s" % rev)
        files, first_line, label = subject_from_rev(rev)
        refs, wts, ledgers, summary = all_sources(args)
    report = Report()
    judge(report, files, first_line, label, set(v for v, _ in files), refs, wts, ledgers)
    missing_locals(report, files, label, ledgers)
    return report, summary


def check_range(args, base, head, root):
    """Range mode: only versions added in base..head are judged; edits to applied
    migrations in the range fail."""
    if not rev_exists(head):
        raise Fatal("no such commit: %s" % head)
    if base is None or set(base) == {"0"} or not rev_exists(base):
        print("⚠ base %s unknown; judging the whole tree of %s instead" % (base, head))
        return check_tree(args, head, root)
    if subprocess.run(["git", "merge-base", "--is-ancestor", base, head], capture_output=True).returncode != 0:
        base = git("merge-base", base, head).strip()
    touched_paths = git("diff", "--name-only", base, head, "--", MIG_DIR + "/").strip()
    if not touched_paths:
        return None, "%s..%s touches no migration" % (base[:12], head[:12])
    added, touched = range_changes(base, head)
    files, first_line, label = subject_from_rev(head)
    refs, wts, ledgers, summary = all_sources(args)
    report = Report()
    judge(report, files, first_line, label, set(v for v, _ in added), refs, wts, ledgers)
    for status, v, name in touched:
        on = sorted(db for db, rows in ledgers.items() if v in rows)
        if on:
            report.fail("edited  %s_%s was %s in %s..%s, and %s already ran it. Never edit an applied migration:"
                        " write a new one" % (v, name, status, base[:12], head[:12], " and ".join(on)))
    summary = "%d added, %d changed in %s..%s; %s" % (len(added), len(touched), base[:12], head[:12], summary)
    return report, summary


def check_pushing(args, root):
    """pre-push: stdin lines `<local ref> <local sha> <remote ref> <remote sha>`."""
    rc = 0
    any_ran = False
    for line in sys.stdin:
        parts = line.split()
        if len(parts) != 4:
            continue
        lref, lsha, rref, rsha = parts
        if lsha == ZERO_SHA:
            continue                       # deleting a remote ref
        if rref.startswith("refs/tags/"):
            if not rref.startswith("refs/tags/release-"):
                continue
            print("→ release tag %s: judging its whole tree against every source" % rref[len("refs/tags/"):])
            report, summary = check_tree(args, lsha, root)
        else:
            base = rsha if rsha != ZERO_SHA and rev_exists(rsha) else None
            if base is None and rev_exists("origin/main"):
                base = git("merge-base", "origin/main", lsha).strip()
            if base is None:
                report, summary = check_tree(args, lsha, root)
            else:
                report, summary = check_range(args, base, lsha, root)
            if report is None:
                continue                   # no migration in the range: say nothing
            print("→ %s: %s" % (rref.replace("refs/heads/", ""), summary.split(";")[0]))
        any_ran = True
        rc = max(rc, report.dump(summary))
    if any_ran and rc:
        print("\n✗ push refused by the migration version gate (.githooks/pre-push)."
              "\n  Only after reading the report, and meaning it:  MIGRATION_GATE=skip git push ...")
    return rc


# -------------------------------------------------------------------- main

def main(argv):
    ap = argparse.ArgumentParser(prog="migration_version.py",
                                 description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--db", default="prod,staging",
                        help="ledgers to read: prod,staging (default), prod, staging, or none")
    common.add_argument("--no-fetch", action="store_true", help="do not `git fetch --prune origin` first")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_next = sub.add_parser("next", parents=[common], help="print the next free version for a date")
    p_next.add_argument("--date", help="YYYYMMDD (default: today, local time)")

    p_new = sub.add_parser("new", parents=[common], help="allocate a version and create the file")
    p_new.add_argument("slug", help='"cod is due on delivery" -> cod_is_due_on_delivery')
    p_new.add_argument("--date", help="YYYYMMDD (default: today, local time)")

    p_chk = sub.add_parser("check", parents=[common], help="the gate")
    mode = p_chk.add_mutually_exclusive_group()
    mode.add_argument("--range", help="A..B: judge the migrations added in the range")
    mode.add_argument("--tree", metavar="REV", help="judge every migration of REV's tree")
    mode.add_argument("--pushing", action="store_true", help="pre-push hook mode; ranges on stdin")

    args = ap.parse_args(argv)
    args.dbs = [] if args.db == "none" else [d.strip() for d in args.db.split(",") if d.strip()]
    for d in args.dbs:
        if d not in DATABASES:
            ap.error("unknown database %r (prod, staging, none)" % d)

    try:
        root = repo_root()
        if args.cmd in ("next", "new"):
            date = args.date or datetime.date.today().strftime("%Y%m%d")
            if not re.match(r"^\d{8}$", date):
                raise Fatal("--date must be YYYYMMDD")
            if args.cmd == "next":
                print(next_version(args, root, date))
            else:
                new_file(args, root, date)
            return 0
        if args.pushing:
            return check_pushing(args, root)
        if args.range:
            if ".." not in args.range:
                raise Fatal("--range wants A..B")
            base, head = args.range.split("..", 1)
            report, summary = check_range(args, base or None, head or "HEAD", root)
            if report is None:
                print("✓ " + summary)
                return 0
            return report.dump(summary)
        report, summary = check_tree(args, args.tree, root)
        return report.dump(summary)
    except Fatal as e:
        print("✗ " + str(e), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
