---
description: Turn ccguard OFF right now — nothing gets blocked, and any pause in progress is lifted
allowed-tools: Bash
---

Run this and show the output:

```bash
"$HOME/.ccguard/bin/ccguard" off
```

Then confirm to the user, briefly: ccguard is off. Nothing will be blocked, and if it
had them paused, that pause is lifted immediately — they can keep working right now.
Turn it back on with `/ccguard-on`.

This is the switch, not an uninstall. If they want it gone entirely, tell them:
`/plugin uninstall ccguard`, then `bash ~/.ccguard/bin/ccguard-teardown.sh` to remove
the background timer, then `rm -rf ~/.ccguard` to delete the rest.
