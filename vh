#!/usr/bin/env python3
"""vh — a small, file-backed harness for AI-assisted coding.

The harness is deliberately dependency-free.  Its state is plain JSON and
Markdown inside the target repository's .harness directory.
"""

from __future__ import annotations

import argparse
import datetime as _dt
import fnmatch
import gzip
import hashlib
import json
import os
import re
import secrets
import signal
import shutil
import subprocess
import sys
import time
import zlib
from contextlib import contextmanager
from pathlib import Path
from typing import Any


TOOL_VERSION = "0.4.0"
PROTOCOL_VERSION = 4
STATE_SCHEMA = 3
HARNESS = ".harness"
CONFIG = "config.json"
STATE = "state.json"
DESIGN = "DESIGN.md"
TASKS = "TASKS.md"
RUNBOOK = "RUNBOOK.md"
PROTOCOL = "AGENT_PROTOCOL.md"
DECISIONS = "DECISIONS.md"
SCOPE_DOCS = (PROTOCOL, DESIGN, RUNBOOK, DECISIONS)
ARCHIVE = "archive"
ARCHIVE_TASKS = "tasks"
ARCHIVE_HISTORY = "history"
ARCHIVE_RUNS = "runs"
ARCHIVE_SNAPSHOTS = "snapshots"
# These are "read every round" documents.  DECISIONS.md is a reference archive
# and is intentionally not part of this budget.
DOC_BUDGETS = {DESIGN: 8000, RUNBOOK: 6000}
TASKS_RECENT_DONE = 10
# Retention defaults.  The hot state keeps a bounded working set; full task
# records and event history move to the on-demand archive.
HOT_TERMINAL_TASKS = 20
HOT_HISTORY_EVENTS = 200
KEEP_RUNS_PER_TASK = 20
MAX_CHECK_OUTPUT = 8_000_000

STATUS_LABELS = {
    "todo": "待规划",
    "planned": "已规划",
    "doing": "进行中",
    "review": "待审阅",
    "blocked": "已阻塞",
    "done": "已完成",
    "cancelled": "已取消",
}
STATUS_ORDER = {"doing": 0, "review": 1, "planned": 2, "todo": 3, "blocked": 4, "done": 5, "cancelled": 6}
TERMINAL_STATUSES = ("done", "cancelled")

PRUNE_DIRS = {
    ".git",
    HARNESS,
    "node_modules",
    "__pycache__",
    ".venv",
    "venv",
    ".mypy_cache",
    ".pytest_cache",
    ".ruff_cache",
    ".next",
    ".nuxt",
    "dist",
    "build",
    "coverage",
    ".idea",
    ".vscode",
}


class VHError(Exception):
    """An expected error with a message that is safe to show the user."""


class HelpFormatter(argparse.RawDescriptionHelpFormatter):
    pass


def now_iso() -> str:
    return _dt.datetime.now().astimezone().isoformat(timespec="seconds")


def eprint(message: str) -> None:
    print(message, file=sys.stderr)


def hpath(root: Path, name: str) -> Path:
    return root / HARNESS / name


def atomic_write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.replace(tmp, path)


