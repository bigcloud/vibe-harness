---
name: vibe-harness
description: "当项目祖先目录中存在 .harness/config.json，或用户要求初始化、检查、恢复 Vibe Coding Harness 时使用。适用于功能实现、bug 修复、重构、测试、文档与代码审阅等任何可能改动项目的任务。此技能通过 vh 命令强制走计划→范围检查→验证→提交→审阅的闭环；没有 doing 状态的活动任务时不要直接改代码。"
---

# Vibe Coding Harness

`vh` 已安装并可从 PATH 调用。项目根目录下有 `.harness/config.json` 表示 Harness 已启用。

这是 DSH 的可选自动触发层，不是唯一接入方式。工具无关的规范正文在 `.harness/AGENT_PROTOCOL.md`；同一套 `vh` 流程也用于 Claude Code、Cursor、GitHub Copilot、Gemini CLI、Qoder 或纯终端。若本技能和项目协议细节不一致，以仓库中的项目协议和实际 `vh` 行为为准。

## 铁的规则

1. 在启用了 Harness 的项目里改任何文件前，先运行 `vh status`，读 `.harness/AGENT_PROTOCOL.md`、`.harness/DESIGN.md`、`.harness/RUNBOOK.md`、`.harness/TASKS.md` 和 `vh status` 指出的当前任务；只有需要历史背景时才读 `.harness/DECISIONS.md`。不要每轮全文读历史档案。
2. 没有 `doing` 状态的活动任务时，不编辑源码或测试。先完成下面“选择/创建任务 → 写方案 → 启动”的步骤；初始化时填写 `.harness/DESIGN.md` / `RUNBOOK.md` / `DECISIONS.md` 属于 bootstrap 例外。
3. 只修改任务 `--allow` 允许的路径。绝不为过关而悄悄扩大范围、削弱测试、替换/删除检查或造一个永远通过的检查。
4. 只有 `vh verify` 通过后才能 `vh submit`；只有复核之后才能 `vh review --pass`。只能由真人验证的标准必须用 `--manual-accept` 创建，并由真人 `vh confirm --by human`。绝不能伪造通过、验收、审阅者类型或测试结果。
5. 不手改 `.harness/state.json`、`.harness/TASKS.md`（生成物）、`.harness/runs/`、`.harness/snapshots/`、`.harness/archive/`；用 `vh` 推进状态，归档与清理用 `vh gc`。
6. 若当前只是解释问题、查资料或用户没要求改动，不要创建任务或改文件。
7. 若项目没有 Harness，只有当用户要求启用/使用 Harness 时才运行 `vh init`。常规无关问答不要初始化。

## 已启用项目：每轮照着做

### 1. 看状态

```bash
vh status
```

它会给出当前任务和精确的下一步命令。不要凭记忆猜状态；中断或 compact 后先运行它。

### 2. 没有可执行任务时

如果已有合适的 `todo`/`planned` 任务，复用它。否则从用户需求创建一个**可独立验收**的小任务：

```bash
vh add '实现订单 CSV 导出' \
  --accept '空数据下载空表并提示' \
  --accept '未登录返回 401' \
  --accept '导出测试通过' \
  --manual-accept '目标软件能打开真机导出的文件' \
  --allow 'src/export/**' --allow 'tests/export/**' \
  --priority P1 --risk normal
```

`--accept` 是自动/可复核的验收项，审阅通过时由 `vh review --pass` 确认。真机、实际打印、主观体验、对外部系统的不可逆操作等只能由真人判断的标准必须用 `--manual-accept`；否则会把“等待人工验收”误当作普通自动项。验收项会获得 A1、A2… 编号。

高危任务加 `--risk high`（例如支付、权限、隐私、生产数据），完成前必须有真实人工复核。不要一次创建很多臆测任务；按真实交付切片。

### 3. 先方案，后代码

为下一个任务写方案并记录：

```bash
vh plan T-001 --file - <<'EOF'
目标与非目标：...
实现思路：...
将改动的文件：...
接口 / 数据 / 权限影响：...
风险与回滚：...
如何验证：...
EOF
```

