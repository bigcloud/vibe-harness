from __future__ import annotations

import gzip
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


VH = Path(__file__).resolve().parents[1] / "vh"


class VHTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        (self.root / "src").mkdir()
        (self.root / "tests").mkdir()
        (self.root / "README.md").write_text("# demo\n", encoding="utf-8")
        (self.root / "src" / "app.py").write_text(
            "def add(a, b):\n    return a + b\n", encoding="utf-8"
        )
        (self.root / "tests" / "test_app.py").write_text(
            "import unittest\n"
            "from src.app import add\n"
            "class AppTest(unittest.TestCase):\n"
            "    def test_add(self):\n"
            "        self.assertEqual(add(2, 3), 5)\n",
            encoding="utf-8",
        )
        self.ok("init", "--name", "demo")

    def call(
        self,
        *args: str,
        cwd: Path | None = None,
        stdin: str | None = None,
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(VH), *args],
            cwd=str(cwd or self.root),
            input=stdin,
            text=True,
            capture_output=True,
        )

    def ok(self, *args: str, cwd: Path | None = None, stdin: str | None = None) -> subprocess.CompletedProcess[str]:
        result = self.call(*args, cwd=cwd, stdin=stdin)
        self.assertEqual(result.returncode, 0, msg=result.stdout + result.stderr)
        return result

    def must_fail(self, *args: str, cwd: Path | None = None, stdin: str | None = None) -> subprocess.CompletedProcess[str]:
        result = self.call(*args, cwd=cwd, stdin=stdin)
        self.assertNotEqual(result.returncode, 0, msg=result.stdout + result.stderr)
        return result

    def state(self) -> dict:
        return json.loads((self.root / ".harness" / "state.json").read_text(encoding="utf-8"))

    def add_task(
        self,
        title: str = "实现减法",
        allow: tuple[str, ...] = ("src/**", "tests/**"),
        manual: tuple[str, ...] = (),
    ) -> str:
        args = ["add", title, "--accept", "减法函数返回正确结果", "--accept", "自动测试通过"]
        for criterion in manual:
            args.extend(["--manual-accept", criterion])
        for pattern in allow:
            args.extend(["--allow", pattern])
        result = self.ok(*args)
        self.assertIn("T-001", result.stdout)
        return "T-001"

    def add_unit_check(self) -> None:
        self.ok("check", "add", "--name", "test", "python3 -m unittest discover -s tests -q")

    def write_subtract(self) -> None:
        app = self.root / "src" / "app.py"
        app.write_text(app.read_text(encoding="utf-8") + "\ndef subtract(a, b):\n    return a - b\n", encoding="utf-8")
        test = self.root / "tests" / "test_app.py"
        test.write_text(
            test.read_text(encoding="utf-8")
            + "\nclass SubtractTest(unittest.TestCase):\n"
            + "    def test_subtract(self):\n"
            + "        from src.app import subtract\n"
            + "        self.assertEqual(subtract(5, 2), 3)\n",
            encoding="utf-8",
        )

    # ------------------------------------------------------------------
    # main happy path
    # ------------------------------------------------------------------
    def test_complete_lifecycle(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.assertIn("vh plan T-001", self.ok("status").stdout)

        plan = "在 src/app.py 增加 subtract(a,b)。\n补充 tests/test_app.py 单测。\n运行 python3 -m unittest discover -s tests -q 验证。"
        self.ok("plan", "T-001", "--file", "-", stdin=plan)
        self.assertIn("方案：", self.ok("show", "T-001").stdout)
        self.assertIn("vh start T-001", self.ok("next").stdout)
        self.ok("start", "T-001")
        self.assertIn("doing", self.ok("show", "T-001").stdout)

        self.write_subtract()
        verified = self.ok("verify", "T-001")
        self.assertIn("范围检查通过", verified.stdout)
        self.assertIn("PASS", verified.stdout)
        self.assertIn("vh submit T-001", verified.stdout)

        submitted = self.ok("submit", "T-001", "--summary", "新增 subtract，并补了两条单测；unittest 全过。")
        self.assertIn("已提交审阅", submitted.stdout)
        self.assertEqual(self.state()["tasks"][0]["status"], "review")

        self.ok("review", "T-001", "--pass", "--note", "按验收标准检查了 diff 和测试结果，通过。", "--by", "subagent")
        state = self.state()
        self.assertEqual(state["tasks"][0]["status"], "done")
        self.assertIsNone(state["active_id"])
        self.assertIn("已完成", self.ok("list").stdout)
        self.assertIn("[x]", (self.root / ".harness" / "TASKS.md").read_text(encoding="utf-8"))

        runs = list((self.root / ".harness" / "runs").glob("T-001-*"))
        self.assertTrue(any(p.suffix == ".log" for p in runs), msg=runs)
        self.assertTrue(any(p.suffix == ".json" for p in runs), msg=runs)
        log_text = next(p for p in runs if p.suffix == ".log").read_text(encoding="utf-8")
        self.assertIn("overall: PASS", log_text)
        self.assertIn("Ran 2 tests", next(p for p in runs if p.suffix == ".log").read_text(encoding="utf-8"))

        doctor = self.ok("doctor")
        self.assertIn("结构无错误", doctor.stdout)
        self.assertIn("check_added", self.ok("log").stdout)

    # ------------------------------------------------------------------
    # scope boundary and failure gates
    # ------------------------------------------------------------------
    def test_scope_violation_blocks_verification_and_submit(self) -> None:
        self.add_unit_check()
        self.add_task(allow=("src/app.py",))
        self.ok("plan", "T-001", "--text", "只改 app.py。")
        self.ok("start", "T-001")
        (self.root / "README.md").write_text("# changed outside scope\n", encoding="utf-8")
        (self.root / "src" / "app.py").write_text(
            (self.root / "src" / "app.py").read_text(encoding="utf-8") + "\n# changed\n", encoding="utf-8"
        )
        result = self.must_fail("verify", "T-001")
        self.assertIn("范围检查失败", result.stdout)
        self.assertIn("README.md", result.stdout)
        task = self.state()["tasks"][0]
        self.assertFalse(task["last_verify"]["ok"])
        run = json.loads(next((self.root / ".harness" / "runs").glob("T-001-*.json")).read_text(encoding="utf-8"))
        self.assertFalse(run["scope_ok"])
        self.assertEqual(run["scope_violations"], ["README.md"])
        self.assertIn("没有通过的验证", self.must_fail("submit", "T-001", "--summary", "x").stderr)

        # Revert the out-of-scope change and the remaining in-scope change is valid.
        (self.root / "README.md").write_text("# demo\n", encoding="utf-8")
        self.ok("verify", "T-001")

    def test_failed_check_then_stale_verification_and_review_changes(self) -> None:
        command = (
            "python3 -c 'from pathlib import Path; import sys; "
            "sys.exit(0 if \"subtract\" in Path(\"src/app.py\").read_text() else 1)'"
        )
        self.ok("check", "add", "--name", "feature", command)
        self.add_task()
        self.ok("plan", "T-001", "--text", "增加 subtract 并通过检查。")
        self.ok("start", "T-001")
        failed = self.must_fail("verify", "T-001")
        self.assertIn("FAIL", failed.stdout)
        self.assertEqual(self.state()["tasks"][0]["last_verify"]["ok"], False)

        self.write_subtract()
        self.ok("verify", "T-001")
        # Any edit after the passing check invalidates that evidence.
        app = self.root / "src" / "app.py"
        app.write_text(app.read_text(encoding="utf-8") + "\n# stale\n", encoding="utf-8")
        stale = self.must_fail("submit", "T-001", "--summary", "测试通过")
        self.assertIn("验证结果已过期", stale.stderr)

        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "新增 subtract，feature 检查通过。")
        changed = self.ok(
            "review", "T-001", "--request-changes", "--note", "请补充边界输入（负数）测试后再提交。", "--by", "subagent"
        )
        self.assertIn("已打回", changed.stdout)
        task = self.state()["tasks"][0]
        self.assertEqual(task["status"], "doing")
        self.assertIsNone(task["last_verify"])
        self.assertIn("没有通过的验证", self.must_fail("submit", "T-001", "--summary", "再次提交").stderr)

        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "已补边界测试。")
        self.ok("review", "T-001", "--pass", "--note", "边界测试已补充，通过。", "--by", "agent")
        self.assertEqual(self.state()["tasks"][0]["status"], "done")

    def test_no_checks_is_an_error(self) -> None:
        self.add_task()
        self.ok("plan", "T-001", "--text", "测试无检查配置时不能完成验证。")
        result = self.must_fail("start", "T-001")
        self.assertIn("尚未配置检查命令", result.stderr)
        self.assertIsNone(self.state()["tasks"][0]["last_verify"])
        self.assertEqual(self.state()["tasks"][0]["status"], "planned")

    def test_high_risk_requires_human_review(self) -> None:
        self.add_unit_check()
        self.ok(
            "add",
            "修改权限判断",
            "--accept",
            "权限测试通过",
            "--allow",
            "src/**",
            "--allow",
            "tests/**",
            "--risk",
            "high",
        )
        self.ok("plan", "T-001", "--text", "先确认权限矩阵，再改实现与测试。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "已补测试。")
        rejected = self.must_fail("review", "T-001", "--pass", "--note", "AI 自审通过", "--by", "agent")
        self.assertIn("high risk", rejected.stderr)
        self.assertEqual(self.state()["tasks"][0]["status"], "review")
        self.ok("review", "T-001", "--pass", "--note", "人已确认权限矩阵与测试结果。", "--by", "human")
        self.assertEqual(self.state()["tasks"][0]["status"], "done")

    # ------------------------------------------------------------------
    # task gates
    # ------------------------------------------------------------------
    def test_acceptance_and_scope_required(self) -> None:
        no_accept = self.must_fail("add", "没有验收", "--allow", "src/**")
        self.assertIn("验收标准", no_accept.stderr)
        no_allow = self.must_fail("add", "没有范围", "--accept", "测试通过")
        self.assertIn("允许修改范围", no_allow.stderr)
        # The invalid calls did not consume an ID.
        self.assertIn("T-001", self.ok("add", "有验收和范围", "--accept", "测试通过", "--allow", "src/**").stdout)

    def test_dependency_and_single_active_task(self) -> None:
        self.add_unit_check()
        self.ok("add", "基础任务", "--accept", "完成", "--allow", "src/**")
        self.ok("add", "依赖任务", "--accept", "完成", "--allow", "src/**", "--depends", "T-001")
        self.ok("plan", "T-001", "--text", "方案一")
        self.ok("plan", "T-002", "--text", "方案二")
        blocked = self.must_fail("start", "T-002")
        self.assertIn("依赖尚未完成", blocked.stderr)
        self.ok("start", "T-001")
        active = self.must_fail("start", "T-002")
        self.assertIn("已有当前任务", active.stderr)

    def test_block_and_resume(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "先写实现。")
        self.ok("start", "T-001")
        self.ok("block", "T-001", "--reason", "等待用户确认接口字段。")
        self.assertIn("vh resume T-001", self.ok("next").stdout)
        self.assertIn("只有 doing", self.must_fail("verify", "T-001").stderr)
        self.ok("resume", "T-001")
        self.assertIn("PASS", self.ok("verify", "T-001").stdout)
        self.write_subtract()
        self.ok("verify", "T-001")

    def test_plan_cannot_be_rewritten_while_doing(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "初始方案")
        self.ok("start", "T-001")
        res = self.must_fail("plan", "T-001", "--text", "偷偷改方案")
        self.assertIn("不能重写计划", res.stderr)

    def test_amend_invalidates_verification_and_cancel_releases_active(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "初始方案")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        amended = self.ok(
            "amend",
            "T-001",
            "--accept",
            "减法函数返回正确结果",
            "--accept",
            "自动测试通过",
            "--accept",
            "新的验收标准",
            "--reason",
            "追加一项自动验收",
        )
        self.assertIn("已修改", amended.stdout)
        task = self.state()["tasks"][0]
        self.assertIsNone(task["last_verify"])
        self.assertEqual([item["text"] for item in task["acceptance"]], ["减法函数返回正确结果", "自动测试通过", "新的验收标准"])
        self.assertEqual(task["amendments"][-1]["by"], "agent")
        self.assertEqual(task["amendments"][-1]["reason"], "追加一项自动验收")
        before_acceptance = task["amendments"][-1]["before"]["acceptance"]
        self.assertEqual([item["text"] for item in before_acceptance], ["减法函数返回正确结果", "自动测试通过"])
        self.assertTrue(all(item["status"] == "pending" for item in before_acceptance))
        self.assertEqual(task["amendments"][-1]["after"]["acceptance"], task["acceptance"])
        self.assertIn("没有通过的验证", self.must_fail("submit", "T-001", "--summary", "旧验证").stderr)

        self.ok("cancel", "T-001", "--reason", "用户决定缩小项目范围。")
        state = self.state()
        self.assertIsNone(state["active_id"])
        self.assertEqual(state["tasks"][0]["status"], "cancelled")
        self.assertEqual(state["tasks"][0]["cancel_reason"], "用户决定缩小项目范围。")
        self.assertIn("取消", self.ok("list").stdout)

    # ------------------------------------------------------------------
    # initialization, path discovery, and check management
    # ------------------------------------------------------------------
    def test_init_is_idempotent_and_preserves_existing_agents_md(self) -> None:
        other = tempfile.TemporaryDirectory()
        self.addCleanup(other.cleanup)
        fresh = Path(other.name) / "fresh-project"
        fresh.mkdir()
        (fresh / "AGENTS.md").write_text("existing instructions\n", encoding="utf-8")
        res = self.ok("init", cwd=fresh)
        self.assertIn("已初始化", res.stdout)
        content = (fresh / "AGENTS.md").read_text(encoding="utf-8")
        self.assertTrue(content.startswith("existing instructions"))
        self.assertEqual(content.count("<!-- vibe-harness:begin -->"), 1)
        self.assertIn("Vibe Coding Harness", content)
        self.assertTrue((fresh / ".harness" / ".lock").exists())
        self.assertIn(".lock", (fresh / ".harness" / ".gitignore").read_text(encoding="utf-8"))
        self.assertTrue((fresh / ".harness" / "DECISIONS.md").is_file())
        res = self.ok("init", cwd=fresh)
        self.assertIn("已存在", res.stdout)
        self.assertEqual((fresh / "AGENTS.md").read_text(encoding="utf-8").count("<!-- vibe-harness:begin -->"), 1)
        # Re-running init also repairs a removed managed block without overwriting custom text.
        (fresh / "AGENTS.md").write_text("custom after init\n", encoding="utf-8")
        res = self.ok("init", cwd=fresh)
        self.assertIn("已同步 AGENTS.md", res.stdout)
        repaired = (fresh / "AGENTS.md").read_text(encoding="utf-8")
        self.assertTrue(repaired.startswith("custom after init"))
        self.assertEqual(repaired.count("<!-- vibe-harness:begin -->"), 1)

    def test_init_installs_tool_agnostic_protocol(self) -> None:
        protocol = self.root / ".harness" / "AGENT_PROTOCOL.md"
        self.assertTrue(protocol.is_file())
        text = protocol.read_text(encoding="utf-8")
        self.assertIn("通用 Agent 协议", text)
        self.assertIn("vh status", text)
        self.assertIn("vh verify", text)
        self.assertIn("DSH 全局技能只是可选的自动触发层", text)
        agent = (self.root / "AGENTS.md").read_text(encoding="utf-8")
        self.assertIn(".harness/AGENT_PROTOCOL.md", agent)
        config = json.loads((self.root / ".harness" / "config.json").read_text(encoding="utf-8"))
        self.assertEqual(config["protocol_version"], 4)
        doctor = self.ok("doctor")
        self.assertIn("protocol OK", doctor.stdout)
        # A generated protocol is refreshed by init when stale.
        protocol.write_text("old protocol\n", encoding="utf-8")
        self.ok("init")
        self.assertIn("# Vibe Coding Harness — 通用 Agent 协议", protocol.read_text(encoding="utf-8"))

    def test_concurrent_add_is_serialized_by_harness_lock(self) -> None:
        command = [
            sys.executable,
            str(VH),
            "-C",
            str(self.root),
            "add",
            "并发任务",
            "--accept",
            "完成",
            "--allow",
            "src/**",
        ]
        procs = [
            subprocess.Popen(command, cwd=str(self.root), text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            for _ in range(8)
        ]
        results = []
        for proc in procs:
            out, err = proc.communicate(timeout=30)
            results.append((proc.returncode, out, err))
        self.assertTrue(all(rc == 0 for rc, _, _ in results), msg=results)
        self.assertEqual([task["id"] for task in self.state()["tasks"]], [f"T-{i:03d}" for i in range(1, 9)])

    def test_init_updates_old_managed_block_and_keeps_outer_content(self) -> None:
        agents = self.root / "AGENTS.md"
        agents.write_text(
            "top line\n\n<!-- vibe-harness:begin -->\nOLD RULE\n<!-- vibe-harness:end -->\n\nbottom line\n",
            encoding="utf-8",
        )
        self.ok("init")
        content = agents.read_text(encoding="utf-8")
        self.assertNotIn("OLD RULE", content)
        self.assertIn("AGENT_PROTOCOL.md", content)
        self.assertTrue(content.startswith("top line"))
        self.assertIn("bottom line", content)
        self.assertEqual(content.count("<!-- vibe-harness:begin -->"), 1)

    def test_adapters_install_list_and_remove(self) -> None:
        self.add_task()
        before = self.ok("adapters", "list").stdout
        self.assertIn("未安装", before)
        self.assertIn("CLAUDE.md", before)
        claude = self.root / "CLAUDE.md"
        claude.write_text("my existing Claude rule\n", encoding="utf-8")
        installed = self.ok("adapters", "install", "claude", "cursor")
        self.assertIn("已追加 claude", installed.stdout)
        self.assertIn("已创建 cursor", installed.stdout)
        self.assertTrue(claude.read_text(encoding="utf-8").startswith("my existing Claude rule"))
        self.assertEqual(claude.read_text(encoding="utf-8").count("<!-- vibe-harness:begin -->"), 1)
        self.assertIn(".harness/AGENT_PROTOCOL.md", claude.read_text(encoding="utf-8"))
        cursor = self.root / ".cursor" / "rules" / "vibe-harness.mdc"
        cursor_text = cursor.read_text(encoding="utf-8")
        self.assertIn("alwaysApply: true", cursor_text)
        self.assertIn("<!-- vibe-harness:begin -->", cursor_text)
        listed = self.ok("adapters", "list").stdout
        self.assertGreaterEqual(listed.count("已安装"), 2)
        # Idempotent and preserves text the user appended outside the managed block.
        claude.write_text(claude.read_text(encoding="utf-8") + "\nmy extra note\n", encoding="utf-8")
        again = self.ok("adapters", "install", "claude", "cursor")
        self.assertIn("无变化 claude", again.stdout)
        self.assertIn("无变化 cursor", again.stdout)
        self.assertIn("my extra note", claude.read_text(encoding="utf-8"))
        removed = self.ok("adapters", "remove", "claude", "cursor")
        self.assertEqual(removed.stdout.count("已移除"), 2)
        self.assertNotIn("<!-- vibe-harness:begin -->", claude.read_text(encoding="utf-8"))
        self.assertIn("my existing Claude rule", claude.read_text(encoding="utf-8"))
        self.assertIn("my extra note", claude.read_text(encoding="utf-8"))
        self.assertFalse(cursor.exists())

    def test_rule_adapters_support_all_and_refuse_unmanaged_files(self) -> None:
        self.ok("adapters", "install", "all")
        for name, path in {
            "claude": "CLAUDE.md",
            "cursor": ".cursor/rules/vibe-harness.mdc",
            "copilot": ".github/copilot-instructions.md",
            "gemini": "GEMINI.md",
            "qoder": ".qoder/rules/vibe-harness.md",
        }.items():
            self.assertTrue((self.root / path).is_file(), msg=f"{name}: {path}")
        self.must_fail("adapters", "install", "no-such-tool")
        # Rule-file adapters own their path; never clobber an unknown file there.
        other = tempfile.TemporaryDirectory()
        self.addCleanup(other.cleanup)
        fresh = Path(other.name) / "fresh"
        fresh.mkdir()
        self.ok("init", cwd=fresh)
        for name, relative in (
            ("cursor", ".cursor/rules/vibe-harness.mdc"),
            ("qoder", ".qoder/rules/vibe-harness.md"),
        ):
            target = fresh / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("user-owned rule\n", encoding="utf-8")
            result = self.must_fail("adapters", "install", name, cwd=fresh)
            self.assertIn("不是 vh 管理的文件", result.stderr)
            self.assertEqual(target.read_text(encoding="utf-8"), "user-owned rule\n")

    def test_init_refreshes_managed_adapter_blocks(self) -> None:
        self.ok("adapters", "install", "claude", "cursor")
        claude = self.root / "CLAUDE.md"
        original = claude.read_text(encoding="utf-8")
        claude.write_text(
            original.replace(" 或 `.harness/archive/`", "") + "\nuser note\n", encoding="utf-8"
        )
        refreshed = self.ok("init").stdout
        self.assertIn("已同步已有适配器", refreshed)
        updated = claude.read_text(encoding="utf-8")
        self.assertIn(" 或 `.harness/archive/`", updated)
        self.assertIn("user note", updated)

    def test_qoder_rule_is_always_on_and_removable(self) -> None:
        installed = self.ok("adapters", "install", "qoder")
        self.assertIn("已创建 qoder", installed.stdout)
        rule = self.root / ".qoder" / "rules" / "vibe-harness.md"
        text = rule.read_text(encoding="utf-8")
        self.assertTrue(text.startswith("---\n"))
        self.assertIn("trigger: always_on", text)
        self.assertIn("description: Vibe Coding Harness", text)
        self.assertIn("<!-- vibe-harness:begin -->", text)
        self.assertIn(".harness/AGENT_PROTOCOL.md", text)
        again = self.ok("adapters", "install", "qoder")
        self.assertIn("无变化 qoder", again.stdout)
        self.assertIn("qoder", self.ok("adapters", "list").stdout)
        removed = self.ok("adapters", "remove", "qoder")
        self.assertIn("已移除", removed.stdout)
        self.assertFalse(rule.exists())

    def test_prompt_gives_portable_instructions_and_next_command(self) -> None:
        self.add_task()
        prompt = self.ok("prompt").stdout
        self.assertIn("AGENT_PROTOCOL.md", prompt)
        self.assertIn("vh plan T-001", prompt)
        self.assertNotIn("vibe-harness:protocol", prompt)
        full = self.ok("prompt", "--full").stdout
        self.assertIn("# Vibe Coding Harness — 通用 Agent 协议", full)
        self.assertIn("vibe-harness:protocol", full)

    def test_discovery_from_subdirectory_and_root_option(self) -> None:
        self.add_unit_check()
        self.add_task()
        # Commands can run from a nested directory.
        self.ok("plan", "T-001", "--text", "通过子目录也能找到 .harness。", cwd=self.root / "src")
        self.ok("start", "T-001", cwd=self.root / "src")
        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "子目录命令成功。", cwd=self.root / "src")
        # Explicit -C works even from a directory outside the project.
        elsewhere = self.root.parent
        shown = self.ok("-C", str(self.root), "show", "T-001", cwd=elsewhere)
        self.assertIn("待审阅", shown.stdout)

    def test_check_add_list_remove(self) -> None:
        res = self.ok("check", "list")
        self.assertIn("尚未配置", res.stdout)
        self.ok("check", "add", "--name", "one", "python3 -c 'print(1)'")
        self.must_fail("check", "add", "--name", "one", "python3 -c 'print(2)'")
        self.ok("check", "add", "--name", "two", "--timeout", "10", "python3 -c 'print(2)'")
        listed = self.ok("check", "list").stdout
        self.assertIn("one", listed)
        self.assertIn("two", listed)
        self.ok("check", "remove", "one")
        listed = self.ok("check", "list").stdout
        self.assertNotIn("1. one", listed)
        self.assertIn("two", listed)
        self.ok("check", "remove", "1")
        self.assertIn("尚未配置", self.ok("check", "list").stdout)

    def test_check_command_is_executed_and_logged(self) -> None:
        self.ok("check", "add", "--name", "echo", "printf 'hello-from-check\\n'")
        self.add_task()
        self.ok("plan", "T-001", "--text", "验证命令会被真实执行并记录。")
        self.ok("start", "T-001")
        result = self.ok("verify", "T-001")
        self.assertIn("hello-from-check", result.stdout)
        log = next((self.root / ".harness" / "runs").glob("*.log")).read_text(encoding="utf-8")
        self.assertIn("hello-from-check", log)

    def test_fail_fast_skips_rest_and_keep_going_runs_rest(self) -> None:
        self.ok("check", "add", "--name", "fails", "python3 -c 'import sys; sys.exit(3)'")
        self.ok("check", "add", "--name", "second", "printf 'second-ran\\n'")
        self.add_task()
        self.ok("plan", "T-001", "--text", "测试失败时的两种执行策略。")
        self.ok("start", "T-001")
        fast = self.must_fail("verify", "T-001")
        self.assertNotIn("second-ran", fast.stdout)
        self.assertEqual([c["returncode"] for c in self.state()["tasks"][0]["last_verify"]["checks"]], [3, 125])
        kept = self.must_fail("verify", "T-001", "--keep-going")
        self.assertIn("second-ran", kept.stdout)
        self.assertEqual([c["returncode"] for c in self.state()["tasks"][0]["last_verify"]["checks"]], [3, 0])

    def test_check_that_writes_outside_scope_fails_verification(self) -> None:
        self.ok(
            "check",
            "add",
            "--name",
            "side-effect",
            "python3 -c 'from pathlib import Path; Path(\"outside.txt\").write_text(\"x\")'",
        )
        self.add_task(allow=("src/**",))
        self.ok("plan", "T-001", "--text", "检查阶段的范围也要被强制。")
        self.ok("start", "T-001")
        result = self.must_fail("verify", "T-001")
        self.assertIn("检查执行后出现范围外改动", result.stdout)
        task = self.state()["tasks"][0]
        self.assertFalse(task["last_verify"]["ok"])
        self.assertEqual(task["last_verify"]["changed_files"], ["outside.txt"])
        run = json.loads(next((self.root / ".harness" / "runs").glob("T-001-*.json")).read_text(encoding="utf-8"))
        self.assertEqual(run["scope_violations"], ["outside.txt"])

    # ------------------------------------------------------------------
    # v0.3 evidence, acceptance, and amend gates
    # ------------------------------------------------------------------
    def test_review_rechecks_tree_digest_after_submit(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "已验证。")
        app = self.root / "src" / "app.py"
        app.write_text(app.read_text(encoding="utf-8") + "\n# changed after submit\n", encoding="utf-8")
        rejected = self.must_fail("review", "T-001", "--pass", "--note", "通过", "--by", "agent")
        self.assertIn("验证结果已过期", rejected.stderr)
        self.assertEqual(self.state()["tasks"][0]["status"], "review")

        self.ok("review", "T-001", "--request-changes", "--note", "代码在提交后又有改动，重新验证。")
        self.assertIsNone(self.state()["tasks"][0]["last_verify"])
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "重新验证。")
        self.ok("review", "T-001", "--pass", "--note", "当前树已验证，通过。", "--by", "agent")
        self.assertEqual(self.state()["tasks"][0]["status"], "done")

    def test_verify_rejects_files_changed_by_check_even_if_allowed(self) -> None:
        self.ok(
            "check",
            "add",
            "--name",
            "mutating-check",
            "python3 -c 'from pathlib import Path; Path(\"src/generated.txt\").write_text(\"x\")'",
        )
        self.add_task(allow=("src/**",))
        self.ok("plan", "T-001", "--text", "检查只能读；即使写入允许路径也不能签认最终树。")
        self.ok("start", "T-001")
        rejected = self.must_fail("verify", "T-001")
        self.assertIn("检查执行期间文件发生了变化", rejected.stdout)
        task = self.state()["tasks"][0]
        self.assertFalse(task["last_verify"]["ok"])
        self.assertFalse(task["last_verify"]["checks_stable"])
        run = json.loads(next((self.root / ".harness" / "runs").glob("T-001-*.json")).read_text(encoding="utf-8"))
        self.assertFalse(run["ok"])
        self.assertEqual(run["files_changed_during_checks"], ["src/generated.txt"])

    def test_harness_design_changes_are_in_scope_and_can_be_authorized(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法并更新设计说明。")
        self.ok("start", "T-001")
        self.write_subtract()
        design = self.root / ".harness" / "DESIGN.md"
        design.write_text(design.read_text(encoding="utf-8") + "\n新增的架构约束。\n", encoding="utf-8")
        rejected = self.must_fail("verify", "T-001")
        self.assertIn("范围检查失败", rejected.stdout)
        self.assertIn(".harness/DESIGN.md", rejected.stdout)
        self.assertEqual(self.state()["tasks"][0]["last_verify"]["scope_violations"], [".harness/DESIGN.md"])

        self.ok(
            "amend",
            "T-001",
            "--allow",
            "src/**",
            "--allow",
            "tests/**",
            "--allow",
            ".harness/DESIGN.md",
            "--by",
            "human",
            "--reason",
            "本任务包含已评审的设计文档更新",
        )
        self.ok("verify", "T-001")

    def test_decisions_year_archives_are_part_of_the_snapshot(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        self.write_subtract()
        archive = self.root / ".harness" / "decisions" / "2025.md"
        archive.parent.mkdir()
        archive.write_text("# 2025 decisions\n", encoding="utf-8")
        rejected = self.must_fail("verify", "T-001")
        self.assertIn(".harness/decisions/2025.md", rejected.stdout)

    def test_status_and_start_warn_when_a_hot_document_exceeds_budget(self) -> None:
        self.add_unit_check()
        design = self.root / ".harness" / "DESIGN.md"
        design.write_text(design.read_text(encoding="utf-8") + "\n" + "x" * 8001, encoding="utf-8")
        self.add_task()
        self.assertIn("WARN: .harness/DESIGN.md", self.ok("status").stdout)
        self.ok("plan", "T-001", "--text", "实现减法。")
        started = self.ok("start", "T-001").stdout
        self.assertIn("WARN: .harness/DESIGN.md", started)

    def test_check_contract_is_locked_and_add_only_strengthens(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        rejected = self.must_fail("check", "remove", "test")
        self.assertIn("不能移除检查命令", rejected.stderr)
        self.ok("check", "add", "--name", "extra", "--timeout", "10", "true")
        task = self.state()["tasks"][0]
        self.assertIsNone(task["last_verify"])
        self.assertEqual([item["name"] for item in task["check_contract"]], ["test"])
        self.assertEqual(
            [item["name"] for item in json.loads((self.root / ".harness" / "config.json").read_text(encoding="utf-8"))["checks"]],
            ["test", "extra"],
        )

        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "验证通过。")
        self.must_fail("check", "remove", "test")
        self.must_fail("check", "add", "--name", "third", "true")
        config = json.loads((self.root / ".harness" / "config.json").read_text(encoding="utf-8"))
        self.assertEqual([item["name"] for item in config["checks"]], ["test", "extra"])

    def test_check_config_tampering_invalidates_verify(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        config_path = self.root / ".harness" / "config.json"
        original = config_path.read_text(encoding="utf-8")
        config = json.loads(original)
        config["checks"][0]["command"] = "true"
        config_path.write_text(json.dumps(config, ensure_ascii=False, indent=2), encoding="utf-8")
        rejected = self.must_fail("submit", "T-001", "--summary", "验证通过。")
        self.assertIn("检查配置在验证之后改变了", rejected.stderr)

        config_path.write_text(original, encoding="utf-8")
        self.ok("submit", "T-001", "--summary", "验证通过。")
        config_path.write_text(json.dumps(config, ensure_ascii=False, indent=2), encoding="utf-8")
        rejected = self.must_fail("review", "T-001", "--pass", "--note", "通过", "--by", "agent")
        self.assertIn("检查配置在验证之后改变了", rejected.stderr)
        self.assertEqual(self.state()["tasks"][0]["status"], "review")

    def test_amend_guards_and_audit_history(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("amend", "T-001", "--risk", "high", "--reason", "开工前标记高风险")
        self.ok("plan", "T-001", "--text", "实现减法并准备真机验证。")
        self.ok("start", "T-001")

        rejected = self.must_fail("amend", "T-001", "--risk", "normal", "--reason", "想省掉人审")
        self.assertIn("high risk", rejected.stderr)
        rejected = self.must_fail(
            "amend", "T-001", "--accept", "减法函数返回正确结果", "--reason", "删除自动测试验收"
        )
        self.assertIn("不能由 Agent 删除或改写验收标准", rejected.stderr)
        rejected = self.must_fail("amend", "T-001", "--allow", "src/**", "--reason", "缩小范围")
        self.assertIn("允许范围", rejected.stderr)

        self.ok(
            "amend",
            "T-001",
            "--accept",
            "减法函数返回正确结果",
            "--accept",
            "自动测试通过",
            "--accept",
            "新增的可验证标准",
            "--reason",
            "只追加新的验收标准",
        )
        self.ok(
            "amend",
            "T-001",
            "--allow",
            "src/**",
            "--allow",
            "tests/**",
            "--allow",
            ".harness/DESIGN.md",
            "--by",
            "human",
            "--reason",
            "设计说明也在本任务范围内",
        )
        self.ok("amend", "T-001", "--risk", "normal", "--by", "human", "--reason", "人已确认风险可接受")
        task = self.state()["tasks"][0]
        self.assertEqual(task["acceptance"][-1]["text"], "新增的可验证标准")
        amendments = task["amendments"]
        last_risk = [item for item in amendments if item["fields"] == ["risk"]][-1]
        self.assertEqual(last_risk["by"], "human")
        self.assertEqual(last_risk["reason"], "人已确认风险可接受")
        self.assertEqual(last_risk["before"], {"risk": "high"})
        self.assertEqual(last_risk["after"], {"risk": "normal"})
        allowed_change = [item for item in amendments if item["fields"] == ["allowed_paths"]][-1]
        self.assertEqual(allowed_change["before"]["allowed_paths"], ["src/**", "tests/**"])
        self.assertIn(".harness/DESIGN.md", allowed_change["after"]["allowed_paths"])

    def test_dependency_cycle_is_rejected_and_doctor_reports_it(self) -> None:
        self.ok("add", "任务 A", "--accept", "完成", "--allow", "src/**")
        self.ok("add", "任务 B", "--accept", "完成", "--allow", "src/**", "--depends", "T-001")
        rejected = self.must_fail("amend", "T-001", "--depends", "T-002", "--reason", "形成循环")
        self.assertIn("依赖关系形成了环", rejected.stderr)
        self.assertEqual(self.state()["tasks"][0]["depends_on"], [])

        state = self.state()
        state["tasks"][0]["depends_on"] = ["T-002"]
        (self.root / ".harness" / "state.json").write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
        doctor = self.must_fail("doctor")
        self.assertIn("任务依赖成环", doctor.stdout)

    def test_manual_acceptance_confirmation_and_evidence_digest(self) -> None:
        self.add_unit_check()
        self.add_task(manual=("在目标真机上确认导出结果",))
        self.ok("plan", "T-001", "--text", "实现减法，并保留真机人工验收。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        shown = self.ok("show", "T-001").stdout
        self.assertIn("[A3]", shown)
        self.assertIn("人工 / 待确认", shown)

        rejected = self.must_fail("confirm", "T-001", "A3", "--by", "agent", "--note", "假装验过")
        self.assertIn("只能由真实的人确认", rejected.stderr)
        rejected = self.must_fail("confirm", "T-001", "A1", "--by", "human", "--note", "自动项无需确认")
        self.assertIn("是自动验收项", rejected.stderr)
        self.ok("confirm", "T-001", "A3", "--by", "human", "--note", "第一版已在真机验证")
        manual = self.state()["tasks"][0]["acceptance"][2]
        self.assertEqual(manual["status"], "satisfied")
        self.assertEqual(manual["confirmed_by"], "human")
        self.assertEqual(manual["evidence_digest"], self.state()["tasks"][0]["last_verify"]["tree_digest"])

        app = self.root / "src" / "app.py"
        app.write_text(app.read_text(encoding="utf-8") + "\n# revised after human confirmation\n", encoding="utf-8")
        rejected = self.must_fail("confirm", "T-001", "A3", "--by", "human", "--note", "旧版本确认")
        self.assertIn("验证结果已过期", rejected.stderr)
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "重新验证一版。")
        rejected = self.must_fail("review", "T-001", "--pass", "--by", "agent", "--note", "通过")
        self.assertIn("人工验收项", rejected.stderr)

        self.ok("confirm", "T-001", "A3", "--by", "human", "--note", "新版已在真机验证")
        self.ok("review", "T-001", "--request-changes", "--note", "补充边界说明后再完成")
        task = self.state()["tasks"][0]
        self.assertIsNone(task["last_verify"])
        self.assertEqual(task["acceptance"][2]["status"], "pending")
        self.assertIsNone(task["acceptance"][2]["evidence_digest"])

        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "已补充边界说明。")
        rejected = self.must_fail("review", "T-001", "--pass", "--by", "agent", "--note", "通过")
        self.assertIn("人工验收项", rejected.stderr)
        self.ok("confirm", "T-001", "A3", "--by", "human", "--note", "最终版本已人工验收")
        self.ok("review", "T-001", "--pass", "--by", "agent", "--note", "复核通过")
        task = self.state()["tasks"][0]
        self.assertEqual(task["status"], "done")
        self.assertEqual(task["acceptance"][2]["confirmed_by"], "human")
        self.assertEqual(task["acceptance"][2]["evidence_digest"], task["last_verify"]["tree_digest"])
        self.assertEqual(task["reviewed_digest"], task["last_verify"]["tree_digest"])
        self.assertEqual(task["reviews"][-1]["tree_digest"], task["last_verify"]["tree_digest"])
        self.assertTrue(all(item["status"] == "satisfied" for item in task["acceptance"]))
        self.assertEqual(task["acceptance"][0]["confirmed_by"], "agent")

    def test_schema1_acceptance_migration_and_legacy_verify_digest(self) -> None:
        self.add_unit_check()
        self.add_task()
        state = self.state()
        state["schema"] = 1
        task = state["tasks"][0]
        task["acceptance"] = ["旧验收一", "旧验收二"]
        for key in ("amendments", "submitted_digest", "reviewed_digest", "check_contract"):
            task.pop(key, None)
        (self.root / ".harness" / "state.json").write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
        self.assertIn("[A1]", self.ok("show", "T-001").stdout)
        self.ok("init")
        migrated = self.state()
        self.assertEqual(migrated["schema"], 3)
        task = migrated["tasks"][0]
        self.assertEqual([item["id"] for item in task["acceptance"]], ["A1", "A2"])
        self.assertEqual([item["text"] for item in task["acceptance"]], ["旧验收一", "旧验收二"])
        self.assertFalse(task["acceptance"][0]["manual"])
        self.assertEqual(task["acceptance"][0]["status"], "pending")
        self.assertEqual(task["amendments"], [])
        self.assertIsNone(task["submitted_digest"])

        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "验证通过。")
        state = self.state()
        del state["tasks"][0]["last_verify"]["checks_digest"]
        (self.root / ".harness" / "state.json").write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
        rejected = self.must_fail("review", "T-001", "--pass", "--note", "通过", "--by", "agent")
        self.assertIn("旧版 vh", rejected.stderr)
        self.assertIn("旧版 vh", self.must_fail("doctor").stdout)
        self.ok("review", "T-001", "--request-changes", "--note", "旧证据无法复核，重新验证。")
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "新证据。")
        self.ok("review", "T-001", "--pass", "--note", "当前证据通过。", "--by", "agent")

    def test_tasks_md_keeps_only_recent_done_summary(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "验证通过。")
        self.ok("review", "T-001", "--pass", "--note", "通过", "--by", "agent")
        state = self.state()
        base = state["tasks"][0]
        state["tasks"] = []
        for index in range(1, 13):
            task = json.loads(json.dumps(base))
            task["id"] = f"T-{index:03d}"
            task["title"] = f"完成项 {index}"
            state["tasks"].append(task)
        state["next_id"] = 13
        state["active_id"] = None
        (self.root / ".harness" / "state.json").write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
        self.ok("init")
        text = (self.root / ".harness" / "TASKS.md").read_text(encoding="utf-8")
        self.assertIn("仅最近 10 个", text)
        self.assertIn("更早的 2 个", text)
        self.assertNotIn("**T-002**", text)
        self.assertIn("**T-003**", text)
        self.assertIn("**T-012**", text)

    def test_task_archive_keeps_hot_state_bounded_and_queryable(self) -> None:
        self.add_unit_check()
        self.add_task()
        state = self.state()
        base = state["tasks"][0]
        state["tasks"] = []
        for index in range(1, 26):
            task = json.loads(json.dumps(base))
            task["id"] = f"T-{index:03d}"
            task["title"] = f"完成项 {index}"
            task["status"] = "done"
            task["completed_at"] = f"2026-01-{index:02d}T00:00:00+00:00"
            task["updated_at"] = task["completed_at"]
            for item in task["acceptance"]:
                item["status"] = "satisfied"
            state["tasks"].append(task)
        state["next_id"] = 26
        state["active_id"] = None
        (self.root / ".harness" / "state.json").write_text(
            json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8"
        )

        preview = self.ok("gc").stdout
        self.assertIn("5 个终态任务", preview)
        self.assertEqual(len(self.state()["tasks"]), 25)

        applied = self.ok("gc", "--apply").stdout
        self.assertIn("归档终态任务：5", applied)
        hot = self.state()
        self.assertEqual(len(hot["tasks"]), 20)
        self.assertNotIn("T-001", {task["id"] for task in hot["tasks"]})
        self.assertIn("T-025", {task["id"] for task in hot["tasks"]})
        archived = self.root / ".harness" / "archive" / "tasks"
        self.assertEqual(len(list(archived.glob("*.json"))), 5)
        record = json.loads((archived / "T-001.json").read_text(encoding="utf-8"))
        self.assertEqual(record["archive_schema"], 1)
        self.assertEqual(record["task"]["id"], "T-001")

        shown = self.ok("show", "T-001").stdout
        self.assertIn("归档任务", shown)
        self.assertIn("完成项 1", shown)
        listed = self.ok("list", "--all").stdout
        self.assertIn("T-001", listed)
        self.assertIn("归档任务", listed)
        listed_json = json.loads(self.ok("list", "--all", "--json").stdout)
        archived_json = next(item for item in listed_json if item["id"] == "T-001")
        self.assertTrue(archived_json["_archive"]["path"].endswith("archive/tasks/T-001.json"))
        self.assertNotIn("T-001", self.ok("list").stdout)

        stale = self.state()
        stale["next_id"] = 1
        (self.root / ".harness" / "state.json").write_text(
            json.dumps(stale, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        added = self.ok(
            "add", "依赖归档任务", "--accept", "可以启动", "--allow", "src/**",
            "--depends", "T-001",
        ).stdout
        self.assertIn("T-026", added)
        self.ok("plan", "T-026", "--text", "验证可以读取归档中的已完成依赖。")
        self.ok("start", "T-026")
        self.ok("doctor")
        archive_path = archived / "T-001.json"
        original_record = archive_path.read_text(encoding="utf-8")
        broken = json.loads(original_record)
        del broken["task"]["title"]
        archive_path.write_text(json.dumps(broken, ensure_ascii=False, indent=2), encoding="utf-8")
        broken_doctor = self.must_fail("doctor")
        self.assertIn("任务归档损坏", broken_doctor.stdout)
        broken_show = self.must_fail("show", "T-001")
        self.assertIn("任务归档损坏", broken_show.stderr)
        self.assertNotIn("Traceback", broken_show.stderr)
        archive_path.write_text(original_record, encoding="utf-8")
        bad_gzip = self.root / ".harness" / "archive" / "snapshots" / "T-001.json.gz"
        bad_gzip.parent.mkdir(parents=True, exist_ok=True)
        bad_gzip.write_bytes(b"not a gzip")
        bad_gzip_doctor = self.must_fail("doctor")
        self.assertIn("压缩归档校验失败", bad_gzip_doctor.stdout)

    def test_protected_terminal_task_uses_hot_slot_until_dependency_closes(self) -> None:
        self.add_unit_check()
        self.add_task()
        state = self.state()
        base = state["tasks"][0]
        state["tasks"] = []
        for index in range(1, 26):
            task = json.loads(json.dumps(base))
            task["id"] = f"T-{index:03d}"
            task["title"] = f"完成项 {index}"
            task["status"] = "done"
            task["completed_at"] = f"2026-01-{index:02d}T00:00:00+00:00"
            task["updated_at"] = task["completed_at"]
            for item in task["acceptance"]:
                item["status"] = "satisfied"
            state["tasks"].append(task)
        waiting = json.loads(json.dumps(base))
        waiting.update(
            id="T-026",
            title="等待依赖",
            status="todo",
            depends_on=["T-001"],
            plan=None,
        )
        state["tasks"].append(waiting)
        state["next_id"] = 27
        state["active_id"] = None
        (self.root / ".harness" / "state.json").write_text(
            json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8"
        )

        self.ok("gc", "--apply")
        hot_ids = {task["id"] for task in self.state()["tasks"]}
        self.assertIn("T-001", hot_ids)
        self.assertNotIn("T-002", hot_ids)
        archived = self.root / ".harness" / "archive" / "tasks"
        self.assertEqual(
            {path.stem for path in archived.glob("*.json")},
            {"T-002", "T-003", "T-004", "T-005", "T-006"},
        )
        self.assertEqual(len(hot_ids), 21)
        self.assertIn(
            "T-001",
            {task["id"] for task in self.state()["tasks"] if task["status"] == "done"},
        )

        self.ok("plan", "T-026", "--text", "只启动再取消，用来解除归档保护。")
        self.ok("start", "T-026")
        self.ok("cancel", "T-026", "--reason", "解除对旧终态任务的依赖。")
        final_ids = {task["id"] for task in self.state()["tasks"]}
        self.assertNotIn("T-001", final_ids)
        self.assertIn("T-026", final_ids)
        self.assertEqual(len(final_ids), 20)

    def test_history_archive_keeps_recent_events_and_supports_log_all(self) -> None:
        state = self.state()
        state["history"] = [
            {
                "id": f"h-{index:04d}",
                "at": "2026-01-01T00:00:00+00:00",
                "event": "history-test",
                "task": None,
                "detail": f"ancient-{index}",
            }
            for index in range(250)
        ]
        (self.root / ".harness" / "state.json").write_text(
            json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8"
        )

        preview = self.ok("gc").stdout
        self.assertIn("50 条事件", preview)
        self.assertEqual(len(self.state()["history"]), 250)
        self.ok("gc", "--apply")
        self.assertEqual(len(self.state()["history"]), 200)
        history_files = list((self.root / ".harness" / "archive" / "history").glob("*.jsonl"))
        self.assertEqual(len(history_files), 1)
        archived_text = history_files[0].read_text(encoding="utf-8")
        self.assertIn("ancient-0", archived_text)
        self.assertIn("ancient-49", archived_text)
        self.assertNotIn("ancient-249", archived_text)
        all_output = self.ok("log", "--all").stdout
        self.assertIn("ancient-0", all_output)
        self.assertIn("ancient-249", all_output)
        recent_output = self.ok("log").stdout
        self.assertNotIn("ancient-0", recent_output)
        self.assertIn("ancient-249", recent_output)

    def test_terminal_snapshot_and_old_runs_are_gc_archived_then_purged(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "验证通过。")
        self.ok("review", "T-001", "--pass", "--note", "通过", "--by", "agent")

        harness = self.root / ".harness"
        self.assertFalse((harness / "snapshots" / "T-001.json").exists())
        archived_snapshot = harness / "archive" / "snapshots" / "T-001.json.gz"
        self.assertTrue(archived_snapshot.is_file())
        self.assertIn("src/app.py", gzip.decompress(archived_snapshot.read_bytes()).decode("utf-8"))

        runs = harness / "runs"
        for path in runs.iterdir():
            if path.is_file():
                path.unlink()
        for index in range(1, 22):
            run_id = f"T-001-202601{index:02d}-000000-ab{index:02d}"
            (runs / f"{run_id}.json").write_text('{"task": "T-001"}\n', encoding="utf-8")
            (runs / f"{run_id}.log").write_text(f"log {index}\n", encoding="utf-8")

        preview = self.ok("gc").stdout
        self.assertIn("2 个旧文件将压缩", preview)
        self.assertEqual(len(list(runs.glob("*.json"))), 21)
        overlap = self.ok("gc", "--purge-runs-before", "2026-01-02").stdout
        self.assertIn("运行记录：0 个旧文件将压缩", overlap)
        self.assertIn("永久清理：2 个运行文件", overlap)
        self.ok("gc", "--apply")
        self.assertEqual(len(list(runs.glob("*.json"))), 20)
        self.assertFalse((runs / "T-001-20260101-000000-ab01.json").exists())
        archived_runs = harness / "archive" / "runs" / "T-001"
        old_json = archived_runs / "T-001-20260101-000000-ab01.json.gz"
        old_log = archived_runs / "T-001-20260101-000000-ab01.log.gz"
        self.assertEqual(json.loads(gzip.decompress(old_json.read_bytes()))["task"], "T-001")
        self.assertEqual(gzip.decompress(old_log.read_bytes()), b"log 1\n")

        purge_preview = self.ok("gc", "--purge-runs-before", "2026-01-02").stdout
        self.assertIn("永久清理：2 个运行文件", purge_preview)
        self.assertTrue(old_json.exists())
        self.ok("gc", "--purge-runs-before", "2026-01-02", "--apply")
        self.assertFalse(old_json.exists())
        self.assertFalse(old_log.exists())
        self.assertTrue(archived_snapshot.is_file())

    def test_failed_state_commit_keeps_snapshot_for_review_retry(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        self.ok("start", "T-001")
        self.write_subtract()
        self.ok("verify", "T-001")
        self.ok("submit", "T-001", "--summary", "验证通过。")
        harness = self.root / ".harness"
        (harness / "archive" / "snapshots").mkdir(parents=True, exist_ok=True)
        os.chmod(harness, 0o555)
        try:
            self.must_fail(
                "review", "T-001", "--pass", "--note", "尝试完成", "--by", "agent"
            )
        finally:
            os.chmod(harness, 0o755)
        state = self.state()
        self.assertEqual(state["tasks"][0]["status"], "review")
        self.assertTrue((harness / "snapshots" / "T-001.json").is_file())
        self.ok(
            "review", "T-001", "--request-changes", "--note", "模拟写入失败后重新验证。"
        )
        self.ok("verify", "T-001")

    def test_schema2_state_upgrades_to_schema3_history_ids(self) -> None:
        state = self.state()
        state["schema"] = 2
        for entry in state["history"]:
            entry.pop("id", None)
        (self.root / ".harness" / "state.json").write_text(
            json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        config_path = self.root / ".harness" / "config.json"
        config = json.loads(config_path.read_text(encoding="utf-8"))
        config["protocol_version"] = 3
        config["tool_version"] = "0.3.0"
        config_path.write_text(json.dumps(config, ensure_ascii=False, indent=2), encoding="utf-8")
        refused = self.must_fail("add", "旧状态升级", "--accept", "可以启动", "--allow", "src/**")
        self.assertIn("先运行 `vh init`", refused.stderr)
        self.assertEqual(self.state()["schema"], 2)
        self.ok("list")
        self.ok("init")
        migrated = self.state()
        self.assertEqual(migrated["schema"], 3)
        self.assertTrue(all(entry.get("id") for entry in migrated["history"]))
        self.assertNotIn("_loaded_old_schema", migrated)
        self.assertEqual(json.loads(config_path.read_text(encoding="utf-8"))["protocol_version"], 4)

    def test_old_schema_write_guard_runs_before_any_side_effect(self) -> None:
        self.add_unit_check()
        self.add_task()
        self.ok("plan", "T-001", "--text", "实现减法。")
        state_path = self.root / ".harness" / "state.json"
        config_path = self.root / ".harness" / "config.json"
        planned_state = state_path.read_text(encoding="utf-8")
        current_config = config_path.read_text(encoding="utf-8")

        def make_old() -> None:
            state = json.loads(state_path.read_text(encoding="utf-8"))
            state["schema"] = 2
            state_path.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
            config = json.loads(config_path.read_text(encoding="utf-8"))
            config["protocol_version"] = 3
            config["tool_version"] = "0.3.0"
            config_path.write_text(json.dumps(config, ensure_ascii=False, indent=2), encoding="utf-8")

        def harness_files() -> dict[str, bytes]:
            base = self.root / ".harness"
            return {
                path.relative_to(base).as_posix(): path.read_bytes()
                for path in base.rglob("*")
                if path.is_file() and path.name != ".lock"
            }

        make_old()
        baseline = harness_files()
        for command in (
            ("add", "被拦截", "--accept", "不写入", "--allow", "src/**"),
            ("plan", "T-001", "--text", "不应改写方案。"),
            ("start", "T-001"),
            ("check", "add", "--name", "extra", "true"),
            ("gc", "--purge-runs-before", "2020-01-01", "--apply"),
            ("adapters", "install", "claude"),
        ):
            result = self.must_fail(*command)
            self.assertIn("先运行 `vh init`", result.stderr, msg=command)
            self.assertEqual(harness_files(), baseline, msg=command)
        self.assertFalse((self.root / "CLAUDE.md").exists())

        state_path.write_text(planned_state, encoding="utf-8")
        config_path.write_text(current_config, encoding="utf-8")
        self.ok("start", "T-001")
        self.write_subtract()
        (self.root / ".harness" / "runs" / "T-001-20200101-000000-dead.json").write_text("{}", encoding="utf-8")
        (self.root / ".harness" / "runs" / "T-001-20200101-000000-dead.log").write_text("old", encoding="utf-8")
        archived = self.root / ".harness" / "archive" / "runs" / "T-001"
        archived.mkdir(parents=True, exist_ok=True)
        (archived / "T-001-20191231-000000-old.log.gz").write_bytes(gzip.compress(b"old"))
        make_old()
        baseline = harness_files()
        for command in (
            ("verify", "T-001"),
            ("check", "add", "--name", "extra", "true"),
            ("gc", "--purge-runs-before", "2020-01-01", "--apply"),
        ):
            result = self.must_fail(*command)
            self.assertIn("先运行 `vh init`", result.stderr, msg=command)
            self.assertEqual(harness_files(), baseline, msg=command)
        self.assertTrue((self.root / ".harness" / "snapshots" / "T-001.json").is_file())

    def test_git_repository_snapshot(self) -> None:
        other = tempfile.TemporaryDirectory()
        self.addCleanup(other.cleanup)
        repo = Path(other.name) / "git-demo"
        repo.mkdir()
        (repo / "app.py").write_text("x = 1\n", encoding="utf-8")
        subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
        subprocess.run(["git", "add", "app.py"], cwd=repo, check=True)
        subprocess.run(
            ["git", "-c", "user.name=vh-test", "-c", "user.email=vh@example.invalid", "commit", "-qm", "initial"],
            cwd=repo,
            check=True,
        )
        self.ok("init", cwd=repo)
        self.ok("check", "add", "--name", "test", "python3 -c 'import sys; sys.exit(0)'", cwd=repo)
        self.ok("add", "改 app", "--accept", "可导入", "--allow", "app.py", cwd=repo)
        self.ok("plan", "T-001", "--text", "修改 app.py。", cwd=repo)
        self.ok("start", "T-001", cwd=repo)
        (repo / "app.py").write_text("x = 2\n", encoding="utf-8")
        self.ok("verify", "T-001", cwd=repo)
        state = json.loads((repo / ".harness" / "state.json").read_text(encoding="utf-8"))
        self.assertTrue(state["tasks"][0]["last_verify"]["ok"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
