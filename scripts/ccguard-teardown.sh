#!/usr/bin/env bash
# Removes the ccguard resume timer and restores any statusLine we wrapped.
# The hooks belong to the plugin, so `/plugin uninstall ccguard` removes those.
set -euo pipefail

CCG="${CCGUARD_HOME:-$HOME/.ccguard}"
SETTINGS="$HOME/.claude/settings.json"
PLIST_ID="com.ccguard.daemon"

echo "ccguard teardown"

if [ "$(uname -s)" = "Darwin" ]; then
  launchctl bootout "gui/$(id -u)/$PLIST_ID" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/$PLIST_ID.plist"
elif command -v systemctl >/dev/null; then
  systemctl --user disable --now ccguard.timer 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/ccguard."{service,timer}
  systemctl --user daemon-reload 2>/dev/null || true
else
  crontab -l 2>/dev/null | grep -v 'ccguard tick' | crontab - || true
fi
echo "  resume timer removed"

# Restore the ORIGINAL statusLine dict, whole -- padding and all.
#
# Guard on OUR OWN path, not the bare word "ccguard". settings.json is global,
# but CCGUARD_HOME is not: a teardown run with a different CCGUARD_HOME (a test
# install, a second profile, a CI sandbox) would otherwise look for its backup,
# not find one, conclude "they never had a status line", and DELETE the status
# line belonging to the real install. That is silent data loss, and it bit us
# for real. Only ever touch a statusLine that points at this install's script.
OURS="$CCG/bin/ccguard-statusline.sh"
if [ -f "$SETTINGS" ] && grep -qF "$OURS" "$SETTINGS" 2>/dev/null; then
  cp "$SETTINGS" "$SETTINGS.bak.$(date +%Y%m%d-%H%M%S)"
  python3 - "$SETTINGS" "$CCG" <<'PY'
import json, os, sys
sp, ccg = sys.argv[1], sys.argv[2]
s = json.load(open(sp))
ours = os.path.join(ccg, "bin", "ccguard-statusline.sh")
if ours not in json.dumps(s.get("statusLine", {})):
    print("  statusLine belongs to a different install; left alone")
    sys.exit(0)
wrapped = os.path.join(ccg, "wrapped-statusline.json")
if os.path.exists(wrapped):
    s["statusLine"] = json.load(open(wrapped))
    print(f"  statusLine restored: {str(s['statusLine'].get('command',''))[:50]}")
else:
    s.pop("statusLine", None)
    print("  statusLine removed (you had none before we wrapped it)")
json.dump(s, open(sp, "w"), indent=2)
PY
else
  echo "  statusLine untouched (not ours)"
fi

# Never leave a stale tripped state -- a later re-setup would pick it back up
# and pause a machine for no reason.
echo '{"state": "armed"}' > "$CCG/state.json" 2>/dev/null || true
rm -rf "$CCG/halted" 2>/dev/null || true
echo
echo "  Done. Run '/plugin uninstall ccguard' to remove the hooks."
echo "  Scripts and logs remain in $CCG (rm -rf it to fully remove)."
