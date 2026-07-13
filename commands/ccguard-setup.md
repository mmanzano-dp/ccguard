---
description: Install the ccguard resume timer (run once, after installing the plugin)
allowed-tools: Bash
argument-hint: "[--with-statusline]"
---

Set up ccguard's resume timer.

Context you should relay to the user, briefly, once it succeeds:

- The plugin already installed the **pause** half (the `PreToolUse` and
  `UserPromptSubmit` hooks). Those run inside Claude Code and need no setup.
- This installs the **resume** half: a 60-second system timer. It has to live
  outside Claude Code, because its job is to restart work at 4am when nothing is
  running, and a stopped process cannot wake itself up.

Run this, then show the output:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/ccguard-setup.sh" $ARGUMENTS
```

If the user passed `--with-statusline`, it also wraps their status line so
interactive sessions get a free instant usage readout (it preserves any status
line they already had, and backs up settings.json). Without that flag,
settings.json is never touched.

If the output says the resume timer did NOT load, say so plainly and do not
describe the install as successful. ccguard would still pause, but it would not
resume on time, which is the part that matters overnight.
