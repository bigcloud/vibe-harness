# Runbook — Vibe Notes Demo

> 每轮工作前读这个文件；它只保留仍然有效的操作规则、红线和完成定义。
> 历史决策与经过写到 `.harness/DECISIONS.md`。

## 每次开工

1. 运行 `vh status`，读 AGENT_PROTOCOL.md、DESIGN.md、RUNBOOK.md、TASKS.md 和当前任务；需要历史背景再查 DECISIONS.md。
2. 没有任务就先写 `vh add`（验收标准 + 允许范围），再用 `vh plan` 记录方案；确认已配置真实检查再 `vh start`。
3. `vh start` 之后只改 `--allow` 内的文件；新需求写回后续任务。
4. 完成后跑 `vh verify`；通过后 `vh submit`，独立复核后再 `vh review --pass`。

## 验证命令

- 固定测试命令：`python3 -m unittest discover -s tests -q`。
- 也配置为 `vh check` 的 `test`；`vh verify` 会真实执行并保存日志。
- 结果必须出现 `Ran N tests`（N > 0）且退出码为 0；只看退出 0 不等于测试有效。

## 完成定义（DoD）

- `DESIGN.md` 中的当前任务验收标准逐条满足，有对应测试。
- `vh verify` 通过，并且验证后没有再改代码。
- 只能由真人验证的标准（若有）由真人 `vh confirm --by human`；当前已无需人工项。
- 已独立复核 diff、验收标准和日志；非平凡改动优先让新上下文复核。
- 只把当前事实写进 DESIGN；新决定和踩坑经过写入 DECISIONS；RUNBOOK 只留仍有效的预防规则。

## 归档与清理

- `state.json` 保留全部未结束任务、200 条事件，并以 20 个终态任务为保留目标；超出时先归档最旧且未被未结束任务依赖的终态任务，受保护的旧终态占保留名额。更早的完整任务与事件自动进入 `.harness/archive/`。旧任务用 `vh list --all`、`vh show <ID>` 查，历史用 `vh log --all`。
- 不要修改 `.harness/archive/`、`.harness/runs/` 或 `.harness/snapshots/`。`vh gc` 默认只预览；`vh gc --apply` 才归档旧运行文件；`--purge-runs-before YYYY-MM-DD --apply` 是显式永久清理。
- 归档任务和事件随 Git 保留；旧运行/快照压缩件是本机冷数据。

## 红线

- 不改任务允许范围之外的文件；需要变更先 `vh amend --reason ...`，需要真人确认的变更传 `--by human`。
- 不删除或跳过失败测试、不写总是通过的假检查、不伪造 `--by` 审阅者。
- 不替换或删除任务已绑定的检查；检查执行期间不能让文件发生变化。
- 不提交 `__pycache__`，不修改 `.harness/state.json`、`.harness/runs/`、`.harness/snapshots/` 或 `.harness/archive/`；清理只走 `vh gc`。
- 不做不必要的依赖引入；本示例只用 Python 标准库。

## 已知坑与规则

- 现象：在项目根直接运行 `python3 -m unittest -q` 报告 `Ran 0 tests` 但仍退出 0。
  根因：`tests/` 不是包时，默认发现规则没有递归进入该目录。
  规则：始终使用 `python3 -m unittest discover -s tests -q`，并确认实际运行的测试数大于 0。
- 现象：检查命令通过后仅添加注释也可能使旧验证无效。
  根因：验证绑定到完整项目树摘要，不是单个文件或时间。
  规则：任何验证后的改动，都重新 `vh verify` 再提交。
