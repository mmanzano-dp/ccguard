#!/usr/bin/env python3
"""ccguard UserPromptSubmit hook.

Blocking here is FREE: a blocked prompt never reaches the model. Measured on
Claude Code 2.1.207: num_turns=0, total_cost_usd=0, every token counter 0.
So while paused, new work costs nothing at all -- cron jobs, loops and
scheduled runs fire, get refused, and cost zero.

The prompt is captured into the resume queue on the way out, so nothing an
overnight job wanted to do is lost.

FAILS OPEN, including on a STALE trip: if the daemon died and never cleared a
tripped state, we let go once we are past resets_at + grace. Being locked out of
your own CLI at 3am is worse than any overage.
"""
import json
import os
import sys
import time
from pathlib import Path

HOME = Path(os.environ.get("CCGUARD_HOME", Path.home() / ".ccguard"))
GRACE_SEC = 900
HARD_CEILING_SEC = 6 * 3600  # if we never learned resets_at


def safe_num(v, default=None):
    try:
        return float(v)
    except (TypeError, ValueError):
        return default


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

# Self-expiry: the daemon is what normally un-trips us. If it is dead, unloaded,
# or the machine rebooted to a login window overnight, a stale tripped file would
# block forever. Past the reset, always let go.
expiry = safe_num(state.get("resets_at"))
if expiry is None:
    tripped_at = safe_num(state.get("tripped_at"))
    expiry = tripped_at + HARD_CEILING_SEC if tripped_at is not None else None
if expiry is None or time.time() > expiry + GRACE_SEC:
    sys.exit(0)  # fail open

prompt = (payload.get("prompt") or "").strip()
entrypoint = os.environ.get("CLAUDE_CODE_ENTRYPOINT", "unknown")

# Only unattended entrypoints are auto-rerun at reset (a human at the keyboard
# can retype). Tell the truth about which case this is -- promising an
# interactive user that their prompt "will run automatically" is a lie.
UNATTENDED = {"sdk-cli", "sdk-py", "sdk-ts", "claude-code-github-action"}
will_rerun = entrypoint in UNATTENDED

queued = False
if prompt and will_rerun:
    try:
        HOME.mkdir(parents=True, exist_ok=True)
        fd = os.open(HOME / "queue.jsonl",
                     os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a") as fh:
            fh.write(json.dumps({
                "ts": time.time(),
                "kind": "prompt",
                "cwd": payload.get("cwd") or os.getcwd(),
                "session_id": payload.get("session_id"),
                "entrypoint": entrypoint,
                # Set by the daemon when IT relaunched us. Carries the retry
                # count across pause/resume cycles so a job that can never fit
                # in one 5h window gets dropped instead of looping forever.
                "attempts": int(safe_num(os.environ.get("CCGUARD_ATTEMPT"), 0)),
                "prompt": prompt,
            }) + "\n")
        queued = True
    except Exception:
        pass  # bookkeeping must never break the block

reset = state.get("resets_at_human", "the next window reset")
pct = state.get("utilization_pct", "?")

tail = ("It has been queued and will run automatically when the window resets at "
        f"{reset}. No action is needed."
        if queued else
        f"Nothing was lost -- just resubmit after the window resets at {reset}.")

print(json.dumps({
    "decision": "block",
    "reason": (
        f"ccguard: PAUSED. The Claude 5-hour usage window is at {pct}% "
        f"(threshold {state.get('threshold_pct')}%). This prompt was not sent to the "
        f"model and cost zero tokens. {tail}"
    ),
}))
