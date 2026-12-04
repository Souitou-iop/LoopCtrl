package agents

// SkillMarkdown teaches AI agents how to operate LoopCtrl Desktop safely over MCP.
const SkillMarkdown = `---
name: loopctrl
description: Control connected iOS phones (and future Android devices) through LoopCtrl Desktop MCP with human-in-the-loop safety policies.
---

# LoopCtrl Desktop MCP Guide

Use LoopCtrl Desktop tools to observe and interact with leased phones:

1. Call **phone_devices** first if unsure which device is online, then **phone_connect** with a short ` + "`task`" + ` description (and optional ` + "`apps`" + ` allow-list or ` + "`read_only: true`" + `).
2. Read the screen via **phone_observe**. Tap using stable integer refs (` + "`[3]`" + ` -> ` + "`ref: 3`" + `) rather than raw pixel guesses whenever refs exist.
3. Prefer **phone_launch** instead of hunting icons on the home screen.
4. When a call returns **approval_pending** with an ` + "`approval_id`" + `:
   - Tell the user plainly what you are waiting to approve, OR retry the **exact same call with ` + "`approval_id`" + `** once approved.
5. When a call returns **user_took_over** or **paused**, stop touching the phone and call **phone_handoff** to wait until the person finishes and returns control.
6. Never try to bypass **blocked_by_policy** (` + "`blocked_app`" + `, ` + "`credentials`" + `); ask the user via **phone_handoff** if manual entry is needed.
7. Always finish cleanly by calling **phone_release** with ` + "`outcome`" + ` and a brief ` + "`summary`" + `.
`
