#!/usr/bin/env bash
# Install syncthing-conflict-merger as a systemd user timer (no sudo needed).
# Safe to re-run. Remove it again with:  ./install.sh --remove
set -euo pipefail

UNIT="syncthing-conflict-merger"
BIN="$HOME/.local/bin/$UNIT"
CFG_DIR="$HOME/.config/$UNIT"
CFG_FILE="$CFG_DIR/config.env"
SYS_DIR="$HOME/.config/systemd/user"
HERE="$(cd "$(dirname "$0")" && pwd)"

usage() {
  cat <<'EOF'
Usage:
  ./install.sh --sync-dir PATH [options]
  ./install.sh --remove

Options:
  --sync-dir PATH       Syncthing folder to watch (required on first install)
  --history-dir PATH    Private bare git dir, outside --sync-dir
  --conflict-dir PATH   Folder for parked/merged conflicts and merge.log, outside --sync-dir
  --exclude-file PATH   File of gitignore-style patterns to keep out of history
  --excludes LIST       Comma-separated extra exclude patterns
  --ntfy-url URL        Optional ntfy topic URL (default: empty, no alerts)
  --min-age SECS        Skip conflict files newer than this (default: 20)
  --interval DUR        How often to run, e.g. 2min, 5min, 90s (default: 2min)
  --remove              Disable and remove the timer, service and installed copy
                        (keeps your history, parked conflicts and config file)
EOF
}

REMOVE=0
SYNC_DIR=""
HISTORY_DIR=""
CONFLICT_DIR=""
EXCLUDE_FILE=""
EXCLUDES=""
NTFY_URL=""
MIN_AGE_S="20"
INTERVAL="2min"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --remove)       REMOVE=1 ;;
    --sync-dir)     SYNC_DIR="${2:-}"; shift ;;
    --history-dir)  HISTORY_DIR="${2:-}"; shift ;;
    --conflict-dir) CONFLICT_DIR="${2:-}"; shift ;;
    --exclude-file) EXCLUDE_FILE="${2:-}"; shift ;;
    --excludes)     EXCLUDES="${2:-}"; shift ;;
    --ntfy-url)     NTFY_URL="${2:-}"; shift ;;
    --min-age)      MIN_AGE_S="${2:-}"; shift ;;
    --interval)     INTERVAL="${2:-}"; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [[ "$REMOVE" -eq 1 ]]; then
  systemctl --user disable --now "$UNIT.timer" 2>/dev/null || true
  rm -f "$SYS_DIR/$UNIT.service" "$SYS_DIR/$UNIT.timer" "$BIN"
  systemctl --user daemon-reload
  echo "Removed $UNIT timer, service and $BIN."
  echo "Kept your config ($CFG_FILE), history and parked conflicts."
  exit 0
fi

if [[ -z "$SYNC_DIR" ]]; then
  echo "Error: --sync-dir PATH is required." >&2
  usage >&2
  exit 2
fi
if [[ ! -d "$SYNC_DIR" ]]; then
  echo "Error: --sync-dir does not exist: $SYNC_DIR" >&2
  exit 1
fi
if ! [[ "$MIN_AGE_S" =~ ^[0-9]+$ ]]; then
  echo "Error: --min-age must be a whole number of seconds." >&2
  exit 2
fi
if ! [[ "$INTERVAL" =~ ^[0-9]+(s|sec|m|min|h|hr)$ ]]; then
  echo "Error: --interval must look like 90s, 2min, 5min, or 1h." >&2
  exit 2
fi
if [[ -n "$EXCLUDE_FILE" ]]; then
  [[ -f "$EXCLUDE_FILE" ]] || { echo "Error: --exclude-file not found: $EXCLUDE_FILE" >&2; exit 1; }
  EXCLUDE_FILE="$(realpath "$EXCLUDE_FILE")"
fi
command -v python3 >/dev/null 2>&1 || { echo "Error: python3 is required." >&2; exit 1; }
command -v git >/dev/null 2>&1 || { echo "Error: git is required." >&2; exit 1; }

SYNC_ABS="$(realpath "$SYNC_DIR")"
HISTORY_DIR="${HISTORY_DIR:-$HOME/.local/share/$UNIT/history.git}"
CONFLICT_DIR="${CONFLICT_DIR:-$HOME/.local/state/$UNIT/conflicts}"
HISTORY_ABS="$(realpath -m "$HISTORY_DIR")"
CONFLICT_ABS="$(realpath -m "$CONFLICT_DIR")"

if [[ "$HISTORY_ABS" == "$SYNC_ABS" || "$HISTORY_ABS" == "$SYNC_ABS/"* ]]; then
  echo "Error: --history-dir must be outside --sync-dir." >&2
  exit 1
fi
if [[ "$CONFLICT_ABS" == "$SYNC_ABS" || "$CONFLICT_ABS" == "$SYNC_ABS/"* ]]; then
  echo "Error: --conflict-dir must be outside --sync-dir." >&2
  exit 1
fi

mkdir -p "$HOME/.local/bin" "$CFG_DIR" "$SYS_DIR" "$CONFLICT_ABS"
# Copy the script out of the synced folder so a half-synced edit cannot break the timer.
install -m 755 "$HERE/sync-conflict-merge.py" "$BIN"

# Write config with mode 600 in case NTFY_URL contains a private topic name.
env_kv() {
  local key="$1" val="$2"
  val="${val//\\/\\\\}"
  val="${val//\"/\\\"}"
  val="${val//\$/\\\$}"
  printf '%s="%s"\n' "$key" "$val"
}
umask 077
{
  env_kv SYNC_DIR "$SYNC_ABS"
  env_kv HISTORY_DIR "$HISTORY_ABS"
  env_kv CONFLICT_DIR "$CONFLICT_ABS"
  env_kv EXCLUDE_FILE "$EXCLUDE_FILE"
  env_kv EXCLUDES "$EXCLUDES"
  env_kv NTFY_URL "$NTFY_URL"
  env_kv MIN_AGE_S "$MIN_AGE_S"
} > "$CFG_FILE"
chmod 600 "$CFG_FILE"

cat > "$SYS_DIR/$UNIT.service" <<EOF
[Unit]
Description=Merge safe Syncthing conflict copies

[Service]
Type=oneshot
EnvironmentFile=%h/.config/$UNIT/config.env
ExecStart=%h/.local/bin/$UNIT
Nice=10
EOF

cat > "$SYS_DIR/$UNIT.timer" <<EOF
[Unit]
Description=Run $UNIT every $INTERVAL

[Timer]
OnBootSec=3min
OnUnitActiveSec=$INTERVAL
AccuracySec=15s

[Install]
WantedBy=timers.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now "$UNIT.timer"
systemctl --user start "$UNIT.service"
echo "Installed $UNIT (every $INTERVAL)."
echo "  Watching : $SYNC_ABS"
echo "  History  : $HISTORY_ABS"
echo "  Conflicts: $CONFLICT_ABS"
echo "  Config   : $CFG_FILE"
systemctl --user list-timers "$UNIT.timer" --no-pager | head -n 3
