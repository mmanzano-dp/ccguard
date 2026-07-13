#!/usr/bin/env bash
# ccguard installer. Idempotent: safe to re-run. Backs up settings.json.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CCG="${CCGUARD_HOME:-$HOME/.ccguard}"
CLAUDE_DIR="$HOME/.claude"
SETTINGS="$CLAUDE_DIR/settings.json"
PLIST_ID="com.ccguard.daemon"
PLIST="$HOME/Library/LaunchAgents/$PLIST_ID.plist"

say() { printf '  %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

echo "ccguard install"
command -v python3 >/dev/null || die "python3 not found"
command -v claude  >/dev/null || die "claude not found on PATH"
CLAUDE_BIN="$(command -v claude)"
[ -d "$CLAUDE_DIR" ] || die "$CLAUDE_DIR not found -- run claude once first"

# ---------------------------------------------------------------- 1. files
mkdir -p "$CCG/bin" "$CCG/logs"
# The queue holds raw prompts and the resume logs hold full transcripts of runs
# made with --dangerously-skip-permissions. That is not world-readable material.
chmod 700 "$CCG"
cp "$SRC/bin/ccguard" "$SRC/bin/ccguard-gate.sh" "$SRC/bin/ccguard-prompt.py" \
   "$SRC/bin/ccguard-halt.py" "$SRC/bin/ccguard-harvest.py" \
   "$SRC/bin/ccguard-statusline.sh" "$CCG/bin/"
chmod +x "$CCG"/bin/*
say "installed -> $CCG/bin"

if [ ! -f "$CCG/config.json" ]; then
  python3 - "$CCG/config.json" "$CLAUDE_BIN" <<'PY'
import json, sys
path, claude_bin = sys.argv[1], sys.argv[2]
json.dump({
    "threshold_pct": 95.0,
    "seven_day_threshold_pct": 98.0,
    "resume_below_pct": 80.0,
    "resume_buffer_sec": 90,
    "claude_bin": claude_bin,
    "resume": {
        "mode": "rerun",
        "claude_args": ["--dangerously-skip-permissions"],
        "rerun_entrypoints": ["sdk-cli", "sdk-py", "sdk-ts", "claude-code-github-action"],
        "max_items": 25,
        "stagger_sec": 20,
        "max_attempts": 3,
    },
    "on_pause": "",
    "on_resume": "",
    "notify": True,
}, open(path, "w"), indent=2)
PY
  chmod 600 "$CCG/config.json"
  say "wrote config.json (threshold 95%)"
else
  python3 - "$CCG/config.json" "$CLAUDE_BIN" <<'PY'
import json, sys
path, claude_bin = sys.argv[1], sys.argv[2]
cfg = json.load(open(path))
cfg.setdefault("claude_bin", claude_bin)
json.dump(cfg, open(path, "w"), indent=2)
PY
  say "kept existing config.json"
fi

# Do NOT clobber a live paused state on reinstall -- that would silently unblock
# a machine that is deliberately paused, until the daemon noticed again.
if [ ! -f "$CCG/state.json" ]; then
  echo '{"state": "armed"}' > "$CCG/state.json"
elif grep -q '"tripped"' "$CCG/state.json" 2>/dev/null; then
  say "NOTE: ccguard is currently PAUSED; leaving that state intact"
fi

# ------------------------------------------------- 2. settings.json (merged)
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
BACKUP="$SETTINGS.bak.$(date +%Y%m%d-%H%M%S)"
cp "$SETTINGS" "$BACKUP"
say "backed up settings -> $(basename "$BACKUP")"

python3 - "$SETTINGS" "$CCG" <<'PY'
import json, os, sys
settings_path, ccg = sys.argv[1], sys.argv[2]
s = json.load(open(settings_path))
hooks = s.setdefault("hooks", {})

GATE   = f"{ccg}/bin/ccguard-gate.sh"
PROMPT = f"{ccg}/bin/ccguard-prompt.py"
OURS   = (GATE, PROMPT)

def strip(event):
    """Remove ONLY the hooks we installed, matched by their exact script path.
    Matching on the substring 'ccguard' would silently delete a user's own
    ~/bin/my-ccguard-wrapper.sh hook and never give it back."""
    kept = []
    for entry in hooks.get(event, []):
        cmds = " ".join(h.get("command", "") for h in entry.get("hooks", []))
        if not any(o in cmds for o in OURS):
            kept.append(entry)
    if kept:
        hooks[event] = kept
    else:
        hooks.pop(event, None)

strip("PreToolUse")
strip("UserPromptSubmit")

# PreToolUse fires on every tool call, including inside subagents, and is not
# bypassed by --dangerously-skip-permissions. This is what halts in-flight work.
hooks.setdefault("PreToolUse", []).append({
    "matcher": "*",
    "hooks": [{"type": "command", "command": f"bash {GATE}", "timeout": 10}],
})
# UserPromptSubmit refuses new prompts for exactly zero tokens.
hooks.setdefault("UserPromptSubmit", []).append({
    "hooks": [{"type": "command", "command": f"python3 {PROMPT}", "timeout": 10}],
})

# Wrap (never clobber) an existing statusLine. Preserve the whole original dict,
# not just its command, so settings like padding survive a round trip.
wrapped_path = os.path.join(ccg, "wrapped-statusline.json")
sl = s.get("statusLine")
if isinstance(sl, dict) and "ccguard-statusline" not in sl.get("command", ""):
    json.dump(sl, open(wrapped_path, "w"))
    print(f"  wrapping your existing statusLine: {sl.get('command','')[:55]}")
elif not isinstance(sl, dict) and os.path.exists(wrapped_path):
    # They had no statusLine this time. Clear any stale one we saved earlier, or
    # uninstall would resurrect a statusLine the user had since deleted.
    os.remove(wrapped_path)

s["statusLine"] = {"type": "command",
                   "command": f"bash {ccg}/bin/ccguard-statusline.sh", "padding": 0}

json.dump(s, open(settings_path, "w"), indent=2)
print("  hooks merged: PreToolUse + UserPromptSubmit + statusLine sensor")
PY

# ---------------------------------------------------------------- 3. daemon
# The daemon is what un-pauses you. If it silently fails to load, ccguard would
# still pause -- and the hooks' self-expiry would be the only thing that ever let
# you back in. So verify the load and fail loudly rather than print "ok".
OS="$(uname -s)"
DAEMON_OK=0
if [ "$OS" = "Darwin" ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$PLIST_ID</string>
  <key>ProgramArguments</key>
  <array>
    <string>$CCG/bin/ccguard</string>
    <string>tick</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>CCGUARD_HOME</key><string>$CCG</string>
  </dict>
  <key>StartInterval</key><integer>60</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$CCG/logs/daemon.out</string>
  <key>StandardErrorPath</key><string>$CCG/logs/daemon.err</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(id -u)/$PLIST_ID" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null \
    || launchctl load -w "$PLIST" 2>/dev/null || true
  sleep 1
  if launchctl list 2>/dev/null | grep -q "$PLIST_ID"; then
    DAEMON_OK=1; say "daemon loaded (launchd, every 60s)"
  fi
elif command -v systemctl >/dev/null; then
  mkdir -p "$HOME/.config/systemd/user"
  cat > "$HOME/.config/systemd/user/ccguard.service" <<EOF
[Unit]
Description=ccguard usage-limit tick
[Service]
Type=oneshot
Environment=CCGUARD_HOME=$CCG
ExecStart=$CCG/bin/ccguard tick
EOF
  cat > "$HOME/.config/systemd/user/ccguard.timer" <<EOF
[Unit]
Description=ccguard every 60s
[Timer]
OnBootSec=60
OnUnitActiveSec=60
AccuracySec=10s
[Install]
WantedBy=timers.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable --now ccguard.timer
  systemctl --user is-active --quiet ccguard.timer && { DAEMON_OK=1; say "daemon enabled (systemd timer, every 60s)"; }
else
  line="* * * * * CCGUARD_HOME=$CCG $CCG/bin/ccguard tick >/dev/null 2>&1"
  ( crontab -l 2>/dev/null | grep -v 'ccguard tick' ; echo "$line" ) | crontab -
  crontab -l 2>/dev/null | grep -q 'ccguard tick' && { DAEMON_OK=1; say "daemon installed (cron, every 60s)"; }
fi

if [ "$DAEMON_OK" -ne 1 ]; then
  echo
  echo "  !! DAEMON DID NOT LOAD. ccguard can pause but nothing will auto-resume"
  echo "  !! on time. Fix this before relying on it. (The hooks self-expire past"
  echo "  !! the reset, so you cannot be locked out -- but resume will be late.)"
fi

# ---------------------------------------------------------------- 4. verify
echo
"$CCG/bin/ccguard" doctor || true
echo
echo "Done. Add to PATH:  export PATH=\"\$PATH:$CCG/bin\""
echo "Hooks are re-read live, so the guard is active in sessions already running."
echo "It is ARMED, not tripped -- nothing is blocked until you cross the threshold."