方案要能让另一个工程师复核。通常直接继续，不必为每个常规小任务反复问“可以开始吗”；但高风险、不可逆操作或需求不明时，先把方案给用户确认。

### 4. 启动并修改

```bash
vh start T-001
```

启动前必须至少配置一个真实检查（见第 5 步）。`vh start` 会冻结开工快照并绑定当时的检查（名称、命令、超时）。之后小步修改，严格限制在 `--allow` 内。发现新需求时不要顺手加，写到用户可见的后续建议或新任务；若必须改范围、验收或方案，使用：

```bash
vh amend T-001 --allow 'src/export/**' --allow 'tests/export/**' \
  --accept '空数据提示已实现' --accept '导出测试通过' \
  --reason '用户补充了空数据提示需求' --by human
```

`--allow` 替换整个路径列表；`--accept` 只替换自动验收组，`--manual-accept` 只替换人工验收组，请把要保留的条目一起传入。`amend` 必须写 `--reason`，每个字段的 before/after 会进入任务审计记录。`doing` 状态下任何 amend 都会使旧验证失效，需要重新验证。任务开始后，Agent 只能追加验收项；删除/改写既有验收、改变 `--allow`、把 high risk 降级都必须由真人执行并传 `--by human`。大改动前先告诉用户变化。

### 5. 验证（真实执行）

写完实现后：

```bash
vh verify T-001
```

它会：

- 比较开工快照与当前项目，发现所有改动；
- 拒绝任何不在 `--allow` 内的改动（`.harness/DESIGN.md`、`RUNBOOK.md` 等长期文档也受此约束）；
- 拒绝检查执行期间任何受跟踪文件变化（即使该文件在 `--allow` 内），避免把结果签给没被检查的最终树；
- 逐条执行 `vh check list` 中的命令，并保存日志和证据；
- 把验证绑定到当时的代码状态和检查配置摘要。

失败就修，再运行 `vh verify`。不要通过删除测试、放宽断言、mock 掉风险或改检查命令来“变绿”。任务期间可以 `vh check add` 追加检查（会让旧验证失效），但不能替换或移除已绑定的检查；任务处于 review/blocked 时也不能修改检查。同一个失败连续修两次仍反复时，停下来重写方案，或 `vh block`。

若还没有检查命令，必须在 `vh start` 前先问项目里真正的测试/构建/类型检查是什么，然后：

```bash
vh check add --name test 'python3 -m unittest discover -s tests -q'
```

检查必须是真实的：会因目标行为破坏而失败。禁止 `true`、`echo ok`、空测试集或只检查进程退出 0 的假检查。

### 6. 人工验收与提交审阅

验证当前版本通过后，人工验收项还要由真人确认（Agent 不能伪造 `--by human`）：

```bash
vh confirm T-001 A3 --by human --note '已在目标真机验证，记录或证据：…'
```

确认绑定当时已验证的树摘要。验证之后代码再变（即使重新验证通过），旧确认也过期；`review --request-changes` 会重置人工确认。只有 `--manual-accept` 创建的项可以 confirm，自动验收项由审阅通过记录。

验证通过后，提交真实摘要：

```bash
vh submit T-001 --summary '实现订单 CSV 导出；新增 4 个测试；pytest 3.2s 全过。'
```

然后进行复核：

- 非平凡改动优先让**新上下文或独立子代理**读 `git diff` / 改动文件、任务验收标准与验证日志，挑错式复核；也可以请用户复核。
- 人审关注：是否满足需求、是否越界、是否漏测、是否有数据/权限/安全风险、是否过度工程。
- 审阅意见没问题后，才运行：

```bash
vh review T-001 --pass --note '复核了 diff 与测试；验收标准逐条满足。' --by subagent
```

若发现问题：

```bash
vh review T-001 --request-changes --note '缺少负数边界测试，请补充。' --by subagent
```

