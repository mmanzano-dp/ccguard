# ccguard

Autonomous 5-hour usage-limit guard for Claude Code.

It watches your **real** usage limit, pauses **everything** before you hit it, and
starts everything back up by itself when the window resets. No human in the loop.
It is designed for the 3am case: you are asleep, a long job is running, and you
want it to stop cleanly at 95% and pick itself back up at reset.

```
$ ccguard status
  ccguard   armed
  five_hour [██░░░░░░░░░░░░░░░░░░]   9.4%  (trip 95.0%)  resets Sun 20:30 MST
  seven_day [░░░░░░░░░░░░░░░░░░░░]   2.0%  (trip 98.0%)  resets Mon 07:00 MST
  source    api
```

## Install

```bash
git clone https://github.com/<you>/ccguard && cd ccguard && ./install.sh
export PATH="$PATH:$HOME/.ccguard/bin"     # add to your shell rc
```

Idempotent. Backs up `settings.json`. Wraps (never clobbers) an existing
`statusLine`. `./uninstall.sh` puts everything back.

## Why this exists

Claude Code has no built-in "stop before the limit and resume after." You find
out you are out of quota when a job dies mid-flight, and whatever it was doing
at 3am is simply gone.

## How it works

Two halves: a **sensor** that knows your real usage, and an **actuator** that can
actually stop work.

### Sensor

Your true, server-side limit lives at `GET /api/oauth/usage` — the same endpoint
Claude Code's own `/usage` command calls:

```json
{"five_hour": {"utilization": 9.4, "resets_at": "2026-07-13T03:30:00+00:00"},
 "seven_day": {"utilization": 2.0, "resets_at": "2026-07-13T14:00:00+00:00"}}
```

This is the number you actually get billed against — not a token-count estimate
from local transcripts. It is a plain GET, so **polling it costs zero tokens** and
does not touch your limit. A 60s daemon (launchd / systemd / cron) is the backbone,
and it works for headless runs, which is what matters overnight.

When you are in an interactive session there is a second, free feed: Claude Code
hands its `statusLine` command a payload that already contains the live limits,
harvested from the `anthropic-ratelimit-unified-*` response headers. We read it on
the way past. That makes interactive sessions trip within one render instead of
waiting up to a full poll.

> **Two units, one trap.** The raw `anthropic-ratelimit-unified-*-utilization`
> **header** is a fraction (`0.94`), which is why Claude Code multiplies it by 100.
> But `/api/oauth/usage` returns `utilization` **already as a percent** (`9.4`), and
> so does the statusLine payload's `used_percentage`. Never "helpfully" rescale a
> value ≤ 1.0 — a real 1% reading becomes 100% and pauses an idle machine.

### Actuator

Hooks. They read one small file (`state.json`) and do no network I/O, so they add
single-digit milliseconds to a tool call.

| Hook | What it does | Cost while paused |
| --- | --- | --- |
| `UserPromptSubmit` | Refuses new prompts, queues them | **zero.** `num_turns:0`, `$0`, 0 tokens |
| `PreToolUse` | Returns `continue:false`, halting the agent loop | at most one in-flight turn |

Both were verified against Claude Code 2.1.207:

- A blocked prompt **never reaches the model**. Cron jobs, `/loop`s and scheduled
  runs still fire while paused; they are refused and cost nothing.
- `PreToolUse` fires **inside spawned subagents**, not just the top-level loop — so
  `continue:false` reaches into a running fan-out.
- `--dangerously-skip-permissions` does **not** bypass hooks. It skips permission
  *prompts*. The guard still stops your most permissive overnight job.

That is the whole reason the default threshold is 95 and not 100: new work costs
zero, but agents already in flight get one more turn each. The 5% is their landing
strip.

### Resume

While paused, the daemon watches for the window to roll, and resumes on **either**
signal, so one failing does not strand you:

- **Utilization collapses** below `resume_below_pct` (ground truth), or
- **`resets_at` passes** on the wall clock (backstop — survives the OAuth token
  going stale overnight, an API outage, anything that blinds the sensor).

Then it drains the queue, which holds two different kinds of thing:

- **Prompts refused while paused** (cron jobs, scheduled runs). Relaunched in their
  original working directory.
- **Sessions halted mid-flight by the gate.** This is the one that matters. A job
  that started at 60% and got stopped at 95% consumed its prompt hours ago, so
  queueing prompts alone would never bring it back — ccguard would have protected
  your quota and lost your work. Instead the gate records the halted `session_id`,
  and resume relaunches it with `claude --resume <id>`, which **continues the
  conversation** rather than re-running it from zero (so it does not repeat side
  effects it already performed).

