---
trigger: always_on
description: Vibe Coding Harness workflow and verification gates
---

<!-- vibe-harness:begin -->
## Vibe Coding Harness（适用于所有编码 Agent/编辑器）

本仓库使用 `.harness/` 作为与工具无关的编码工作流。修改源码或测试前，先运行 `vh status`，并阅读 `.harness/AGENT_PROTOCOL.md`、`.harness/RUNBOOK.md`、`.harness/TASKS.md`；没有 `doing` 状态的活动任务不要编辑代码。用 `vh` 完成 add → plan → start → verify → submit → review；不得伪造检查或审阅，不得手改 `.harness/state.json`、`.harness/runs/`、`.harness/snapshots/`。
<!-- vibe-harness:end -->
