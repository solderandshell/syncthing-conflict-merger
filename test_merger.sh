#!/usr/bin/env bash
# Offline test for sync-conflict-merge.py in a throwaway folder under /tmp.
# Never touches real folders, systemd timers, or the network.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d /tmp/scm-test-XXXXXX)"
trap 'rm -rf "$T"' EXIT

export SYNC_DIR="$T/wt"
export HISTORY_DIR="$T/hist.git"
export CONFLICT_DIR="$T/park"
export NTFY_URL=""
export MIN_AGE_S="0"
export EXCLUDES="big-backups/,*.img"
export PYTHONDONTWRITEBYTECODE=1

M=(python3 -B "$HERE/sync-conflict-merge.py")

fail=0
check() {
  if eval "$2"; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    fail=1
  fi
}

mkdir -p "$SYNC_DIR/sub" "$SYNC_DIR/big-backups"
printf 'a\nb\nc\nd\ne\n' > "$SYNC_DIR/sub/notes.md"
printf 'x\ny\n' > "$SYNC_DIR/clash.md"
printf 'same\n' > "$SYNC_DIR/same.txt"
printf '\x00\x01bin' > "$SYNC_DIR/blob.bin"
printf 'skip-me\n' > "$SYNC_DIR/big-backups/dump.txt"
printf 'disk\n' > "$SYNC_DIR/card.img"
chmod 755 "$SYNC_DIR/sub/notes.md"

# Run 1: create base snapshot
"${M[@]}" >/dev/null

# Idempotent re-run with no changes creates no extra commit
"${M[@]}" >/dev/null
check "no empty commit on unchanged run" '[ "$(GIT_DIR="$HISTORY_DIR" git rev-list --count HEAD)" = 1 ]'

# Create conflicts for run 2:
# 1) clean 3-way merge (device A edited top, device B edited bottom)
printf 'TOP\na\nb\nc\nd\ne\n' > "$SYNC_DIR/sub/notes.md"
printf 'a\nb\nc\nd\ne\nBOTTOM\n' > "$SYNC_DIR/sub/notes.sync-conflict-20261224-120000-ABCDEFG.md"
# 2) overlapping edits -> park, keep original untouched
printf 'x-one\ny\n' > "$SYNC_DIR/clash.md"
printf 'x-two\ny\n' > "$SYNC_DIR/clash.sync-conflict-20261224-120000-ABCDEFG.md"
# 3) identical bytes -> remove conflict copy, keep original
printf 'same\n' > "$SYNC_DIR/same.sync-conflict-20261224-120000-ABCDEFG.txt"
# 4) binary conflict -> park
printf '\x00\x02bin' > "$SYNC_DIR/blob.sync-conflict-20261224-120000-ABCDEFG.bin"
# 5) missing original -> park
printf 'orphan\n' > "$SYNC_DIR/gone.sync-conflict-20261224-120000-ABCDEFG.md"
# 6) brand-new file with no earlier snapshot -> park
printf 'v1\n' > "$SYNC_DIR/fresh.md"
printf 'v2\n' > "$SYNC_DIR/fresh.sync-conflict-20261224-120000-ABCDEFG.md"

# Run 2: handle all conflicts and snapshot
"${M[@]}" >/dev/null

check "clean merge keeps both edits" '[ "$(cat "$SYNC_DIR/sub/notes.md")" = "$(printf "TOP\na\nb\nc\nd\ne\nBOTTOM")" ]'
check "merged file keeps its mode" '[ "$(stat -c %a "$SYNC_DIR/sub/notes.md")" = 755 ]'
check "merged conflict copy removed" '! ls "$SYNC_DIR/sub/"*sync-conflict* >/dev/null 2>&1'
check "merged copy archived" '[ -f "$CONFLICT_DIR/merged/sub/notes.sync-conflict-20261224-120000-ABCDEFG.md" ]'
check "clash left original alone" '[ "$(head -n 1 "$SYNC_DIR/clash.md")" = x-one ]'
check "clash parked outside folder" '[ -f "$CONFLICT_DIR/clash.sync-conflict-20261224-120000-ABCDEFG.md" ] && [ ! -e "$SYNC_DIR/clash.sync-conflict-20261224-120000-ABCDEFG.md" ]'
check "identical copy removed" '[ ! -e "$SYNC_DIR/same.sync-conflict-20261224-120000-ABCDEFG.txt" ] && [ "$(cat "$SYNC_DIR/same.txt")" = same ]'
check "binary parked" '[ -f "$CONFLICT_DIR/blob.sync-conflict-20261224-120000-ABCDEFG.bin" ]'
check "missing original parked" '[ -f "$CONFLICT_DIR/gone.sync-conflict-20261224-120000-ABCDEFG.md" ]'
check "no-base conflict parked" '[ -f "$CONFLICT_DIR/fresh.sync-conflict-20261224-120000-ABCDEFG.md" ] && [ "$(cat "$SYNC_DIR/fresh.md")" = v1 ]'
check "history has 2 snapshots" '[ "$(GIT_DIR="$HISTORY_DIR" git rev-list --count HEAD)" = 2 ]'
check "conflict files not in history" '! GIT_DIR="$HISTORY_DIR" git ls-files --with-tree=HEAD | grep -q sync-conflict'
check "excluded dir not in history" '! GIT_DIR="$HISTORY_DIR" git ls-files --with-tree=HEAD | grep -q big-backups'
check "excluded extension not in history" '! GIT_DIR="$HISTORY_DIR" git ls-files --with-tree=HEAD | grep -q "\.img$"'

