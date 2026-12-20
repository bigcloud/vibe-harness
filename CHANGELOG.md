# Changelog

本项目遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 的结构，
版本号遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [0.4.0] - 2026-12-21

本次发布解决 0.3 只缓解文档长度、热状态仍随历史增长的问题。`state.json` 现在是
有界工作集，完整旧记录进入按需读取的 `archive/`。

### Added

- 状态 `schema 3` 和协议版本 `4`：热状态以 20 个终态任务为保留目标（未结束
  任务依赖的旧终态占保留名额，保护项过多时可能超过 20）和 200 条事件；更早的
  完整任务/事件自动写入 `.harness/archive/tasks/` 与
  `.harness/archive/history/YYYY-MM.jsonl`。
- 归档任务可通过 `vh show <ID>` 透明读取、`vh list --all` 列出；`vh log --all`
  合并归档历史。未结束任务不会归档，被未结束任务依赖的终态任务也暂不归档；
  新任务仍可依赖归档的已完成任务。
- `vh gc`（默认预览）/ `vh gc --apply`：终态快照自动压缩归档，每个任务只保留
  最近 20 次验证的 JSON/日志，更早运行文件压缩到 `.harness/archive/runs/`。
- `vh gc --purge-runs-before YYYY-MM-DD --apply`：显式、永久地清理 `runs/` 和
  `archive/runs/` 中指定日期之前的运行证据。
- `vh doctor` 检查任务归档完整性并显示保留窗口；`vh status` / `vh start` 也会
 显示 DESIGN/RUNBOOK 文档预算警告。
- 新增任务归档、历史归档、快照与运行记录整理、旧 state 升级的回归测试，共 44 项。

### Changed

- `vh init` 会把旧项目升级到当前状态/协议；旧事件补稳定 ID。升级后首次写状态
  会按保留窗口自动归档超出部分，不会静默丢弃记录。
- `vh init` 会同步已安装的 Claude/Cursor/Copilot/Gemini/Qoder 适配器块；升级
  state schema 前若没有运行 init，写命令会在改 config、拍快照、写运行日志或
  清理归档之前明确拒绝，避免新 state 配旧协议或留下半升级副作用。
- `.harness/.gitignore` 新增 `archive/runs/`、`archive/snapshots/`；归档任务与
  历史仍建议随 Git 提交。
- `vh list` 默认行为不变；只有显式 `--all` 才扫描归档。

### Fixed

- 快照归档只在 state/TASKS 写入成功后移除热快照。写入失败或崩溃时，仍处于
  review/doing 的任务继续拥有原始快照，不会因为归档先删源文件而无法重新验证。
- `vh gc` 预览不再把将被 `--purge-runs-before` 删除的运行文件同时计为“旧文件
  压缩”，预览和 apply 的清单保持一致。
- 任务归档现在校验 `archive_schema`、必需字段、验收项、review/verify 结构；
  `vh doctor` 还校验归档依赖和 `.json.gz` / `.log.gz` 完整性。损坏的归档不再
  让 `vh list --all` / `vh show` 崩溃，而会返回明确错误。
- `vh add` 在 `next_id` 过期时按热任务与归档任务的最大编号继续分配，避免新 ID
  与冷任务冲突；`vh doctor` 也会报告失效的 `next_id`。

### Migration

- 0.3 项目运行 `vh init` 即可把 state schema 2、protocol 3 升级到 schema 3 /
  protocol 4；归档文件按需创建。归档任务记录不自动迁移到旧版本工具。未运行
  init 的旧 schema 写命令现在会被拒绝（只读命令仍可查看）。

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
[0.4.0]: https://github.com/bigcloud/vibe-harness/releases/tag/v0.4.0
