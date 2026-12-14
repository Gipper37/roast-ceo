#!/usr/bin/env python3
"""
migration_version.py -- the one place a migration version number comes from.

  scripts/migration_version.py next                        print the next free version for today
  scripts/migration_version.py new "cod is due on delivery"  allocate it and create the file
  scripts/migration_version.py where 20261214000001        every place that version is taken
  scripts/migration_version.py check                       the gate on this working tree
  scripts/migration_version.py check --range origin/main..HEAD
  scripts/migration_version.py check --tree release-2026-12-09-1
  scripts/migration_version.py check --staged              (the pre-commit hook)
  scripts/migration_version.py check --pushing             (the pre-push hook; ranges on stdin)

WHY THIS EXISTS. Every session used to type <today>000001 by hand, and the check
that would catch a clash lived in prose. Three collisions on 2026-12-09 alone.
Supabase matches a migration to the ledger by VERSION ONLY: when two files share
a version, whichever reaches a database second is skipped, silently, and
`db push` prints green.

WHAT IS SWEPT, every run:
  1. the subject (the working directory, the index, or a commit's tree)
  2. every local branch and every remote branch (after `git fetch --all --prune`)
  3. every worktree registered to this repository, as it is on disk
     (an uncommitted file counts)
  4. the migration ledgers of prod and staging:
     supabase_migrations.schema_migrations (version, name)
  next, new and where print every source they read, and name what they could
  not, before the answer. A file that exists only on another machine, never
  pushed, is invisible to everyone; the push gate and CI are where it meets
  the rest.

THE GATES, both installed by scripts/install-githooks.sh into the hooks
directory every worktree of the clone shares:
  pre-commit  check --staged: the migrations a commit adds or renames. A commit
              that stages no migration never starts this script.
  pre-push    check --pushing: the migrations the pushed refs add, edits to
              applied ones, and a release tag's whole tree.
  new holds a lock in the git common directory while it sweeps and writes the
  file, so two sessions on this machine cannot draw the same number.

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
  - A file renamed in place (same version, new slug) is the same migration: a
    branch or worktree still carrying the old name is not a clash with it.

WHAT ELSE FAILS:
  dup      two files in the subject tree (or the index) share a version
  missing  (tree mode) a ledger records a version this tree has no file for:
           `db push` to that database dies with ErrMissingLocal until a file
           exists at that version (a TOMBSTONE, if the version was burned)
  edited   (range mode) a file whose version a ledger records was modified,
           renamed or deleted in the range. Never edit an applied migration.

CREDENTIALS, same as scripts/db-push.sh: env first, then the macOS keychain.
  SUPABASE_PROD_REF / supabase-prod-ref           SUPABASE_PROD_DB_PASSWORD / supabase-prod-db-pw
  SUPABASE_STAGING_REF / supabase-staging-ref     SUPABASE_STAGING_DB_PASSWORD / supabase-staging-db-pw
For check --tree, --range and --pushing a ledger that cannot be read is an error
(exit 2), not a pass. check --staged gives the ledgers 5 seconds and names any it
skipped (the push gate reads it). next, new and where answer from what they
could read and print UNREACHABLE for the rest. `--db none` skips both loudly.

Exit codes: 0 clean (where: free), 1 at least one FAIL (where: taken),
2 could not run (usage, git, ledger).
"""

import argparse
import concurrent.futures
import contextlib
import datetime
import fcntl
import glob
import os
import re
import shutil
import subprocess
import sys
import time
from collections import defaultdict

MIG_DIR = "supabase/migrations"
FILE_RE = re.compile(r"^(\d{14})_(.+)\.sql$")
SLUG_RE = re.compile(r"^[a-z0-9_]+$")
VERSION_RE = re.compile(r"^\d{14}$")
ZERO_SHA = "0" * 40
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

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

# How long each mode waits on the network. The commit gate is interactive and
# has the push gate behind it, so it gives up early and says so.
PATIENCE = {
    "gate":   {"fetch": 60, "connect": 8, "budget": None},   # check --tree/--range/--pushing
    "ask":    {"fetch": 30, "connect": 8, "budget": 20},     # next, new, where
    "commit": {"fetch": 10, "connect": 3, "budget": 5},      # check --staged
}


class Fatal(Exception):
    pass


