#!/usr/bin/env python3
"""Merge safe Syncthing conflict copies using a private local git history.

How it works:
  * A private bare git repository (outside the synced folder) snapshots the
    folder at the end of every run. It supplies the common ancestor for a
    3-way merge and doubles as an undo history.
  * For each <name>.sync-conflict-YYYYMMDD-HHMMSS-<DEV>[.ext] file:
      - identical bytes to the original          -> conflict copy removed
                                                    (original stays intact)
      - UTF-8 text and clean 3-way merge         -> copy saved to
                                                    CONFLICT_DIR/merged/,
                                                    merged into original,
                                                    conflict copy removed
      - overlapping edits, binary, no clear
        ancestor, or missing original            -> conflict copy moved to
                                                    CONFLICT_DIR/ (never
                                                    overwriting an existing file)
  * Alerts are sent only when NTFY_URL is set. Empty means no alerts.

Settings (environment variables):
  SYNC_DIR      Folder synced by Syncthing (required).
  HISTORY_DIR   Private bare git directory, outside SYNC_DIR.
                Default: ~/.local/share/syncthing-conflict-merger/history.git
  CONFLICT_DIR  Where parked conflicts, merged copies, and merge.log go,
                outside SYNC_DIR.
                Default: ~/.local/state/syncthing-conflict-merger/conflicts
  EXCLUDE_FILE  Optional file of gitignore-style patterns to skip in history
                (one per line, # comments allowed).
  EXCLUDES      Optional comma-separated extra patterns to skip in history.
  NTFY_URL      Optional full ntfy topic URL. Empty = no alerts (default).
  MIN_AGE_S     Skip conflict files newer than this many seconds (default 20).
"""
import difflib
import fcntl
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

HOME = Path.home()
PAT = re.compile(r"^(?P<stem>.+)\.sync-conflict-\d{8}-\d{6}-[A-Z0-9]{7}(?P<ext>\.[^./]*)?$")
CORE_EXCLUDES = [
    "*.sync-conflict-*",
    ".stversions/",
    ".stfolder",
    ".git/",
    "*.tmp",
    "~syncthing~*",
    ".syncthing.*",
    "__pycache__/",
    "node_modules/",
]
SKIP_WALK_DIRS = {".stversions", ".stfolder", ".git"}
MAX_HISTORY = 50


def load_config():
    sync_raw = os.environ.get("SYNC_DIR", "").strip()
    if not sync_raw:
        sys.exit("Set SYNC_DIR to the Syncthing folder you want to watch (see README.md).")
    wt = Path(sync_raw).expanduser().resolve()
    gd = Path(os.environ.get(
        "HISTORY_DIR",
        str(HOME / ".local" / "share" / "syncthing-conflict-merger" / "history.git"),
    )).expanduser().resolve()
    park = Path(os.environ.get(
        "CONFLICT_DIR",
        str(HOME / ".local" / "state" / "syncthing-conflict-merger" / "conflicts"),
    )).expanduser().resolve()
    ntfy = os.environ.get("NTFY_URL", "").strip()
    try:
        min_age = max(0, int(os.environ.get("MIN_AGE_S", "20")))
    except ValueError:
        sys.exit("MIN_AGE_S must be a whole number of seconds.")

    exclude_file = os.environ.get("EXCLUDE_FILE", "").strip()
    extra_raw = os.environ.get("EXCLUDES", "")
    patterns = list(CORE_EXCLUDES)
    if exclude_file:
        ef = Path(exclude_file).expanduser()
        if not ef.is_file():
            sys.exit(f"EXCLUDE_FILE not found: {ef}")
        for line in ef.read_text(encoding="utf-8").splitlines():
            s = line.strip()
            if s and not s.startswith("#"):
                patterns.append(s)
    for item in extra_raw.split(","):
        s = item.strip()
        if s:
            patterns.append(s)
    # Deduplicate while keeping order.
    deduped = list(dict.fromkeys(patterns))

    return {
        "wt": wt,
        "gd": gd,
        "park": park,
        "ntfy": ntfy,
        "min_age": min_age,
        "excludes": deduped,
    }


def is_inside(child, parent):
    try:
        child.relative_to(parent)
        return True
    except ValueError:
        return False


