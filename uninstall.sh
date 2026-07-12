#!/usr/bin/env bash
# Cleanly remove ccguard: hooks, statusLine (restored), daemon. Keeps logs.
set -euo pipefail

CCG="${CCGUARD_HOME:-$HOME/.ccguard}"
SETTINGS="$HOME/.claude/settings.json"
PLIST_ID="com.ccguard.daemon"

echo "ccguard uninstall"

if [ "$(uname -s)" = "Darwin" ]; then
  launchctl bootout "gui/$(id -u)/$PLIST_ID" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/$PLIST_ID.plist"
  echo "  daemon removed"
elif command -v systemctl >/dev/null; then
  systemctl --user disable --now ccguard.timer 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/ccguard."{service,timer}
  systemctl --user daemon-reload 2>/dev/null || true
  echo "  daemon removed"
else
  crontab -l 2>/dev/null | grep -v 'ccguard tick' | crontab - || true
  echo "  cron entry removed"
fi

if [ -f "$SETTINGS" ]; then
  cp "$SETTINGS" "$SETTINGS.bak.$(date +%Y%m%d-%H%M%S)"
  python3 - "$SETTINGS" "$CCG" <<'PY'
import json, os, sys
settings_path, ccg = sys.argv[1], sys.argv[2]
s = json.load(open(settings_path))
hooks = s.get("hooks", {})
for event in ("PreToolUse", "UserPromptSubmit"):
    kept = [e for e in hooks.get(event, [])
            if "ccguard" not in " ".join(h.get("command", "") for h in e.get("hooks", []))]
    if kept:
        hooks[event] = kept
    else:
        hooks.pop(event, None)
if not hooks:
    s.pop("hooks", None)

# Put back whatever statusLine we wrapped.
wrapped = os.path.join(ccg, "wrapped-statusline")
if "ccguard" in json.dumps(s.get("statusLine", {})):
    if os.path.exists(wrapped):
        cmd = open(wrapped).read().strip()
        s["statusLine"] = {"type": "command", "command": cmd}
        print(f"  statusLine restored: {cmd[:60]}")
    else:
        s.pop("statusLine", None)
        print("  statusLine removed")
json.dump(s, open(settings_path, "w"), indent=2)
print("  hooks removed from settings.json")
PY
fi

# Never leave a stale tripped state behind -- that would block everything.
echo '{"state": "armed"}' > "$CCG/state.json" 2>/dev/null || true
echo
echo "Done. Scripts and logs remain in $CCG (rm -rf it to fully remove)."