@contextmanager
def harness_lock(root: Path):
    """Serialize read-modify-write commands across processes.

    The lock file only carries an OS advisory lock, so an agent crash releases
    it automatically.  POSIX uses flock; Windows uses msvcrt.locking.
    """
    lock_path = hpath(root, ".lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    handle = lock_path.open("a+b")
    lock_mode = None
    try:
        try:
            import fcntl

            fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
            lock_mode = "fcntl"
        except ImportError:
            import msvcrt

            handle.write(b"\0")
            handle.flush()
            handle.seek(0)
            while True:
                try:
                    msvcrt.locking(handle.fileno(), msvcrt.LK_LOCK, 1)
                    break
                except OSError:
                    time.sleep(0.05)
            lock_mode = "msvcrt"
        yield
    finally:
        if lock_mode == "fcntl":
            import fcntl

            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        elif lock_mode == "msvcrt":
            import msvcrt

            handle.seek(0)
            msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
        handle.close()


def write_json(path: Path, value: Any) -> None:
    atomic_write(path, json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def read_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise VHError(f"文件不存在：{path}") from exc
    except (OSError, ValueError) as exc:
        raise VHError(f"无法读取 {path}：{exc}") from exc


def atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_bytes(data)
    os.replace(tmp, path)


def archive_path(root: Path, *parts: str) -> Path:
    return hpath(root, ARCHIVE).joinpath(*parts)


def gzip_bytes(data: bytes) -> bytes:
    return gzip.compress(data, mtime=0)


def read_gzip(path: Path) -> bytes:
    try:
        return gzip.decompress(path.read_bytes())
    except (OSError, EOFError, zlib.error) as exc:
        raise VHError(f"无法读取压缩归档 {path}：{exc}") from exc


def validate_gzip_archive(path: Path, *, snapshot: bool = False) -> None:
    data = read_gzip(path)
    if not snapshot:
        return
    try:
        value = json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise VHError(f"快照压缩归档不是有效 JSON：{path}：{exc}") from exc
    if not isinstance(value, dict):
        raise VHError(f"快照压缩归档不是 JSON 对象：{path}")


def archive_file_gzip(source: Path, destination: Path, *, unlink_source: bool = True) -> bool:
    """Copy one runtime file into a gzip archive, idempotently."""
    data = source.read_bytes()
    if destination.exists():
        if read_gzip(destination) != data:
            raise VHError(f"归档目标已存在且内容不同：{destination}")
    else:
        atomic_write_bytes(destination, gzip_bytes(data))
    if unlink_source:
        source.unlink()
    return True


def new_event_id() -> str:
    return f"h-{secrets.token_hex(8)}"


def event_id(entry: dict[str, Any]) -> str:
    raw = entry.get("id")
    if isinstance(raw, str) and raw:
        return raw
    payload = json.dumps(entry, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return "legacy-" + hashlib.sha256(payload.encode("utf-8")).hexdigest()[:16]


def history_archive_path(root: Path, entry: dict[str, Any]) -> Path:
    at = str(entry.get("at") or "")
    month = at[:7] if re.fullmatch(r"\d{4}-\d{2}", at[:7]) else "unknown"
    return archive_path(root, ARCHIVE_HISTORY, f"{month}.jsonl")


def append_history_archive(root: Path, entries: list[dict[str, Any]]) -> int:
    groups: dict[Path, list[dict[str, Any]]] = {}
    for entry in entries:
        groups.setdefault(history_archive_path(root, entry), []).append(entry)
    appended = 0
    for path, items in groups.items():
        existing_text = path.read_text(encoding="utf-8") if path.is_file() else ""
        existing_ids: set[str] = set()
        for line in existing_text.splitlines():
            if not line.strip():
                continue
            try:
                record = json.loads(line)
            except ValueError as exc:
                raise VHError(f"历史归档损坏：{path}：{exc}") from exc
            if not isinstance(record, dict):
                raise VHError(f"历史归档损坏：{path} 含非对象记录。")
            existing_ids.add(event_id(record))
        new_lines: list[str] = []
        for entry in items:
            eid = str(entry.get("id") or event_id(entry))
            if eid in existing_ids:
                continue
            existing_ids.add(eid)
            new_lines.append(json.dumps(entry, ensure_ascii=False, separators=(",", ":")))
        if not new_lines:
            continue
        updated = existing_text.rstrip("\n")
        if updated:
            updated += "\n"
        updated += "\n".join(new_lines) + "\n"
        atomic_write(path, updated)
        appended += len(new_lines)
    return appended


def read_archived_history(root: Path) -> list[dict[str, Any]]:
    directory = archive_path(root, ARCHIVE_HISTORY)
    if not directory.is_dir():
        return []
    entries: list[dict[str, Any]] = []
    seen: set[str] = set()
    for path in sorted(directory.glob("*.jsonl")):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if not line.strip():
                continue
            try:
                record = json.loads(line)
            except ValueError as exc:
                raise VHError(f"历史归档损坏：{path}:{number}：{exc}") from exc
            if not isinstance(record, dict):
                raise VHError(f"历史归档损坏：{path}:{number} 不是对象。")
            if not isinstance(record.get("at"), str) or not record["at"].strip():
                raise VHError(f"历史归档损坏：{path}:{number} 缺少 at。")
            if not isinstance(record.get("event"), str) or not record["event"].strip():
                raise VHError(f"历史归档损坏：{path}:{number} 缺少 event。")
            eid = event_id(record)
            if eid in seen:
                raise VHError(f"历史归档损坏：{path}:{number} 重复事件 id {eid}。")
            seen.add(eid)
            entries.append(record)
    return entries


def spill_history(root: Path, state: dict[str, Any]) -> int:
    history = state.get("history", [])
    if not isinstance(history, list) or len(history) <= HOT_HISTORY_EVENTS:
        return 0
    old = history[:-HOT_HISTORY_EVENTS]
    for entry in old:
        if not isinstance(entry, dict):
            raise VHError("state.json 的 history 含非对象记录，拒绝归档以免丢失数据。")
        entry.setdefault("id", event_id(entry))
    append_history_archive(root, old)
    state["history"] = history[-HOT_HISTORY_EVENTS:]
    return len(old)


def combined_history(root: Path, state: dict[str, Any]) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    seen: set[str] = set()
    for entry in [*read_archived_history(root), *state.get("history", [])]:
        if not isinstance(entry, dict):
            continue
        eid = event_id(entry)
        if eid in seen:
            continue
        seen.add(eid)
        entries.append(entry)
    return entries


def find_root(start: Path) -> Path | None:
    start = start.expanduser().resolve()
    if start.is_file():
        start = start.parent
    for candidate in (start, *start.parents):
        if (candidate / HARNESS / CONFIG).is_file():
            return candidate
    return None


def require_root(cli_root: Path | None) -> Path:
    start = cli_root.expanduser().resolve() if cli_root else Path.cwd().resolve()
    root = find_root(start)
    if root is None:
        raise VHError(
            "当前目录没有初始化 Harness。\n"
            "  在项目根目录运行：vh init\n"
            "  然后按提示配置检查命令并创建任务。"
        )
    return root


def load_config(root: Path) -> dict[str, Any]:
    cfg = read_json(hpath(root, CONFIG))
    if not isinstance(cfg, dict):
        raise VHError(f"{hpath(root, CONFIG)} 不是 JSON 对象。")
    if cfg.get("schema") != 1:
        raise VHError(f"不支持的 Harness schema：{cfg.get('schema')!r}")
    return cfg


def load_state(root: Path) -> dict[str, Any]:
    state = read_json(hpath(root, STATE))
    if not isinstance(state, dict) or not isinstance(state.get("tasks"), list):
        raise VHError(f"{hpath(root, STATE)} 损坏：缺少 tasks 列表。")
    schema = state.get("schema", 1)
    if not isinstance(schema, int) or schema < 1 or schema > STATE_SCHEMA:
        raise VHError(f"不支持的 state schema：{schema!r}")
    if schema < STATE_SCHEMA:
        migrate_state(state)
        # Read-only commands may inspect the migrated view, but persisting it
        # also requires `vh init` to refresh config/protocol/agent entrypoints.
        state["_loaded_old_schema"] = schema
    return state


OLD_SCHEMA_WRITE_MESSAGE = (
    "state.json 仍是旧 schema；写入前请先运行 `vh init`，"
    "同时同步 config、协议和 Agent 入口后再自动迁移。"
)


def require_current_state_for_write(root: Path) -> None:
    """Reject an old state before config, snapshots, runs, or gc are touched."""
    state = load_state(root)
    if state.get("_loaded_old_schema") is not None:
        raise VHError(OLD_SCHEMA_WRITE_MESSAGE)


def new_acceptance_item(text: str, manual: bool, item_id: str) -> dict[str, Any]:
    return {
        "id": item_id,
        "text": text,
        "manual": manual,
        "status": "pending",
        "confirmed_by": None,
        "confirmed_at": None,
        "confirm_note": None,
        "evidence_digest": None,
    }


def normalize_acceptance(raw_items: list[Any], task_done: bool = False) -> list[dict[str, Any]]:
    """Accept old string criteria and normalize every item to the structured form."""
    items: list[dict[str, Any]] = []
    for index, raw in enumerate(raw_items, 1):
        if isinstance(raw, str):
            item = new_acceptance_item(raw, False, f"A{index}")
            if task_done:
                item["status"] = "satisfied"
                item["confirmed_by"] = "legacy"
            items.append(item)
        elif isinstance(raw, dict):
            item = new_acceptance_item(
                str(raw.get("text", "")),
                bool(raw.get("manual", False)),
                str(raw.get("id") or f"A{index}"),
            )
            for key in (
                "status",
                "confirmed_by",
                "confirmed_at",
                "confirm_note",
                "evidence_digest",
            ):
                if key in raw:
                    item[key] = raw[key]
            if task_done and item.get("status") != "satisfied":
                item["status"] = "satisfied"
                item["confirmed_by"] = item.get("confirmed_by") or "legacy"
            items.append(item)
    return items


def migrate_state(state: dict[str, Any]) -> None:
    """Upgrade older state in memory.  The next save persists the current schema."""
    for task in state["tasks"]:
        task["acceptance"] = normalize_acceptance(
            task.get("acceptance", []), task.get("status") == "done"
        )
        task.setdefault("amendments", [])
        task.setdefault("submitted_digest", None)
        task.setdefault("reviewed_digest", None)
    history = state.setdefault("history", [])
    for index, entry in enumerate(history):
        if isinstance(entry, dict):
            entry.setdefault("id", f"legacy-{index}-{event_id(entry)[:12]}")
    state["schema"] = STATE_SCHEMA


def acceptance_items(task: dict[str, Any]) -> list[dict[str, Any]]:
    return [
        item if isinstance(item, dict) else {"id": "?", "text": str(item), "manual": False, "status": "pending"}
        for item in task.get("acceptance", [])
    ]


def acceptance_label(item: dict[str, Any]) -> str:
    owner = "人工" if item.get("manual") else "自动"
    status = "已确认" if item.get("status") == "satisfied" else "待确认"
    return f"[{item.get('id', '?')}] [{owner} / {status}] {item.get('text', '')}"


def normalize_item_id(raw: str) -> str:
    raw = raw.strip().upper()
    if raw.isdigit():
        return f"A{int(raw)}"
    if raw.startswith("A") and raw[1:].isdigit():
        return f"A{int(raw[1:])}"
    return raw


def reset_manual_acceptance(task: dict[str, Any]) -> None:
    for item in acceptance_items(task):
        if item.get("manual"):
            item["status"] = "pending"
            item["confirmed_by"] = None
            item["confirmed_at"] = None
            item["confirm_note"] = None
            item["evidence_digest"] = None


def rebuild_acceptance(
    old_items: list[dict[str, Any]],
    auto_texts: list[str] | None,
    manual_texts: list[str] | None,
) -> list[dict[str, Any]]:
    """Replace one or both acceptance groups, preserving matching old items.

    An empty list is meaningful here: passing an empty --accept/--manual-accept
    removes that group.  Matching by (manual, text) keeps confirmations and IDs
    stable when unrelated criteria are added.
    """
    def text_list(texts: list[str], what: str) -> list[str]:
        cleaned = [text.strip() for text in texts if text.strip()]
        if len(cleaned) != len(set(cleaned)):
            raise VHError(f"{what}中有重复项；每条验收标准只写一次。")
        return cleaned

    old_by_pair: dict[tuple[bool, str], list[dict[str, Any]]] = {}
    for item in old_items:
        old_by_pair.setdefault((bool(item.get("manual")), str(item.get("text", ""))), []).append(item)

    def chosen(
        manual: bool, replacement: list[str] | None, old_group: list[dict[str, Any]], label: str
    ) -> list[dict[str, Any]]:
        if replacement is None:
            return list(old_group)
        result: list[dict[str, Any]] = []
        for text in text_list(replacement, label):
            candidates = old_by_pair.get((manual, text), [])
            if candidates:
                result.append(candidates.pop(0))
            else:
                result.append(new_acceptance_item(text, manual, ""))
        return result

    rebuilt = chosen(
        False, auto_texts, [item for item in old_items if not item.get("manual")], "自动验收"
    ) + chosen(
        True, manual_texts, [item for item in old_items if item.get("manual")], "人工验收"
    )
    for index, item in enumerate(rebuilt, 1):
        item["id"] = f"A{index}"
    return rebuilt


def normalize_checks(checks: list[Any]) -> list[dict[str, Any]]:
    """Return the part of each check that is part of the verification contract."""
    normalized: list[dict[str, Any]] = []
    for index, check in enumerate(checks, 1):
        if not isinstance(check, dict):
            raise VHError(f"检查配置第 {index} 项不是对象。")
        normalized.append(
            {
                "name": str(check.get("name", "check")),
                "command": str(check.get("command", "")),
                "timeout_seconds": int(check.get("timeout_seconds", 900)),
            }
        )
    return normalized


def checks_digest(checks: list[Any]) -> str:
    payload = json.dumps(normalize_checks(checks), ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def check_contract_problem(current_checks: list[Any], contract: list[Any] | None) -> str | None:
    """Changing/removing a check bound at start is forbidden; adding is allowed."""
    if not contract:
        return None
    current = {item["name"]: item for item in normalize_checks(current_checks)}
    for expected in normalize_checks(contract):
        actual = current.get(expected["name"])
        if actual is None:
            return f"任务开始时绑定的检查 {expected['name']!r} 已被移除"
        if actual != expected:
            return f"任务开始时绑定的检查 {expected['name']!r} 的命令或超时已被修改"
    return None


def save_state(root: Path, state: dict[str, Any]) -> None:
    if state.get("_loaded_old_schema") is not None:
        raise VHError(OLD_SCHEMA_WRITE_MESSAGE)
    spill_history(root, state)
    staged_snapshots = stage_terminal_snapshots(root, state)
    archive_excess_tasks(root, state)
    state["updated_at"] = now_iso()
    write_json(hpath(root, STATE), state)
    atomic_write(hpath(root, TASKS), render_tasks(state))
    # Only remove the hot snapshot after the state commit succeeds.  If the
    # state write fails, the task may still be review/doing and needs it.
    for source in staged_snapshots:
        try:
            source.unlink()
        except OSError:
            # A leftover hot copy is harmless and the next save retries it.
            pass


def add_history(state: dict[str, Any], event: str, task: str | None = None, detail: str = "") -> None:
    state.setdefault("history", []).append(
        {
            "id": new_event_id(),
            "at": now_iso(),
            "event": event,
            "task": task,
            "detail": detail[:800],
        }
    )


def get_task(state: dict[str, Any], raw_id: str) -> dict[str, Any]:
    tid = normalize_task_id(raw_id)
    for task in state["tasks"]:
        if task["id"] == tid:
            return task
    raise VHError(f"找不到热任务 {tid}。运行 `vh list --all` 查看热任务与归档任务；归档任务用 `vh show {tid}` 只读查看。")


def normalize_task_id(raw_id: str) -> str:
    raw_id = raw_id.strip().upper()
    if raw_id.startswith("T-") and raw_id[2:].isdigit():
        return f"T-{int(raw_id[2:]):03d}"
    if raw_id.isdigit():
        return f"T-{int(raw_id):03d}"
    return raw_id


def task_by_id(state: dict[str, Any], tid: str) -> dict[str, Any] | None:
    for task in state["tasks"]:
        if task["id"] == tid:
            return task
    return None


def archived_task_path(root: Path, tid: str) -> Path:
    return archive_path(root, ARCHIVE_TASKS, f"{tid}.json")


def validate_archived_task_record(record: Any, path: Path) -> dict[str, Any]:
    """Reject task archives that would make list/show/doctor lie or crash."""

    def fail(message: str) -> None:
        raise VHError(f"任务归档损坏（{message}）：{path}")

    if not isinstance(record, dict):
        fail("记录不是 JSON 对象")
    if record.get("archive_schema") != 1:
        fail("archive_schema 不是 1")
    if not isinstance(record.get("archived_at"), str) or not record["archived_at"].strip():
        fail("缺少 archived_at")
    if "tool_version" in record and not isinstance(record["tool_version"], str):
        fail("tool_version 不是字符串")
    task = record.get("task")
    if not isinstance(task, dict):
        fail("缺少 task 对象")
    if task.get("id") != path.stem:
        fail("任务 ID 与文件名不匹配")
    if task.get("status") not in TERMINAL_STATUSES:
        fail("任务不是终态")
    if not isinstance(task.get("title"), str) or not task["title"].strip():
        fail("缺少 title")
    for field in ("allowed_paths", "depends_on"):
        value = task.get(field)
        if not isinstance(value, list) or any(not isinstance(item, str) for item in value):
            fail(f"{field} 不是字符串列表")
    acceptance = task.get("acceptance")
    if not isinstance(acceptance, list):
        fail("acceptance 不是列表")
    for item in acceptance:
        if not isinstance(item, dict):
            fail("验收项不是对象")
        if not isinstance(item.get("id"), str) or not item["id"].strip():
            fail("验收项缺少 id")
        if not isinstance(item.get("text"), str) or not item["text"].strip():
            fail("验收项缺少 text")
        if not isinstance(item.get("manual"), bool):
            fail("验收项 manual 不是布尔值")
        if item.get("status") not in ("pending", "satisfied"):
            fail("验收项 status 非法")
        if task.get("status") == "done" and item.get("status") != "satisfied":
            fail("已完成任务仍有未满足的验收项")
    for field in ("reviews", "amendments"):
        value = task.get(field, [])
        if not isinstance(value, list) or any(not isinstance(item, dict) for item in value):
            fail(f"{field} 不是对象列表")
    for review in task.get("reviews", []):
        for field in ("at", "result", "by", "note"):
            if not isinstance(review.get(field), str):
                fail(f"review.{field} 不是字符串")
    for amendment in task.get("amendments", []):
        fields = amendment.get("fields", [])
        if not isinstance(fields, list) or any(not isinstance(item, str) for item in fields):
            fail("amendment.fields 不是字符串列表")
    last_verify = task.get("last_verify")
    if last_verify is not None:
        if not isinstance(last_verify, dict):
            fail("last_verify 不是对象")
        checks = last_verify.get("checks", [])
        if not isinstance(checks, list) or any(not isinstance(item, dict) for item in checks):
            fail("last_verify.checks 不是对象列表")
        changed = last_verify.get("changed_files", [])
        if not isinstance(changed, list) or any(not isinstance(item, str) for item in changed):
            fail("last_verify.changed_files 不是字符串列表")
    check_contract = task.get("check_contract")
    if check_contract is not None:
        if not isinstance(check_contract, list) or any(not isinstance(item, dict) for item in check_contract):
            fail("check_contract 不是对象列表")
    for field in ("priority", "risk"):
        if field in task and not isinstance(task[field], str):
            fail(f"{field} 不是字符串")
    return task


def read_archived_task_record(root: Path, raw_id: str) -> dict[str, Any] | None:
    tid = normalize_task_id(raw_id)
    path = archived_task_path(root, tid)
    if not path.is_file():
        return None
    record = read_json(path)
    validate_archived_task_record(record, path)
    return record


def archived_task_by_id(root: Path, raw_id: str) -> dict[str, Any] | None:
    record = read_archived_task_record(root, raw_id)
    return record["task"] if record else None


def max_task_number(root: Path, state: dict[str, Any]) -> int:
    maximum = 0
    ids = [task.get("id") for task in state.get("tasks", [])]
    archived_dir = archive_path(root, ARCHIVE_TASKS)
    if archived_dir.is_dir():
        ids.extend(path.stem for path in archived_dir.glob("*.json"))
    for tid in ids:
        match = re.fullmatch(r"T-(\d+)", str(tid))
        if match:
            maximum = max(maximum, int(match.group(1)))
    return maximum


def allocate_task_id(root: Path, state: dict[str, Any]) -> str:
    try:
        candidate = int(state.get("next_id", 1))
    except (TypeError, ValueError):
        candidate = 1
    candidate = max(candidate, max_task_number(root, state) + 1)
    state["next_id"] = candidate + 1
    return f"T-{candidate:03d}"


def task_with_record(
    root: Path, state: dict[str, Any], raw_id: str
) -> tuple[dict[str, Any], dict[str, Any] | None]:
    tid = normalize_task_id(raw_id)
    task = task_by_id(state, tid)
    if task is not None:
        return task, None
    record = read_archived_task_record(root, tid)
    if record is not None:
        return record["task"], record
    raise VHError(f"找不到任务 {tid}。运行 `vh list --all` 查看任务。")


def dep_satisfied(root: Path, state: dict[str, Any], dep: str) -> bool:
    tid = normalize_task_id(dep)
    task = task_by_id(state, tid)
    if task is None:
        task = archived_task_by_id(root, tid)
    return bool(task and task.get("status") == "done")


def task_dependencies_done(root: Path, state: dict[str, Any], task: dict[str, Any]) -> bool:
    return all(dep_satisfied(root, state, dep) for dep in task.get("depends_on", []))


def terminal_task_time(task: dict[str, Any]) -> str:
    return str(
        task.get("completed_at")
        or task.get("cancelled_at")
        or task.get("updated_at")
        or task.get("created_at")
        or ""
    )


def archive_task_candidates(state: dict[str, Any]) -> list[dict[str, Any]]:
    terminals = [
        (index, task)
        for index, task in enumerate(state["tasks"])
        if task.get("status") in TERMINAL_STATUSES
    ]
    excess = len(terminals) - HOT_TERMINAL_TASKS
    if excess <= 0:
        return []
    protected: set[str] = set()
    for task in state["tasks"]:
        if task.get("status") not in TERMINAL_STATUSES:
            protected.update(str(dep) for dep in task.get("depends_on", []))
    ordered = sorted(terminals, key=lambda pair: (terminal_task_time(pair[1]), pair[0]))
    selected: list[dict[str, Any]] = []
    for _, task in ordered:
        if len(selected) >= excess:
            break
        if task.get("id") in protected:
            continue
        selected.append(task)
    return selected


def archive_task_file(root: Path, task: dict[str, Any]) -> Path:
    path = archived_task_path(root, task["id"])
    if path.is_file():
        existing = read_json(path)
        if isinstance(existing, dict) and existing.get("task") == task:
            return path
        raise VHError(
            f"任务归档冲突：{path} 已存在但内容不同。请先运行 `vh doctor` 检查归档。"
        )
    write_json(
        path,
        {
            "archive_schema": 1,
            "archived_at": now_iso(),
            "tool_version": TOOL_VERSION,
            "task": task,
        },
    )
    return path


def archive_excess_tasks(root: Path, state: dict[str, Any]) -> list[str]:
    candidates = archive_task_candidates(state)
    if not candidates:
        return []
    for task in candidates:
        archive_task_file(root, task)
    archived_ids = {task["id"] for task in candidates}
    state["tasks"] = [task for task in state["tasks"] if task.get("id") not in archived_ids]
    return sorted(archived_ids)


def list_archived_tasks(root: Path) -> list[tuple[dict[str, Any], dict[str, Any]]]:
    directory = archive_path(root, ARCHIVE_TASKS)
    if not directory.is_dir():
        return []
    result: list[tuple[dict[str, Any], dict[str, Any]]] = []
    for path in sorted(directory.glob("*.json")):
        record = read_json(path)
        task = validate_archived_task_record(record, path)
        result.append((task, record))
    return result


def count_archived_tasks(root: Path) -> int:
    directory = archive_path(root, ARCHIVE_TASKS)
    return len(list(directory.glob("*.json"))) if directory.is_dir() else 0


def terminal_snapshot_files(root: Path, state: dict[str, Any]) -> list[tuple[Path, str]]:
    directory = hpath(root, "snapshots")
    if not directory.is_dir():
        return []
    result: list[tuple[Path, str]] = []
    for path in sorted(directory.glob("*.json")):
        tid = path.stem
        task = task_by_id(state, tid)
        if task is None:
            task = archived_task_by_id(root, tid)
        if task is not None and task.get("status") in TERMINAL_STATUSES:
            result.append((path, tid))
    return result


def stage_terminal_snapshots(root: Path, state: dict[str, Any]) -> list[Path]:
    staged: list[Path] = []
    for source, _ in terminal_snapshot_files(root, state):
        destination = archive_path(root, ARCHIVE_SNAPSHOTS, source.name + ".gz")
        archive_file_gzip(source, destination, unlink_source=False)
        staged.append(source)
    return staged


def short(text: str, n: int = 140) -> str:
    one_line = " ".join((text or "").split())
    return one_line if len(one_line) <= n else one_line[: n - 1] + "…"


def read_text_input(text: str | None, file: str | None, what: str) -> str:
    if text is not None and file is not None:
        raise VHError(f"{what} 只能指定 --text 或 --file 其中一个。")
    if text is not None:
        value = text
    elif file is not None:
        if file == "-":
            value = sys.stdin.read()
        else:
            path = Path(file).expanduser().resolve()
            try:
                value = path.read_text(encoding="utf-8")
            except OSError as exc:
                raise VHError(f"无法读取 {path}：{exc}") from exc
    else:
        if sys.stdin.isatty():
            raise VHError(
                f"没有提供{what}。用 --text '...'、--file <路径>，或通过标准输入传入（--file -）。"
            )
        value = sys.stdin.read()
    value = value.strip()
    if not value:
        raise VHError(f"{what}不能为空。")
    return value


def snapshot_project(root: Path) -> dict[str, str]:
    """Return path -> content hash for project files, excluding harness internals."""
    root = root.resolve()
    paths: list[str] = []
    git_dir = root / ".git"
    if git_dir.exists() and shutil.which("git"):
        try:
            tracked = subprocess.run(
                ["git", "-C", str(root), "ls-files", "-z"],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            ).stdout.decode("utf-8", "surrogateescape")
            other = subprocess.run(
                ["git", "-C", str(root), "ls-files", "--others", "--exclude-standard", "-z"],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            ).stdout.decode("utf-8", "surrogateescape")
            paths = list(dict.fromkeys(x for x in (tracked + other).split("\0") if x))
        except (OSError, subprocess.SubprocessError):
            paths = []
    if not paths:
        for dirpath, dirnames, filenames in os.walk(root):
            rel_dir = Path(dirpath).relative_to(root)
            dirnames[:] = sorted(
                d for d in dirnames if d not in PRUNE_DIRS and not (rel_dir == Path(".") and d == HARNESS)
            )
            for filename in filenames:
                rel = (rel_dir / filename).as_posix().lstrip("./")
                if rel.startswith(f"{HARNESS}/") or rel == HARNESS:
                    continue
                paths.append(rel)
    result: dict[str, str] = {}
    for rel in sorted(set(paths)):
        if rel.startswith(f"{HARNESS}/"):
            continue
        path = root / rel
        try:
            if path.is_symlink():
                result[rel] = "symlink:" + os.readlink(path)
            elif path.is_file():
                h = hashlib.sha256()
                with path.open("rb") as fh:
                    for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                        h.update(chunk)
                result[rel] = h.hexdigest()
        except OSError:
            # A transient unreadable file should not hide other changes.  Mark it
            # distinctly so it cannot compare equal to a readable hash.
            result[rel] = "unreadable"
    # State, logs, snapshots, config, and generated TASKS.md stay outside the
    # implementation snapshot.  The long-lived project documents do not: an
    # agent must not silently rewrite DESIGN/RUNBOOK/protocol during a task.
    for name in SCOPE_DOCS:
        rel = f"{HARNESS}/{name}"
        path = root / rel
        try:
            if path.is_symlink():
                result[rel] = "symlink:" + os.readlink(path)
            elif path.is_file():
                h = hashlib.sha256()
                with path.open("rb") as fh:
                    for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                        h.update(chunk)
                result[rel] = h.hexdigest()
        except OSError:
            result[rel] = "unreadable"
    decisions_dir = hpath(root, "decisions")
    if decisions_dir.is_dir():
        for path in sorted(decisions_dir.rglob("*.md")):
            rel = path.relative_to(root).as_posix()
            try:
                if path.is_symlink():
                    result[rel] = "symlink:" + os.readlink(path)
                elif path.is_file():
                    h = hashlib.sha256()
                    with path.open("rb") as fh:
                        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                            h.update(chunk)
                    result[rel] = h.hexdigest()
            except OSError:
                result[rel] = "unreadable"
    return result


def snapshot_digest(snapshot: dict[str, str]) -> str:
    payload = json.dumps(snapshot, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def changed_files(before: dict[str, str], after: dict[str, str]) -> list[str]:
    keys = set(before) | set(after)
    return sorted(k for k in keys if before.get(k) != after.get(k))


def normalize_pattern(pattern: str) -> str:
    p = pattern.strip().replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    if p.endswith("/"):
        p += "**"
    return p


def path_is_allowed(path: str, patterns: list[str]) -> bool:
    for raw in patterns:
        pat = normalize_pattern(raw)
        if fnmatch.fnmatchcase(path, pat):
            return True
    return False


def save_snapshot(root: Path, tid: str, snapshot: dict[str, str]) -> None:
    write_json(hpath(root, "snapshots") / f"{tid}.json", snapshot)


def load_snapshot(root: Path, tid: str) -> dict[str, str]:
    value = read_json(hpath(root, "snapshots") / f"{tid}.json")
    if not isinstance(value, dict):
        raise VHError("任务基线快照损坏。")
    return value


def next_action(root: Path, state: dict[str, Any], config: dict[str, Any]) -> str:
    active_id = state.get("active_id")
    active = task_by_id(state, active_id) if active_id else None
    if active:
        tid = active["id"]
        status = active.get("status")
        if status == "blocked":
            return f"解除阻塞后运行 `vh resume {tid}`。原因：{short(active.get('blocked_reason', ''), 160)}"
        if status == "doing":
            checks = config.get("checks", [])
            if not checks:
                return "先配置至少一个检查：`vh check add --name test '<真实测试命令>'`。"
            lv = active.get("last_verify")
            if lv and lv.get("ok") and last_verify_current(root, active, config):
                return f"验证已通过。运行 `vh submit {tid} --summary '完成内容与验证结果'` 提交审阅。"
            if lv and lv.get("ok"):
                return f"验证结果已过期（代码或检查配置变了）。重新运行 `vh verify {tid}`。"
            if lv and not lv.get("ok"):
                return f"修复失败的检查后运行 `vh verify {tid}`。"
            return f"完成修改后运行 `vh verify {tid}`。"
        if status == "review":
            stale = verification_stale_reason(root, active, config)
            if stale:
                return (
                    f"待审阅证据已失效。先运行 `vh review {tid} --request-changes --note '重新验证'`，"
                    f"回到 doing 后重新 `vh verify {tid}`。"
                )
            review_digest = (active.get("last_verify") or {}).get("tree_digest")
            pending_manual = [
                item.get("id", "?")
                for item in acceptance_items(active)
                if item.get("manual")
                and (
                    item.get("status") != "satisfied"
                    or item.get("confirmed_by") != "human"
                    or item.get("evidence_digest") != review_digest
                )
            ]
            if pending_manual:
                return (
                    f"等待真人确认人工验收项 {', '.join(pending_manual)}："
                    f"`vh confirm {tid} {pending_manual[0]} --by human --note '验收依据'`。"
                )
            return f"完成复核后运行 `vh review {tid} --pass --note '复核结论'`（或 --request-changes）。"
        return f"检查任务 {tid} 的状态。"
    planned = [
        t for t in state["tasks"]
        if t["status"] == "planned" and task_dependencies_done(root, state, t)
    ]
    planned.sort(key=lambda t: (t.get("priority", "P1"), t["id"]))
    if planned:
        tid = planned[0]["id"]
        return f"启动已规划任务：`vh start {tid}`。"
    ready = [
        t for t in state["tasks"]
        if t["status"] == "todo" and task_dependencies_done(root, state, t)
    ]
    ready.sort(key=lambda t: (t.get("priority", "P1"), t["id"]))
    if ready:
        tid = ready[0]["id"]
        return f"为下一个任务写方案：`vh plan {tid} --text '实现思路、改动文件、风险、验证方法'`。"
    blocked = [t for t in state["tasks"] if t["status"] == "blocked"]
    if blocked:
        return f"有一个阻塞任务 {blocked[0]['id']}：`vh resume {blocked[0]['id']}`。"
    return "没有可执行任务。用 `vh add '任务标题' --accept '可验证标准' --allow 'src/**'` 创建任务。"


def verification_stale_reason(
    root: Path, task: dict[str, Any], config: dict[str, Any] | None = None
) -> str | None:
    lv = task.get("last_verify")
    if not lv or not lv.get("ok"):
        return "还没有通过的验证。先运行 `vh verify`。"
    if lv.get("tree_digest") != snapshot_digest(snapshot_project(root)):
        return "验证结果已过期：验证之后代码又变了。重新运行 `vh verify`，通过后再提交。"
    if config is not None:
        if not lv.get("checks_digest"):
            return "这次验证由旧版 vh 生成，缺少检查配置摘要。重新运行 `vh verify`。"
        current_checks = config.get("checks", [])
        if lv.get("checks_digest") != checks_digest(current_checks):
            return "验证结果已过期：检查配置在验证之后改变了。重新运行 `vh verify`。"
        problem = check_contract_problem(current_checks, task.get("check_contract"))
        if problem:
            return f"验证合同已破坏：{problem}。恢复原检查后重新运行 `vh verify`。"
    return None


def last_verify_current(
    root: Path, task: dict[str, Any], config: dict[str, Any] | None = None
) -> bool:
    return verification_stale_reason(root, task, config) is None


def dependency_cycles(state: dict[str, Any]) -> list[list[str]]:
    """Return dependency cycles as node lists (for doctor and amend guards)."""
    graph = {
        task["id"]: [dep for dep in task.get("depends_on", []) if task_by_id(state, dep)]
        for task in state["tasks"]
    }
    cycles: list[list[str]] = []
    visiting: list[str] = []
    done: set[str] = set()

    def visit(node: str) -> None:
        if node in done:
            return
        if node in visiting:
            start = visiting.index(node)
            cycles.append(visiting[start:] + [node])
            return
        visiting.append(node)
        for dep in graph.get(node, []):
            visit(dep)
        visiting.pop()
        done.add(node)

    for node in graph:
        visit(node)
    return cycles


def render_tasks(state: dict[str, Any]) -> str:
    lines = [
        "# Vibe Harness Tasks",
        "",
        "> 由 `vh` 自动生成，不要手改。先读 `.harness/AGENT_PROTOCOL.md`；用 `vh add / plan / start / verify / submit / review` 操作。旧的完成任务只保留最近摘要，完整记录用 `vh show <id>` 或 `vh list --all`（含归档）。",
        "",
    ]
    active_id = state.get("active_id")
    if active_id:
        task = task_by_id(state, active_id)
    else:
        task = None
    lines.append("## 当前任务")
    lines.append("")
    if task:
        lines.append(f"- **{task['id']}** [{task.get('status')} / {STATUS_LABELS.get(task.get('status'), '')}] {task['title']}")
        lines.append(f"  - 允许修改：`{', '.join(task.get('allowed_paths', []))}`")
        lines.append("  - 验收标准：")
        for criterion in acceptance_items(task):
            lines.append(f"    - {acceptance_label(criterion)}")
        if task.get("plan"):
            lines.append("")
            lines.append("### 已记录方案")
            lines.append("")
            lines.append(task["plan"])
        lv = task.get("last_verify")
        if lv:
            mark = "PASS" if lv.get("ok") else "FAIL"
            lines.append("")
            lines.append(f"最近验证：**{mark}** — `{lv.get('run_id')}`")
        if task.get("summary"):
            lines.append("")
            lines.append(f"提交摘要：{task['summary']}")
        if task.get("blocked_reason"):
            lines.append("")
            lines.append(f"阻塞原因：{task['blocked_reason']}")
    else:
        lines.append("（无活动任务）")
    lines.append("")
    for status in ("planned", "todo", "blocked", "review", "done", "cancelled"):
        tasks = [t for t in state["tasks"] if t["status"] == status and t["id"] != active_id]
        if not tasks:
            continue
        omitted = 0
        if status in ("done", "cancelled") and len(tasks) > TASKS_RECENT_DONE:
            omitted = len(tasks) - TASKS_RECENT_DONE
            tasks = tasks[-TASKS_RECENT_DONE:]
        heading = STATUS_LABELS.get(status, status)
        if omitted:
            heading += f"（仅最近 {TASKS_RECENT_DONE} 个；更早的 {omitted} 个或已归档任务用 `vh list --all` / `vh show` 查看）"
        lines.append(f"## {heading}")
        lines.append("")
        for t in tasks:
            checkbox = "[x]" if status == "done" else "[ ]"
            lines.append(
                f"- {checkbox} **{t['id']}** [{t.get('priority', 'P1')} / {t.get('risk', 'normal')}] {t['title']}"
            )
            if status not in ("done", "cancelled"):
                lines.append(f"  - 允许修改：`{', '.join(t.get('allowed_paths', []))}`")
                for criterion in acceptance_items(t):
                    lines.append(f"  - 验收：{acceptance_label(criterion)}")
                if t.get("depends_on"):
                    lines.append(f"  - 依赖：{', '.join(t['depends_on'])}")
                if status == "blocked" and t.get("blocked_reason"):
                    lines.append(f"  - 阻塞：{short(t['blocked_reason'], 200)}")
            if status == "done" and t.get("summary"):
                lines.append(f"  - 结果：{short(t['summary'], 240)}")
            if status == "cancelled" and t.get("cancel_reason"):
                lines.append(f"  - 取消原因：{short(t['cancel_reason'], 200)}")
        lines.append("")
    lines.extend(["---", "", f"更新于 {state.get('updated_at', '')}", ""])
    return "\n".join(lines)


def print_task_line(task: dict[str, Any], active_id: str | None = None) -> None:
    marker = "*" if task["id"] == active_id else " "
    label = STATUS_LABELS.get(task.get("status", ""), task.get("status", "?"))
    print(
        f"{marker} {task['id']}  {label:6} {task.get('priority', 'P1'):2} "
        f"{task.get('risk', 'normal'):6} {task['title']}"
    )


def print_all_tasks(
    root: Path,
    state: dict[str, Any],
    include_done: bool = True,
    json_mode: bool = False,
    include_archived: bool = False,
) -> None:
    archived = list_archived_tasks(root) if include_archived else []
    if json_mode:
        records: list[dict[str, Any]] = []
        for task in state["tasks"]:
            if include_done or task["status"] != "done":
                records.append(task)
        for task, record in archived:
            if include_done or task["status"] != "done":
                item = dict(task)
                item["_archive"] = {
                    "archived_at": record.get("archived_at"),
                    "path": f"{HARNESS}/{ARCHIVE}/{ARCHIVE_TASKS}/{task['id']}.json",
                }
                records.append(item)
        print(json.dumps(records, ensure_ascii=False, indent=2))
        return
    tasks = state["tasks"]
    shown = tasks if include_done else [t for t in tasks if t["status"] != "done"]
    archived_shown = [
        (task, record) for task, record in archived
        if include_done or task["status"] != "done"
    ]
    if not shown and not archived_shown:
        print("（还没有任务）")
        return
    if shown:
        print("标记 * 为当前任务。")
        for task in sorted(shown, key=lambda t: (STATUS_ORDER.get(t["status"], 9), t["id"])):
            print_task_line(task, state.get("active_id"))
    if archived_shown:
        if shown:
            print()
        print("归档任务（只读，`vh show <ID>` 可读完整记录）：")
        for task, record in sorted(archived_shown, key=lambda pair: pair[0]["id"]):
            label = STATUS_LABELS.get(task.get("status", ""), task.get("status", "?"))
            print(
                f"  {task['id']}  {label:6} {task.get('priority', 'P1'):2} "
                f"{task['title']}  · 归档于 {record.get('archived_at', '')}"
            )


def print_verify_summary(task: dict[str, Any]) -> None:
    lv = task.get("last_verify")
    if not lv:
        print("最近验证：无")
        return
    result = "PASS" if lv.get("ok") else "FAIL"
    print(f"最近验证：{result}  {lv.get('run_id', '')}  {lv.get('at', '')}")
    if lv.get("checks_stable") is False:
        print("  该次验证中检查期间有文件或检查配置变化，结果无效。")
    checks = lv.get("checks", [])
    for c in checks:
        rc = c.get("returncode")
        print(f"  - {c.get('name', 'check')}: {'PASS' if rc == 0 else 'FAIL'} (exit {rc})")
    changed = lv.get("changed_files", [])
    print(f"改动文件（{len(changed)}）：{', '.join(changed[:8])}{' …' if len(changed) > 8 else ''}")


def check_descriptions(config: dict[str, Any]) -> list[str]:
    result = []
    for idx, c in enumerate(config.get("checks", []), 1):
        result.append(f"{idx}. {c.get('name', 'check')} · `{c.get('command', '')}` · timeout {c.get('timeout_seconds', 900)}s")
    return result


def doc_budget_warnings(root: Path) -> list[str]:
    warnings: list[str] = []
    for filename, budget in DOC_BUDGETS.items():
        doc = hpath(root, filename)
        if doc.is_file():
            size = len(doc.read_text(encoding="utf-8", errors="replace"))
            if size > budget:
                warnings.append(
                    f"{HARNESS}/{filename} 已有 {size} 字符（建议 <= {budget}）；"
                    "当前事实留在 DESIGN，历史决策移到 DECISIONS，操作细节移出常读文档。"
                )
    return warnings


def ensure_gitignore(root: Path) -> None:
    path = hpath(root, ".gitignore")
    existing = path.read_text(encoding="utf-8", errors="replace").splitlines() if path.is_file() else []
    desired = ["runs/", "snapshots/", "archive/runs/", "archive/snapshots/", "*.tmp", ".lock"]
    missing = [line for line in desired if line not in existing]
    if missing:
        atomic_write(path, "\n".join(existing + missing) + "\n")


def init_existing(root: Path) -> int:
    protocol_status = ensure_protocol(root)
    if install_agent_block(root):
        print("已同步 AGENTS.md 接入块。")
    synced_adapters = []
    for name in ADAPTERS:
        if adapter_installed(root, name):
            if install_adapter(root, name) != "unchanged":
                synced_adapters.append(name)
    if synced_adapters:
        print(f"已同步已有适配器：{', '.join(synced_adapters)}")
    if protocol_status != "unchanged":
        verb = "创建" if protocol_status == "created" else "更新"
        print(f"已{verb}通用 Agent 协议：{HARNESS}/{PROTOCOL}")
    config = load_config(root)
    (root / HARNESS / "runs").mkdir(exist_ok=True)
    (root / HARNESS / "snapshots").mkdir(exist_ok=True)
    for filename, template in (
        (DESIGN, design_template),
        (RUNBOOK, runbook_template),
        (DECISIONS, decisions_template),
    ):
        if not hpath(root, filename).is_file():
            atomic_write(hpath(root, filename), template(config.get("project", root.name)))
            print(f"已补齐 {HARNESS}/{filename}")
    ensure_gitignore(root)
    config_changed = False
    if config.get("tool_version") != TOOL_VERSION:
        config["tool_version"] = TOOL_VERSION
        config_changed = True
    if config.get("protocol_version") != PROTOCOL_VERSION:
        config["protocol_version"] = PROTOCOL_VERSION
        config_changed = True
    if config_changed:
        write_json(hpath(root, CONFIG), config)
    state = load_state(root)
    state.pop("_loaded_old_schema", None)
    save_state(root, state)
    print(f"Harness 已存在于：{root}")
    print("下一步：在该目录运行 `vh status`。")
    return 0


def init_new(root: Path, args: argparse.Namespace) -> int:
    name = args.name or root.name or "project"
    hdir = root / HARNESS
    (hdir / "runs").mkdir(exist_ok=True)
    (hdir / "snapshots").mkdir(exist_ok=True)
    ts = now_iso()
    config = {
        "schema": 1,
        "tool": "vibe-harness",
        "tool_version": TOOL_VERSION,
        "protocol_version": PROTOCOL_VERSION,
        "project": name,
        "created_at": ts,
        "checks": [],
    }
    state = {
        "schema": STATE_SCHEMA,
        "next_id": 1,
        "active_id": None,
        "tasks": [],
        "history": [
            {
                "id": new_event_id(),
                "at": ts,
                "event": "init",
                "task": None,
                "detail": f"initialized {name}",
            }
        ],
        "updated_at": ts,
    }
    write_json(hpath(root, CONFIG), config)
    write_json(hpath(root, STATE), state)
    atomic_write(hpath(root, DESIGN), design_template(name))
    atomic_write(hpath(root, RUNBOOK), runbook_template(name))
    atomic_write(hpath(root, DECISIONS), decisions_template(name))
    install_protocol(root)
    ensure_gitignore(root)
    save_state(root, state)
    install_agent_block(root)
    print(f"已初始化 Harness：{root}")
    print(f"文档：{HARNESS}/AGENT_PROTOCOL.md、{HARNESS}/DESIGN.md、{HARNESS}/RUNBOOK.md、{HARNESS}/DECISIONS.md、{HARNESS}/TASKS.md")
    print("任何读 AGENTS.md 的编码 Agent 会自动看到规则；其他工具可运行 `vh adapters install <工具>` 或 `vh prompt`。")
    suggestions = suggest_checks(root)
    if suggestions:
        print("检测到可以配置的检查：")
        for label, cmd in suggestions:
            print(f"  vh check add --name {label} '{cmd}'")
    else:
        print("下一步：配置至少一个真实检查（测试/构建/类型检查）。")
    print("  vh check add --name test '<真实的测试命令>'")
    print("  vh add '第一个任务' --accept '可验证的完成标准' --allow 'src/**'")
    print("然后看 `vh status`；它会告诉你下一步命令。")
    return 0


def cmd_init(args: argparse.Namespace) -> int:
    target = args.root.expanduser().resolve() if args.root else Path.cwd().resolve()
    found = find_root(target)
    if found:
        with harness_lock(found):
            return init_existing(found)
    target.mkdir(parents=True, exist_ok=True)
    (target / HARNESS).mkdir(parents=True, exist_ok=True)
    with harness_lock(target):
        # Another process may have initialized it while we waited for the lock.
        raced = find_root(target)
        if raced:
            return init_existing(raced)
        return init_new(target, args)


def cmd_status(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    active_id = state.get("active_id")
    active = task_by_id(state, active_id) if active_id else None
    checks = config.get("checks", [])
    doc_warnings = doc_budget_warnings(root)
    archived_count = count_archived_tasks(root)
    if args.json:
        payload = {
            "root": str(root),
            "project": config.get("project"),
            "active": active,
            "checks": checks,
            "tasks": state["tasks"],
            "archived_tasks": archived_count,
            "warnings": doc_warnings,
            "next": next_action(root, state, config),
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0
    print(f"Harness：{config.get('project', root.name)}  ·  {root}")
    print(f"工具：vh {TOOL_VERSION}  ·  协议：{HARNESS}/{PROTOCOL}  ·  文档：{HARNESS}/DESIGN.md、{HARNESS}/RUNBOOK.md、{HARNESS}/TASKS.md（历史决策看 DECISIONS.md）")
    print(f"检查命令：{len(checks)} 个" + (f" — {', '.join(c.get('name', 'check') for c in checks)}" if checks else "（尚未配置）"))
    print()
    if active:
        print(f"当前任务：{active['id']}  [{STATUS_LABELS.get(active['status'], active['status'])}]  {active['title']}")
        print(f"  允许修改：{', '.join(active.get('allowed_paths', []))}")
        for criterion in acceptance_items(active):
            print(f"  验收：{acceptance_label(criterion)}")
        if active.get("plan"):
            print(f"  方案：{short(active['plan'], 500)}")
        if active.get("blocked_reason"):
            print(f"  阻塞：{active['blocked_reason']}")
        print_verify_summary(active)
        lv = active.get("last_verify")
        if lv and lv.get("ok") and not last_verify_current(root, active, config):
            print("注意：验证后代码或检查配置又有改动，最近一次验证已过期；需要重新 `vh verify`。")
    else:
        print("当前任务：无")
    print()
    counts: dict[str, int] = {}
    for t in state["tasks"]:
        counts[t["status"]] = counts.get(t["status"], 0) + 1
    if counts:
        print("任务统计：" + "  ".join(f"{STATUS_LABELS.get(k, k)} {v}" for k, v in sorted(counts.items(), key=lambda kv: STATUS_ORDER.get(kv[0], 9))))
    if archived_count:
        print(f"另有归档任务 {archived_count} 个（`vh list --all` 查看，`vh show <ID>` 读取详情）。")
    print()
    print("下一步：")
    print(f"  {next_action(root, state, config)}")
    for warning in doc_warnings:
        print("WARN: " + warning)
    return 0


def cmd_next(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    print(next_action(root, state, config))
    return 0


def cmd_add(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    title = args.title.strip()
    if not title:
        raise VHError("任务标题不能为空。")
    acceptance = rebuild_acceptance([], args.acceptance, args.manual_acceptance)
    if not acceptance:
        raise VHError(
            "缺少验收标准。请至少写一条可验证的完成标准，例如：\n"
            "  vh add '导出订单 CSV' --accept '未登录返回 401' --allow 'src/export/**'\n"
            "只能由真人验证的标准请改用 --manual-accept（例如真机、主观体验、对外部系统的不可逆操作）。"
        )
    allowed = [a.strip() for a in args.allowed if a.strip()]
    if not allowed:
        raise VHError(
            "缺少允许修改范围。用 --allow 指定路径 glob，例如 --allow 'src/export/**' --allow 'tests/export/**'。"
        )
    deps = []
    for raw in args.depends:
        dep = normalize_task_id(raw)
        if task_by_id(state, dep) is None and archived_task_by_id(root, dep) is None:
            raise VHError(f"依赖任务不存在：{raw}")
        if dep not in deps:
            deps.append(dep)
    tid = allocate_task_id(root, state)
    ts = now_iso()
    task = {
        "id": tid,
        "title": title,
        "description": args.description or "",
        "priority": args.priority,
        "risk": args.risk,
        "status": "todo",
        "acceptance": acceptance,
        "allowed_paths": allowed,
        "depends_on": deps,
        "plan": None,
        "summary": None,
        "created_at": ts,
        "updated_at": ts,
        "started_at": None,
        "submitted_at": None,
        "completed_at": None,
        "last_verify": None,
        "check_contract": None,
        "submitted_digest": None,
        "reviewed_digest": None,
        "amendments": [],
        "reviews": [],
    }
    state["tasks"].append(task)
    add_history(state, "task_added", tid, title)
    save_state(root, state)
    print(f"已创建 {tid}：{title}")
    for item in acceptance:
        print(f"  {acceptance_label(item)}")
    print(f"下一步：vh plan {tid} --text '实现思路、改动文件、风险、验证方法'")
    return 0


def cmd_plan(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    task = get_task(state, args.task)
    if task["status"] not in ("todo", "planned"):
        raise VHError(
            f"{task['id']} 当前状态为 {task['status']}，不能重写计划。"
            f"doing 状态可用 `vh amend {task['id']} --plan-text '新方案' --reason '原因'`（会作废旧验证）。"
        )
    plan = read_text_input(args.text, args.file, "方案")
    if len(plan) > 100_000:
        raise VHError("方案太长（超过 100000 字符）；请精简为可执行计划后重试。")
    task["plan"] = plan
    task["status"] = "planned"
    task["updated_at"] = now_iso()
    add_history(state, "planned", task["id"], short(plan, 200))
    save_state(root, state)
    print(f"{task['id']} 已记录方案。")
    print(f"下一步：vh start {task['id']}  （或先向用户确认方案）")
    return 0


def cmd_start(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    task = get_task(state, args.task)
    if state.get("active_id"):
        other = state["active_id"]
        raise VHError(f"已有当前任务 {other}；完成、阻塞或审阅后再启动另一个任务。")
    if task["status"] != "planned":
        raise VHError(
            f"{task['id']} 状态为 {task['status']}，只有 planned（已规划）才能启动。先运行 `vh plan {task['id']} ...`。"
        )
    missing = [d for d in task.get("depends_on", []) if not dep_satisfied(root, state, d)]
    if missing:
        raise VHError(f"依赖尚未完成：{', '.join(missing)}。先完成依赖任务。")
    checks = normalize_checks(config.get("checks", []))
    if not checks:
        raise VHError(
            "尚未配置检查命令，不能启动任务。先运行：\n"
            "  vh check add --name test '<真实的测试/构建命令>'\n"
            "再运行 vh start。检查配置在任务期间只允许追加，不允许替换或删除。"
        )
    snapshot = snapshot_project(root)
    save_snapshot(root, task["id"], snapshot)
    ts = now_iso()
    task["status"] = "doing"
    task["started_at"] = ts
    task["updated_at"] = ts
    task["last_verify"] = None
    task["summary"] = None
    task["reviews"] = []
    task["check_contract"] = checks
    task["submitted_digest"] = None
    task["reviewed_digest"] = None
    for item in acceptance_items(task):
        item["status"] = "pending"
        item["confirmed_by"] = None
        item["confirmed_at"] = None
        item["confirm_note"] = None
        item["evidence_digest"] = None
    task["attempts"] = int(task.get("attempts", 0)) + 1
    state["active_id"] = task["id"]
    add_history(state, "started", task["id"], f"{len(snapshot)} file baseline; {len(checks)} check(s)")
    save_state(root, state)
    print(f"已启动 {task['id']}。基线快照：{len(snapshot)} 个文件。")
    print(f"绑定检查：{', '.join(check['name'] for check in checks)}（任务期间可以追加，不能替换或删除）。")
    for warning in doc_budget_warnings(root):
        print("WARN: " + warning)
    print(f"现在按方案修改；完成后：vh verify {task['id']}")
    return 0


def run_one_check(root: Path, check: dict[str, Any]) -> tuple[int, str, bool]:
    command = check.get("command", "")
    timeout = int(check.get("timeout_seconds", 900))
    shell = "/bin/bash" if Path("/bin/bash").exists() else None
    posix = os.name != "nt"
    try:
        proc = subprocess.Popen(
            command,
            shell=True,
            cwd=root,
            executable=shell,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
            start_new_session=posix,
        )
        try:
            out, _ = proc.communicate(timeout=timeout)
            text = out or ""
            if len(text) > MAX_CHECK_OUTPUT:
                half = MAX_CHECK_OUTPUT // 2
                text = text[:half] + "\n... [OUTPUT TRUNCATED] ...\n" + text[-half:]
            return proc.returncode, text, False
        except subprocess.TimeoutExpired:
            # subprocess.run's timeout only kills the direct shell.  Tests that
            # spawn compilers/servers would otherwise keep writing after vh
            # has returned.  Start a new session and tear down the whole group.
            try:
                if posix:
                    os.killpg(proc.pid, signal.SIGKILL)
                else:
                    proc.kill()
            except (ProcessLookupError, PermissionError):
                pass
            try:
                out, _ = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                out = ""
                proc.kill()
            text = out or ""
            return 124, text + f"\n[TIMEOUT after {timeout}s]\n", True
    except OSError as exc:
        return 1, f"cannot execute check: {exc}\n", False


def cmd_verify(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    if args.task:
        task = get_task(state, args.task)
        if task["id"] != state.get("active_id"):
            raise VHError(f"{task['id']} 不是当前任务；当前任务是 {state.get('active_id') or '无'}。")
    else:
        if not state.get("active_id"):
            raise VHError("没有当前任务。先用 `vh start <task-id>` 启动任务。")
        task = get_task(state, state["active_id"])
    if task.get("status") != "doing":
        raise VHError(f"{task['id']} 当前为 {task['status']}，只有 doing 状态可以验证。")
    checks = normalize_checks(config.get("checks", []))
    if not checks:
        raise VHError(
            "未配置检查命令，不能把'能跑'当验证。\n"
            "  先运行：vh check add --name test '<真实的测试/构建命令>'\n"
            "  查看现有检查：vh check list"
        )
    contract = task.get("check_contract")
    if contract is not None:
        problem = check_contract_problem(checks, contract)
        if problem:
            raise VHError(
                f"{problem}。任务开始时绑定的检查不能替换或删除；恢复原检查后再验证，"
                "或取消任务后重新开始。"
            )
    else:
        # State from vh <= 0.2 did not record the contract.  Bind the current
        # set once so changes made from this point on are detectable.
        task["check_contract"] = checks
    before = load_snapshot(root, task["id"])
    precheck_snapshot = snapshot_project(root)
    changed = changed_files(before, precheck_snapshot)
    violations = [path for path in changed if not path_is_allowed(path, task.get("allowed_paths", []))]
    checks_digest_before = checks_digest(checks)
    stamp = _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    run_id = f"{task['id']}-{stamp}-{secrets.token_hex(2)}"
    run_dir = hpath(root, "runs")
    run_dir.mkdir(parents=True, exist_ok=True)
    log_path = run_dir / f"{run_id}.log"
    lines: list[str] = []
    started = now_iso()
    overall = True
    results: list[dict[str, Any]] = []
    scope_ok = not violations
    checks_stable = True
    files_during_checks: list[str] = []
    config_changed_during_checks = False

    def log(line: str = "") -> None:
        lines.append(line)

    log(f"task: {task['id']} — {task['title']}")
    log(f"started: {started}")
    log(f"changed files ({len(changed)}): {json.dumps(changed, ensure_ascii=False)}")
    if violations:
        overall = False
        log(f"SCOPE VIOLATION: {json.dumps(violations, ensure_ascii=False)}")
        log(f"allowed paths: {json.dumps(task.get('allowed_paths', []), ensure_ascii=False)}")
        print("范围检查失败。以下改动不在任务允许范围内：")
        for path in violations:
            print(f"  - {path}")
        print(f"允许范围：{', '.join(task.get('allowed_paths', []))}")
        print(f"可撤销改动，或把任务范围更新后重新验证。")
    else:
        print(f"范围检查通过：{len(changed)} 个改动都在允许范围内。")
    if scope_ok:
        for index, check in enumerate(checks, 1):
            if overall is False and getattr(args, "fail_fast", True):
                results.append(
                    {
                        "name": check.get("name", "check"),
                        "command": check.get("command", ""),
                        "returncode": 125,
                        "skipped": True,
                    }
                )
                log(f"\n[{index}/{len(checks)}] {check.get('name', 'check')}: SKIPPED after earlier failure")
                continue
            name = check.get("name", "check")
            cmd = check.get("command", "")
            print(f"\n[{index}/{len(checks)}] {name}: {cmd}")
            log(f"\n===== {name} =====\n$ {cmd}")
            t0 = time.monotonic()
            rc, output, timed_out = run_one_check(root, check)
            dur = time.monotonic() - t0
            log(output.rstrip())
            log(f"\n[exit {rc} in {dur:.2f}s]")
            if output.strip():
                display = output if len(output) <= 12000 else output[:4000] + "\n... [truncated] ...\n" + output[-6000:]
                print(display.rstrip())
            else:
                print("(no output)")
            print(f"  -> {'PASS' if rc == 0 else 'FAIL'}  (exit {rc}, {dur:.2f}s)")
            results.append(
                {
                    "name": name,
                    "command": cmd,
                    "returncode": rc,
                    "duration_seconds": round(dur, 3),
                    "timed_out": timed_out,
                }
            )
            if rc != 0:
                overall = False
    # Tests/builds may create or touch files.  A PASS is only meaningful for
    # the snapshot the checks actually saw.  If something changed while they
    # were running, reject the run rather than signing off on the new tree.
    finished = now_iso()
    final_snapshot = snapshot_project(root)
    final_changed = changed_files(before, final_snapshot)
    files_during_checks = changed_files(precheck_snapshot, final_snapshot)
    final_violations = [
        path for path in final_changed if not path_is_allowed(path, task.get("allowed_paths", []))
    ]
    if files_during_checks:
        checks_stable = False
        overall = False
        print("检查执行期间文件发生了变化，无法证明检查验证了最终内容：")
        for path in files_during_checks:
            print(f"  - {path}")
        print("请先完成生成/格式化，确保检查只读取或写被忽略的产物，然后重新运行 `vh verify`。")
        log(f"FILES CHANGED DURING CHECKS: {json.dumps(files_during_checks, ensure_ascii=False)}")
    if final_changed != changed:
        log(f"changed files after checks ({len(final_changed)}): {json.dumps(final_changed, ensure_ascii=False)}")
    if scope_ok and final_violations and set(final_violations) != set(violations):
        print("检查执行后出现范围外改动，验证失败：")
        for path in final_violations:
            print(f"  - {path}")
        log(f"SCOPE VIOLATION after checks: {json.dumps(final_violations, ensure_ascii=False)}")
    changed = final_changed
    violations = final_violations
    scope_ok = not violations
    if not scope_ok:
        overall = False
    try:
        post_checks = normalize_checks(load_config(root).get("checks", []))
    except VHError as exc:
        post_checks = []
        config_changed_during_checks = True
        log(f"cannot reload checks after run: {exc}")
    if checks_digest(post_checks) != checks_digest_before:
        config_changed_during_checks = True
        checks_stable = False
        overall = False
        print("检查配置在验证执行期间发生了变化，本次验证无效；请重新运行 `vh verify`。")
        log("CHECK CONFIG CHANGED DURING CHECKS")
    tree_digest = snapshot_digest(final_snapshot)
    summary = {
        "schema": 2,
        "id": run_id,
        "task": task["id"],
        "started_at": started,
        "finished_at": finished,
        "ok": bool(overall),
        "scope_ok": scope_ok,
        "changed_files": changed,
        "scope_violations": violations,
        "tree_digest": tree_digest,
        "checks_digest": checks_digest_before,
        "checks_stable": checks_stable,
        "files_changed_during_checks": files_during_checks,
        "config_changed_during_checks": config_changed_during_checks,
        "checks": results,
        "log": str(log_path.relative_to(root)),
    }
    write_json(run_dir / f"{run_id}.json", summary)
    log(f"\nfinished: {finished}\noverall: {'PASS' if overall else 'FAIL'}")
    atomic_write(log_path, "\n".join(lines) + "\n")
    task["last_verify"] = {
        "run_id": run_id,
        "ok": bool(overall),
        "at": finished,
        "tree_digest": tree_digest,
        "changed_files": changed,
        "scope_violations": violations,
        "checks": [{"name": r["name"], "returncode": r["returncode"]} for r in results],
        "checks_digest": checks_digest_before,
        "checks_stable": checks_stable,
    }
    task["updated_at"] = finished
    add_history(state, "verify_pass" if overall else "verify_fail", task["id"], run_id)
    save_state(root, state)
    print()
    print(f"日志：{log_path.relative_to(root)}")
    if overall:
        print(f"验证通过。下一步：vh submit {task['id']} --summary '完成了什么、如何验证'")
        return 0
    print(f"验证未通过。修复后重新运行：vh verify {task['id']}")
    return 1


def cmd_submit(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    task = get_task(state, args.task)
    if state.get("active_id") != task["id"] or task.get("status") != "doing":
        raise VHError(f"{task['id']} 不是 doing 状态的当前任务，不能提交。")
    lv = task.get("last_verify")
    if not lv or not lv.get("ok"):
        raise VHError(
            f"{task['id']} 还没有通过的验证。先运行：vh verify {task['id']}"
        )
    stale = verification_stale_reason(root, task, config)
    if stale:
        raise VHError(stale)
    summary = read_text_input(args.summary, args.file, "提交摘要")
    task["summary"] = summary
    task["status"] = "review"
    task["submitted_digest"] = lv.get("tree_digest")
    task["reviewed_digest"] = None
    task["submitted_at"] = now_iso()
    task["updated_at"] = now_iso()
    add_history(state, "submitted", task["id"], short(summary, 200))
    save_state(root, state)
    print(f"{task['id']} 已提交审阅。")
    print("下一步：做一次独立复核，然后运行：")
    print(f"  vh review {task['id']} --pass --note '复核结论'")
    print(f"  或 vh review {task['id']} --request-changes --note '需要改的地方'")
    return 0


def cmd_review(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    task = get_task(state, args.task)
    if task.get("status") != "review":
        raise VHError(f"{task['id']} 状态为 {task.get('status')}，只有 review 状态可以记录审阅。")
    note = args.note.strip()
    if not note:
        raise VHError("审阅结论不能为空。用 --note 写清楚通过或打回的依据。")
    if args.approve and task.get("risk") == "high" and args.by != "human":
        raise VHError(
            f"{task['id']} 标记为 high risk；通过并完成必须由人复核：\n"
            f"  vh review {task['id']} --pass --by human --note '人的复核结论'"
        )
    if args.approve:
        stale = verification_stale_reason(root, task, config)
        if stale:
            raise VHError(
                f"{stale}\n任务仍在 review。先运行 `vh review {task['id']} --request-changes --note '重新验证'`，"
                "回到 doing 后重新 verify、submit。"
            )
        lv = task.get("last_verify") or {}
        digest = lv.get("tree_digest")
        pending_manual = []
        for item in acceptance_items(task):
            if item.get("manual"):
                if item.get("status") != "satisfied" or item.get("confirmed_by") != "human":
                    pending_manual.append(item)
                elif item.get("evidence_digest") != digest:
                    pending_manual.append(item)
        if pending_manual:
            lines = [
                f"还有未确认或确认已过期的人工验收项（{item.get('id')}）：{item.get('text')}"
                for item in pending_manual
            ]
            raise VHError(
                "\n".join(lines)
                + f"\n先由真人确认当前已验证版本：`vh confirm {task['id']} <A1> --by human --note '验收依据'`。"
            )
    review = {
        "at": now_iso(),
        "result": "pass" if args.approve else "changes_requested",
        "by": args.by,
        "note": note,
        "tree_digest": (task.get("last_verify") or {}).get("tree_digest") if args.approve else None,
    }
    task.setdefault("reviews", []).append(review)
    task["updated_at"] = review["at"]
    if args.approve:
        digest = task["last_verify"]["tree_digest"]
        for item in acceptance_items(task):
            if not item.get("manual"):
                item["status"] = "satisfied"
                item["confirmed_by"] = args.by
                item["confirmed_at"] = review["at"]
                item["confirm_note"] = "review --pass"
                item["evidence_digest"] = digest
        task["status"] = "done"
        task["completed_at"] = review["at"]
        task["reviewed_digest"] = digest
        state["active_id"] = None
        add_history(state, "review_pass", task["id"], note)
        save_state(root, state)
        print(f"{task['id']} 已完成。")
        print("下一步：vh status  查看下一个任务。")
        return 0
    task["status"] = "doing"
    task["last_verify"] = None
    task["summary"] = None
    task["submitted_digest"] = None
    task["reviewed_digest"] = None
    reset_manual_acceptance(task)
    add_history(state, "review_changes_requested", task["id"], note)
    save_state(root, state)
    print(f"{task['id']} 已打回 doing。按审阅意见修改后重新运行：vh verify {task['id']}")
    return 0


def cmd_confirm(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    task = get_task(state, args.task)
    if state.get("active_id") != task["id"] or task.get("status") not in ("doing", "review"):
        raise VHError(f"{task['id']} 不是 doing/review 状态的当前任务，不能确认验收项。")
    if args.by != "human":
        raise VHError("人工验收项只能由真实的人确认：请由人运行并传 `--by human`；不能冒用 human。")
    note = args.note.strip()
    if not note:
        raise VHError("确认人工验收项需要 --note 说明验收依据。")
    stale = verification_stale_reason(root, task, config)
    if stale:
        raise VHError(f"{stale}\n先验证当前代码版本，再确认该版本的人工验收项。")
    lv = task.get("last_verify") or {}
    digest = lv.get("tree_digest")
    items_by_id = {item.get("id"): item for item in acceptance_items(task)}
    ids: list[str] = []
    for raw in args.items:
        item_id = normalize_item_id(raw)
        if item_id not in items_by_id:
            raise VHError(f"找不到验收项 {raw}。用 `vh show {task['id']}` 查看 A1、A2 等 ID。")
        if item_id not in ids:
            ids.append(item_id)
    non_manual = [item_id for item_id in ids if not items_by_id[item_id].get("manual")]
    if non_manual:
        raise VHError(
            f"{', '.join(non_manual)} 是自动验收项，无需人工确认；"
            f"审阅通过时由 `vh review --pass` 记录。只有 `--manual-accept` 创建的项可用 confirm。"
        )
    for item_id in ids:
        item = items_by_id[item_id]
        item["status"] = "satisfied"
        item["confirmed_by"] = "human"
        item["confirmed_at"] = now_iso()
        item["confirm_note"] = note
        item["evidence_digest"] = digest
    task["updated_at"] = now_iso()
    add_history(state, "acceptance_confirmed", task["id"], f"{', '.join(ids)} by human: {short(note, 200)}")
    save_state(root, state)
    print(f"已记录人工验收：{', '.join(ids)}。")
    print(f"下一步：{next_action(root, state, config)}")
    return 0


def cmd_block(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    task = get_task(state, args.task)
    if task["status"] in ("done", "cancelled"):
        raise VHError(f"{task.get('status')} 任务不能阻塞。")
    if task["status"] == "blocked":
        raise VHError(f"{task['id']} 已经是 blocked。")
    reason = args.reason.strip()
    if not reason:
        raise VHError("需要 --reason 说明具体阻塞条件。")
    task["blocked_previous_status"] = task["status"]
    task["status"] = "blocked"
    task["blocked_reason"] = reason
    task["updated_at"] = now_iso()
    add_history(state, "blocked", task["id"], reason)
    save_state(root, state)
    print(f"{task['id']} 已阻塞：{short(reason, 200)}")
    print(f"解除后：vh resume {task['id']}")
    return 0


def cmd_resume(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    task = get_task(state, args.task)
    if task.get("status") != "blocked":
        raise VHError(f"{task['id']} 不是 blocked 状态。")
    previous = task.pop("blocked_previous_status", None) or ("doing" if state.get("active_id") == task["id"] else "todo")
    task["status"] = previous
    task["updated_at"] = now_iso()
    add_history(state, "resumed", task["id"], f"from blocked to {previous}")
    save_state(root, state)
    print(f"{task['id']} 已恢复为 {previous}。")
    print(f"下一步：{next_action(root, state, load_config(root))}")
    return 0


def cmd_amend(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    task = get_task(state, args.task)
    if task.get("status") in ("done", "cancelled", "review", "blocked"):
        raise VHError(
            f"{task['id']} 当前为 {task.get('status')}；只有 todo/planned/doing 状态可以用 amend 修改。"
        )
    reason = args.reason.strip()
    if not reason:
        raise VHError("amend 需要 --reason 说明为什么更改；这会把前后值写入审计记录。")
    started = bool(task.get("started_at")) or task.get("status") == "doing"
    before: dict[str, Any] = {}
    after: dict[str, Any] = {}
    changed: list[str] = []

    def record(field: str, old: Any, new: Any) -> None:
        before[field] = json.loads(json.dumps(old, ensure_ascii=False))
        after[field] = json.loads(json.dumps(new, ensure_ascii=False))
        changed.append(field)

    if args.title is not None:
        title = args.title.strip()
        if not title:
            raise VHError("标题不能为空。")
        if title != task.get("title"):
            record("title", task.get("title"), title)
            task["title"] = title
    if args.acceptance is not None or args.manual_acceptance is not None:
        old_items = acceptance_items(task)
        acceptance = rebuild_acceptance(old_items, args.acceptance, args.manual_acceptance)
        if not acceptance:
            raise VHError("验收标准不能为空。")
        if acceptance != old_items:
            old_pairs = {(bool(item.get("manual")), item.get("text")) for item in old_items}
            new_pairs = {(bool(item.get("manual")), item.get("text")) for item in acceptance}
            removed = old_pairs - new_pairs
            if started and removed and args.by != "human":
                raise VHError(
                    "任务开始后不能由 Agent 删除或改写验收标准："
                    + "、".join(f"{'人工' if manual else '自动'}「{text}」" for manual, text in sorted(removed))
                    + "。这需要真人确认并传 `--by human`，或保留原验收项只追加新的标准。"
                )
            record("acceptance", old_items, acceptance)
            task["acceptance"] = acceptance
    if args.allowed is not None:
        allowed = [a.strip() for a in args.allowed if a.strip()]
        if not allowed:
            raise VHError("允许修改范围不能为空。")
        if allowed != task.get("allowed_paths"):
            if started and args.by != "human":
                raise VHError(
                    "任务开始后变更允许范围需要由真人确认并传 `--by human`；"
                    "不要让 Agent 为已经完成的修改事后扩大范围。"
                )
            record("allowed_paths", task.get("allowed_paths", []), allowed)
            task["allowed_paths"] = allowed
    if args.depends is not None:
        if task.get("status") == "doing":
            raise VHError("任务已经开始，不能修改依赖；如需求变化请取消后重建任务。")
        deps = []
        for raw in args.depends:
            dep = normalize_task_id(raw)
            if dep == task["id"]:
                raise VHError("任务不能依赖自己。")
            if task_by_id(state, dep) is None and archived_task_by_id(root, dep) is None:
                raise VHError(f"依赖任务不存在：{raw}")
            if dep not in deps:
                deps.append(dep)
        if deps != task.get("depends_on", []):
            old_deps = task.get("depends_on", [])
            task["depends_on"] = deps
            cycles = dependency_cycles(state)
            if cycles:
                raise VHError("修改后的依赖关系形成了环：" + " → ".join(cycles[0]))
            record("depends_on", old_deps, deps)
    if args.priority is not None:
        if args.priority != task.get("priority"):
            record("priority", task.get("priority"), args.priority)
            task["priority"] = args.priority
    if args.risk is not None:
        if args.risk != task.get("risk"):
            if started and task.get("risk") == "high" and args.risk != "high" and args.by != "human":
                raise VHError(
                    "high risk 任务开始后降级必须由真人确认并传 `--by human`；"
                    "不能由 Agent 自行移除人审门槛。"
                )
            record("risk", task.get("risk"), args.risk)
            task["risk"] = args.risk
    if args.description is not None:
        if args.description != task.get("description"):
            record("description", task.get("description"), args.description)
            task["description"] = args.description
    if args.plan_text is not None or args.plan_file is not None:
        plan = read_text_input(args.plan_text, args.plan_file, "方案")
        if len(plan) > 100_000:
            raise VHError("方案太长（超过 100000 字符）；请精简为可执行计划后重试。")
        if plan != task.get("plan"):
            record("plan", task.get("plan"), plan)
            task["plan"] = plan
            if task.get("status") == "todo":
                task["status"] = "planned"
    if not changed:
        raise VHError(
            "没有要修改的字段。可用：--title / --accept / --manual-accept / --allow / --depends / --priority / --risk / "
            "--description / --plan-text / --plan-file。"
        )
    if task.get("status") == "doing":
        task["last_verify"] = None
        task["submitted_digest"] = None
        task["reviewed_digest"] = None
    task.setdefault("amendments", []).append(
        {
            "at": now_iso(),
            "by": args.by,
            "reason": reason,
            "fields": changed,
            "before": before,
            "after": after,
        }
    )
    task["updated_at"] = now_iso()
    add_history(state, "amended", task["id"], f"{', '.join(changed)} · by {args.by} · {short(reason, 200)}")
    save_state(root, state)
    print(f"{task['id']} 已修改：{', '.join(changed)}。")
    if task.get("status") == "doing":
        print(f"任务进行中，之前的验证已失效；完成后重新运行 `vh verify {task['id']}`。")
    print(f"下一步：{next_action(root, state, load_config(root))}")
    return 0


def cmd_cancel(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    task = get_task(state, args.task)
    if task.get("status") in ("done", "cancelled"):
        raise VHError(f"{task['id']} 已经是 {task.get('status')}，不能取消。")
    reason = args.reason.strip()
    if not reason:
        raise VHError("需要 --reason 说明为什么取消任务。")
    task["status"] = "cancelled"
    task["cancel_reason"] = reason
    task["cancelled_at"] = now_iso()
    task["updated_at"] = now_iso()
    if state.get("active_id") == task["id"]:
        state["active_id"] = None
    add_history(state, "cancelled", task["id"], reason)
    save_state(root, state)
    print(f"{task['id']} 已取消。")
    print(f"下一步：{next_action(root, state, load_config(root))}")
    return 0


def cmd_check(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    sub = args.check_command
    checks = config.setdefault("checks", [])
    active = task_by_id(state, state.get("active_id")) if state.get("active_id") else None
    if sub == "list":
        if not checks:
            print("尚未配置检查命令。用 `vh check add --name test '<命令>'` 添加。")
        else:
            print("已配置的检查（按顺序运行）：")
            for line in check_descriptions(config):
                print(line)
        return 0
    if sub == "add":
        if active and active.get("status") in ("review", "blocked"):
            raise VHError(
                f"{active['id']} 当前为 {active.get('status')}，不能追加检查；"
                "先打回 doing 或解除阻塞，再在 doing 中追加。"
            )
        command = args.command.strip()
        if not command:
            raise VHError("检查命令不能为空。")
        name = (args.name or command.split()[0]).strip()
        if any(c.get("name") == name for c in checks):
            raise VHError(f"已存在同名检查 {name}；用别的 --name 或先移除旧的。")
        timeout = int(args.timeout)
        if timeout < 1 or timeout > 86400:
            raise VHError("--timeout 必须在 1 到 86400 秒之间。")
        checks.append({"name": name, "command": command, "timeout_seconds": timeout})
        active = task_by_id(state, state.get("active_id")) if state.get("active_id") else None
        if active and active.get("status") == "doing":
            active["last_verify"] = None
            active["submitted_digest"] = None
            active["reviewed_digest"] = None
            active["updated_at"] = now_iso()
        add_history(state, "check_added", active["id"] if active else None, f"{name}: {command}")
        write_json(hpath(root, CONFIG), config)
        save_state(root, state)
        print(f"已添加检查 {name}：{command}")
        if active and active.get("status") == "doing":
            print(f"任务进行中，之前的验证已失效；完成后重新运行 `vh verify {active['id']}`。")
        return 0
    if sub == "remove":
        if active:
            raise VHError(
                f"存在活动任务 {active['id']}（{active.get('status')}），不能移除检查命令。"
                "任务开始后绑定的检查只能追加；完成或取消任务后再移除。"
            )
        key = args.key
        found = None
        if key.isdigit():
            idx = int(key) - 1
            if 0 <= idx < len(checks):
                found = idx
        if found is None:
            for idx, c in enumerate(checks):
                if c.get("name") == key:
                    found = idx
                    break
        if found is None:
            raise VHError(f"找不到检查：{key}")
        removed = checks.pop(found)
        add_history(state, "check_removed", None, removed.get("name", ""))
        write_json(hpath(root, CONFIG), config)
        save_state(root, state)
        print(f"已移除检查 {removed.get('name')}。")
        return 0
    raise VHError("未知 check 子命令。")


RUN_FILE_RE = re.compile(
    r"^(?P<task>T-\d+)-(?P<date>\d{8})-(?P<time>\d{6})-(?P<nonce>[0-9a-z]+)"
    r"\.(?P<kind>json|log)(?:\.gz)?$"
)


def run_file_info(path: Path) -> dict[str, str] | None:
    match = RUN_FILE_RE.match(path.name)
    if not match:
        return None
    return {
        "task": match.group("task"),
        "date": match.group("date"),
        "run_id": f"{match.group('task')}-{match.group('date')}-{match.group('time')}-{match.group('nonce')}",
    }


def list_run_files(root: Path, include_archive: bool = False) -> list[Path]:
    directories = [hpath(root, "runs")]
    if include_archive:
        directories.append(archive_path(root, ARCHIVE_RUNS))
    files: list[Path] = []
    for directory in directories:
        if not directory.is_dir():
            continue
        for path in sorted(directory.rglob("*")):
            if path.is_file() and run_file_info(path) is not None:
                files.append(path)
    return files


def run_archive_candidates(root: Path) -> list[Path]:
    grouped: dict[str, dict[str, list[Path]]] = {}
    for path in list_run_files(root):
        info = run_file_info(path)
        if info is None:
            continue
        grouped.setdefault(info["task"], {}).setdefault(info["run_id"], []).append(path)
    candidates: list[Path] = []
    for runs in grouped.values():
        ordered = sorted(runs, reverse=True)
        for run_id in ordered[KEEP_RUNS_PER_TASK:]:
            candidates.extend(sorted(runs[run_id]))
    return sorted(candidates)


def archive_run_file(root: Path, source: Path) -> Path:
    info = run_file_info(source)
    if info is None:
        raise VHError(f"无法识别运行记录文件名：{source.name}")
    destination = archive_path(root, ARCHIVE_RUNS, info["task"], source.name + ".gz")
    archive_file_gzip(source, destination)
    return destination


def purgeable_run_files(root: Path, before: _dt.date) -> list[Path]:
    files: list[Path] = []
    for path in list_run_files(root, include_archive=True):
        info = run_file_info(path)
        if info is None:
            continue
        try:
            day = _dt.datetime.strptime(info["date"], "%Y%m%d").date()
        except ValueError:
            continue
        if day < before:
            files.append(path)
    return files


def purge_run_files(root: Path, before: _dt.date) -> tuple[int, int]:
    targets = purgeable_run_files(root, before)
    deleted = 0
    freed = 0
    for path in targets:
        try:
            freed += path.stat().st_size
            path.unlink()
            deleted += 1
        except FileNotFoundError:
            continue
    directory = archive_path(root, ARCHIVE_RUNS)
    if directory.is_dir():
        for child in sorted(directory.rglob("*"), key=lambda p: len(p.parts), reverse=True):
            if child.is_dir():
                try:
                    child.rmdir()
                except OSError:
                    pass
    return deleted, freed


def cmd_gc(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    purge_before: _dt.date | None = None
    if getattr(args, "purge_runs_before", None):
        try:
            purge_before = _dt.date.fromisoformat(args.purge_runs_before)
        except ValueError as exc:
            raise VHError(f"--purge-runs-before 需要 YYYY-MM-DD 日期：{args.purge_runs_before}") from exc

    task_candidates = archive_task_candidates(state)
    history_count = max(0, len(state.get("history", [])) - HOT_HISTORY_EVENTS)
    snapshots = terminal_snapshot_files(root, state)
    run_candidates = run_archive_candidates(root)
    purge_files = purgeable_run_files(root, purge_before) if purge_before else []
    purge_set = set(purge_files)
    # A file that will be purged is not also "kept by compression"; keeping
    # the preview and apply lists disjoint also makes their counts match.
    run_candidates = [path for path in run_candidates if path not in purge_set]
    run_bytes = sum(path.stat().st_size for path in run_candidates if path.exists())
    purge_bytes = sum(path.stat().st_size for path in purge_files if path.exists())
    snapshot_bytes = sum(path.stat().st_size for path, _ in snapshots if path.exists())

    if not args.apply:
        print("vh gc 预览（尚未修改文件）")
        print(
            f"  任务：{len(task_candidates)} 个终态任务将进入 archive/tasks/"
            + (f"（{', '.join(t['id'] for t in task_candidates[:8])}{' …' if len(task_candidates) > 8 else ''}）" if task_candidates else "")
        )
        print(f"  历史：{history_count} 条事件将进入 archive/history/")
        print(f"  快照：{len(snapshots)} 个终态快照将压缩（{snapshot_bytes} 字节）")
        print(f"  运行记录：{len(run_candidates)} 个旧文件将压缩（{run_bytes} 字节）")
        if purge_before:
            print(
                f"  永久清理：{len(purge_files)} 个运行文件早于 {purge_before.isoformat()}"
                f"（{purge_bytes} 字节）"
            )
        print("执行：vh gc --apply" + (f" --purge-runs-before {purge_before.isoformat()}" if purge_before else ""))
        return 0

    deleted, freed = purge_run_files(root, purge_before) if purge_before else (0, 0)
    archived_run_files = 0
    for source in run_candidates:
        if source.exists():
            archive_run_file(root, source)
            archived_run_files += 1
    save_state(root, state)
    print("gc 已完成：")
    print(f"  归档终态任务：{len(task_candidates)}")
    print(f"  归档历史事件：{history_count}")
    print(f"  压缩终态快照：{len(snapshots)}")
    print(f"  压缩旧运行文件：{archived_run_files}")
    if purge_before:
        print(
            f"  永久清理运行文件：{deleted} 个，释放 {freed} 字节"
            f"（早于 {purge_before.isoformat()}）"
        )
    return 0


def cmd_list(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    print_all_tasks(
        root,
        state,
        include_done=not args.open,
        json_mode=args.json,
        include_archived=args.all,
    )
    return 0


def cmd_show(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    task, archive_record = task_with_record(root, state, args.task)
    if archive_record:
        print(f"归档任务（只读，归档于 {archive_record.get('archived_at', '')}）：")
    print(f"{task['id']} — {task['title']}")
    print(
        f"状态：{task['status']}（{STATUS_LABELS.get(task['status'], task['status'])}）  ·  "
        f"优先级：{task.get('priority', 'P1')}  ·  风险：{task.get('risk', 'normal')}"
    )
    print(f"创建：{task.get('created_at')}  ·  开始：{task.get('started_at')}  ·  完成：{task.get('completed_at')}")
    if task.get("description"):
        print(f"说明：{task['description']}")
    print("允许修改：")
    for p in task.get("allowed_paths", []):
        print(f"  - {p}")
    print("验收标准：")
    for item in acceptance_items(task):
        print(f"  - {acceptance_label(item)}")
        if item.get("manual") and item.get("status") == "satisfied":
            print(
                f"      确认：{item.get('confirmed_by')} · {item.get('confirmed_at')} · "
                f"{item.get('confirm_note')}"
            )
            if item.get("evidence_digest"):
                print(f"      证据版本：{item.get('evidence_digest', '')[:12]}")
    if task.get("check_contract"):
        print("任务开始绑定的检查：" + "、".join(c.get("name", "check") for c in task["check_contract"]))
    if task.get("depends_on"):
        print("依赖：" + ", ".join(task["depends_on"]))
    if task.get("plan"):
        print("\n方案：")
        print(task["plan"])
    print()
    print_verify_summary(task)
    if task.get("summary"):
        print("\n提交摘要：\n" + task["summary"])
    if task.get("reviews"):
        print("\n审阅记录：")
        for r in task["reviews"]:
            version = f" · {r.get('tree_digest', '')[:12]}" if r.get("tree_digest") else ""
            print(f"  - {r['at']} [{r['result']} by {r['by']}{version}] {r['note']}")
    amendments = task.get("amendments", [])
    if amendments:
        print(f"\n修订记录：共 {len(amendments)} 次（完整前后值保存在任务记录的 amendments 中）")
        for amendment in amendments[-5:]:
            print(
                f"  - {amendment.get('at')} by {amendment.get('by')} · "
                f"{', '.join(amendment.get('fields', []))} · {amendment.get('reason')}"
            )
    if task.get("blocked_reason"):
        print("\n阻塞原因：" + task["blocked_reason"])
    return 0


def cmd_log(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    state = load_state(root)
    history = combined_history(root, state)
    if not args.all and args.limit and args.limit > 0:
        history = history[-args.limit:]
    for entry in history:
        task = f" {entry.get('task')}" if entry.get("task") else ""
        detail = f" · {entry.get('detail')}" if entry.get("detail") else ""
        print(f"{entry.get('at', '')}  {entry.get('event', ''):22}{task}{detail}")
    return 0


def cmd_doctor(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    errors: list[str] = []
    warnings: list[str] = []
    try:
        config = load_config(root)
    except VHError as exc:
        print(f"ERROR config: {exc}")
        return 1
    try:
        state = load_state(root)
    except VHError as exc:
        print(f"ERROR state: {exc}")
        return 1
    for filename in (DESIGN, RUNBOOK, TASKS):
        if not hpath(root, filename).is_file():
            errors.append(f"缺少 {HARNESS}/{filename}")
    if not protocol_path(root).is_file():
        errors.append(f"缺少 {HARNESS}/{PROTOCOL}；运行 `vh init` 同步通用 Agent 协议。")
    if not hpath(root, DECISIONS).is_file():
        warnings.append(f"缺少 {HARNESS}/{DECISIONS}；运行 `vh init` 补齐决策归档模板。")
    warnings.extend(doc_budget_warnings(root))
    try:
        current_checks = normalize_checks(config.get("checks", []))
    except VHError as exc:
        current_checks = []
        errors.append(f"检查配置损坏：{exc}")
    if not config.get("checks"):
        warnings.append("尚未配置检查命令；运行 `vh check add --name test '<命令>'`。")
    if not (root / ".git").exists():
        warnings.append("项目不是 Git 仓库；建议先 git init，便于审阅和回滚。")
    agent_content = (root / "AGENTS.md").read_text(encoding="utf-8", errors="replace") if (root / "AGENTS.md").is_file() else ""
    if "<!-- vibe-harness:begin -->" not in agent_content:
        warnings.append("根目录 AGENTS.md 缺少 vibe-harness 接入块；运行 `vh init` 可补上（保留既有内容）。")
    elif AGENT_BLOCK not in agent_content:
        warnings.append("AGENTS.md 接入块不是当前版本；运行 `vh init` 同步。")
    installed_adapters = [name for name in ADAPTERS if adapter_installed(root, name)]
    if config.get("protocol_version") != PROTOCOL_VERSION:
        warnings.append("config.json 的 protocol_version 不是当前版本；运行 `vh init` 同步。")
    if state.get("active_id"):
        active = task_by_id(state, state["active_id"])
        if not active:
            errors.append(f"active_id {state['active_id']} 不存在")
        elif active.get("status") not in ("doing", "review", "blocked"):
            errors.append(f"活动任务 {active['id']} 状态异常：{active.get('status')}")
        elif active.get("status") == "review":
            stale = verification_stale_reason(root, active, config)
            if stale:
                errors.append(f"待审阅任务 {active['id']} 的证据无效：{stale}")
        if active:
            problem = check_contract_problem(current_checks, active.get("check_contract"))
            if problem:
                errors.append(f"活动任务 {active['id']} 的验证合同损坏：{problem}")
    try:
        archived_pairs = list_archived_tasks(root)
    except VHError as exc:
        archived_pairs = []
        errors.append(f"归档校验失败：{exc}")
    try:
        read_archived_history(root)
    except VHError as exc:
        errors.append(f"历史归档校验失败：{exc}")
    for part, is_snapshot in ((ARCHIVE_SNAPSHOTS, True), (ARCHIVE_RUNS, False)):
        directory = archive_path(root, part)
        if not directory.is_dir():
            continue
        for gz_path in sorted(directory.rglob("*.gz")):
            try:
                validate_gzip_archive(gz_path, snapshot=is_snapshot)
            except VHError as exc:
                errors.append(f"压缩归档校验失败：{exc}")
    archived_ids = {str(task.get("id")) for task, _ in archived_pairs}
    seen=set()
    for task in state["tasks"]:
        tid = task.get("id", "?")
        if tid in seen:
            errors.append(f"重复任务 ID：{tid}")
        seen.add(tid)
        for dep in task.get("depends_on", []):
            if task_by_id(state, dep) is None and dep not in archived_ids:
                errors.append(f"{tid} 依赖不存在：{dep}")
        if task.get("status") == "done":
            pending = [
                item.get("id", "?")
                for item in acceptance_items(task)
                if item.get("status") != "satisfied"
            ]
            if pending:
                errors.append(f"已完成任务 {tid} 仍有未满足的验收项：{', '.join(pending)}")
    archived_seen: set[str] = set()
    archived_by_id: dict[str, dict[str, Any]] = {}
    for task, _ in archived_pairs:
        tid = str(task.get("id", "?"))
        if tid in seen:
            errors.append(f"任务 {tid} 同时存在于热状态与归档")
        if tid in archived_seen:
            errors.append(f"归档中重复任务 ID：{tid}")
        archived_seen.add(tid)
        archived_by_id[tid] = task
        if task.get("status") not in TERMINAL_STATUSES:
            errors.append(f"归档任务 {tid} 不是终态：{task.get('status')}")
    for task, _ in archived_pairs:
        tid = str(task.get("id", "?"))
        for dep in task.get("depends_on", []):
            dep_task = task_by_id(state, dep) or archived_by_id.get(dep)
            if dep_task is None:
                errors.append(f"归档任务 {tid} 依赖不存在：{dep}")
            elif task.get("status") == "done" and dep_task.get("status") != "done":
                errors.append(f"归档任务 {tid} 已完成，但依赖 {dep} 未完成")
    next_id = state.get("next_id")
    if not isinstance(next_id, int) or isinstance(next_id, bool) or next_id <= max_task_number(root, state):
        errors.append(f"state.next_id 应为大于所有热/归档任务编号的整数（当前为 {next_id!r}）。")
    for cycle in dependency_cycles(state):
        errors.append("任务依赖成环：" + " → ".join(cycle))
    print(f"vh {TOOL_VERSION} · 项目 {config.get('project', root.name)} · {root}")
    print(f"文档：protocol {'OK' if protocol_path(root).is_file() else 'MISSING'} · design {'OK' if hpath(root, DESIGN).is_file() else 'MISSING'} · runbook {'OK' if hpath(root, RUNBOOK).is_file() else 'MISSING'} · decisions {'OK' if hpath(root, DECISIONS).is_file() else 'MISSING'} · tasks.md {'OK' if hpath(root, TASKS).is_file() else 'MISSING'}")
    print(f"Agent 入口：AGENTS.md {'OK' if '<!-- vibe-harness:begin -->' in agent_content else 'MISSING'} · 其他适配器：{', '.join(installed_adapters) if installed_adapters else '未安装（可选）'}")
    print(f"检查命令：{len(config.get('checks', []))} 个")
    print(f"归档：任务 {len(archived_pairs)} 个 · 热终态保留目标 {HOT_TERMINAL_TASKS} 个（受保护的旧任务占名额）、{HOT_HISTORY_EVENTS} 条历史、每任务 {KEEP_RUNS_PER_TASK} 次运行记录")
    for e in errors:
        print("ERROR: " + e)
    for w in warnings:
        print("WARN: " + w)
    if not errors and not warnings:
        print("OK：Harness 结构完整。")
    elif not errors:
        print("结构无错误；警告不阻止使用。")
    return 0 if not errors else 1


AGENT_BLOCK = """<!-- vibe-harness:begin -->
## Vibe Coding Harness（适用于所有编码 Agent/编辑器）

本仓库使用 `.harness/` 作为与工具无关的编码工作流。修改源码或测试前，先运行 `vh status`，并阅读 `.harness/AGENT_PROTOCOL.md`、`.harness/DESIGN.md`、`.harness/RUNBOOK.md`、`.harness/TASKS.md`；查历史决策时再读 `.harness/DECISIONS.md`。没有 `doing` 状态的活动任务不要编辑代码。用 `vh` 完成 add → plan → start → verify → submit → review；只有真人能验证的标准用 `--manual-accept`，审核前由真人 `vh confirm --by human`；不得伪造检查、验收或审阅，不得手改 `.harness/state.json`、`.harness/runs/`、`.harness/snapshots/` 或 `.harness/archive/`。旧任务用 `vh list --all` / `vh show <id>` 查，整理运行证据用 `vh gc`。
<!-- vibe-harness:end -->"""

MANAGED_BLOCK_RE = re.compile(
    r"<!-- vibe-harness:begin -->.*?<!-- vibe-harness:end -->", re.DOTALL
)

# Adapter files are thin pointers to the canonical .harness/AGENT_PROTOCOL.md.
ADAPTERS: dict[str, dict[str, str]] = {
    "claude": {
        "label": "Claude Code",
        "path": "CLAUDE.md",
        "kind": "markdown",
    },
    "cursor": {
        "label": "Cursor",
        "path": ".cursor/rules/vibe-harness.mdc",
        "kind": "rule",
        "frontmatter": (
            "---\n"
            "description: Vibe Coding Harness workflow and verification gates\n"
            "alwaysApply: true\n"
            "---\n\n"
        ),
    },
    "copilot": {
        "label": "GitHub Copilot",
        "path": ".github/copilot-instructions.md",
        "kind": "markdown",
    },
    "gemini": {
        "label": "Gemini CLI",
        "path": "GEMINI.md",
        "kind": "markdown",
    },
    "qoder": {
        "label": "Qoder IDE / CLI",
        "path": ".qoder/rules/vibe-harness.md",
        "kind": "rule",
        "frontmatter": (
            "---\n"
            "trigger: always_on\n"
            "description: Vibe Coding Harness workflow and verification gates\n"
            "---\n\n"
        ),
    },
}


def protocol_template() -> str:
    return f"""<!-- vibe-harness:protocol {PROTOCOL_VERSION} — generated by `vh`, do not edit manually -->

# Vibe Coding Harness — 通用 Agent 协议

本文件是工具无关的编码工作流。任何能运行 shell 的编码 Agent（Claude Code、Cursor、GitHub Copilot、Codex/AGENTS.md 读取器、Gemini CLI、Qoder IDE/CLI、DSH、纯终端）都应遵守。
DSH 全局技能只是可选的自动触发层；本文件不依赖 DSH。

## 铁的规则

1. 在启用 Harness 的仓库（祖先目录有 `.harness/config.json`）中，开始或恢复任何编码工作前先运行 `vh status`。它给出当前状态和准确的下一步命令。
2. 阅读 `.harness/AGENT_PROTOCOL.md`、`.harness/DESIGN.md`、`.harness/RUNBOOK.md`、`.harness/TASKS.md` 和当前任务（`vh show <id>`）。需要查历史决定时才读 `.harness/DECISIONS.md`；它是按需参考，不是每轮全文。
3. 没有 `doing` 状态的活动任务时，不编辑源码或测试。选择匹配的待办，或用 `vh add` 创建一个可独立验收的小任务。
4. 只修改任务 `--allow` 匹配的路径。不要为了通过而悄悄扩大范围、削弱测试或造一个永远通过的检查。
5. 不手改 `.harness/state.json`、`.harness/TASKS.md`（生成物）、`.harness/runs/`、`.harness/snapshots/` 或 `.harness/archive/`；用 `vh` 命令推进状态。不要删除或替换已绑定的检查来让验证变绿。
6. 只有真实 `vh verify` 通过后才能 `vh submit`；只有复核之后才能 `vh review --pass`。人工验收项要由真人 `vh confirm --by human`。不能伪造退出码、测试输出、验收或审阅者类型。
7. 若用户只是问问题、查资料或没有要求修改，不要创建任务或修改文件。

## 每轮工作

### 1. 看状态

```bash
vh status
```

中断或上下文压缩后也先运行它。它比记忆可靠。

### 2. 创建或选择任务

`vh add` 必须给出可观察的验收标准和修改范围，例如：

```bash
vh add '实现订单 CSV 导出' \
  --accept '空数据下载空表并提示' \
  --accept '未登录返回 401' \
  --accept '导出测试通过' \
  --manual-accept '真机导出文件可被目标软件打开' \
  --allow 'src/export/**' --allow 'tests/export/**'
```

`--accept` 是自动/可复核的验收项，审阅通过时由 `vh review --pass` 一并确认；只能由真人判断的标准（真机、实际打印、主观体验、对外部系统的不可逆操作）必须用 `--manual-accept`，否则系统无法区分“待真机验收”和“已完成”。验收项会标为 A1、A2…。

付款、权限、隐私、生产数据等路径加 `--risk high`；高风险任务完成前必须有真实人工复核。high risk 任务开始后不能由 Agent 自行降级。

### 3. 先写方案，再改代码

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

常规小任务通常直接继续；高风险、不可逆或需求不明时，先向用户展示方案并取得确认。

### 4. 启动并小步修改

```bash
vh start T-001
```

启动前必须至少配置一个真实检查（`vh check add ...`）。`vh start` 会拍下开工快照并绑定当时的检查集合；任务期间可以追加新检查，但不能替换或删除已绑定的检查。然后只改允许范围内文件。

需求澄清或范围必须变化时用：

```bash
vh amend T-001 --allow 'src/export/**' --allow 'tests/export/**' \
  --accept '空数据提示已实现' --accept '导出测试通过' \
  --reason '用户补充了空数据提示需求' --by human
```

`--accept` 替换自动验收项，`--manual-accept` 替换人工验收项（两者互不影响）；`--allow` 替换整个范围列表。`amend` 必须写 `--reason`，并把改动前后值写入任务审计记录。`doing` 状态下任何 amend 都会让旧验证失效。

任务开始后，Agent 可以追加验收项，但不能删除或改写既有验收项；不能自行扩大 `--allow`，也不能把 high risk 降级。这些操作需要真人执行并传 `--by human`。新需求不要顺手塞进当前 diff。

### 5. 真实验证

```bash
vh verify T-001
```

它会对比开工快照、检查允许范围、逐条执行 `vh check` 命令并保存日志。验证前后会对项目取快照：**检查执行期间任何受跟踪文件发生变化，本次验证都无效**，需要把生成/格式化做完后重新验证。没有配置检查命令时不能开始任务：

```bash
vh check add --name test '真实的测试或构建命令'
```

检查必须真实：会因目标行为损坏而失败。禁止 `true`、`echo ok`、空测试集或只检查进程退出 0 的假检查。失败就修复后重新 `vh verify`；同一个失败反复出现两次以上时，停下来重写方案或 `vh block`。

人工验收项要在当前版本 `vh verify` 通过后，由真人运行（Agent 不能伪造 `--by human`）：

```bash
vh confirm T-001 A4 --by human --note '已在目标真机验证，证据链接或观察结果：...'
```

确认绑定当时已验证的树摘要；代码变了，确认也随之过期。`vh review --request-changes` 会重新打开人工验收项。

### 6. 提交审阅

```bash
vh submit T-001 --summary '完成摘要和真实验证结果'
```

然后做一次复核：

- 非平凡改动优先让新上下文、独立子代理或人来复核；读 diff、验收标准和验证日志。
- 通过：`vh review T-001 --pass --note '复核结论' --by subagent`
- 需要修改：`vh review T-001 --request-changes --note '具体意见' --by subagent`

打回会回到 `doing` 并作废旧验证，修改后必须重新 `vh verify`、`vh submit`。`risk=high` 只能由真实人工执行 `--by human` 才能完成，不能冒用 human。
`vh review --pass` 会再次确认当前树仍等于验证过的树、检查配置未变；存在未确认或已过期的人工验收项时拒绝完成。

### 7. 阻塞、恢复与取消

```bash
vh block T-001 --reason '等待用户确认外部依赖'
vh resume T-001
vh cancel T-001 --reason '需求已取消'
```

阻塞时不要假装完成。`vh doctor` 可检查文档和状态结构。

## 文档怎么保持短小

- `AGENT_PROTOCOL.md`、`DESIGN.md`、`RUNBOOK.md`、`TASKS.md` 是开工常读；`DECISIONS.md` 是按需查的历史归档。
- `DESIGN.md` 只写**当前为真**的目标、架构、约束和接口；不要追加决策流水。历史决定、方案比较、踩坑经过写进 `DECISIONS.md`，并带上日期与影响。
- `DESIGN.md` 目标不超过 8000 字符、`RUNBOOK.md` 不超过 6000 字符；`vh doctor` 超预算会提醒。超长时先把细节移到按需文档，再保留链接。
- `TASKS.md` 是自动生成的简报：显示活动、待办和最近完成/取消任务，不保留全部历史；完整任务用 `vh list --all` / `vh show`。
- 只有新增会改变长期约束的决策才写 `DESIGN.md` 一行摘要并链接 `DECISIONS.md`；不要把每个任务的完整方案贴进设计文档。
- `DECISIONS.md` 过大时可按年份把旧条目移到 `.harness/decisions/YYYY.md`，在主文件留索引；年档与常读长期文档一样进入开工快照，修改要在 `--allow` 范围内；`vh` 不自动猜测或搬移历史内容。

## 归档与长期运行

- 热状态有界：`state.json` 保留所有未结束任务（`doing`、`review`、`planned`、`todo`、`blocked`），以 20 个终态任务为保留目标，并保留最近 200 条历史事件。超出时先归档最旧且未被未结束任务依赖的终态任务；受保护的旧终态会占一个保留名额，保护项过多时热终态数可能超过 20。完整旧任务与事件自动进入 `.harness/archive/tasks/` 和 `.harness/archive/history/`。
- 工具版本升级后先运行 `vh init`，同步 state schema、config、协议和已安装适配器；旧 schema 的写命令会被拒绝，不要手工改 state 绕过。
- 仍被未结束任务依赖的终态任务会留在热状态。归档的已完成任务仍可作为 `--depends` 依赖，`vh start` / `vh next` 会读取它。不要手改归档文件来绕过状态机。
- `vh show <ID>` 透明读取热任务或归档任务；`vh list --all` 显示归档摘要；`vh log --all` 合并且显示全部历史事件。默认 `vh list` 与 `vh log` 仍只输出常用范围。
- 终态任务（`done` / `cancelled`）的快照会自动压缩到 `.harness/archive/snapshots/`；只有进行中的任务才需要 `snapshots/`。`vh gc` 默认只预览，`vh gc --apply` 把超出每任务 20 次保留窗口的运行文件压缩到 `.harness/archive/runs/`。
- 需要真正删除旧运行证据时，必须明确运行 `vh gc --purge-runs-before YYYY-MM-DD --apply`。它永久删除 `runs/` 和 `archive/runs/` 中该日期之前的文件，但不会删除归档任务记录。日常不要主动清理审阅证据。
- 归档任务与事件应随 Git 提交并保留；`archive/runs/`、`archive/snapshots/` 是 git 忽略的本机冷数据。归档让热文件和上下文有界，不等于总磁盘或既有 Git 历史自动缩小。
- `vh status` / `vh start` / `vh doctor` 会提示 `DESIGN.md`、`RUNBOOK.md` 超预算；`vh doctor` 也会检查归档完整性与依赖。出现归档损坏时不要手改修复，先从 Git 或备份恢复并运行 `vh doctor`。

## 新项目初始化

当用户要求启用 Harness 时：

```bash
vh init --name '项目名'
```

然后填写 `.harness/DESIGN.md` 与 `.harness/RUNBOOK.md`（不知道的写“待确认”，不要编造）；把长期决策写在 `.harness/DECISIONS.md`。配置至少一个真实检查命令，再建任务进入上面的循环。

## 其他工具怎么接入

- `AGENTS.md` 由 `vh init` 自动维护；Codex、Qoder 等读 `AGENTS.md` 的工具无需额外步骤。
- `vh adapters install claude cursor copilot gemini qoder` 会为对应工具创建/更新项目规则文件（也支持 `all`）；Qoder 规则写入 `.qoder/rules/vibe-harness.md`。
- `vh adapters list` 查看可用适配器；`vh prompt` 输出可粘贴的提示，`vh prompt --full` 连协议全文一起输出。
- 工具若只能读一个自定义指令文件：把它指向 `.harness/AGENT_PROTOCOL.md` 即可。

完整命令帮助：`vh --help`。每一步不确定：先 `vh status`。
"""


def protocol_path(root: Path) -> Path:
    return hpath(root, PROTOCOL)


def install_protocol(root: Path) -> str:
    """Create or refresh the generated protocol. Returns created/updated/unchanged."""
    path = protocol_path(root)
    desired = protocol_template()
    if path.is_file():
        try:
            current = path.read_text(encoding="utf-8")
        except OSError:
            current = ""
        if current == desired:
            return "unchanged"
        atomic_write(path, desired)
        return "updated"
    atomic_write(path, desired)
    return "created"


def ensure_protocol(root: Path) -> str:
    """Alias with a name that reads naturally from cmd_init."""
    return install_protocol(root)


def install_managed_block(path: Path, block: str) -> str:
    """Append or update one managed Markdown block, preserving user content."""
    if path.exists():
        content = path.read_text(encoding="utf-8", errors="replace")
        match = MANAGED_BLOCK_RE.search(content)
        if match:
            if match.group(0) == block:
                return "unchanged"
            content = content[: match.start()] + block + content[match.end() :]
            atomic_write(path, content)
            return "updated"
        if content and not content.endswith("\n"):
            content += "\n"
        if content and not content.endswith("\n\n"):
            content += "\n"
        content += block + "\n"
        atomic_write(path, content)
        return "appended"
    atomic_write(path, block + "\n")
    return "created"


def install_agent_block(root: Path) -> bool:
    """Maintain the AGENTS.md entry block. Returns True when the file changed."""
    return install_managed_block(root / "AGENTS.md", AGENT_BLOCK) != "unchanged"


def adapter_installed(root: Path, name: str) -> bool:
    path = root / ADAPTERS[name]["path"]
    if not path.is_file():
        return False
    try:
        content = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    return "<!-- vibe-harness:begin -->" in content and "<!-- vibe-harness:end -->" in content


def install_adapter(root: Path, name: str) -> str:
    spec = ADAPTERS[name]
    path = root / spec["path"]
    if spec["kind"] == "rule":
        frontmatter = spec["frontmatter"]
        if path.exists():
            existing = path.read_text(encoding="utf-8", errors="replace")
            match = MANAGED_BLOCK_RE.search(existing)
            if match is None:
                raise VHError(
                    f"{path.relative_to(root)} 已存在且不是 vh 管理的文件；请先重命名或移走它，避免覆盖。"
                )
            updated = existing[: match.start()] + AGENT_BLOCK + existing[match.end() :]
            if not updated.startswith("---\n"):
                updated = frontmatter + updated
            if updated == existing:
                return "unchanged"
            atomic_write(path, updated)
            return "updated"
        atomic_write(path, frontmatter + AGENT_BLOCK + "\n")
        return "created"
    return install_managed_block(path, AGENT_BLOCK)


def remove_adapter(root: Path, name: str) -> str:
    spec = ADAPTERS[name]
    path = root / spec["path"]
    if not path.is_file():
        return "absent"
    content = path.read_text(encoding="utf-8", errors="replace")
    match = MANAGED_BLOCK_RE.search(content)
    if not match:
        return "not-managed"
    remaining = (content[: match.start()] + content[match.end() :]).rstrip() + "\n"
    if spec["kind"] == "rule" and remaining.lstrip().startswith("---"):
        # A rule adapter is ours only if this managed block was the sole content
        # after the frontmatter.  Keep the file if the user added notes.
        closing = remaining.find("\n---", remaining.find("---") + 3)
        tail = remaining[closing + 4 :] if closing != -1 else remaining
        if not tail.strip():
            path.unlink()
            return "removed"
    if remaining.strip():
        atomic_write(path, remaining)
    else:
        path.unlink()
    return "removed"


def resolve_adapter_names(names: list[str]) -> list[str]:
    selected: list[str] = []
    for raw in names:
        for part in raw.split(","):
            name = part.strip().lower()
            if not name:
                continue
            if name == "all":
                selected.extend(ADAPTERS.keys())
            elif name in ADAPTERS:
                selected.append(name)
            else:
                raise VHError(
                    f"未知适配器：{part}。可用：{', '.join(ADAPTERS)}，或 all。"
                )
    result = list(dict.fromkeys(selected))
    if not result:
        raise VHError("至少指定一个适配器名，例如 claude、cursor、all。")
    return result


def cmd_adapters(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    if args.adapters_command == "list":
        print("内置：AGENTS.md（由 vh init 自动维护；Codex 等读取 AGENTS.md 的工具直接使用）")
        print("可选适配器：")
        for name, spec in ADAPTERS.items():
            mark = "已安装" if adapter_installed(root, name) else "未安装"
            print(f"  {name:8} {mark:4}  {spec['path']}  — {spec['label']}")
        print("安装：vh adapters install " + " ".join(ADAPTERS) + "（或 all）")
        return 0
    names = resolve_adapter_names(args.names)
    labels = {"created": "已创建", "updated": "已更新", "appended": "已追加", "unchanged": "无变化", "removed": "已移除", "absent": "不存在", "not-managed": "不是 vh 管理的块，未改动"}
    if args.adapters_command == "install":
        pstatus = install_protocol(root)
        if pstatus != "unchanged":
            print(f"已同步 {HARNESS}/{PROTOCOL}")
        for name in names:
            status = install_adapter(root, name)
            print(f"{labels[status]} {name} → {ADAPTERS[name]['path']}")
        return 0
    if args.adapters_command == "remove":
        for name in names:
            status = remove_adapter(root, name)
            print(f"{labels[status]}：{name}（{ADAPTERS[name]['path']}）")
        return 0
    raise VHError("未知 adapters 子命令。")


def cmd_prompt(args: argparse.Namespace) -> int:
    root = require_root(args.root)
    config = load_config(root)
    state = load_state(root)
    intro = (
        "你正在一个使用 Vibe Coding Harness 的仓库里工作。\n"
        f"项目根目录：{root}\n\n"
        "请先运行 `vh status`，完整阅读并遵守 `.harness/AGENT_PROTOCOL.md`。"
        "没有 `doing` 状态的活动任务时不要编辑源码或测试；"
        "只改任务的 `--allow` 范围；用 `vh verify` 真实执行检查，"
        "通过后再 `vh submit`，完成复核后才 `vh review --pass`。\n"
        "不确定下一步时运行 `vh status`。"
    )
    print(intro)
    if args.full:
        print("\n" + "=" * 60 + "\n")
        print(protocol_template())
    print("\n当前下一步：")
    print(next_action(root, state, config))
    return 0


def design_template(name: str) -> str:
    return f"""# Design — {name}

> 这里只写**当前为真**的架构、接口和约束，供每个任务开工时快速阅读。
> 目标控制在 8000 字符内。历史决策、方案比较和实现过程写到 DECISIONS.md；领域细节放到按需阅读的文档并从本文件引用。

## 目标与用户

- 要解决的问题：
- 使用者：
- 成功的样子：

## 范围

现在要做：

-

明确不做：

-

## 核心用户流程

1.

## 技术选择

- 语言 / 框架：
- 运行方式：
- 选择理由：
- 放弃的备选方案及原因：

## 架构与数据流

- 主要模块和职责：
- 数据从哪里来、到哪里去：
- 对外接口：
- 关键数据模型：

## 权限、安全与约束

- 登录 / 权限边界：
- 密钥与配置：
- 绝对不可破坏的约束：

## 故障与回滚

- 最可能坏的地方：
- 如何发现：
- 如何恢复：

## 相关文档

- 长期决策与沿革：`.harness/DECISIONS.md`（按需检索，不要每次通读）
- 操作规则与红线：`.harness/RUNBOOK.md`
"""


def runbook_template(name: str) -> str:
    return f"""# Runbook — {name}

> 每轮工作前读这个文件。它只保留**当前仍有效**的操作规则、红线和完成定义。
> 规则要可检查：触发条件 → 动作 → 禁止项 → 需要的证据。目标控制在 6000 字符内。
> 已经解决的踩坑经过、决策原因写到 DECISIONS.md；这里只留下仍然适用的预防规则。

## 每次开工

1. 运行 `vh status`，读取 AGENT_PROTOCOL.md、DESIGN.md、RUNBOOK.md、TASKS.md 和当前任务卡。
2. 没有活动任务：选择/新建一个任务；`vh plan <id> --text '...'`；确认至少配置一个真实检查后 `vh start <id>`。
3. 只改任务 `--allow` 范围；遇到新需求写回 backlog，不顺手塞进当前 diff。

## 验证

- `vh check list` 查看固定检查命令。
- 每轮实现后运行 `vh verify`；失败先修复再继续。
- `vh verify` 还会比较开工快照，检查是否有超出 `--allow` 的改动。
- 验证通过后才能 `vh submit`；审阅通过才能 `vh review --pass` 完成。
- 检查执行期间文件不得发生变化；否则本次验证失败，需要重新运行。
- 只能由真人验证的标准用 `--manual-accept` 创建；验证当前版本后由真人运行 `vh confirm <id> <A#> --by human`。

## 完成定义（DoD）

- 验收标准逐条满足，有测试或可复现验证证据。
- `vh verify` 通过，且验证之后代码没有再次改动。
- 人工验收项已针对当前已验证版本由真人确认。
- 已做独立复核（至少换一个新上下文/模型读过 diff）；高风险路径有人审。
- 更新 DESIGN.md（只写当前事实）、RUNBOOK.md（只留仍有效的规则）；决策与事故经过写 DECISIONS.md。

## 归档与长期运行

- 不要手工删减 `state.json` 里的历史来“瘦身”：未结束任务始终保留在热状态，超过窗口的终态任务与事件由 `vh` 自动归档。仍被未结束任务依赖的终态任务会留在热状态。
- 旧任务用 `vh list --all` / `vh show <id>` 查，全部历史用 `vh log --all`。不要修改 `.harness/archive/` 里的归档文件。
- `vh gc` 只预览；确认后 `vh gc --apply` 压缩旧运行文件。`--purge-runs-before YYYY-MM-DD --apply` 会永久删除运行证据，执行前确认保留要求。
- 归档任务和事件随 Git 保留；旧运行/快照压缩件是本机冷数据。热状态有界不代表既有 Git 历史自动缩小。

## 红线

- 不把密钥、令牌、生产环境配置写进仓库或日志。
- 不自动删除数据、覆盖生产数据或执行不可逆迁移；先确认并写回滚办法。
- 不修改运行时状态目录 `.harness/runs/`、`.harness/snapshots/`、`.harness/archive/`；不手改 `state.json`；清理只走 `vh gc`。
- 不通过让测试删除或 mock 掉真实风险来“变绿”。

## 已知坑与规则

- 现象 → 长期预防规则（只保留仍然有效的规则；根因和经过写入 DECISIONS.md）。
"""


def decisions_template(name: str) -> str:
    return f"""# Decisions — {name}

> 只追加历史，不改写过去。记录改变架构、接口或长期约束的决定，以及值得复用的踩坑经过。
> 本文件是参考资料，不是每轮必读；每个任务只检索相关条目。不要把聊天流水账写进来。
> 文件过大时可按年份把旧条目移到 `.harness/decisions/YYYY.md`，并在本文件保留索引；年档也受任务快照范围约束。

## 条目格式

### YYYY-MM-DD · 决定或事件的短标题

- 背景：
- 决定 / 根因：
- 影响与约束：
- 相关文件或任务：
"""


def suggest_checks(root: Path) -> list[tuple[str, str]]:
    suggestions: list[tuple[str, str]] = []
    pkg = root / "package.json"
    if pkg.is_file():
        try:
            data = json.loads(pkg.read_text(encoding="utf-8"))
            scripts = data.get("scripts", {}) if isinstance(data, dict) else {}
            if (root / "pnpm-lock.yaml").is_file():
                pm, sep = "pnpm", " "
            elif (root / "yarn.lock").is_file():
                pm, sep = "yarn", " "
            elif (root / "bun.lockb").is_file() or (root / "bun.lock").is_file():
                pm, sep = "bun", " "
            else:
                pm, sep = "npm", " "
            for name in ("test", "typecheck", "type-check", "lint", "build"):
                if name in scripts:
                    label = name.replace("-", "")
                    if name == "test":
                        cmd = f"{pm} test"
                    else:
                        cmd = f"{pm} run {name}"
                    suggestions.append((label, cmd))
            if suggestions:
                return suggestions
        except (OSError, ValueError):
            pass
    if any((root / n).exists() for n in ("pyproject.toml", "pytest.ini", "tox.ini", "setup.cfg")):
        suggestions.append(("test", "python3 -m pytest -q"))
    return suggestions


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="vh",
        formatter_class=HelpFormatter,
        description=(
            "Vibe Coding Harness：与编辑器/Agent 无关的编程工作流：可验收、可验证、可回滚。\n"
            "在项目根目录运行 `vh init` 开始；之后用 `vh status` 查看下一步。\n"
            "其他工具：`vh adapters list` / `vh prompt`。"
        ),
    )
    parser.add_argument("--version", action="version", version=f"vh {TOOL_VERSION}")
    parser.add_argument("-C", "--root", type=Path, help="项目目录；默认从当前目录向上查找 .harness/config.json")
    sub = parser.add_subparsers(dest="command", required=True, metavar="<command>")

    p = sub.add_parser("init", help="在项目中初始化 .harness 文档和状态")
    p.add_argument("--name", help="项目显示名（默认用目录名）")
    p.set_defaults(func=cmd_init)

    p = sub.add_parser("adapters", aliases=["adapter"], help="查看或安装其他编码工具的规则适配器")
    adapters_sub = p.add_subparsers(dest="adapters_command", required=True)
    a = adapters_sub.add_parser("list", help="查看可用适配器及是否安装")
    a.set_defaults(func=cmd_adapters)
    a = adapters_sub.add_parser("install", help="创建/更新所选工具的规则文件")
    a.add_argument("names", nargs="+", metavar="NAME", help="claude / cursor / copilot / gemini / qoder / all（可用逗号分隔）")
    a.set_defaults(func=cmd_adapters)
    a = adapters_sub.add_parser("remove", help="只移除 vh 管理的规则块；保留你自己的内容")
    a.add_argument("names", nargs="+", metavar="NAME", help="要移除的适配器名，或 all")
    a.set_defaults(func=cmd_adapters)

    p = sub.add_parser("prompt", help="输出可粘贴到任意 AI 工具的 Harness 提示")
    p.add_argument("--full", action="store_true", help="同时输出完整协议正文")
    p.set_defaults(func=cmd_prompt)

    p = sub.add_parser("status", help="查看当前任务、验证状态和下一步该做什么")
    p.add_argument("--json", action="store_true", help="输出供程序读取的 JSON")
    p.set_defaults(func=cmd_status)

    p = sub.add_parser("next", help="只输出下一步命令建议")
    p.set_defaults(func=cmd_next)

    p = sub.add_parser("add", help="新增一个带验收标准的任务")
    p.add_argument("title", help="任务标题")
    p.add_argument("--accept", "--acceptance", dest="acceptance", action="append", default=[], metavar="TEXT", help="验收标准；可重复，至少一条")
    p.add_argument("--manual-accept", dest="manual_acceptance", action="append", default=[], metavar="TEXT", help="只能由真人验收的标准；审阅前需 vh confirm --by human")
    p.add_argument("--allow", dest="allowed", action="append", default=[], metavar="GLOB", help="允许修改的路径 glob；可重复，至少一条")
    p.add_argument("--depends", action="append", default=[], metavar="ID", help="前置任务 ID；可重复")
    p.add_argument("--priority", choices=("P0", "P1", "P2"), default="P1", help="优先级，默认 P1")
    p.add_argument("--risk", choices=("low", "normal", "high"), default="normal", help="风险等级，默认 normal")
    p.add_argument("--description", default="", help="补充说明")
    p.set_defaults(func=cmd_add)

    p = sub.add_parser("plan", help="为任务记录实现方案（必须已有验收标准）")
    p.add_argument("task", help="任务 ID")
    p.add_argument("--text", help="方案正文")
    p.add_argument("--file", help="从文件读取；- 表示标准输入")
    p.set_defaults(func=cmd_plan)

    p = sub.add_parser("start", help="启动一个已规划的任务并拍开工快照")
    p.add_argument("task", help="任务 ID")
    p.set_defaults(func=cmd_start)

    p = sub.add_parser("verify", help="执行范围检查与已配置的验证命令，保存证据")
    p.add_argument("task", nargs="?", help="任务 ID（默认当前任务）")
    p.add_argument("--fail-fast", dest="fail_fast", action="store_true", default=True, help="遇到失败就停止（默认）")
    p.add_argument("--keep-going", dest="fail_fast", action="store_false", help="失败后继续运行其余检查")
    p.set_defaults(func=cmd_verify)

    p = sub.add_parser("submit", help="验证通过后提交审阅")
    p.add_argument("task", help="任务 ID")
    p.add_argument("--summary", help="完成摘要与验证证据")
    p.add_argument("--file", help="从文件读取摘要；- 表示标准输入")
    p.set_defaults(func=cmd_submit)

    p = sub.add_parser("review", help="记录复核结论；通过后任务完成")
    p.add_argument("task", help="任务 ID")
    verdict = p.add_mutually_exclusive_group(required=True)
    verdict.add_argument("--pass", dest="approve", action="store_true", help="通过并完成")
    verdict.add_argument("--request-changes", dest="approve", action="store_false", help="打回并继续修改")
    p.add_argument("--note", required=True, help="审阅依据或修改意见")
    p.add_argument("--by", choices=("agent", "subagent", "human"), default="agent", help="审阅者类型，默认 agent")
    p.set_defaults(func=cmd_review)

    p = sub.add_parser("confirm", help="由真人确认当前已验证版本的人工验收项")
    p.add_argument("task", help="任务 ID")
    p.add_argument("items", nargs="+", metavar="A#", help="验收项 ID，例如 A4；可一次确认多个")
    p.add_argument("--note", required=True, help="人工验收依据或证据链接")
    p.add_argument("--by", choices=("agent", "subagent", "human"), default="agent", help="必须为 human")
    p.set_defaults(func=cmd_confirm)

    p = sub.add_parser("block", help="标记任务被阻塞")
    p.add_argument("task", help="任务 ID")
    p.add_argument("--reason", required=True, help="具体阻塞条件")
    p.set_defaults(func=cmd_block)

    p = sub.add_parser("resume", help="从阻塞恢复任务")
    p.add_argument("task", help="任务 ID")
    p.set_defaults(func=cmd_resume)

    p = sub.add_parser("amend", help="调整任务的验收/范围/方案（适用于需求澄清后，必须写原因）")
    p.add_argument("task", help="任务 ID")
    p.add_argument("--title", help="新标题")
    p.add_argument("--accept", "--acceptance", dest="acceptance", action="append", default=None, metavar="TEXT", help="替换自动验收项；可重复")
    p.add_argument("--manual-accept", dest="manual_acceptance", action="append", default=None, metavar="TEXT", help="替换人工验收项；可重复")
    p.add_argument("--allow", dest="allowed", action="append", default=None, metavar="GLOB", help="替换全部允许路径；可重复")
    p.add_argument("--depends", action="append", default=None, metavar="ID", help="替换依赖列表；可重复")
    p.add_argument("--priority", choices=("P0", "P1", "P2"), default=None, help="优先级")
    p.add_argument("--risk", choices=("low", "normal", "high"), default=None, help="风险等级")
    p.add_argument("--description", default=None, help="补充说明")
    p.add_argument("--plan-text", help="替换方案正文")
    p.add_argument("--plan-file", help="从文件读取新方案；- 表示标准输入")
    p.add_argument("--reason", required=True, help="为什么修改；前后值会写入任务审计记录")
    p.add_argument("--by", choices=("agent", "subagent", "human"), default="agent", help="修订者类型；开始后删改验收、变更允许范围、降 high risk 需 human")
    p.set_defaults(func=cmd_amend)

    p = sub.add_parser("cancel", help="取消任务并释放活动任务")
    p.add_argument("task", help="任务 ID")
    p.add_argument("--reason", required=True, help="取消原因")
    p.set_defaults(func=cmd_cancel)

    p = sub.add_parser("list", help="列出任务")
    list_group = p.add_mutually_exclusive_group()
    list_group.add_argument("--open", action="store_true", help="只显示未完成任务")
    list_group.add_argument("--all", action="store_true", help="同时显示归档任务（只读）")
    p.add_argument("--json", action="store_true", help="输出 JSON")
    p.set_defaults(func=cmd_list)

    p = sub.add_parser("show", help="查看一个任务的完整信息与验证记录")
    p.add_argument("task", help="任务 ID")
    p.set_defaults(func=cmd_show)

    p = sub.add_parser("check", help="管理固定验证命令")
    chk = p.add_subparsers(dest="check_command", required=True)
    c = chk.add_parser("add", help="添加检查命令")
    c.add_argument("--name", help="检查名（默认取命令第一个词）")
    c.add_argument("--timeout", type=int, default=900, help="超时秒数，默认 900")
    c.add_argument("command", help="要执行的命令（在项目根目录用 bash 运行）")
    c.set_defaults(func=cmd_check)
    c = chk.add_parser("list", help="列出检查命令")
    c.set_defaults(func=cmd_check)
    c = chk.add_parser("remove", help="按名称或序号移除检查命令")
    c.add_argument("key", help="检查名，或 1-based 序号")
    c.set_defaults(func=cmd_check)

    p = sub.add_parser("log", help="查看状态变更历史")
    p.add_argument("--limit", type=int, default=30, help="最多显示多少条，默认 30")
    p.add_argument("--all", action="store_true", help="包含归档历史，显示全部事件")
    p.set_defaults(func=cmd_log)

    p = sub.add_parser("doctor", help="检查 Harness 文件、状态和配置是否健康")
    p.set_defaults(func=cmd_doctor)

    p = sub.add_parser("gc", help="整理归档任务/历史并压缩旧运行证据；默认只预览")
    p.add_argument("--apply", action="store_true", help="实际执行整理（不加时只预览）")
    p.add_argument(
        "--purge-runs-before",
        metavar="YYYY-MM-DD",
        help="永久删除该日期之前的运行证据，同时作用于 runs/ 与 archive/runs/；需配合 --apply",
    )
    p.set_defaults(func=cmd_gc)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        func = args.func
        mutating = func in {
            cmd_adapters,
            cmd_add,
            cmd_plan,
            cmd_start,
            cmd_verify,
            cmd_submit,
            cmd_review,
            cmd_confirm,
            cmd_block,
            cmd_resume,
            cmd_amend,
            cmd_cancel,
            cmd_check,
            cmd_gc,
        }
        if func is cmd_adapters and getattr(args, "adapters_command", None) not in ("install", "remove"):
            mutating = False
        if func is cmd_check and getattr(args, "check_command", None) not in ("add", "remove"):
            mutating = False
        if func is cmd_gc and not getattr(args, "apply", False):
            mutating = False
        if mutating:
            start = args.root.expanduser().resolve() if args.root else Path.cwd().resolve()
            root = find_root(start)
            if root is not None:
                with harness_lock(root):
                    require_current_state_for_write(root)
                    return int(func(args))
        return int(func(args))
    except VHError as exc:
        eprint(f"vh: {exc}")
        return 1
    except KeyboardInterrupt:
        eprint("vh: 已中断")
        return 130
    except BrokenPipeError:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
