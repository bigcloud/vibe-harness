---
trigger: always_on
description: Vibe Coding Harness workflow and verification gates
---

<!-- vibe-harness:begin -->
## Vibe Coding Harness（适用于所有编码 Agent/编辑器）

本仓库使用 `.harness/` 作为与工具无关的编码工作流。修改源码或测试前，先运行 `vh status`，并阅读 `.harness/AGENT_PROTOCOL.md`、`.harness/DESIGN.md`、`.harness/RUNBOOK.md`、`.harness/TASKS.md`；查历史决策时再读 `.harness/DECISIONS.md`。没有 `doing` 状态的活动任务不要编辑代码。用 `vh` 完成 add → plan → start → verify → submit → review；只有真人能验证的标准用 `--manual-accept`，审核前由真人 `vh confirm --by human`；不得伪造检查、验收或审阅，不得手改 `.harness/state.json`、`.harness/runs/`、`.harness/snapshots/` 或 `.harness/archive/`。旧任务用 `vh list --all` / `vh show <id>` 查，整理运行证据用 `vh gc`。
<!-- vibe-harness:end -->
