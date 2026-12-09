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

It is a Claude Code plugin. From inside Claude Code:

```
/plugin marketplace add dualpath-emarkow/ccguard
/plugin install ccguard@ccguard
/ccguard-setup
/ccguard-on          # <-- it ships OFF. Nothing is guarded until you do this.
```

**ccguard is OFF by default.** Installing a plugin should never silently take over your
CLI and start refusing your prompts. You opt in.

The plugin carries its own hooks (`hooks/hooks.json`), so **your `settings.json` is never
modified**. `/ccguard-setup` installs the one piece that cannot live inside Claude Code:
a 60-second timer (see below).

## Upgrading

**Upgrading turns ccguard OFF, even if you had it on.** That is deliberate. 1.3.0 changes
what resume actually *does* — it now replays the prompt you were blocked on, interactive
ones included — and every version before it told you to "resubmit" instead. Nobody should
stay silently armed across a change like that.

So after `/ccguard-setup`, you re-arm on purpose:

```
/ccguard-on
```

If it had you paused at the time, the upgrade lifts that pause too. Re-running
`/ccguard-setup` later, once you are on 1.3.0, leaves your choice alone.

## Turning it off

**Instantly, at any time:**

```
/ccguard-off             # or: ccguard off
```

That is immediate. Nothing more gets blocked, and **if it currently has you paused, that
pause is lifted right away** — you can keep working the second you run it. It is a switch,
not a setting you have to wait on.

**If you cannot get to a prompt** (say ccguard has blocked you and you want out *now*), from
any terminal:

```
~/.ccguard/bin/ccguard off
```

