# 贡献指南

感谢你考虑改进 Vibe Coding Harness。`vh` 是一个小型、零运行时依赖的 Python
命令行工具，目标是把“方案、范围、真实验证、复核”变成可检查的项目流程。

## 开发环境

- Python 3.11 或更高版本；
- Linux 或 macOS（Windows 尚未验证，见 [README](README.md)）；
- 可选：`pytest`。测试只依赖标准库，也可以用 `unittest` 运行。

```bash
git clone https://github.com/bigcloud/vibe-harness.git
cd vibe-harness
python3 -m py_compile vh tests/test_vh.py
python3 -m unittest discover -s tests -q
```

如果已安装 `pytest`，可以运行 `python3 -m pytest -q`。本仓库本身不需要初始化
`.harness/` 才能开发和测试。

## 改动原则

- 保持核心在 Python 标准库内，不增加运行时第三方依赖。
- 不要削弱验证、人工确认、摘要过期、范围检查或检查合同等门禁来让测试变绿。
- 修改 `vh` 的公开命令、状态机、输出或协议时，同时更新 `README.md`、
  `tests/test_vh.py`、`dsh-skill/vibe-harness/SKILL.md` 和协议模板中受影响的部分。
- 每个提交聚焦一个问题；避免把格式化噪声和大规模重构混在行为变更里。
- 不要提交 `.harness/runs/`、`.harness/snapshots/`、`.harness/archive/runs/`、
  `.harness/archive/snapshots/`、`.harness/.lock`、缓存或本机临时文件。demo
  的运行证据按仓库策略被忽略；归档任务记录与事件历史则应提交。
- 新增行为应有回归测试；影响验证模型、权限门槛或文件写入的改动尤其需要。
- 不提交密钥、令牌、本机绝对路径或真实个人数据。示例使用虚构的
  `*.invalid` 地址。

## Issue 与 Pull Request

- Bug 报告请说明 `vh --version`、Python 与操作系统版本，并附最小复现。
- 安全漏洞不要开公开 issue，请按 [SECURITY.md](SECURITY.md) 私下报告。
- 较大改动建议先开 issue 说明动机和兼容性影响。
- Pull Request 请说明改了什么、为什么、如何验证，并勾选模板中的检查项。
- 提交贡献即表示你同意其按本仓库的 MIT 许可证发布。建议在提交信息末尾使用
  `Signed-off-by`（[Developer Certificate of Origin 1.1](https://developercertificate.org/)）。

行为准则见 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。