class LedgerUnreachable(Fatal):
    """A ledger that could not be read; `short` is the reason on one line."""

    def __init__(self, full, short):
        Fatal.__init__(self, full)
        self.short = short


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


def in_mig_dir(path):
    """supabase/migrations/<file>: not a file in a folder under it (_archive/)."""
    return os.path.dirname(path) == MIG_DIR


def tilde(path):
    home = os.path.expanduser("~")
    if home not in ("", "/") and (path == home or path.startswith(home + os.sep)):
        return "~" + path[len(home):]
    return path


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


@contextlib.contextmanager
def allocation_lock(wait=120):
    """One allocation at a time on this machine. Two sessions that sweep in the
    same few seconds would otherwise both find the same number free. flock is
    released when the process ends, however it ends, so it cannot go stale."""
    common = os.path.abspath(git("rev-parse", "--git-common-dir").strip())
    path = os.path.join(common, "migration_version.flock")
    with open(path, "a") as f:
        start, said = time.monotonic(), False
        while True:
            try:
                fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                if not said:
                    print("waiting for another allocation on this machine to finish (%s)" % path,
                          file=sys.stderr)
                    said = True
                if time.monotonic() - start > wait:
                    raise Fatal("another next/new has held %s for %ds" % (path, wait))
                time.sleep(0.25)
        try:
            yield
        finally:
            fcntl.flock(f.fileno(), fcntl.LOCK_UN)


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


def subject_from_index():
    """The commit being made: the index git hands the pre-commit hook
    (GIT_INDEX_FILE, so `git commit -a` and `git commit <paths>` are judged as
    they will land)."""
    listing = git("ls-files", "--", MIG_DIR + "/")
    files = parse_names(sorted(set(p for p in listing.splitlines() if in_mig_dir(p))))

    def first_line(version, name):
        p = subprocess.run(["git", "show", ":%s/%s_%s.sql" % (MIG_DIR, version, name)],
                           capture_output=True, text=True)
        return p.stdout.split("\n", 1)[0]
    return files, first_line, "staged"


def fetch_remotes(timeout):
    """`git fetch --all --prune`, bounded. None when it worked, else why not."""
    cmd = ["git", "fetch", "--all", "--prune", "--quiet", "--no-auto-maintenance"]
    try:
        p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    except OSError as e:
        return str(e)
    try:
        _, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        p.terminate()                  # SIGTERM: git removes its own lock files (SIGKILL would not)
        try:
            p.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.communicate()
        return "no answer within %ds" % timeout
    if p.returncode != 0:
        return (err.strip().splitlines() or ["exit %d" % p.returncode])[-1]
    return None


def sweep_refs(fetch, fetch_timeout):
    """version -> [Holder(branch, ...)] over every local and remote branch."""
    lines, blind = [], []
    if fetch:
        why = fetch_remotes(fetch_timeout)
        if why:
            lines.append("fetch     FAILED (%s): remote branches are as last fetched" % why)
            blind.append("git fetch failed (%s): a branch pushed since the last fetch is invisible" % why)
        else:
            lines.append("fetch     git fetch --all --prune: done")
    else:
        lines.append("fetch     not run (--no-fetch): remote branches are as last fetched")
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
        found = parse_names(listing.splitlines())
        for v, name in found:
            held[v].append(Holder("branch", short, name))
        lines.append("branch    %s  (%d)" % (short, len(found)))
    return held, n, lines, blind


def sweep_worktrees(skip_path=None, skip_note="the subject"):
    """version -> [Holder(worktree, ...)] over every worktree's on-disk directory."""
    held = defaultdict(list)
    lines = []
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
        label = "%s (%s)" % (tilde(path), branch)
        if skip_path and os.path.realpath(path) == os.path.realpath(skip_path):
            lines.append("worktree  %s  %s" % (label, skip_note))
            continue
        d = os.path.join(path, MIG_DIR)
        if not os.path.isdir(d):
            lines.append("worktree  %s  nothing on disk at %s (gone, or its branch has none)" % (label, MIG_DIR))
            continue
        n += 1
        found = parse_names(os.listdir(d))
        for v, name in found:
            held[v].append(Holder("worktree", label, name))
        lines.append("worktree  %s  (%d on disk)" % (label, len(found)))
    return held, n, lines


