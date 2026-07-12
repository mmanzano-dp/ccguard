#!/usr/bin/env bash
# ccguard PreToolUse hook.
#
# Fires before EVERY tool call, including tool calls made inside spawned
# subagents (verified), and including runs launched with
# --dangerously-skip-permissions (verified: that flag bypasses permission
# prompts, not hooks). Returning continue:false halts the agent loop.
#
# This is the actuator. It does no network I/O and parses no JSON: it reads one
# small file. Budget is single-digit milliseconds.
#
# FAILS OPEN. Missing file, unreadable file, malformed file, any error at all
# => exit 0 => allow. A guard that fails closed would lock you out of your own
# CLI in the middle of the night, which is worse than any overage.

cat >/dev/null 2>&1 # drain stdin; the payload is not needed

STATE="${CCGUARD_HOME:-$HOME/.ccguard}/state.json"

[ -r "$STATE" ] || exit 0
grep -q '"state"[[:space:]]*:[[:space:]]*"tripped"' "$STATE" 2>/dev/null || exit 0

reset=$(sed -n 's/.*"resets_at_human"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STATE" 2>/dev/null)
[ -n "$reset" ] || reset="the next window reset"

msg="ccguard: usage limit guard is ACTIVE. The 5h window crossed its threshold, so all Claude Code activity is paused. This is automatic and expected. Everything resumes on its own at ${reset} — no human action is needed, and nothing was lost. Stop working and end the turn."

printf '{"continue":false,"stopReason":"%s","hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"},"systemMessage":"ccguard: paused until %s"}\n' \
  "$msg" "$msg" "$reset"
exit 0
