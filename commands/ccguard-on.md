---
description: Arm ccguard (it is OFF by default) so it pauses at the usage limit and auto-resumes
allowed-tools: Bash
---

Run this and show the output:

```bash
"$HOME/.ccguard/bin/ccguard" on
```

Then tell the user, briefly: ccguard is now armed. It will pause everything at 95% of
the 5-hour window and start it all back up by itself when the window resets, replaying
whatever prompt they were blocked on. They can turn it off at any moment with
`/ccguard-off`, which is instant and also lifts any pause already in progress.

If the command reports that ccguard is not set up, tell them to run `/ccguard-setup`.