任务回到 `doing`，旧验证作废，人工验收确认重置，修改后重新执行 `vh verify`。

`risk=high` 的任务完成前必须由人复核：

```bash
vh review T-001 --pass --note '人已确认权限矩阵及测试结果。' --by human
```

没有经过真实人工复核时，绝不能填 `human`。

### 7. 卡住、需求变化或取消

```bash
vh block T-001 --reason '等待用户确认生产数据的保留期限'
vh resume T-001                      # 阻塞解除后
vh cancel T-001 --reason '需求已取消'
```

阻塞时不要假装完成。`vh status` / `vh next` 永远给出下一步可执行命令。`vh doctor` 可检查文档、状态、依赖环、人工验收和验证摘要是否完整。

## 文档增长边界

- 常读：`AGENT_PROTOCOL.md`、`DESIGN.md`、`RUNBOOK.md`、`TASKS.md`；按需查：`DECISIONS.md`。
- `DESIGN.md` 只写当前有效的目标和约束，`RUNBOOK.md` 只留仍有效的规则；目标分别不超过 8000 / 6000 字符。历史决定、方案比较和踩坑经过写进 `DECISIONS.md`，不要继续把它们堆进常读文档。
- 不要把每个任务的完整方案和全部完成记录追加到 DESIGN；方案留在任务状态（`vh show`），`TASKS.md` 只显示最近 10 个完成/取消摘要。`DECISIONS.md` 过大时可按年把旧条目移到 `.harness/decisions/YYYY.md` 并在主文件留索引（年档也进入任务快照）。
- 热状态有界：`state.json` 保留所有未结束任务、200 条事件，并以 20 个终态任务为保留目标；超出时归档最旧且未被未结束任务依赖的终态任务。受保护的旧终态占保留名额（保护项过多时热终态可超过 20）。更早的完整任务/事件自动进入 `.harness/archive/tasks/` 与 `.harness/archive/history/`。不要手工删 state，也不要直接改 archive。
- `vh show <id>` 透明读取归档任务；`vh list --all` 查看归档摘要；`vh log --all` 查看全部历史。终态任务快照自动压缩到 `archive/snapshots/`。
- `vh gc` 默认只预览，`vh gc --apply` 才把每任务超过最近 20 次的运行文件压缩到 `archive/runs/`。`vh gc --purge-runs-before YYYY-MM-DD --apply` 会永久删除运行证据，只能在确认保留要求后显式执行。
- 升级 vh 后如果 state schema 还是旧的，写入会被拒绝并要求先运行 `vh init`；它会同步 config、协议、`AGENTS.md` 和已安装适配器。不要绕过该门槛手改 state。
- `vh doctor` 会提示超预算、缺失 DECISIONS、归档损坏、依赖环、review 证据过期、done 验收未满足等结构问题；`vh status` / `vh start` 也会显示文档预算警告。

## 只初始化新项目时

```bash
vh init --name '项目名'
```

然后把用户给出的真实信息与仓库调查结果写进 `.harness/DESIGN.md` 和 `.harness/RUNBOOK.md`，长期决策和背景写到 `.harness/DECISIONS.md`，删除无关占位符；不知道的写“待确认”，不要编造。配置真实检查命令（`vh check add`，可用 `vh init` 的建议命令）；然后从用户目标创建任务并运行上述闭环。

如果 Harness 文件存在但从未验收、或 `vh doctor` 报错，先修正。不要把没有检查、没有通过验证的状态说成“完成”。

## 用户不使用 DSH 时

Harness 不依赖本技能。可以让用户运行 `vh adapters install claude cursor copilot gemini qoder`（只装实际使用的工具），会生成对应工具的项目规则文件；读 `AGENTS.md` 的工具已经由 `vh init` 覆盖。Qoder 还支持 `.qoder/rules/vibe-harness.md` 的 always-on 规则。若工具不读任何项目规则，用 `vh prompt` 或 `vh prompt --full` 生成可粘贴的提示。不要声称其他工具会自动加载本技能。