def read_ledger(db, connect_timeout=8, budget=None):
    """version -> name from one database's supabase_migrations.schema_migrations.
    budget: seconds for the whole read, every host included (None: no limit)."""
    cfg = DATABASES[db]
    ref = os.environ.get(cfg["ref_env"]) or keychain(cfg["ref_kc"])
    pw = os.environ.get(cfg["pw_env"]) or keychain(cfg["pw_kc"])
    if not ref or not pw:
        raise LedgerUnreachable(
            "%s: no project ref or password (%s / keychain %s, %s / keychain %s)"
            % (db, cfg["ref_env"], cfg["ref_kc"], cfg["pw_env"], cfg["pw_kc"]),
            "no credentials (%s, %s or their keychain items)" % (cfg["ref_env"], cfg["pw_env"]))
    try:
        psql = find_psql()
    except Fatal as e:
        raise LedgerUnreachable(str(e), "psql not found")
    start = time.monotonic()
    errors = []
    for host in cfg["hosts"]:
        if host == "direct":
            dsn = "postgresql://postgres@db.%s.supabase.co:5432/postgres" % ref
        else:
            dsn = "postgresql://postgres.%s@%s:5432/postgres" % (ref, host)
        left = None if budget is None else budget - (time.monotonic() - start)
        if left is not None and left < 1:
            errors.append("%s: not tried, the %ds allowed are spent" % (dsn, budget))
            break
        wait = connect_timeout if left is None else max(2, min(connect_timeout, int(left)))
        env = dict(os.environ, PGPASSWORD=pw, PGCONNECT_TIMEOUT=str(wait))
        try:
            p = subprocess.run([psql, dsn, "-X", "-At", "-F", "\t", "-v", "ON_ERROR_STOP=1", "-c", LEDGER_SQL],
                               capture_output=True, text=True, env=env, timeout=left)
        except subprocess.TimeoutExpired:
            errors.append("%s: no answer within %ds" % (dsn, budget))
            break
        if p.returncode == 0:
            rows = {}
            for line in p.stdout.splitlines():
                if "\t" in line:
                    v, name = line.split("\t", 1)
                    rows[v] = name
            return rows, dsn
        errors.append("%s: %s" % (dsn, (p.stderr.strip().splitlines() or ["?"])[-1]))
    other = [d for d in DATABASES if d != db]
    raise LedgerUnreachable(
        "%s ledger unreachable:\n    " % db + "\n    ".join(errors)
        + "\n  A version recorded there is invisible to this run, so it is not a pass."
          "\n  If %s is paused or down and you must go on: --db %s, and say so in the commit."
        % (db, ",".join(other)),
        (errors[-1].split(": ", 1)[-1] if errors else "?")[:160])


class Sweep:
    """Everything one run could see, and what it could not."""
    __slots__ = ("refs", "wts", "ledgers", "summary", "lines", "blind")


def all_sources(args, patience, required=True, skip_worktree=None, skip_note="the subject"):
    """Branches, worktrees and ledgers. The ledgers are read while git works.
    required: a ledger that cannot be read is Fatal; otherwise it is a blind spot."""
    wait = PATIENCE[patience]
    sw = Sweep()
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(args.dbs)))
    try:
        pending = [(db, pool.submit(read_ledger, db, wait["connect"], wait["budget"])) for db in args.dbs]
        sw.refs, nrefs, ref_lines, sw.blind = sweep_refs(not args.no_fetch, wait["fetch"])
        sw.wts, nwts, wt_lines = sweep_worktrees(skip_worktree, skip_note)
        sw.ledgers, db_lines, fatal = {}, [], []
        for db, future in pending:
            try:
                rows, _ = future.result()
            except LedgerUnreachable as e:
                if required:
                    fatal.append(str(e))
                else:
                    db_lines.append("ledger    %-8s UNREACHABLE: %s" % (db, e.short))
                    sw.blind.append("%s ledger not read (%s): a version recorded only on %s is invisible here"
                                    % (db, e.short, db))
                continue
            sw.ledgers[db] = rows
            db_lines.append("ledger    %-8s %d versions" % (db, len(rows)))
    finally:
        pool.shutdown(wait=True)
    if fatal:
        raise Fatal("\n".join(fatal))
    if not args.dbs:
        db_lines.append("ledger    none read (--db none)")
    sw.lines = ref_lines + wt_lines + db_lines
    summary = "swept %d branches, %d worktrees" % (nrefs, nwts)
    for db in args.dbs:
        if db in sw.ledgers:
            summary += ", %s (%d versions)" % (db, len(sw.ledgers[db]))
        else:
            summary += ", %s NOT READ" % db
    if not args.dbs:
        summary += ", NO DATABASE LEDGER (--db none): a version recorded there is invisible to this run"
    sw.summary = summary
    return sw


