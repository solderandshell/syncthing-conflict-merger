# Syncthing conflict merger

When two devices edit the same file before Syncthing finishes syncing, it saves the second copy as
`file.sync-conflict-...`. This small script checks one synced folder on a schedule, merges clean text edits safely,
and moves anything risky out of the way.

Run it on **one** device only (such as an always-on server or Raspberry Pi), so two devices never merge the same file
twice.

## How it stays safe

It keeps a private bare git history **outside** your synced folder, updated at the end of every run. That gives it a
common ancestor for 3-way merges (and doubles as an undo history). The ancestor is the earlier version closest to the
conflict copy, so a device that was offline for a while does not undo newer edits.

For each `*.sync-conflict-*` file older than `MIN_AGE_S` seconds:

| Situation | What happens |
|---|---|
| Same bytes as the original | Conflict copy removed (original stays intact and in history) |
| UTF-8 text, clean 3-way merge | Copy saved in `CONFLICT_DIR/merged/`, merged into the original, conflict copy removed |
| Same lines edited on both sides | Never guessed: original left alone, conflict copy **moved** to `CONFLICT_DIR/` |
| Binary file, missing original, no clear earlier version, or a copy equal to an old version | Moved to `CONFLICT_DIR/` |

If `CONFLICT_DIR` already holds a file with the same name, `.2`, `.3`, etc. is added so nothing is overwritten.
It refuses to run if `HISTORY_DIR` or `CONFLICT_DIR` is inside `SYNC_DIR`.

## What you need

- Linux with Python 3.8+, `git`, and `systemd` (for the timer installer)
- Standard library only: no pip packages

## Set it up

1. Install it as a systemd user timer (no `sudo` needed):

   ```bash
   ./install.sh --sync-dir ~/Documents/notes --interval 2min
   ```

   With optional exclusions and [ntfy](https://ntfy.sh) alerts:

   ```bash
   ./install.sh \
     --sync-dir ~/Documents/notes \
     --excludes "*.zip,*.img,big-folder/" \
     --ntfy-url "https://ntfy.example.com/your-topic" \
     --interval 5min
   ```

   The installer copies the script to `~/.local/bin/syncthing-conflict-merger` so a half-synced edit can't break the
   timer. Re-run `./install.sh` after updating the script.

2. Check the timer and logs:

   ```bash
   systemctl --user list-timers syncthing-conflict-merger.timer
   cat ~/.local/state/syncthing-conflict-merger/conflicts/merge.log
   ```

3. Remove the timer later:

   ```bash
   ./install.sh --remove
   ```

   Your history, parked conflicts and config file are kept.

## Settings

Pass flags to `install.sh` or set environment variables directly (see [config.env.example](config.env.example)):

| Setting | Default | What it is |
|---|---|---|
| `SYNC_DIR` | *(required)* | Folder synced by Syncthing |
| `HISTORY_DIR` | `~/.local/share/syncthing-conflict-merger/history.git` | Private bare git history (outside `SYNC_DIR`) |
| `CONFLICT_DIR` | `~/.local/state/syncthing-conflict-merger/conflicts` | Parked conflicts, `merged/` copies, and `merge.log` |
| `EXCLUDE_FILE` | empty | Optional file of gitignore-style patterns to skip in history |
| `EXCLUDES` | empty | Extra comma-separated patterns to skip in history |
| `NTFY_URL` | empty | Optional ntfy topic URL. **Empty means no alerts** |
| `MIN_AGE_S` | `20` | Wait this many seconds before touching a new conflict file |

## Good to know

- Exclude large archives or disk images before the first run, or the private git history will copy them.
- Built-in excludes always skip `.stversions/`, `.stfolder`, `.git/`, `*.sync-conflict-*`, `*.tmp`, Syncthing temp
  files, `__pycache__/`, and `node_modules/`.
- If your device runs headless without an active login session, systemd user timers run only while lingering is on:
  `loginctl enable-linger "$USER"`.
- On public `ntfy.sh`, anyone who guesses your topic name can read the filenames in alerts.

## Test

```bash
bash test_merger.sh
```

It runs in a throwaway folder under `/tmp` and touches nothing real (and tests alerts against a temporary local port).

The installer has not been tried on many systems yet. Keep a backup of your folder, as with any tool that edits files.

Licence: [MIT](LICENSE).