## Everything fails open

If `state.json` is missing, unreadable, empty, or corrupt — **the hooks allow the
call**. Every error path is `exit 0`.

The hooks also **self-expire**. They do not just check "am I paused?", they check
"am I paused, and is the reset still in the future?" Past `resets_at` + 15 min, they
allow regardless of what the state file says. The daemon is normally what un-pauses
you, so without this, a daemon that never loaded, got unloaded, died, or belonged to
a Mac that rebooted to a login window overnight would leave a stale `tripped` file
that locks you out **forever**.

Tested: disk full, unwritable state file, *and* a dead daemon — the user still gets
through, 15 minutes past the reset at worst.

This is deliberate and non-negotiable. A guard that fails *closed* would lock you
out of your own CLI in the middle of the night, which is a far worse outcome than
any overage. If ccguard breaks, it gets out of the way.

## Config — `~/.ccguard/config.json`

```jsonc
{
  "threshold_pct": 95.0,          // pause the 5h window here
  "seven_day_threshold_pct": 98.0,// also guard the weekly window (null to ignore)
  "resume_below_pct": 80.0,       // "the window rolled" if usage falls under this
  "resume_buffer_sec": 90,        // wait this long past resets_at

  "resume": {
    "mode": "rerun",              // rerun | notify | off
    "claude_args": ["--dangerously-skip-permissions"],
    "rerun_entrypoints": ["sdk-cli", "sdk-py", "sdk-ts"],
    "max_items": 25,
    "stagger_sec": 20,
    "max_attempts": 3
  },

  "on_pause":  "",                // your script: stop workers, LaunchAgents, ...
  "on_resume": "",                // your script: start them again
  "notify": true
}
```

**`claude_args` defaults to `--dangerously-skip-permissions`.** Unattended resume
means nobody is there to answer a permission prompt, so a job that stops to ask is
a job that hangs until morning. That is the honest trade for full autonomy. If you
are not comfortable with it, set `"mode": "notify"` — the queue is preserved and
you decide in the morning.

**Interactive prompts are not auto-rerun.** If you were at the keyboard when the
guard tripped, you can retype. Only unattended entrypoints (`sdk-cli`, cron,
LaunchAgents, SDK) are restarted — those are the ones that must survive the night.

**`max_attempts`** stops a job that cannot fit inside one 5h window from
ping-ponging forever (run → 95% → blocked → requeued → run → …). After 3 tries it
is dropped and logged loudly, because it needs a human, not another restart.

### `on_pause` / `on_resume`

The extensibility seam. ccguard stops *Claude Code*; these stop everything else.

```bash
# ~/.ccguard/config.json -> "on_pause": "~/bin/quiesce.sh"
launchctl bootout gui/$UID/com.me.nightly-agents
docker compose -f ~/stack/agents.yml stop
```

Both receive `CCGUARD_EVENT`, `CCGUARD_LIMIT`, `CCGUARD_UTILIZATION`,
`CCGUARD_RESETS_AT`.

## Commands

```
ccguard status          usage + guard state       ccguard doctor   verify the install
ccguard trip            force a pause (holds until reset)
ccguard resume          force resume now
ccguard queue [list|clear|drain]
ccguard tick            one daemon iteration (what launchd runs)
```

## Limits, honestly

- **`claude --bare` bypasses it.** `--bare` skips hooks by design. So does pointing
  `--settings` at a config without ccguard's hooks. This guards your normal
  workflow, not a determined adversary.
- **Trip latency is up to 60s** for headless runs (the daemon poll) and ~1 render
  for interactive. Lower `StartInterval` in the plist if you want tighter, but the
  5% headroom already covers a poll interval of burn.
- **It reads your OAuth token** from the login Keychain (macOS) or
  `~/.claude/.credentials.json` (Linux) to call `/api/oauth/usage`. The token is
  used in-process for one HTTPS GET. It is never logged, never printed, and never
  placed on a command line (argv is world-readable via `ps`).
- **Anthropic could change `/api/oauth/usage` without notice.** It is not a
  published, supported API — it is the endpoint the CLI itself uses. If the shape
  changes, the sensor returns nothing, and ccguard fails open (never blocks).

## Requirements

Claude Code (verified on 2.1.207), Python 3.9+, macOS or Linux. No dependencies.

MIT.
