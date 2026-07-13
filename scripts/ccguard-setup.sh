#!/usr/bin/env bash
# ccguard setup: installs the resume timer. Run once, via /ccguard-setup.
#
# The plugin already gives you the hooks (they load from hooks/hooks.json, no
# settings.json surgery). Those hooks are the PAUSE half, and they run inside
# Claude Code.
#
# This installs the RESUME half, which cannot run inside Claude Code: the whole
# job is to restart work at 4am when nothing is running, and a stopped process
# cannot wake itself up. So a 60s system timer holds the clock. That is the only
# thing living outside Claude Code, and all it does is read one number.
#
# Idempotent. Safe to re-run (and you SHOULD re-run it after updating the plugin).
set -euo pipefail

CCG="${CCGUARD_HOME:-$HOME/.ccguard}"
PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PLIST_ID="com.ccguard.daemon"
PLIST="$HOME/Library/LaunchAgents/$PLIST_ID.plist"
WANT_STATUSLINE="${1:-}"

say() { printf '  %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

echo "ccguard setup"
command -v python3 >/dev/null || die "python3 not found"
command -v claude  >/dev/null || die "claude not found on PATH"
CLAUDE_BIN="$(command -v claude)"

# --------------------------------------------------------- 1. daemon's own copy
# The daemon runs from launchd/systemd, outside any Claude Code session, so it
# cannot rely on the plugin being loaded or even installed. Give it its own copy.
mkdir -p "$CCG/bin" "$CCG/logs"
chmod 700 "$CCG" # queued prompts + full resume transcripts live here
cp "$PLUGIN_ROOT/scripts/"ccguard* "$CCG/bin/"
chmod +x "$CCG"/bin/*
say "daemon scripts -> $CCG/bin"

if [ ! -f "$CCG/config.json" ]; then
  python3 - "$CCG/config.json" "$CLAUDE_BIN" <<'PY'
import json, sys
path, claude_bin = sys.argv[1], sys.argv[2]
json.dump({
    "config_version": "1.2.0",
    "enabled": False,
    "threshold_pct": 95.0,
    "seven_day_threshold_pct": 98.0,
    "resume_below_pct": 80.0,
    "resume_buffer_sec": 90,
    "trip_when_blind_above_pct": 90.0,
    "claude_bin": claude_bin,
    "poll": {
        "idle_sec": 600,
        "cold_sec": 300,
        "warm_sec": 120,
        "hot_sec": 45,
        "tripped_sec": 300,
        "max_cache_age_sec": 1800,
    },
    "resume": {
        "mode": "rerun",
        "claude_args": ["--dangerously-skip-permissions"],
        "rerun_entrypoints": ["cli", "sdk-cli", "sdk-py", "sdk-ts",
                              "claude-code-github-action", "unknown"],
        "interactive_grace_sec": 120,
        "max_items": 25,
        "stagger_sec": 20,
        "max_attempts": 3,
    },
    "on_pause": "",
    "on_resume": "",
    "notify": True,
}, open(path, "w"), indent=2)
PY
  chmod 600 "$CCG/config.json"
  say "config.json written (pause at 95%)"
else
  # Backfill keys added in newer versions so upgraders can actually SEE them.
  # Existing values are never overwritten. (Defaults already apply at runtime;
  # this is purely so the options are discoverable in the file.)
  python3 - "$CCG/config.json" "$CLAUDE_BIN" <<'PY'
import json, sys
path, claude_bin = sys.argv[1], sys.argv[2]
cfg = json.load(open(path))
added = []
def put(k, v):
    if k not in cfg:
        cfg[k] = v
        added.append(k)
put("claude_bin", claude_bin)
put("trip_when_blind_above_pct", 90.0)

# --- one-time forced disarm on the way to 1.2.0 ---
# 1.2.0 changes what resume DOES (it now replays the prompt you were blocked on,
# interactive ones included), and every version before it told users to
# "resubmit". Nobody should be left silently armed across that change. So this
# upgrade turns the guard OFF for everyone -- INCLUDING people who had it ON --
# and they re-arm deliberately, with the new behaviour in front of them. Routine
# re-runs at 1.2.0+ leave their choice alone.
CONFIG_VERSION = "1.2.0"
def _v(x):
    try:
        return tuple(int(n) for n in str(x).split("."))
    except Exception:
        return (0,)

forced_off = False
if _v(cfg.get("config_version", "0")) < _v(CONFIG_VERSION):
    forced_off = bool(cfg.get("enabled"))
    cfg["enabled"] = False
    cfg["config_version"] = CONFIG_VERSION
    added.append("config_version")
else:
    cfg.setdefault("enabled", False)
put("poll", {"idle_sec": 600, "cold_sec": 300, "warm_sec": 120,
             "hot_sec": 45, "tripped_sec": 300, "max_cache_age_sec": 1800})
# v1.2: interactive prompts are replayed too. Upgrade an existing config in
# place, or a user who installed v1.1 keeps being told to "resubmit".
r = cfg.setdefault("resume", {})
eps = r.setdefault("rerun_entrypoints", [])
for ep in ("cli", "unknown"):
    if ep not in eps:
        eps.append(ep); added.append(f"resume.rerun_entrypoints+={ep}")
if "interactive_grace_sec" not in r:
    r["interactive_grace_sec"] = 120; added.append("resume.interactive_grace_sec")
json.dump(cfg, open(path, "w"), indent=2)
print("  config.json kept (yours)" + (f"; new keys added: {', '.join(added)}" if added else ""))
if forced_off:
    print("  !! This upgrade turned ccguard OFF (it was on).")
    print("  !! 1.2.0 changes what resume does. Re-arm deliberately:  ccguard on")
PY
fi

# The state file must NEVER claim to be armed while the guard is off. If this run
# disarmed them (a new install, or the forced 1.2.0 disarm), that ALSO lifts any
# pause in progress: you are never left blocked by a guard that is switched off.
if grep -q '"enabled": true' "$CCG/config.json" 2>/dev/null; then
  [ -f "$CCG/state.json" ] || echo '{"state": "armed"}' > "$CCG/state.json"
  if grep -q '"tripped"' "$CCG/state.json" 2>/dev/null; then
    say "NOTE: ccguard is currently PAUSED; leaving that intact"
  fi
else
  echo '{"state": "off"}' > "$CCG/state.json"
fi

# ---------------------------------------------------------------- 2. the timer
OS="$(uname -s)"
DAEMON_OK=0
if [ "$OS" = "Darwin" ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$PLIST_ID</string>
  <key>ProgramArguments</key>
  <array>
    <string>$CCG/bin/ccguard</string>
    <string>tick</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>CCGUARD_HOME</key><string>$CCG</string>
  </dict>
  <key>StartInterval</key><integer>60</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$CCG/logs/daemon.out</string>
  <key>StandardErrorPath</key><string>$CCG/logs/daemon.err</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(id -u)/$PLIST_ID" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null \
    || launchctl load -w "$PLIST" 2>/dev/null || true
  sleep 1
  launchctl list 2>/dev/null | grep -q "$PLIST_ID" && { DAEMON_OK=1; say "resume timer loaded (launchd, 60s)"; }
elif command -v systemctl >/dev/null; then
  mkdir -p "$HOME/.config/systemd/user"
  printf '[Unit]\nDescription=ccguard tick\n[Service]\nType=oneshot\nEnvironment=CCGUARD_HOME=%s\nExecStart=%s/bin/ccguard tick\n' \
    "$CCG" "$CCG" > "$HOME/.config/systemd/user/ccguard.service"
  printf '[Unit]\nDescription=ccguard every 60s\n[Timer]\nOnBootSec=60\nOnUnitActiveSec=60\nAccuracySec=10s\n[Install]\nWantedBy=timers.target\n' \
    > "$HOME/.config/systemd/user/ccguard.timer"
  systemctl --user daemon-reload
  systemctl --user enable --now ccguard.timer
  systemctl --user is-active --quiet ccguard.timer && { DAEMON_OK=1; say "resume timer enabled (systemd, 60s)"; }
else
  line="* * * * * CCGUARD_HOME=$CCG $CCG/bin/ccguard tick >/dev/null 2>&1"
  ( crontab -l 2>/dev/null | grep -v 'ccguard tick'; echo "$line" ) | crontab -
  crontab -l 2>/dev/null | grep -q 'ccguard tick' && { DAEMON_OK=1; say "resume timer installed (cron, 60s)"; }
fi

if [ "$DAEMON_OK" -ne 1 ]; then
  echo
  echo "  !! THE RESUME TIMER DID NOT LOAD."
  echo "  !! ccguard will still pause you, but nothing will auto-resume on time."
  echo "  !! (You cannot get locked out -- the hooks self-expire past the reset --"
  echo "  !!  but resume will be late. Fix this before relying on it overnight.)"
fi

# ------------------------------------------- 3. optional statusLine fast sensor
# Plugins cannot set statusLine (it is a settings key, not a hook event), so this
# is the one piece that needs settings.json -- and it is strictly optional. It
# gives interactive sessions a free, instant usage feed instead of waiting up to
# 60s for the timer. The daemon is the backbone either way.
if [ "$WANT_STATUSLINE" = "--with-statusline" ]; then
  SETTINGS="$HOME/.claude/settings.json"
  [ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
  cp "$SETTINGS" "$SETTINGS.bak.$(date +%Y%m%d-%H%M%S)"
  python3 - "$SETTINGS" "$CCG" <<'PY'
import json, os, sys
sp, ccg = sys.argv[1], sys.argv[2]
s = json.load(open(sp))
wrapped = os.path.join(ccg, "wrapped-statusline.json")
sl = s.get("statusLine")
if isinstance(sl, dict) and "ccguard-statusline" not in sl.get("command", ""):
    json.dump(sl, open(wrapped, "w"))          # preserve theirs, whole
    print(f"  wrapping your statusLine: {sl.get('command','')[:50]}")
elif not isinstance(sl, dict) and os.path.exists(wrapped):
    os.remove(wrapped)                          # do not resurrect a deleted one
s["statusLine"] = {"type": "command",
                   "command": f"bash {ccg}/bin/ccguard-statusline.sh", "padding": 0}
json.dump(s, open(sp, "w"), indent=2)
print("  statusLine sensor installed (settings.json backed up)")
PY
fi

echo
"$CCG/bin/ccguard" doctor || true

if ! grep -q '"enabled": true' "$CCG/config.json" 2>/dev/null; then
  echo
  echo "  ---------------------------------------------------------------"
  echo "  ccguard is installed but OFF. It is not blocking anything yet."
  echo
  echo "    Arm it:     ccguard on      (or /ccguard-on)"
  echo "    Turn off:   ccguard off     (or /ccguard-off)  -- instant, and"
  echo "                                lifts any pause in progress"
  echo "  ---------------------------------------------------------------"
fi