def print_sweep(sw):
    """What an answer was made of, so a reader can see what it could not see."""
    print("swept:", file=sys.stderr)
    for line in sw.lines:
        print("  " + line, file=sys.stderr)
    for b in sw.blind:
        print("  ⚠ " + b, file=sys.stderr)
    print("  not seen  a file on another machine that was never pushed (the push gate and CI meet it)",
          file=sys.stderr)


# ------------------------------------------------------------------- next

def next_version(args, root, date):
    files, _, _ = subject_from_workdir(root)
    sw = all_sources(args, "ask", required=False)
    taken = set(v for v, _ in files) | set(sw.refs) | set(sw.wts)
    for rows in sw.ledgers.values():
        taken |= set(rows)
    same_day = sorted(v for v in taken if v.startswith(date))
    seq = (int(same_day[-1][8:]) + 1) if same_day else 1
    version = "%s%06d" % (date, seq)
    print_sweep(sw)
    if same_day:
        print("%s: %d taken, last %s" % (date, len(same_day), same_day[-1]), file=sys.stderr)
    else:
        print("%s: none taken yet" % date, file=sys.stderr)
    return version


def slugify(text):
    slug = re.sub(r"[\s\-]+", "_", text.strip().lower())
    slug = re.sub(r"[^a-z0-9_]", "", slug).strip("_")
    if not slug or not SLUG_RE.match(slug):
        raise Fatal("cannot make a slug out of %r (lowercase letters, digits, underscores)" % text)
    return slug


def new_file(args, root, date):
    slug = slugify(args.slug)
    with allocation_lock():
        version = next_version(args, root, date)
        path = os.path.join(root, MIG_DIR, "%s_%s.sql" % (version, slug))
        if os.path.exists(path):
            raise Fatal("%s already exists" % path)
        title = slug.replace("_", " ")
        with open(path, "w") as f:
            f.write("-- %s\n--\n-- <what was wrong, what this does, how it is proved>\n\nbegin;\n\n\n\ncommit;\n" % title)
    print(os.path.relpath(path, os.getcwd()))
    print("  then: git add %s/%s" % (MIG_DIR, os.path.basename(path)), file=sys.stderr)


# ------------------------------------------------------------------ where

def where(args, version):
    """Every place a version is taken, grouped by what it is called there."""
    if not VERSION_RE.match(version):
        raise Fatal("a version is 14 digits, YYYYMMDD + six: %r" % version)
    sw = all_sources(args, "ask", required=False)
    print_sweep(sw)
    held = defaultdict(list)
    for db, rows in sorted(sw.ledgers.items()):
        if version in rows:
            held[rows[version]].append("%s ledger (RECORDED: final)" % db)
    for h in sw.refs.get(version, []) + sw.wts.get(version, []):
        held[h.name].append("%s %s" % (h.kind, h.label))
    if not held:
        print("%s is free: nothing swept above holds it" % version)
        return 0
    print("%s is taken:" % version)
    for name in sorted(held):
        print("  %s_%s.sql" % (version, name))
        for place in held[name]:
            print("      %s" % place)
    return 1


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


def copies(n):
    """'1 branch/worktree copy carries' / '3 branch/worktree copies carry'."""
    return "%d branch/worktree %s" % (n, "copy carries" if n == 1 else "copies carry")


