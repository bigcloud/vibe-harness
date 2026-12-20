# Vibe Harness Tasks

> 由 `vh` 自动生成，不要手改。先读 `.harness/AGENT_PROTOCOL.md`；用 `vh add / plan / start / verify / submit / review` 操作。旧的完成任务只保留最近摘要，完整记录用 `vh show <id>` 或 `vh list --all`（含归档）。

## 当前任务

（无活动任务）

## 已完成

- [x] **T-001** [P1 / normal] 按关键词搜索笔记
  - 结果：新增 search_notes：匹配标题或正文、忽略大小写、空查询返回副本、无命中返回空列表；补 5 个单测（总数 8）并更新 README。vh verify PASS，日志 .harness/runs/T-001-20261220-181202-dd39.log。
- [x] **T-002** [P2 / low] 修正示例 README 的测试命令
  - 结果：README 的运行测试命令改为 python3 -m unittest discover -s tests -q，与 RUNBOOK 和固定检查一致；验证真实运行 8 个测试通过。

---

更新于 2026-12-21T00:50:31+08:00
