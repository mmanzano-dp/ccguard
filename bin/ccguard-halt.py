#!/usr/bin/env python3
"""Records a session that the PreToolUse gate just halted -- exactly once.

Without this, ccguard protects the quota but not the work. Consider the case the
whole tool exists for: a long job starts at 60% usage and gets halted at 95% at
3am. Its prompt was consumed hours ago, so the UserPromptSubmit queue never saw
it. Nothing would ever restart it, and you would wake up to a job that simply
stopped. The job was the point.

So the gate records the halted session_id here, and the daemon relaunches it at
reset with `claude --resume <session_id>` -- continuing the conversation rather
than re-running it from zero, which also avoids repeating any side effects it
already performed.

Called backgrounded from the gate, so it is never on the hot path. Silent on
every error: this is bookkeeping, and bookkeeping must never break the block.
"""
import json
import os
import sys
import time
from pathlib import Path

HOME = Path(os.environ.get("CCGUARD_HOME", Path.home() / ".ccguard"))


def safe_int(v, default=0):
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


try:
    payload = json.load(sys.stdin)
    state = json.loads((HOME / "state.json").read_text())
except Exception:
    sys.exit(0)

if state.get("state") != "tripped":
    sys.exit(0)

sid = payload.get("session_id")
if not sid:
    sys.exit(0)

# Once per session. The gate fires on every tool call, and a halted session may
# attempt several more before it winds down; without this marker we would queue
# the same session many times and relaunch it many times.
marker = HOME / "halted" / str(sid).replace("/", "_")
try:
    marker.parent.mkdir(parents=True, exist_ok=True)
    os.close(os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
except FileExistsError:
    sys.exit(0)
except Exception:
    sys.exit(0)

entry = {
    "ts": time.time(),
    "kind": "resume_session",
    "session_id": sid,
    "cwd": payload.get("cwd") or os.getcwd(),
    "entrypoint": os.environ.get("CLAUDE_CODE_ENTRYPOINT", "unknown"),
    "attempts": safe_int(os.environ.get("CCGUARD_ATTEMPT")),
    "prompt": "",
}

try:
    fd = os.open(HOME / "queue.jsonl", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a") as fh:
        fh.write(json.dumps(entry) + "\n")
except Exception:
    pass
