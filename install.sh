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
cp "$SRC/bin/ccguard" "$SRC/bin/ccguard-gate.sh" "$SRC/bin/ccguard-prompt.py" \
   "$SRC/bin/ccguard-harvest.py" "$SRC/bin/ccguard-statusline.sh" "$CCG/bin/"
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
  say "wrote $CCG/config.json (threshold 95%)"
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

echo '{"state": "armed"}' > "$CCG/state.json"

# ------------------------------------------------- 2. settings.json (merged)
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
BACKUP="$SETTINGS.bak.$(date +%Y%m%d-%H%M%S)"
cp "$SETTINGS" "$BACKUP"
say "backed up settings -> $(basename "$BACKUP")"

python3 - "$SETTINGS" "$CCG" <<'PY'
import json, sys
settings_path, ccg = sys.argv[1], sys.argv[2]
s = json.load(open(settings_path))
hooks = s.setdefault("hooks", {})

def strip(event):
    """Remove any prior ccguard entries so re-running never duplicates hooks,
    and never disturbs hooks that belong to anybody else."""
    kept = []
    for entry in hooks.get(event, []):
        cmds = " ".join(h.get("command", "") for h in entry.get("hooks", []))
        if "ccguard" not in cmds:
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
    "hooks": [{"type": "command", "command": f"bash {ccg}/bin/ccguard-gate.sh", "timeout": 10}],
})
# UserPromptSubmit refuses new prompts for exactly zero tokens.
hooks.setdefault("UserPromptSubmit", []).append({
    "hooks": [{"type": "command", "command": f"python3 {ccg}/bin/ccguard-prompt.py", "timeout": 10}],
})

# Wrap (never clobber) an existing statusLine.
sl = s.get("statusLine")
ours = f"bash {ccg}/bin/ccguard-statusline.sh"
if isinstance(sl, dict) and "ccguard" not in sl.get("command", ""):
    open(f"{ccg}/wrapped-statusline", "w").write(sl.get("command", "").strip() + "\n")
    print(f"  wrapping your existing statusLine: {sl.get('command','')[:60]}")
s["statusLine"] = {"type": "command", "command": ours, "padding": 0}

json.dump(s, open(settings_path, "w"), indent=2)
print("  hooks merged: PreToolUse + UserPromptSubmit + statusLine sensor")
PY

# ---------------------------------------------------------------- 3. daemon
OS="$(uname -s)"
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
  say "daemon loaded (launchd, every 60s)"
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
  say "daemon enabled (systemd timer, every 60s)"
else
  line="* * * * * CCGUARD_HOME=$CCG $CCG/bin/ccguard tick >/dev/null 2>&1"
  ( crontab -l 2>/dev/null | grep -v 'ccguard tick' ; echo "$line" ) | crontab -
  say "daemon installed (cron, every 60s)"
fi

# ---------------------------------------------------------------- 4. verify
echo
"$CCG/bin/ccguard" doctor || true
echo
echo "Done. 'ccguard status' any time. Add to PATH:"
echo "    export PATH=\"\$PATH:$CCG/bin\""
echo
echo "NOTE: hooks are re-read live, so the guard is active in sessions already"
echo "running. It is armed, not tripped -- nothing is blocked until you cross"
echo "the threshold."
