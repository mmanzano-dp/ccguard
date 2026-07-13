#!/usr/bin/env bash
# ccguard PreToolUse hook.
#
# Fires before EVERY tool call, including tool calls made inside spawned
# subagents (verified), and including runs launched with
# --dangerously-skip-permissions (verified: that flag bypasses permission
# prompts, not hooks). Returning continue:false halts the agent loop.
#
# This is the actuator. It does no network I/O and parses no JSON: it reads one
# small file. Measured at ~5ms per tool call.
#
# FAILS OPEN, three ways:
#   1. Missing / unreadable / corrupt / empty state  => allow.
#   2. State says tripped but has NO expiry info     => allow.
#   3. State is tripped but EXPIRED (past resets_at  => allow.
#      + grace) -- the daemon should have cleared
#      this and did not, so the daemon is dead.
#
# (3) is the important one. The daemon is normally what un-trips us, but a
# daemon that never bootstrapped, got unloaded, or died on a machine that
# rebooted to a login window overnight would otherwise leave a stale "tripped"
# file that locks the user out of their own CLI forever. Being stuck paused is
# worse than any overage. Past the reset, we always let go.

payload=$(cat) # drain stdin

CCG="${CCGUARD_HOME:-$HOME/.ccguard}"
STATE="$CCG/state.json"

[ -r "$STATE" ] || exit 0
grep -q '"state"[[:space:]]*:[[:space:]]*"tripped"' "$STATE" 2>/dev/null || exit 0

num() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" "$STATE" 2>/dev/null | head -1; }

exp=$(num resets_at)
if [ -z "$exp" ]; then
  tr=$(num tripped_at)
  [ -n "$tr" ] && exp=$((tr + 21600)) # no reset time known: 6h hard ceiling
fi
[ -n "$exp" ] || exit 0                      # no expiry info at all -> fail open
[ "$(date +%s)" -gt $((exp + 900)) ] && exit 0 # stale trip, daemon is gone -> fail open

# Record this interrupted session exactly once, so the resume can continue the
# work instead of losing it. Backgrounded: never on the hot path.
printf '%s' "$payload" | python3 "$CCG/bin/ccguard-halt.py" >/dev/null 2>&1 &

reset=$(sed -n 's/.*"resets_at_human"[[:space:]]*:[[:space:]]*"\([^"\\]*\)".*/\1/p' "$STATE" 2>/dev/null | head -1)
[ -n "$reset" ] || reset="the next window reset"

msg="ccguard: usage limit guard is ACTIVE. The 5h window crossed its threshold, so all Claude Code activity is paused. This is automatic and expected. Work resumes on its own at ${reset} - no human action is needed, and this session has been queued to continue. Stop working and end the turn."

printf '{"continue":false,"stopReason":"%s","hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"},"systemMessage":"ccguard: paused until %s"}\n' \
  "$msg" "$msg" "$reset"
exit 0
