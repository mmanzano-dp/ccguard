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

# EVERY blocked prompt is queued, interactive included.
#
# v1.1 only queued unattended entrypoints, on the reasoning that "a human at the
# keyboard can retype". That was wrong, and a real user caught it: they were told
# to "resubmit after the window resets", which is exactly the babysitting the
# tool exists to eliminate, and it contradicted the promise on the tin. If you
# type a prompt at 11pm and go to bed, you should wake up to it done.
#
# Because we capture session_id, resume replays the prompt with
# `claude --resume <id>` -- verified to APPEND to the same conversation, so the
# work lands in the session you typed it in, not in some orphan log file.
queued = False
if prompt:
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
                "transcript_path": payload.get("transcript_path"),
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

tail = (f"It is QUEUED and will run automatically, in this same conversation, when "
        f"the window resets at {reset}. You do not need to do anything or resubmit. "
        f"(To cancel it: ccguard queue clear)"
        if queued else
        f"The window resets at {reset} and everything unblocks then, on its own.")

print(json.dumps({
    "decision": "block",
    "reason": (
        f"ccguard: PAUSED at {pct}% of the Claude 5-hour usage window "
        f"(threshold {state.get('threshold_pct')}%). This prompt was not sent to the "
        f"model and cost zero tokens. {tail}"
    ),
}))
