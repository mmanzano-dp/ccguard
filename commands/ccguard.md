---
description: Show the current Claude 5-hour usage window and whether ccguard is paused
allowed-tools: Bash
---

Run exactly this command and show me its output verbatim in a code block. Do not
add analysis, do not run anything else, and do not use any other tools.

```bash
"$HOME/.ccguard/bin/ccguard" status --no-fetch 2>/dev/null || bash "${CLAUDE_PLUGIN_ROOT}/scripts/ccguard" status --no-fetch
```

If the command reports that ccguard is not set up, tell me to run `/ccguard-setup`.
