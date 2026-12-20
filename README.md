# Vibe Coding Harness 0.4

[![CI](https://github.com/bigcloud/vibe-harness/actions/workflows/ci.yml/badge.svg)](https://github.com/bigcloud/vibe-harness/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

一套与编辑器、模型、Agent 无关的 AI 编程工作流。它不要求 DSH：核心是一个普通命令行工具，任何能在终端运行命令、能读取项目规则的编码工具都可以用。

- **`vh` 命令**：任务状态机、文件快照、范围检查、验证执行、证据留存、审阅记录。
- **0.3 的证据模型**：检查绑定任务、提交与审阅复核树摘要、验收项结构化、人工验收确认与修订审计。
- **0.4 的归档与保留**：`state.json` 只保留有界工作集；旧任务和事件自动归档、可透明查询；
  `vh gc` 压缩旧运行证据，并提供显式清理入口。
- **项目级协议**：`.harness/AGENT_PROTOCOL.md` 是规范正文，`AGENTS.md` 是默认入口。
- **工具适配器**：按需把规则放入 Claude Code、Cursor、GitHub Copilot、Gemini CLI、Qoder 等工具会读取的项目文件。
- **DSH 技能（可选）**：只是让 DSH 自动触发同一套流程，不是依赖。

运行时只使用 Python 标准库，要求 Python 3.11+。当前支持 Linux 和 macOS；Windows 尚未验证。每个项目的状态都在它的 `.harness/` 中。

## 安装

需要 Python 3.11+、`bash` 和 `git`。安装脚本把 `vh` 和 `vibe-harness` 两个命令链接到
`~/.local/bin`，请确保该目录在 `PATH` 中。

```bash
git clone https://github.com/bigcloud/vibe-harness.git
cd vibe-harness
./install.sh --no-dsh
vh --version   # vh 0.4.0
```

`--no-dsh` 只安装命令行工具。如果你在 DSH 中使用，并希望同步可选的全局技能，可以
运行 `./install.sh`（检测到 `~/.dsh` 时默认同步）或 `./install.sh --with-dsh`。

更新时拉取代码并重新运行安装脚本；卸载时删除 `~/.local/bin/vh` 和
`~/.local/bin/vibe-harness`，以及可选的 `~/.dsh/skills/vibe-harness/SKILL.md`。

## 三步开始

```bash
cd /path/to/your-project
vh init --name "项目名"
```

`vh init` 会生成 `.harness/`、写入项目级协议，并在 `AGENTS.md` 中维护一个接入块。然后只做你需要的工具接入：

| 你用的工具 | 接入方式 |
|---|---|
| Codex 或任何会读取 `AGENTS.md` 的工具 | 无需额外操作 |
| Claude Code | `vh adapters install claude` |
| Cursor | `vh adapters install cursor` |
| GitHub Copilot | `vh adapters install copilot` |
| Gemini CLI | `vh adapters install gemini` |
| Qoder IDE / CLI | `vh adapters install qoder`（不装也已读取 `AGENTS.md`） |
| 其他读项目规则文件的工具 | 把它的规则文件指向 `.harness/AGENT_PROTOCOL.md` |
| 没有规则文件机制，或想临时用一次 | 贴入 `vh prompt` 的输出；要完整规则用 `vh prompt --full` |

Qoder IDE 和 Qoder CLI 都支持项目 `AGENTS.md`，所以 `vh init` 之后已经可以按本流程工作。`vh adapters install qoder` 会额外写入 `.qoder/rules/vibe-harness.md`（`trigger: always_on` 的项目规则），并可在 Qoder 的 Rules 面板里管理。依据 Qoder 官方文档：[Rules](https://docs.qoder.com/user-guide/rules)、[CLI Memory](https://docs.qoder.com/cli/memory)。

可以一次装多个：`vh adapters install claude cursor copilot gemini qoder`（或 `all`）。适配器可以重复运行，只更新 vh 管理的块；`vh adapters remove <名称>` 可移除。`vh adapters list` 查看当前状态。

最后配置一个**真实**的检查命令：

```bash
vh check add --name test 'python3 -m unittest discover -s tests -q'
# 或：vh check add --name test 'npm test'
```

现在 `vh start` 需要至少一个检查。任务开始时 vh 会绑定当时这组检查（名称、命令、超时）：任务进行中可以**追加**检查，但不能替换或移除已绑定的检查；任何检查配置变化都会让旧验证失效。

检查应只读，或者只写被快照排除的产物（如已忽略的缓存）。若检查会生成未被项目忽略的缓存（例如没有写进 `.gitignore` 的 `__pycache__`），`vh verify` 会把它视为范围外改动；如果检查**执行期间**修改了任何受跟踪文件（即使该路径在 `--allow` 内），本次验证也直接失败。让 `.gitignore` 忽略缓存，或在 Python 命令前加 `PYTHONDONTWRITEBYTECODE=1`；生成/格式化完成后先提交到工作树，再运行验证。

现在在任意已接入的 AI 工具里正常提需求即可。工具会从项目规则看到：先运行 `vh status`，再按状态机做事。

## 手动/终端使用

你不需要 AI 也能用同一套状态机：

```bash
vh add '实现订单 CSV 导出' \
  --accept '空数据下载空表并提示' \
  --accept '未登录返回 401' \
  --manual-accept '目标软件能打开真机导出的文件' \
  --allow 'src/export/**' --allow 'tests/export/**'

vh plan T-001 --file - <<'EOF'
目标：新增订单 CSV 导出
非目标：不做批量导出
改动：新增 src/export/csv.ts，改订单页导出按钮，补测试
风险：大文件导出占用内存；失败时回滚到旧按钮版本
验证：npm test；未登录用例；空数据用例
EOF

vh start T-001
# 写代码
vh verify T-001
vh confirm T-001 A3 --by human --note '真机导出文件已打开，记录见 …'
vh submit T-001 --summary '新增 CSV 导出；补 4 个测试；npm test 全过。'
vh review T-001 --pass --note '复核 diff 和测试结果，验收标准逐条满足。' --by subagent
```

`--accept` 是自动/可复核的验收项；审阅通过时由 `vh review --pass` 记录确认。`--manual-accept` 是只能由真人验证的标准（真机、打印、主观体验、对外部系统的不可逆操作等），会显示为 `A1`、`A2`… 中的具体编号。审阅通过前，每一条人工项都必须由人运行 `vh confirm <task> <A#> --by human --note '依据'`。确认绑定当时已验证的树摘要；验证之后代码改变、重新验证后，旧确认不算数。`vh review --request-changes` 会重置人工确认。

**边界：** `--by human` 是流程声明和审计线索，不是密码学身份认证。命令无法证明屏幕前是真人；它防的是流程里“忘了人工验收就完成”，不能防一个有意伪造审阅者类型的人。项目规范要求真正的人执行并承担确认责任。

不知道下一步：运行 `vh status`，它会输出准确命令。

另外打开 `.harness/DESIGN.md` 补充项目目标、当前有效的边界、架构和约束；打开 `.harness/RUNBOOK.md` 补充仍然有效的操作规则和红线；历史决定和踩坑经过记到 `.harness/DECISIONS.md`。不知道的写“待确认”，不要编造。

## 工具无关的规则放在哪里

```text
<项目>/
├── AGENTS.md                          # vh init 默认入口（任何读 AGENTS.md 的工具）
├── CLAUDE.md                          # 可选：vh adapters install claude
├── GEMINI.md                          # 可选：vh adapters install gemini
├── .cursor/rules/vibe-harness.mdc     # 可选：vh adapters install cursor
├── .github/copilot-instructions.md    # 可选：vh adapters install copilot
├── .qoder/rules/vibe-harness.md       # 可选：vh adapters install qoder
└── .harness/
    ├── AGENT_PROTOCOL.md              # 规范正文，所有工具都用这一份
    ├── config.json                    # 项目名、检查命令
    ├── DESIGN.md                      # 当前架构上下文，只写当前为真（人/AI 维护）
    ├── RUNBOOK.md                     # 仍有效的操作规则与红线（人/AI 维护）
    ├── DECISIONS.md                    # 按需查的历史决定/经过，只追加
    ├── TASKS.md                       # 每次状态变化自动生成，不要手改
    ├── state.json                     # 机器状态，不要手改
    ├── runs/                          # 仍需热保留的验证日志与结果 JSON（git 忽略）
    ├── snapshots/                     # 进行中任务的开工快照（git 忽略）
    └── archive/
        ├── tasks/                     # 更早终态任务的完整记录（建议提交 Git）
        ├── history/                   # 按月归档的事件 JSONL（建议提交 Git）
        ├── runs/                      # 旧验证日志的 .gz（git 忽略）
        └── snapshots/                 # 终态快照的 .gz（git 忽略）
```

适配器文件只放一个指向 `.harness/AGENT_PROTOCOL.md` 的短块，不是另一套规则。后来改了协议，运行 `vh init` 会同步协议、`AGENTS.md` 和已经安装的适配器块；也可再运行一次 `vh adapters install <名称>` 单独刷新。

`.harness/.gitignore` 避免提交运行时日志、旧运行产物、快照和锁文件；建议提交 `AGENT_PROTOCOL.md`、`config.json`、`state.json`、`DESIGN.md`、`RUNBOOK.md`、`DECISIONS.md`、`TASKS.md`，以及 `.harness/archive/tasks/`、`.harness/archive/history/`。归档任务和事件是长期审计记录，压缩的运行产物是本机冷数据。

文档分为常读的核心与按需档案。`AGENT_PROTOCOL.md`、`DESIGN.md`、`RUNBOOK.md`、`TASKS.md` 每轮开工读；`DECISIONS.md` 只在需要历史背景时检索。`DESIGN.md` 建议不超过 8000 字符、`RUNBOOK.md` 不超过 6000；超预算时 `vh status`、`vh start`、`vh doctor` 都会警告，不阻止任务。`TASKS.md` 只显示当前/待办任务和最近 10 个已完成或取消任务的摘要；更早的完整任务要 `vh list --all` 找到并用 `vh show <ID>` 读取。`DECISIONS.md` 过大时可按年份把旧条目移到 `.harness/decisions/YYYY.md`，在 `DECISIONS.md` 保留索引；这些长期文档仍受验证快照约束。

## 归档与长期运行（0.4）

`state.json` 不是无限追加的日志。每次正常保存时，vh 自动做三件事：

1. **终态任务有界**：`doing`、`review`、`planned`、`todo`、`blocked` 等未结束任务始终留在热状态；`done` / `cancelled` 以 20 个为保留目标，超出时先归档最旧且没有未结束任务依赖的终态任务，完整记录写入 `.harness/archive/tasks/T-001.json`。仍被未结束任务 `depends_on` 引用的旧终态任务不会被归档，但会占用一个保留名额，所以某个较新的非保护任务可能更早归档；只有受保护任务多到选不出足够的可归档候选时，热终态数才会超过 20。归档任务仍可被新任务依赖，`vh start` 会把它识别为已完成依赖。
2. **事件历史有界**：`state.json` 只保留最近 200 条事件；更早事件按月写入 `.harness/archive/history/YYYY-MM.jsonl`。`vh log` 默认显示最近 30 条（含归档），`vh log --all` 显示全部。
3. **快照按生命周期保留**：任务到达 `done` / `cancelled` 后，它的开工快照自动压缩到 `.harness/archive/snapshots/`，不再占据 `.harness/snapshots/`。

`vh list --all` 同时列出热任务和只读归档任务；`vh show T-001` 无论是热任务还是归档任务都透明读取。`vh list` 默认不扫描归档。

运行日志在 `vh gc` 中处理：每个任务只在 `.harness/runs/` 保留最近 20 次验证的 JSON 和日志，更早的文件压缩到 `.harness/archive/runs/<task>/`。默认 `vh gc` 只预览，`vh gc --apply` 才执行；归档任务/历史/快照也属于同一预览。若确实要删除旧证据，必须显式运行：

```bash
vh gc --purge-runs-before 2026-12-01 --apply
```

这会永久删除 `runs/` 与 `archive/runs/` 中该日期之前的运行文件；它不删除已归档的任务记录。日常保留策略不会自动删除审计任务，归档会继续随任务数量增长，只是移出热状态和每轮上下文。归档任务与事件应提交 Git；在之前的 Git 历史中已经产生的旧状态无法由 vh 自动消除。

从 0.3 升级时，先运行 `vh init`。它会把 state schema 2 升到 3，并同步 config 的 `protocol_version`、协议正文和 Agent 入口；在读旧 state 的只读命令仍可展示迁移后的视图，但写命令会在旧 schema 未正式升级时拒绝，避免出现“新 state + 旧协议”的混用。

## 状态机

```text
 todo ──(vh plan)──▶ planned ──(vh start)──▶ doing ──(vh verify 通过 + vh submit)──▶ review
                                           │                                      │
                                           └────(vh review --request-changes)─────┘
                                                                                 │
                                                       (vh review --pass) ──────▶ done

 doing/planned/todo ──(vh block)──▶ blocked ──(vh resume)──▶ 原状态
 未结束任务 ──(vh cancel)──▶ cancelled
```

状态只能通过命令改变。`vh verify` 通过后，只要受跟踪内容（含 `.harness` 的四份长期文档）相对验证时又改了一个字节，`vh submit` 或 `vh review --pass` 就会因为“验证已过期”而拒绝，必须打回或重新验证。

## 它实际强制了什么

- **没有任务不启动**：没有 `planned` 任务不能 `vh start`；同一时间只有一个活动任务。
- **有验收标准才能建任务**：`vh add` 至少一条 `--accept` / `--manual-accept`。自动项在审阅通过时确认，人工项必须单独由 `vh confirm --by human` 确认当前已验证版本。
- **有修改边界才能启动**：必须给 `--allow`；`vh start` 冻结开工文件快照。
- **改动越界会失败**：`vh verify` 对比快照；`--allow` 之外的改动直接失败，不会运行后面的检查来“掩盖”。`.harness/DESIGN.md`、`RUNBOOK.md`、协议等长期文档也受快照约束，不会因位于 `.harness/` 就自动免检；要改就明确加入范围。测试执行期间有任何受跟踪文件变化（即使被允许），本次验证也失败。测试结束后还会再检查一次范围。
- **验证必须真跑**：检查命令按顺序真实执行，退出码、耗时和日志写入 `.harness/runs/`；`vh start` 和 `vh verify` 都要求已配置检查。验证摘要包含检查配置摘要和“执行期间稳定”标记。
- **验证绑定代码版本**：验证后修改代码会过期；`vh submit` 与 `vh review --pass` 都会重新对比当前树摘要。检查配置被外部改动也会导致摘要失配。
- **检查配置被钉住**：开始任务后，`vh check add` 只能追加并会作废旧验证，`vh check remove` 被拒绝；审阅/阻塞时也不能改检查。
- **提交需要证据**：`vh submit` 只能在当前验证通过后进行，并记录 `submitted_digest`。
- **审阅通过才算完成**：`vh review --pass` 再次复核当前树与检查配置，校验全部人工验收；通过后记录 `reviewed_digest` 和审阅的树摘要。打回会回到 `doing`、清空旧验证并重置人工确认。
- **高风险必须人审**：`--risk high` 的任务，`--by agent` / `--by subagent` 不能让其完成，必须 `--by human`。
- **依赖有效且无环**：被依赖任务未 `done` 时不能 `vh start`；`amend` 和 `vh doctor` 会检查依赖环。
- **修订要留审计**：所有 `vh amend` 必须写 `--reason`；记录 `by`、原因以及每个变更字段的 before/after。任务开始后删改既有验收、改变 `--allow`、把 high risk 降级都需要 `--by human`；Agent 只能追加验收。
- **留下审计轨迹，同时让热状态有界**：状态变化、修订前后值、验证日志和审阅树摘要在 `.harness/`；超过热保留窗口的终态任务/事件进入 `.harness/archive/` 并可 `vh show` / `vh list --all` / `vh log --all` 读取。活动、待办、审阅中和阻塞任务永远不会被归档。
- **写操作串行化**：会改状态的 `vh` 命令通过 `.harness/.lock` 的协作式文件锁串行执行；状态与 TASKS 各自原子替换。锁不能约束绕过 `vh` 直接写文件的外部程序。

## 常用命令

| 场景 | 命令 |
|---|---|
| 初始化项目 | `vh init --name '项目名'` |
| 查看/安装工具规则 | `vh adapters list` / `vh adapters install claude cursor` |
| 移除工具规则 | `vh adapters remove claude` |
| 输出可粘贴提示 | `vh prompt` / `vh prompt --full` |
| 看下一步 | `vh status` 或 `vh next` |
| 建任务 | `vh add '标题' --accept '可验证标准' [--manual-accept '真人验收标准'] --allow 'src/**' [--risk high]` |
| 写方案 | `vh plan T-001 --file - <<'EOF' ... EOF` |
| 启动 | `vh start T-001` |
| 检查 | `vh check list` / `vh check add --name test 'pytest -q'`（开始后只能追加） |
| 验证 | `vh verify T-001` |
| 真人验收 | `vh confirm T-001 A3 --by human --note '验收依据'` |
| 提交审阅 | `vh submit T-001 --summary '完成摘要与证据'` |
| 通过 / 打回 | `vh review T-001 --pass --note '...'` / `--request-changes` |
| 阻塞 / 恢复 | `vh block T-001 --reason '...'` / `vh resume T-001` |
| 改范围或验收 | `vh amend T-001 --allow 'src/**' --accept '...' --reason '原因' [--by human]`（按类别替换列表，留前后值） |
| 取消任务 | `vh cancel T-001 --reason '...'` |
| 所有任务 / 某任务详情 | `vh list`（加 `--all` 含归档）/ `vh show T-001`（归档透明读取） |
| 审计记录 | `vh log`（加 `--all` 含归档） |
| 归档与清理 | `vh gc` 预览；`vh gc --apply` 执行；`vh gc --purge-runs-before YYYY-MM-DD --apply` 永久清理旧运行证据 |
| 自检 | `vh doctor` |

全局选项 `-C <项目目录>` 可放在子命令前；也可从项目子目录运行，`vh` 会向上查找 `.harness/config.json`。

## 可选：在 DSH 中使用

DSH 全局技能位于 `~/.dsh/skills/vibe-harness/SKILL.md`。它和项目协议要求同一套流程：先 `vh status`，无任务不改代码，真实验证后提交，复核通过才结束。它只在 DSH 中使用；不用 DSH 时完全不妨碍 `vh` 和其他适配器。

## 验证这套系统

源码测试位于 `tests/test_vh.py`，覆盖完整生命周期、范围越界、验证过期、审阅打回、检查阶段越界与检查期间文件变化、检查配置篡改、人工验收确认与摘要失效、amend 人工门槛与 before/after 审计、依赖环、并发写锁、旧 state 迁移、旧验证缺少摘要、TASKS 精简、任务/历史归档与透明查询、归档依赖、终态快照、运行日志压缩与显式清理，以及工具无关协议、旧规则块升级、适配器安装、幂等和 `vh prompt`。

```bash
python3 -m unittest discover -s tests -q
# 或，在已安装 pytest 的开发环境中：
python3 -m pytest -q
```

仓库里还有一个已经跑完两个任务闭环的示例：[examples/demo/](examples/demo/)。它记录了真实文件改动、范围检查、8 个 unittest、独立子代理复核和打回修正的状态；可运行 `vh -C examples/demo status`。原始运行日志和开工快照是被忽略的本地产物，不随仓库分发，需要时可按 demo 的说明重新运行测试。CI 在 Linux 和 macOS 上覆盖 Python 3.11、3.12、3.13、3.14。

## 兼容性与限制

- 支持和持续验证的环境：Python 3.11–3.14，Linux 与 macOS。Windows 尚未验证；`install.sh` 需要 Bash。
- 它强制的是 **`vh` 命令执行后的状态和证据**，不能物理阻止一个完全不读项目规则、也不运行 `vh` 的工具乱改代码。项目协议/适配器负责让 Agent 进入流程，`vh verify`/`review` 负责守住关卡。
- 它不能替你证明“测试写得足够好”；配置真实、有效的测试仍然是人的责任。
- `--by human` / `--by subagent` 是自报的审阅者和确认人类型，不进行身份认证；它防止流程性遗漏，不能防止有意冒用。真正重要的是让有权限的真人读变更并承担确认责任。
- 检查命令是本地可执行命令，按当前用户权限运行；只把可信的测试命令加入 `config.json`，不要运行不可信仓库提供的命令。
- 快照对比会读取项目文件内容，以减少“只改了一点点”的漏检；但一次检查期间先改后还原这类瞬时变化无法从前后快照发现。检查应只读或只写被排除的产物。极大的目录请靠 `.gitignore` 排除生成物。
- 检查以独立进程组启动并在超时后整组终止，日志有大小上限；它不是系统调用沙箱。检查脚本仍拥有当前用户的权限，需要隔离时请在容器/沙箱中运行。
- `.harness/.lock` 是 vh 命令之间的协作锁。直接手改 `config.json` 或任意项目文件会绕过锁，但随后的验证摘要/范围检查能暴露持久化的篡改（瞬时篡改不保证可发现）。
- 归档是**热状态与运行产物的保留层**，不是磁盘压缩器：`.harness/archive/tasks/` 和 `.harness/archive/history/` 默认随 Git 提交并继续增长，已发生的 Git 历史也不会被 vh 重写。`.harness/archive/runs/`、`.harness/archive/snapshots/` 被 Git 忽略，只在本机保留。若需要真正删除旧验证证据，必须显式使用 `vh gc --purge-runs-before ... --apply`；`vh gc` 的默认预览不会改动文件。
- 它不是“没有工程判断也能上生产”的许可证。高风险路径仍需要人理解和兜底。

## 参与贡献

欢迎提交 bug 报告、兼容性反馈和 Pull Request。开始前请阅读
[CONTRIBUTING.md](CONTRIBUTING.md)、[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)；安全问题请按
[SECURITY.md](SECURITY.md) 私下报告。版本变化见 [CHANGELOG.md](CHANGELOG.md)。

## 许可证

本项目采用 [MIT License](LICENSE)，Copyright (c) 2026 kevin。
