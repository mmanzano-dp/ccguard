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
import json, sys, time
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
def bar(p):
    f = min(10, int(p / 10))
    return "█" * f + "░" * (10 - f)
bits = []
cw = (d.get("context_window") or {}).get("used_percentage")
if cw is not None:
    bits.append("ctx " + bar(cw) + f" {cw:.0f}%")
rl = d.get("rate_limits") or {}
for key, label in (("five_hour", "5h"), ("seven_day", "7d")):
    w = rl.get(key) or {}
    p = w.get("used_percentage")
    if p is None:
        continue
    seg = f"{label} " + bar(p) + f" {p:.0f}%"
    if key == "five_hour" and w.get("resets_at"):
        # Epoch seconds in this payload (Claude Code converts the header);
        # tolerate milliseconds in case that ever shifts.
        r = float(w["resets_at"])
        left = int((r / 1000.0 if r > 1e12 else r) - time.time())
        # Nothing when the reset is in the past: a stale countdown that says
        # "(0m)" forever is worse than no countdown.
        if left > 0:
            h, m = divmod(left // 60, 60)
            seg += f" ({h}h{m:02d}m)" if h else f" ({m}m)"
    bits.append(seg)
print("  ".join(bits))
'
