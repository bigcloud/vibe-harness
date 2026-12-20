# Design — Vibe Notes Demo

> 这是示例项目的长期上下文；演示真实填写后应是什么样。

## 目标与用户

- 要解决的问题：用最小 Python 项目演示一个可验收的 AI 编程闭环。
- 使用者：想复刻 Vibe Coding Harness 工作流的人。
- 成功的样子：添加、列出和搜索内存笔记；测试可重复运行；任务状态可审计。

## 范围

现在要做：

- 笔记函数 `add_note` / `list_notes`。
- 当前任务：`search_notes` 按关键词搜索标题或正文。

明确不做：

- 持久化、网络、多用户、并发、命令行界面（本示例保持最小）。

## 核心用户流程

1. 调用方创建一个 `list[Note]`。
2. 用 `add_note(notes, title, body="")` 添加；id 从 1 自增。
3. 用 `list_notes(notes)` 获取列表快照。
4. 用 `search_notes(notes, query)` 按关键词搜索（本次任务新增）。

## 技术选择

- 语言 / 框架：Python 3.11 标准库；`dataclasses`、`unittest`。
- 运行方式：`python3 -m unittest discover -s tests -q`。
- 选择理由：零依赖；测试命令真实且能产生非零测试数。
- 放弃的备选方案：pytest 依赖，示例保持最少依赖（把 `pytest` 作为可选工具留给读者）。

## 架构与数据流

- 主要模块：`notes.py` 只有不可变数据类 `Note` 与三个纯函数。
- 数据流：调用方持有 `list[Note]`；函数在传入列表上添加或读取；返回查询结果的新列表。
- 对外接口：`add_note(notes, title, body="") -> Note`、`list_notes(notes) -> list[Note]`、`search_notes(notes, query) -> list[Note]`。
- 关键数据模型：`Note(id: int, title: str, body: str = "")`，`frozen=True`。

## 权限、安全与约束

- 没有登录/网络/密钥；只处理内存里的笔记。
- 不可破坏约束：`add_note` 不接受空白标题；`list_notes` 返回副本；既有 id 从 1 连续递增。
- `search_notes` 必须大小写不敏感，空查询返回全部；不修改入参列表内容。

## 故障与回滚

- 最可能坏的地方：空白查询改变结果数量；搜索索引错误地只查标题。
- 如何发现：`tests/test_notes.py` 的空白、大小写、标题/正文命中用例。
- 如何恢复：代码在 Git 中；每个任务开始前有 `.harness/snapshots/T-*.json`，也可用 `git revert` 到上一提交。

## 相关文档

- 历史决策与选择原因：`.harness/DECISIONS.md`（按需检索，不要每轮通读）。
- 验证命令与红线：`.harness/RUNBOOK.md`。