def judge(report, files, first_line, subject_label, judged, refs, wts, ledgers, renamed=None):
    """The clash and dup rules over `judged` versions of the subject.
    renamed: {version: {old name}} for files the subject renamed in place (same
    version, new slug); a branch or worktree still carrying the old name is that
    same migration, not a clash."""
    renamed = renamed or {}
    by_version = defaultdict(set)
    for v, name in files:
        by_version[v].add(name)
    main_names = {}
    for v, holders in refs.items():
        for h in holders:
            if h.label == "origin/main":
                main_names[v] = h.name

    for v in sorted(judged):
        names = sorted(by_version.get(v, ()))
        if not names:
            continue
        if len(names) > 1:
            # Not the end of it: each file is also judged below, so the report says
            # which of the two the version already means.
            report.fail("dup     %s is %d files in %s: %s" % (v, len(names), subject_label, ", ".join(names)))
        ledger_names = {db: rows[v] for db, rows in ledgers.items() if v in rows}
        # Renaming in place is only a rename while nothing has settled the old
        # name: once a ledger records it or origin/main carries it, the new name
        # is judged like any other file at that version.
        settled = set(ledger_names.values()) | ({main_names[v]} if v in main_names else set())
        old_names = set(n for n in renamed.get(v, ()) if n not in settled)
        stale = [h for h in refs.get(v, []) + wts.get(v, []) if h.name in old_names and h.name not in names]
        if stale:
            report.warn("rename  %s  %s -> %s (%s): %s the old name until it takes this change"
                        % (v, ", ".join(sorted(old_names)), ", ".join(names), subject_label, copies(len(stale))))
        for name in names:
            judge_name(report, v, name, first_line, subject_label, refs, wts, ledger_names,
                       main_names, old_names)


def judge_name(report, v, name, first_line, subject_label, refs, wts, ledger_names, main_names, old_names):
    others = [h for h in refs.get(v, []) + wts.get(v, []) if h.name != name and h.name not in old_names]
    ledger_other = {db: n for db, n in ledger_names.items() if n != name}
    if not others and not ledger_other:
        return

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
        on_main = [h for h in agreeing if h.label == "origin/main"]
        rest = len(agreeing) - len(on_main)
        if on_main:
            holder_lines.append("        means  %s  on branch origin/main" % on_main[0].name)
            if rest:
                holder_lines.append("        (and %s it under that name)" % copies(rest))
        else:
            holder_lines.append("        (%s it under that recorded name)" % copies(rest))
    where_held = "\n".join(holder_lines)
    is_tomb = "TOMBSTONE" in first_line(v, name).upper()

    if authority and name in authority and not ledger_other:
        # The subject agrees with the database (or with main); the others are wrong.
        report.warn("clash   %s  %s  (%s, agrees with %s) -- the other holder must renumber:\n%s"
                    % (v, name, subject_label, ", ".join(sorted(ledger_names) or ["origin/main"]), where_held))
    elif is_tomb:
        report.warn("tomb    %s  %s  (%s) is a TOMBSTONE; its version also:\n%s"
                    % (v, name, subject_label, where_held))
    elif authority:
        report.fail("clash   %s  %s  (%s) must renumber; the version already means:\n%s"
                    % (v, name, subject_label, where_held))
    else:
        report.fail("clash   %s  %s  (%s) is also held, and no database or origin/main has settled it;"
                    " whoever pushes second loses. Renumber now:\n%s" % (v, name, subject_label, where_held))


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


def name_status(out, top_only=False):
    """`git diff --name-status -M` -> (added, touched, renamed). added: [(version,
    name)]; touched: [(status, version, name)] for M/D/R-from; renamed: {version:
    {old name}} for renames that kept their version. top_only: files directly
    under supabase/migrations/ alone (not _archive/)."""
    keep = in_mig_dir if top_only else (lambda path: True)
    added, touched, renamed = [], [], defaultdict(set)
    for line in out.splitlines():
        parts = line.split("\t")
        status = parts[0][0]
        if status == "R":
            old = parse_names([parts[1]]) if keep(parts[1]) else []
            new = parse_names([parts[2]]) if keep(parts[2]) else []
            touched += [("renamed away", v, n) for v, n in old]
            added += new
            for ov, on in old:
                for nv, _ in new:
                    if ov == nv:
                        renamed[nv].add(on)
        elif not keep(parts[1]):
            continue
        elif status == "A":
            added += parse_names([parts[1]])
        elif status == "M":
            touched += [("modified", v, n) for v, n in parse_names([parts[1]])]
        elif status == "D":
            touched += [("deleted", v, n) for v, n in parse_names([parts[1]])]
    return added, touched, renamed


def range_changes(base, head):
    out = git("diff", "--name-status", "-M", "--diff-filter=AMDR", base, head, "--", MIG_DIR + "/")
    return name_status(out)


