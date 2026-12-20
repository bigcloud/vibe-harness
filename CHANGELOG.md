# Changelog

本项目遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 的结构，
版本号遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [0.3.0] - 2026-12-21

首次公开发布，采用 MIT 许可证。

### Added

- 与编辑器、模型和 Agent 无关的项目级工作流：任务状态机、文件快照、范围检查、
  验证日志、审阅记录和项目适配器。
- 结构化验收项：自动验收与 `--manual-accept` 人工验收；`vh confirm` 记录人工
  确认人、说明和当前验证摘要。
- 验证完整性：`vh start` 绑定检查合同；`vh verify` 拒绝检查期间的文件变化与
  配置变化；`vh submit` 和 `vh review --pass` 复核树摘要与检查摘要。
- 可审计的 `vh amend`：必填原因与操作者类型，保存完整 before/after；开工后删改
  验收、改动允许路径、降低 high risk 需要 `--by human`。
- `vh doctor`、文档预算警告、依赖环检测、写入锁和过时验证诊断。
- 长期文档拆分：`DESIGN.md`、`RUNBOOK.md` 与按需检索的 `DECISIONS.md`；
  `TASKS.md` 只展示近期完成摘要。
- 可选的 DSH 技能，以及 Claude Code、Cursor、GitHub Copilot、Gemini CLI、
  Qoder 和通用 `AGENTS.md` 适配器。
- 完整示例 `examples/demo/` 与 34 项回归测试。

[0.3.0]: https://github.com/bigcloud/vibe-harness/releases/tag/v0.3.0
