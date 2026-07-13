#!/usr/bin/env bash
# ccguard statusLine wrapper.
#
# Two jobs:
#   1. Harvest the free live rate-limit feed Claude Code puts in the statusLine
#      payload (backgrounded, so it can never slow your prompt down).
#   2. Hand the payload to whatever statusLine command you already had, so
#      installing ccguard does not cost you your status line.
#
# If you had no statusLine before, we render a reasonable default.

payload=$(cat)
CCG="${CCGUARD_HOME:-$HOME/.ccguard}"

printf '%s' "$payload" | "$CCG/bin/ccguard-harvest.py" >/dev/null 2>&1 &

WRAPPED="$CCG/wrapped-statusline.json"
if [ -s "$WRAPPED" ]; then
  cmd=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("command",""))' "$WRAPPED" 2>/dev/null)
  if [ -n "$cmd" ]; then
    printf '%s' "$payload" | eval "$cmd"
    exit 0
  fi
fi

printf '%s' "$payload" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
bits = []
cw = (d.get("context_window") or {}).get("used_percentage")
if cw is not None:
    f = min(10, int(cw / 10))
    bits.append("ctx " + "█" * f + "░" * (10 - f) + f" {cw:.0f}%")
fh = (d.get("rate_limits") or {}).get("five_hour") or {}
p = fh.get("used_percentage")
if p is not None:
    f = min(10, int(p / 10))
    bits.append("5h " + "█" * f + "░" * (10 - f) + f" {p:.0f}%")
print("  ".join(bits))
'
