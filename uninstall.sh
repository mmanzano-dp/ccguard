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

# Match the exact scripts we installed. A substring match on "ccguard" would
# also delete a user's own hook that merely mentions the word, and never give
# it back.
OURS = (f"{ccg}/bin/ccguard-gate.sh", f"{ccg}/bin/ccguard-prompt.py")

for event in ("PreToolUse", "UserPromptSubmit"):
    kept = [e for e in hooks.get(event, [])
            if not any(o in " ".join(h.get("command", "") for h in e.get("hooks", []))
                       for o in OURS)]
    if kept:
        hooks[event] = kept
    else:
        hooks.pop(event, None)
if not hooks:
    s.pop("hooks", None)

# Put back the ORIGINAL statusLine dict, whole -- padding and all.
wrapped = os.path.join(ccg, "wrapped-statusline.json")
if "ccguard-statusline" in json.dumps(s.get("statusLine", {})):
    if os.path.exists(wrapped):
        original = json.load(open(wrapped))
        s["statusLine"] = original
        print(f"  statusLine restored: {str(original.get('command',''))[:55]}")
    else:
        s.pop("statusLine", None)
        print("  statusLine removed (you had none before)")

json.dump(s, open(settings_path, "w"), indent=2)
print("  hooks removed from settings.json")
PY
fi

# Never leave a stale tripped state behind -- with the hooks gone it would be
# inert, but a reinstall would pick it back up and pause a machine for no reason.
echo '{"state": "armed"}' > "$CCG/state.json" 2>/dev/null || true
rm -rf "$CCG/halted" 2>/dev/null || true
echo
echo "Done. Scripts and logs remain in $CCG (rm -rf it to fully remove)."
