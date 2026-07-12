#!/usr/bin/env python3
"""ccguard UserPromptSubmit hook.

Blocking here is FREE: a blocked prompt never reaches the model. Measured on
Claude Code 2.1.207: num_turns=0, total_cost_usd=0, every token counter 0.
So while paused, new work costs nothing at all -- cron jobs, loops and
scheduled runs fire, get refused, and cost zero.

The prompt is captured into the resume queue on the way out, so nothing an
overnight job wanted to do is lost.

FAILS OPEN: any error => exit 0 => the prompt proceeds normally.
"""
import json
import os
import sys
import time
from pathlib import Path

HOME = Path(os.environ.get("CCGUARD_HOME", Path.home() / ".ccguard"))

try:
    payload = json.load(sys.stdin)
except Exception:
    payload = {}

try:
    state = json.loads((HOME / "state.json").read_text())
except Exception:
    sys.exit(0)  # fail open

if state.get("state") != "tripped":
    sys.exit(0)

prompt = (payload.get("prompt") or "").strip()

# Record what we refused so the daemon can restart it after the reset.
# entrypoint tells us whether a human was at the keyboard ("cli") or whether
# this was an unattended run ("sdk-cli" etc). Only the latter is auto-rerun.
if prompt:
    try:
        HOME.mkdir(parents=True, exist_ok=True)
        with (HOME / "queue.jsonl").open("a") as fh:
            fh.write(json.dumps({
                "ts": time.time(),
                "cwd": payload.get("cwd") or os.getcwd(),
                "session_id": payload.get("session_id"),
                "entrypoint": os.environ.get("CLAUDE_CODE_ENTRYPOINT", "unknown"),
                # Set by the daemon when IT relaunched us. Carries the retry
                # count across pause/resume cycles so a job that can never fit
                # in one 5h window gets dropped instead of looping forever.
                "attempts": int(os.environ.get("CCGUARD_ATTEMPT", "0")),
                "prompt": prompt,
            }) + "\n")
    except Exception:
        pass  # never let bookkeeping break the block

reset = state.get("resets_at_human", "the next window reset")
pct = state.get("utilization_pct", "?")

print(json.dumps({
    "decision": "block",
    "reason": (
        f"ccguard: PAUSED. The Claude 5-hour usage window is at {pct}% "
        f"(threshold {state.get('threshold_pct')}%). This prompt was not sent to the "
        f"model and cost zero tokens. It has been queued and will run automatically "
        f"when the window resets at {reset}. No action is needed."
    ),
}))