**And if all else fails, it cannot trap you anyway.** The hooks self-expire: past the reset
time plus a 15-minute grace, they stop blocking no matter what the daemon thinks, no matter
what the state file says. See [Everything fails open](#everything-fails-open).

**Remove it completely:**

```
/plugin uninstall ccguard                    # removes the hooks
bash ~/.ccguard/bin/ccguard-teardown.sh      # removes the timer, restores your statusLine
rm -rf ~/.ccguard                            # removes config, logs, queue
```

## Day to day

```
/ccguard          # usage + whether it is on, off, or paused
/ccguard-on       # arm it
/ccguard-off      # disarm it, right now
```

## Why this exists

Claude Code has no built-in "stop before the limit and resume after." You find
out you are out of quota when a job dies mid-flight, and whatever it was doing
at 3am is simply gone.

## What actually happens to you

You do not run ccguard. It runs itself, in every Claude Code session, from the moment
you install it. There is nothing to start and no session to attach it to.

**While you are under the limit:** nothing. It is invisible.

**The moment you cross 95%:** your prompt is refused (for zero tokens), and anything
already running stops on its next tool call. You will see:

> `ccguard: PAUSED at 95% ... It is QUEUED and will run automatically, in this same
> conversation, when the window resets at 20:30. You do not need to do anything.`

**When the window resets:** everything unblocks by itself, and **the prompt you were
blocked on is replayed into the same conversation you typed it in.** If you typed
something at 11pm and went to bed, you wake up to it done.

**If you are still at the keyboard when it resets:** you just carry on typing. ccguard
notices you picked it up yourself and cancels its own replay, so your work never runs
twice.

You never have to resubmit anything. That is the entire point.

## What runs where

Most of ccguard runs **inside Claude Code**, as hooks. One small piece cannot, and
it is worth being clear about why.

| Half | Where it runs | Why |
| --- | --- | --- |
| **Pause** (sense + block) | Inside Claude Code, as plugin hooks | Hooks are Claude Code's own extension point. They see every prompt and every tool call. |
| **Resume** (the 60s timer) | Outside, as a launchd/systemd/cron job | Its job is to restart work at 4am **when nothing is running**. A stopped process cannot wake itself up. |

There is no way to do the second one from inside Claude Code. Its own schedulers
(`CronCreate`, `/loop`) are session-only, in-memory, fire only while the REPL is
idle, and die with the session — and they would be blocked by our own guard anyway,
which is the entire point. Something outside has to hold the clock. All it does is
read one number every 60 seconds.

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
does not touch your limit. A timer (launchd / systemd / cron) is the backbone, and
it works for headless runs, which is what matters overnight.

**But that endpoint is itself rate limited.** Hammering it every 60 seconds earns an
HTTP 429 — and *a blind guard never trips*, which is the whole tool silently doing
nothing at 3am. So ccguard polls in proportion to risk:

| Situation | Poll every |
| --- | --- |
| Nothing running (usage cannot climb) | 10 min |
| Running, well under the line | 5 min |
| Within 15 points of the threshold | 2 min |
| Within 5 points | 45 s |
| Already paused (wall clock is the backstop) | 5 min |

"Is anything running" is free: Claude Code writes a transcript line every turn, so a
recent transcript mtime means it is burning. A 429 triggers exponential backoff and
we keep using the last good reading.

**And if we go blind anyway** — 429, token expiry, API outage — while Claude Code is
actively burning *and* the last reading was already ≥ 90%, ccguard **pauses anyway**
(`trip_when_blind_above_pct`). Doing nothing there is not the safe choice, it is the
exact failure this tool exists to prevent. A false pause costs some idle time and
lifts itself at the reset; a missed pause costs the overage *and* the job. Set it to
`null` if you disagree.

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

- **Prompts refused while paused** — *including yours, typed at the keyboard.* Replayed
  with `claude --resume <session>`, which appends to the same conversation, so the answer
  lands where you asked the question instead of in a log file you never open. Interactive
  replays wait a short grace period first and are **cancelled if you come back and drive
  the session yourself** (your retype grows the transcript; that is how we know you are
  there), so nothing ever runs twice.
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
    "mode": "rerun",              // rerun | notify | herdr | off
    "claude_args": ["--dangerously-skip-permissions"],
    "rerun_entrypoints": ["sdk-cli", "sdk-py", "sdk-ts"],
    "max_items": 25,
    "stagger_sec": 20,
    "max_attempts": 3,
    "herdr_bin": "",              // herdr mode: path to herdr (empty = find it)
    "herdr_fallback": "notify",   // herdr mode: notify | rerun for sessions with no pane
    "max_age_hours": 12           // herdr mode: never type into an older entry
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

### `"mode": "herdr"`: continue sessions in their own panes

If you run Claude Code inside [herdr](https://herdr.dev) panes, herdr mode
continues each paused session **in the live session itself**, not as a second
headless `claude -p --resume` next to it. At the reset ccguard asks herdr which
pane holds each queued session (`herdr agent list`). Then it types Claude Code a
continue line, or for a refused prompt, the prompt you typed. That way you see the
work carry on in the pane where you left it.

It leaves a session alone when:

- its pane is busy or at a dialog (herdr reports `working` or `blocked`)
- its transcript moved more than 2 minutes after it was queued, so someone
  already picked it up
- it was queued more than `max_age_hours` ago

Sessions herdr cannot see (no pane, pane closed, herdr down) go to
`herdr_fallback`. With `notify`, the default, they're kept in
`~/.ccguard/unplaced.jsonl` and listed by `ccguard status`. With `rerun`, they're
replayed headlessly as rerun mode does. Every continue is recorded in
`~/.ccguard/continues.jsonl`. The queue is archived before anything is typed, so
a session is never continued twice.

Not yet: switching to another Claude account when one is at its limit, which needs
a second subscription. The approach that works is one `CLAUDE_CONFIG_DIR` per
account, with settings shared and history bind-mounted.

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

In Claude Code:

```
/ccguard                     usage + guard state
/ccguard-setup               install the resume timer (once)
/ccguard-setup --with-statusline    also add the free interactive sensor
```

From a shell (`~/.ccguard/bin/ccguard`):

```
ccguard status          usage + guard state       ccguard doctor   verify the install
ccguard trip            force a pause (holds until reset)
ccguard resume          force resume now
ccguard queue [list|clear|drain]
ccguard tick            one timer iteration (what launchd runs)
```

## Limits, honestly

- **`claude --bare` bypasses it.** `--bare` skips hooks by design. This guards your
  normal workflow, not a determined adversary.
- **The statusLine sensor is optional and needs `settings.json`.** Plugins cannot set
  a status line (it is a settings key, not a hook event), so `/ccguard-setup` only
  touches `settings.json` if you pass `--with-statusline` — and then it backs it up
  and wraps any status line you already had rather than replacing it. Without it,
  the 60s timer is your only sensor, which is fine: it was always the backbone.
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