def check_tree(args, rev, root):
    """Full mode: every file of the tree is judged; missing-local is checked."""
    if rev is None:
        files, first_line, label = subject_from_workdir(root)
        sw = all_sources(args, "gate", skip_worktree=root)
    else:
        if not rev_exists(rev):
            raise Fatal("no such commit: %s" % rev)
        files, first_line, label = subject_from_rev(rev)
        sw = all_sources(args, "gate")
    report = Report()
    for b in sw.blind:
        report.warn(b)
    judge(report, files, first_line, label, set(v for v, _ in files), sw.refs, sw.wts, sw.ledgers)
    missing_locals(report, files, label, sw.ledgers)
    return report, sw.summary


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
    added, touched, renamed = range_changes(base, head)
    files, first_line, label = subject_from_rev(head)
    sw = all_sources(args, "gate")
    report = Report()
    for b in sw.blind:
        report.warn(b)
    judge(report, files, first_line, label, set(v for v, _ in added), sw.refs, sw.wts, sw.ledgers, renamed)
    for status, v, name in touched:
        on = sorted(db for db, rows in sw.ledgers.items() if v in rows)
        if on:
            report.fail("edited  %s_%s was %s in %s..%s, and %s already ran it. Never edit an applied migration:"
                        " write a new one" % (v, name, status, base[:12], head[:12], " and ".join(on)))
    summary = "%d added, %d changed in %s..%s; %s" % (len(added), len(touched), base[:12], head[:12], sw.summary)
    return report, summary


def check_staged(args, root):
    """pre-commit: the migrations the commit being made adds or renames, judged
    against every branch, every OTHER worktree on disk and whichever ledgers
    answer within a few seconds. Edits to applied migrations are the push gate's."""
    base = "HEAD" if rev_exists("HEAD") else EMPTY_TREE
    out = git("diff", "--cached", "--name-status", "-M", "--diff-filter=AR", base, "--", MIG_DIR + "/")
    added, _, renamed = name_status(out, top_only=True)
    if not added:
        return 0
    files, first_line, label = subject_from_index()
    counts = defaultdict(int)
    for v, _ in files:
        counts[v] += 1
    dups = set(v for v, n in counts.items() if n > 1)
    print("→ pre-commit: judging %s" % ", ".join("%s_%s" % a for a in added))
    # This worktree's own disk is not a holder: its staged files are the subject,
    # and an unstaged file here cannot reach a database (db-push.sh refuses a dirty tree).
    sw = all_sources(args, "commit", required=False, skip_worktree=root,
                     skip_note="this worktree: judged by what is staged")
    report = Report()
    for b in sw.blind:
        report.warn(b + ("; the pre-push gate reads it" if " ledger not read " in b else ""))
    judge(report, files, first_line, label, set(v for v, _ in added) | dups,
          sw.refs, sw.wts, sw.ledgers, renamed)
    rc = report.dump(sw.summary)
    if rc:
        print("\n✗ commit refused by the migration version gate (.githooks/pre-commit)."
              "\n  Only after reading the report, and meaning it:  MIGRATION_GATE=skip git commit ...")
    return rc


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
    common.add_argument("--no-fetch", action="store_true", help="do not `git fetch --all --prune` first")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_next = sub.add_parser("next", parents=[common], help="print the next free version for a date")
    p_next.add_argument("--date", help="YYYYMMDD (default: today, local time)")

    p_new = sub.add_parser("new", parents=[common], help="allocate a version and create the file")
    p_new.add_argument("slug", help='"cod is due on delivery" -> cod_is_due_on_delivery')
    p_new.add_argument("--date", help="YYYYMMDD (default: today, local time)")

    p_where = sub.add_parser("where", parents=[common],
                             help="every place a version is taken (exit 1 if anywhere)")
    p_where.add_argument("version", help="14 digits, e.g. 20261214000001")

    p_chk = sub.add_parser("check", parents=[common], help="the gate")
    mode = p_chk.add_mutually_exclusive_group()
    mode.add_argument("--range", help="A..B: judge the migrations added in the range")
    mode.add_argument("--tree", metavar="REV", help="judge every migration of REV's tree")
    mode.add_argument("--staged", action="store_true", help="pre-commit hook mode: the index against HEAD")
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
                with allocation_lock():
                    print(next_version(args, root, date))
            else:
                new_file(args, root, date)
            return 0
        if args.cmd == "where":
            return where(args, args.version)
        if args.staged:
            return check_staged(args, root)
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
