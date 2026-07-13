#!/usr/bin/env python3
"""ccguard statusLine sensor.

Claude Code hands its statusLine command a JSON payload on stdin that contains
the LIVE server-side rate limits, harvested from the anthropic-ratelimit-unified-*
response headers it already received:

    {"rate_limits": {"five_hour": {"used_percentage": 41.9, "resets_at": 1783800000}, ...}}

That is a free, always-fresh usage feed: no API call, no credentials, no cost.
We cache it, and trip immediately if it is already over threshold -- which makes
interactive sessions react in ~1 render instead of waiting for the daemon's poll.

statusLine only renders in interactive mode, so this cannot cover headless runs.
The daemon (which polls /api/oauth/usage) is the backbone; this is a free bonus.
"""
import json
import os
import sys
import time
from pathlib import Path

HOME = Path(os.environ.get("CCGUARD_HOME", Path.home() / ".ccguard"))


def write_atomic(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".tmp.{os.getpid()}")
    tmp.write_text(json.dumps(data, indent=2) + "\n")
    os.replace(tmp, path)


try:
    payload = json.load(sys.stdin)
except Exception:
    sys.exit(0)

def norm_ts(v):
    """Number here (Claude Code already converted the header), but tolerate an
    ISO string in case the payload shape shifts."""
    if v is None:
        return None
    if isinstance(v, (int, float)):
        f = float(v)
        return (f / 1000.0 if f > 1e12 else f) or None
    try:
        from datetime import datetime
        return datetime.fromisoformat(str(v).replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


limits = payload.get("rate_limits") or {}
usage = {}
for key in ("five_hour", "seven_day"):
    w = limits.get(key)
    if not isinstance(w, dict) or w.get("used_percentage") is None:
        continue
    try:
        # used_percentage is ALREADY 0-100 (Claude Code multiplied the 0-1
        # header value by 100 to build this). Do not rescale.
        usage[key] = {
            "used_pct": round(float(w["used_percentage"]), 2),
            "resets_at": norm_ts(w.get("resets_at")),
        }
    except (TypeError, ValueError):
        continue

if not usage:
    sys.exit(0)

usage["source"] = "statusline"
usage["fetched_at"] = time.time()

try:
    write_atomic(HOME / "usage.json", usage)
except Exception:
    sys.exit(0)

# Fast path: trip the instant an interactive session crosses the line, rather
# than waiting up to a full daemon poll interval.
try:
    cfg = json.loads((HOME / "config.json").read_text())
except Exception:
    cfg = {}
threshold = float(cfg.get("threshold_pct", 95.0))

try:
    state = json.loads((HOME / "state.json").read_text())
except Exception:
    state = {"state": "armed"}

fh = usage.get("five_hour")
if state.get("state") != "tripped" and fh and fh["used_pct"] >= threshold:
    now = time.time()
    # Floor the reset time, so a stale/absent value can never produce a trip that
    # instantly wall-clock-resumes and then re-trips in a loop.
    resets_at = max(fh.get("resets_at") or 0, now + 600)
    human = time.strftime("%a %H:%M %Z", time.localtime(resets_at))
    write_atomic(HOME / "state.json", {
        "state": "tripped",
        "limit": "five_hour",
        "utilization_pct": fh["used_pct"],
        "threshold_pct": threshold,
        "tripped_at": now,
        "tripped_at_human": time.strftime("%a %H:%M %Z", time.localtime(now)),
        "resets_at": resets_at,
        "resets_at_human": human,
        "tripped_by": "statusline",
        # We are a hook, not the daemon: we can block instantly, but we cannot
        # run the user's on_pause script or post a notification. Flag it so the
        # daemon does that on its next tick -- otherwise an on_pause that stops
        # docker workers would silently never run for the most common trip path.
        "pending_side_effects": True,
    })
    try:
        (HOME / "logs").mkdir(parents=True, exist_ok=True)
        with (HOME / "logs" / "ccguard.log").open("a") as fh_log:
            fh_log.write(f"[{time.strftime('%FT%T%z')}] TRIP five_hour at "
                         f"{fh['used_pct']}% >= {threshold}% (statusline); "
                         f"resume at {human}\n")
    except Exception:
        pass