def validate_paths(cfg):
    wt, gd, park = cfg["wt"], cfg["gd"], cfg["park"]
    if not wt.is_dir():
        sys.exit(f"SYNC_DIR does not exist or is not a folder: {wt}")
    if is_inside(gd, wt):
        sys.exit(f"Refusing to run: HISTORY_DIR ({gd}) must be outside SYNC_DIR ({wt}).")
    if is_inside(park, wt):
        sys.exit(f"Refusing to run: CONFLICT_DIR ({park}) must be outside SYNC_DIR ({wt}).")
    if not shutil.which("git"):
        sys.exit("git is required but was not found on PATH.")


def git_run(cfg, *args, check=True, binary=False):
    env = dict(
        os.environ,
        GIT_DIR=str(cfg["gd"]),
        GIT_WORK_TREE=str(cfg["wt"]),
        GIT_AUTHOR_NAME="syncthing-conflict-merger",
        GIT_AUTHOR_EMAIL="conflict-merger@localhost",
        GIT_COMMITTER_NAME="syncthing-conflict-merger",
        GIT_COMMITTER_EMAIL="conflict-merger@localhost",
    )
    res = subprocess.run(["git", *args], cwd=str(cfg["wt"]), env=env, capture_output=True)
    if check and res.returncode != 0:
        err = res.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"git {' '.join(args)}: {err}")
    return res if binary else res.stdout.decode("utf-8", errors="replace")


def ensure_repo(cfg):
    gd = cfg["gd"]
    if not gd.is_dir():
        gd.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "init", "-q", "--bare", str(gd)], check=True)
        git_run(cfg, "config", "core.bare", "false")
        os.chmod(gd, 0o700)
    info_dir = gd / "info"
    info_dir.mkdir(parents=True, exist_ok=True)
    (info_dir / "exclude").write_text("\n".join(cfg["excludes"]) + "\n", encoding="utf-8")


def snapshot(cfg, message):
    git_run(cfg, "add", "-A")
    if git_run(cfg, "status", "--porcelain").strip():
        git_run(cfg, "commit", "-q", "-m", message)


def log_line(cfg, line):
    cfg["park"].mkdir(parents=True, exist_ok=True)
    stamp = f"{datetime.now():%Y-%m-%d %H:%M:%S}"
    with open(cfg["park"] / "merge.log", "a", encoding="utf-8") as fh:
        fh.write(f"{stamp} {line}\n")
    print(line, flush=True)


def notify(cfg, title, body, priority):
    url = cfg["ntfy"]
    if not url:
        return
    tag = "twisted_rightwards_arrows" if priority < 4 else "warning"
    req = urllib.request.Request(
        url,
        data=body.encode("utf-8"),
        headers={
            "Title": title.encode("ascii", "replace").decode("ascii"),
            "Priority": str(priority),
            "Tags": tag,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10):
            pass
    except (urllib.error.URLError, OSError, ValueError) as exc:
        log_line(cfg, f"WARN   alert failed: {exc}")


def is_text(data):
    if b"\0" in data:
        return False
    try:
        data.decode("utf-8")
        return True
    except UnicodeDecodeError:
        return False


def unique_path(dst):
    if not dst.exists():
        return dst
    n = 2
    while True:
        cand = dst.with_name(f"{dst.name}.{n}")
        if not cand.exists():
            return cand
        n += 1


def history_versions(cfg, rel):
    """Committed byte contents of rel, newest first (up to MAX_HISTORY)."""
    out = []
    log_res = git_run(cfg, "log", f"-n{MAX_HISTORY}", "--format=%H", "--", rel, check=False, binary=True)
    if log_res.returncode != 0:
        return out
    for commit in log_res.stdout.decode("utf-8", errors="replace").split():
        show = git_run(cfg, "show", f"{commit}:{rel}", check=False, binary=True)
        if show.returncode == 0:
            out.append(show.stdout)
    return out


def closest_versions(versions, conf):
    """The earlier version(s) with the fewest line changes to conf.

    The other device may have been offline for many snapshots. Using the newest
    version as the common ancestor would make every line it never received look
    deleted, and the merge would drop those lines without a clash.
    """
    conf_lines = conf.splitlines(keepends=True)
    scored = []
    for version in dict.fromkeys(versions):
        ops = difflib.SequenceMatcher(None, version.splitlines(keepends=True), conf_lines, autojunk=False).get_opcodes()
        scored.append((sum((i2 - i1) + (j2 - j1) for tag, i1, i2, j1, j2 in ops if tag != "equal"), version))
    best = min((score for score, _ in scored), default=None)
    return [version for score, version in scored if score == best]


def merge_text(cur, base, conf, cur_label, conf_label):
    """3-way merge with git merge-file. Returns (exit code, merged bytes)."""
    with tempfile.TemporaryDirectory(prefix="scm-merge-") as tmp_dir:
        paths = []
        for name, data in (("cur", cur), ("base", base), ("conf", conf)):
            path = Path(tmp_dir) / name
            path.write_bytes(data)
            paths.append(str(path))
        res = subprocess.run(
            ["git", "merge-file", "-p", "-L", cur_label, "-L", "base", "-L", conf_label, *paths],
            capture_output=True,
        )
    return res.returncode, res.stdout


def park_conflict(cfg, conf_path, rel_conf, why):
    dst = unique_path(cfg["park"] / rel_conf)
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(conf_path), str(dst))
    log_line(cfg, f"PARKED {rel_conf}: {why} -> {dst}")
    notify(
        cfg,
        "Syncthing conflict needs you",
        f"{rel_conf}\n{why}.\nThe other version is saved at:\n{dst}",
        4,
    )