# 7) duplicate conflict filename never overwrites already-parked copy
printf 'x-three\ny\n' > "$SYNC_DIR/clash.sync-conflict-20261224-120000-ABCDEFG.md"
"${M[@]}" >/dev/null
check "duplicate parked copy keeps both versions" '[ -f "$CONFLICT_DIR/clash.sync-conflict-20261224-120000-ABCDEFG.md" ] && [ -f "$CONFLICT_DIR/clash.sync-conflict-20261224-120000-ABCDEFG.md.2" ]'

# 8) MIN_AGE_S skips fresh conflict file
printf 'young\n' > "$SYNC_DIR/same.sync-conflict-20261224-130000-ABCDEFG.txt"
MIN_AGE_S=60 "${M[@]}" >/dev/null
check "MIN_AGE_S skips brand-new conflict file" '[ -f "$SYNC_DIR/same.sync-conflict-20261224-130000-ABCDEFG.txt" ]'

# 9) EXCLUDE_FILE works
printf 'secret-dir/\n' > "$T/excludes.txt"
mkdir -p "$SYNC_DIR/secret-dir"
printf 'keep-out\n' > "$SYNC_DIR/secret-dir/a.txt"
EXCLUDE_FILE="$T/excludes.txt" EXCLUDES="" "${M[@]}" >/dev/null
check "EXCLUDE_FILE keeps pattern out of history" '! GIT_DIR="$HISTORY_DIR" git ls-files --with-tree=HEAD | grep -q secret-dir'

# 10) safety refusals: HISTORY_DIR or CONFLICT_DIR inside SYNC_DIR
check "refuses HISTORY_DIR inside SYNC_DIR" '! HISTORY_DIR="$SYNC_DIR/bad.git" python3 -B "$HERE/sync-conflict-merge.py" >/dev/null 2>&1'
check "refuses CONFLICT_DIR inside SYNC_DIR" '! CONFLICT_DIR="$SYNC_DIR/bad-park" python3 -B "$HERE/sync-conflict-merge.py" >/dev/null 2>&1'

# 11) local alert test via temporary loopback server (never external)
ALERT_OUT="$T/alerts.txt"
python3 - "$ALERT_OUT" "$HERE/sync-conflict-merge.py" "$SYNC_DIR" "$HISTORY_DIR" "$CONFLICT_DIR" <<'PY'
import http.server, os, subprocess, sys, threading
out_file, script, wt, gd, park = sys.argv[1:6]
got = []
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        got.append((self.headers.get("Title", ""), self.rfile.read(n).decode("utf-8", "replace")))
        self.send_response(200)
        self.end_headers()
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
with open(os.path.join(wt, "alert-test.sync-conflict-20261224-140000-ABCDEFG.md"), "w") as f:
    f.write("orphan\n")
env = dict(os.environ, SYNC_DIR=wt, HISTORY_DIR=gd, CONFLICT_DIR=park,
           NTFY_URL=f"http://127.0.0.1:{srv.server_port}/test", MIN_AGE_S="0")
subprocess.run(["python3", "-B", script], env=env, check=True, stdout=subprocess.DEVNULL)
srv.shutdown()
with open(out_file, "w") as f:
    f.write(str(len(got)))
PY
check "NTFY_URL sends alert on parked conflict" '[ "$(cat "$ALERT_OUT")" = 1 ]'

# 12) the other device was offline for several snapshots: nothing may be lost
printf '1\n2\n3\n4\n5\n6\n' > "$SYNC_DIR/late.md"
"${M[@]}" >/dev/null
printf '1\nA\n2\n3\n4\n5\n6\n' > "$SYNC_DIR/late.md"
"${M[@]}" >/dev/null
printf '1\nA\n2\n3\nB\n4\n5\n6\n' > "$SYNC_DIR/late.md"
"${M[@]}" >/dev/null
printf '1\n2\n3\n4\n5\n6\nC\n' > "$SYNC_DIR/late.sync-conflict-20261224-150000-ABCDEFG.md"
"${M[@]}" >/dev/null
check "late conflict keeps every edit" '[ "$(tr -d "\n" < "$SYNC_DIR/late.md")" = 1A23B456C ]'
printf '1\n2\n3\n4\n5\n6\n' > "$SYNC_DIR/late.sync-conflict-20261224-160000-ABCDEFG.md"
"${M[@]}" >/dev/null
check "copy equal to an old version is parked, not applied" '[ "$(tr -d "\n" < "$SYNC_DIR/late.md")" = 1A23B456C ] && [ -f "$CONFLICT_DIR/late.sync-conflict-20261224-160000-ABCDEFG.md" ]'

# 13) empty NTFY_URL sends no error and no alert (already exercised above, also confirm no merge-tmp left)
check "no temp merge files left in SYNC_DIR" '! find "$SYNC_DIR" -name "*.merge.tmp" | grep -q .'

exit "$fail"
