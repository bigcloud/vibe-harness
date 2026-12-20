# Vibe Notes Demo

一个小型笔记库，用来演示 Vibe Coding Harness 的完整任务闭环。

## 使用

```python
from notes import add_note, list_notes, search_notes

notes = []
add_note(notes, "买牛奶", "周五前")
print(list_notes(notes))
print(search_notes(notes, "牛奶"))
```

`search_notes(notes, query)` 匹配标题或正文，忽略大小写；去掉首尾空白后的空查询返回全部笔记，结果按原顺序排列且不修改传入列表。

运行测试：

```bash
python3 -m unittest discover -s tests -q
```

本项目已启用 `.harness/`。开始工作前运行：

```bash
vh status
```