def handle_conflict(cfg, conf_path):
    wt = cfg["wt"]
    rel_conf = conf_path.relative_to(wt).as_posix()
    match = PAT.match(conf_path.name)
    if not match:
        return
    orig_path = conf_path.with_name(match.group("stem") + (match.group("ext") or ""))
    rel_orig = orig_path.relative_to(wt).as_posix()

    if time.time() - conf_path.stat().st_mtime < cfg["min_age"]:
        return

    if not orig_path.exists():
        park_conflict(cfg, conf_path, rel_conf, "the original file no longer exists")
        return

    cur = orig_path.read_bytes()
    conf = conf_path.read_bytes()

    if cur == conf:
        conf_path.unlink()
        log_line(cfg, f"SAME   {rel_conf}: identical to {rel_orig}, removed (original kept)")
        return

    if not (is_text(cur) and is_text(conf)):
        park_conflict(cfg, conf_path, rel_conf, "binary file, cannot merge safely")
        return

    versions = history_versions(cfg, rel_orig)
    if conf in versions:
        park_conflict(cfg, conf_path, rel_conf, "it matches an older version, so it may be a deliberate undo")
        return
    bases = closest_versions([h for h in versions if h != cur], conf)
    if not bases:
        park_conflict(cfg, conf_path, rel_conf, "no earlier version to merge from")
        return

    results = [merge_text(cur, base, conf, rel_orig, conf_path.name) for base in bases]
    if any(code != 0 for code, _ in results):
        park_conflict(cfg, conf_path, rel_conf, "both sides changed the same lines")
        return
    if len({out for _, out in results}) != 1:
        park_conflict(cfg, conf_path, rel_conf, "not clear which earlier version it started from")
        return
    merged = results[0][1]

    # Save a copy of the conflict file before touching the original or removing anything.
    keep = unique_path(cfg["park"] / "merged" / rel_conf)
    keep.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(str(conf_path), str(keep))

    mode = orig_path.stat().st_mode & 0o7777
    tmp_out = orig_path.with_name(f".{orig_path.name}.merge.tmp")
    try:
        tmp_out.write_bytes(merged)
        os.chmod(tmp_out, mode)
        os.replace(tmp_out, orig_path)
    except Exception:
        if tmp_out.exists():
            tmp_out.unlink()
        raise

    conf_path.unlink()
    log_line(cfg, f"MERGED {rel_conf} into {rel_orig} (copy saved at {keep})")
    notify(cfg, "Syncthing conflict merged", f"{rel_orig}\nBoth edits kept.", 2)


def find_conflicts(wt):
    found = []
    for root, dirs, files in os.walk(wt):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_WALK_DIRS)
        for name in sorted(files):
            if PAT.match(name):
                found.append(Path(root) / name)
    return found


def main():
    cfg = load_config()
    validate_paths(cfg)
    cfg["park"].mkdir(parents=True, exist_ok=True)
    ensure_repo(cfg)

    lock_path = cfg["gd"] / "merge.lock"
    with open(lock_path, "w", encoding="utf-8") as lock_fh:
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("Another run is already in progress; skipping.", flush=True)
            return

        for conf_path in find_conflicts(cfg["wt"]):
            try:
                handle_conflict(cfg, conf_path)
            except Exception as exc:  # one bad file must not stop the rest
                rel = conf_path.relative_to(cfg["wt"]).as_posix()
                log_line(cfg, f"ERROR  {rel}: {exc}")

        snapshot(cfg, f"snapshot {datetime.now():%Y-%m-%d %H:%M}")


if __name__ == "__main__":
    main()
