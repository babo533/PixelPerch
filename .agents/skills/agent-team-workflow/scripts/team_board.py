#!/usr/bin/env python3
"""Concurrency-safe workflow board, ticket tracker, request inbox, ADR registry,
and state-machine CLI for the 6-agent engineering team workflow.

Roles:
  - coordinator   : Central communicator & orchestrator (talks to user & all agents)
  - pm            : Product Manager (tickets, roadmap, feature tracking, request triage)
  - architect     : Software Architect (API design, scalability, ADRs, architecture audits)
  - developer     : Developer (sole writer of production code changes & unit tests)
  - code-reviewer : Code Reviewer (read-only adversarial diff & contract auditor)
  - qa            : QA Engineer (end-to-end code & interaction testing, verification)

Zero third-party dependencies (Python 3.10+ standard library only).
"""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import fcntl
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

SCHEMA_VERSION = "1.0"

# Canonical SemVer: MAJOR.MINOR or MAJOR.MINOR.PATCH (no leading zeros, no 'v' prefix, no whitespace/prerelease)
SCHEMA_VERSION_RE = re.compile(r"^(0|[1-9]\d*)\.(0|[1-9]\d*)(?:\.(0|[1-9]\d*))?$", re.ASCII)

REQUIRED_BOARD_FIELDS: dict[str, type] = {
    "schema_version": str,
    "project": str,
    "config": dict,
    "counters": dict,
    "tickets": list,
    "requests": list,
    "adrs": list,
    "reviews": list,
    "qa_runs": list,
    "messages": list,
}

_JSON_TYPE_NAMES: dict[type, str] = {
    str: "string",
    dict: "object",
    list: "array",
}

ROLES = ("coordinator", "pm", "architect", "developer", "code-reviewer", "qa", "user")
AGENT_ROLES = ("coordinator", "pm", "architect", "developer", "code-reviewer", "qa")

TICKET_TYPES = ("feature", "bug", "architecture", "chore", "qa-gap")
PRIORITIES = ("P0", "P1", "P2", "P3")
PRIORITY_RANK = {p: i for i, p in enumerate(PRIORITIES)}

TICKET_STATUSES = (
    "intake",
    "backlog",
    "arch_review",
    "ready",
    "in_progress",
    "in_review",
    "changes_requested",
    "in_qa",
    "qa_passed",
    "blocked",
    "done",
    "wont_fix",
)

ACTIVE_STATUSES = {
    "intake",
    "backlog",
    "arch_review",
    "ready",
    "in_progress",
    "in_review",
    "changes_requested",
    "in_qa",
    "qa_passed",
    "blocked",
}

REQUEST_KINDS = ("feature", "bug", "architecture", "tech-debt", "qa-gap", "clarification")
REQUEST_STATUSES = ("open", "accepted", "merged", "declined")

ADR_STATUSES = ("draft", "proposed", "accepted", "superseded")

MESSAGE_INTENTS = ("handoff", "question", "request", "decision", "status", "escalation")

# Allowed state transitions: current_status -> set of next_statuses
ALLOWED_TRANSITIONS: dict[str, set[str]] = {
    "intake": {"backlog", "arch_review", "ready", "blocked", "wont_fix"},
    "backlog": {"arch_review", "ready", "blocked", "wont_fix"},
    "arch_review": {"ready", "backlog", "blocked", "wont_fix"},
    "ready": {"in_progress", "arch_review", "backlog", "blocked", "done", "wont_fix"},
    "in_progress": {"in_review", "blocked", "ready", "done"},
    "in_review": {"in_qa", "changes_requested", "blocked"},
    "changes_requested": {"in_progress", "in_review", "arch_review", "blocked", "wont_fix"},
    "in_qa": {"qa_passed", "changes_requested", "blocked"},
    "qa_passed": {"done", "changes_requested", "in_qa"},
    "blocked": {"intake", "backlog", "arch_review", "ready", "in_progress", "wont_fix"},
    "done": {"changes_requested", "backlog"},  # reopen path (PM/Coordinator)
    "wont_fix": {"backlog"},
}

# Which roles may initiate transitions into target statuses
TRANSITION_ROLES: dict[str, set[str]] = {
    "intake": {"pm", "coordinator"},
    "backlog": {"pm", "coordinator"},
    "arch_review": {"pm", "coordinator", "architect"},
    "ready": {"pm", "coordinator", "architect"},
    "in_progress": {"developer", "coordinator"},
    "in_review": {"developer", "coordinator"},
    "changes_requested": {"code-reviewer", "qa", "pm", "architect", "coordinator"},
    "in_qa": {"code-reviewer", "coordinator"},
    "qa_passed": {"qa", "coordinator"},
    "blocked": {"pm", "architect", "developer", "code-reviewer", "qa", "coordinator"},
    "done": {"pm", "coordinator"},
    "wont_fix": {"pm", "coordinator"},
}


class BoardError(Exception):
    """Domain or validation error raised by team_board operations."""


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def parse_bool(value: str | bool) -> bool:
    if isinstance(value, bool):
        return value
    lowered = value.strip().lower()
    if lowered in ("1", "true", "yes", "y", "on"):
        return True
    if lowered in ("0", "false", "no", "n", "off"):
        return False
    raise argparse.ArgumentTypeError(f"Expected boolean (true/false), got '{value}'")


def slugify(text: str, max_len: int = 48) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return (slug[:max_len].rstrip("-")) or "untitled"


def detect_workspace_root(explicit_root: str | None = None) -> Path:
    if explicit_root:
        return Path(explicit_root).expanduser().resolve()
    env_root = os.environ.get("AGENT_TEAM_ROOT")
    if env_root:
        return Path(env_root).expanduser().resolve()
    cwd = Path.cwd().resolve()
    try:
        # Resolve the common git directory so linked `git worktree` checkouts
        # share one .agent-team/board.json and .lock instead of splitting state.
        res = subprocess.run(
            ["git", "rev-parse", "--git-common-dir"],
            cwd=str(cwd),
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            common_dir = Path(res.stdout.strip())
            if not common_dir.is_absolute():
                common_dir = (cwd / common_dir).resolve()
            else:
                common_dir = common_dir.resolve()
            if common_dir.name == ".git":
                return common_dir.parent
            return common_dir
        res = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            cwd=str(cwd),
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            return Path(res.stdout.strip()).resolve()
    except OSError:
        pass
    return cwd


def state_dir_for(workspace_root: Path) -> Path:
    return workspace_root / ".agent-team"


DEFAULT_MAX_CYCLES = 3


def validate_max_cycles(value: Any) -> int:
    """Validate that max_cycles is a non-boolean integer >= 1."""
    if isinstance(value, bool) or not isinstance(value, int) or value < 1:
        raise BoardError(
            f"Invalid --max-cycles value {value!r}: must be an integer >= 1."
        )
    return value


def default_board(project_name: str, max_cycles: int = DEFAULT_MAX_CYCLES) -> dict[str, Any]:
    max_cycles = validate_max_cycles(max_cycles)
    now = utc_now()
    return {
        "schema_version": SCHEMA_VERSION,
        "project": project_name,
        "created_at": now,
        "updated_at": now,
        "config": {
            "max_cycles": max_cycles,
        },
        "counters": {
            "ticket": 0,
            "request": 0,
            "adr": 0,
            "review": 0,
            "qa": 0,
            "message": 0,
        },
        "tickets": [],
        "requests": [],
        "adrs": [],
        "reviews": [],
        "qa_runs": [],
        "messages": [],
    }


def _source_prefix(source: Path | str | None) -> str:
    return f"Invalid board file {source}: " if source is not None else "Invalid board data: "


def _describe_actual_type(value: Any) -> str:
    if value is None:
        return "null (NoneType)"
    if isinstance(value, bool):
        return "boolean (bool)"
    if isinstance(value, (int, float)):
        return f"number ({type(value).__name__})"
    if isinstance(value, str):
        return "string (str)"
    if isinstance(value, dict):
        return "object (dict)"
    if isinstance(value, list):
        return "array (list)"
    return type(value).__name__


def parse_schema_version(raw: Any, *, source: Path | str | None = None) -> tuple[int, int]:
    """Parse canonical SemVer schema_version ('MAJOR.MINOR' or 'MAJOR.MINOR.PATCH') into (major, minor)."""
    prefix = _source_prefix(source)
    if not isinstance(raw, str):
        raise BoardError(
            f"{prefix}invalid 'schema_version' value {raw!r} (type {_describe_actual_type(raw)}); "
            f"expected a SemVer string like '{SCHEMA_VERSION}'. "
            f"Inspect or restore board.json from git/backup."
        )
    match = SCHEMA_VERSION_RE.fullmatch(raw)
    if not match:
        raise BoardError(
            f"{prefix}malformed 'schema_version' {raw!r}; "
            f"expected canonical MAJOR.MINOR or MAJOR.MINOR.PATCH string (e.g. '{SCHEMA_VERSION}'). "
            f"Inspect or restore board.json from git/backup."
        )
    return int(match.group(1)), int(match.group(2))


def validate_board_data(data: Any, *, source: Path | str | None = None) -> dict[str, Any]:
    """Validate deserialized board JSON root, schema_version major compatibility, and top-level structure."""
    prefix = _source_prefix(source)
    if not isinstance(data, dict):
        raise BoardError(
            f"{prefix}root JSON value must be a JSON object, got {_describe_actual_type(data)}. "
            f"Restore board.json from git/backup or repair the file."
        )

    if "schema_version" not in data:
        raise BoardError(
            f"{prefix}missing required top-level field 'schema_version' (supported: '{SCHEMA_VERSION}'). "
            f"Restore board.json from git/backup or repair the file."
        )

    loaded_major, _loaded_minor = parse_schema_version(data["schema_version"], source=source)
    current_major, _current_minor = parse_schema_version(SCHEMA_VERSION)
    if loaded_major != current_major:
        raise BoardError(
            f"{prefix}incompatible 'schema_version' {data['schema_version']!r}: "
            f"major version {loaded_major} is not supported by this team_board.py "
            f"(supports {current_major}.x / schema '{SCHEMA_VERSION}'). "
            f"Upgrade or downgrade team_board.py to match, or migrate board.json."
        )

    for field, expected_type in REQUIRED_BOARD_FIELDS.items():
        if field not in data:
            raise BoardError(
                f"{prefix}missing required top-level field '{field}'. "
                f"Restore board.json from git/backup or repair the file."
            )
        if not isinstance(data[field], expected_type):
            expected_name = _JSON_TYPE_NAMES.get(expected_type, expected_type.__name__)
            raise BoardError(
                f"{prefix}top-level field '{field}' must be JSON {expected_name}, "
                f"got {_describe_actual_type(data[field])}. "
                f"Restore board.json from git/backup or repair the file."
            )

    return data


def load_and_validate_board(board_path: Path) -> dict[str, Any]:
    """Read, decode, and validate board.json with actionable BoardError diagnostics."""
    try:
        with board_path.open("r", encoding="utf-8") as fh:
            data = json.load(fh)
    except UnicodeDecodeError as exc:
        raise BoardError(
            f"Failed to read {board_path}: invalid UTF-8 encoding at byte {exc.start} ({exc.reason}). "
            f"Restore board.json from git/backup or repair the corrupted file."
        ) from exc
    except json.JSONDecodeError as exc:
        raise BoardError(
            f"Failed to parse JSON in {board_path}: {exc.msg} (line {exc.lineno}, column {exc.colno}). "
            f"Restore board.json from git/backup or fix the JSON syntax error."
        ) from exc
    except OSError as exc:
        raise BoardError(
            f"Failed to read {board_path}: {exc.strerror or exc}. "
            f"Check file permissions/path or restore board.json from git/backup."
        ) from exc
    return validate_board_data(data, source=board_path)


@contextlib.contextmanager
def locked_board(
    workspace_root: Path,
    create_if_missing: bool = False,
    project_name: str | None = None,
    max_cycles: int = DEFAULT_MAX_CYCLES,
):
    """Acquire an exclusive file lock over .agent-team/.lock and yield mutable board dict."""
    sdir = state_dir_for(workspace_root)
    board_path = sdir / "board.json"
    lock_path = sdir / ".lock"

    if create_if_missing:
        validate_max_cycles(max_cycles)
        sdir.mkdir(parents=True, exist_ok=True)
        (sdir / "specs").mkdir(parents=True, exist_ok=True)
    elif not sdir.exists():
        raise BoardError(
            f"Workflow board not initialized at {sdir}. Run `team_board.py init` first."
        )

    lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        if not board_path.exists():
            if not create_if_missing:
                raise BoardError(
                    f"Board file missing at {board_path}. Run `team_board.py init` first."
                )
            board = default_board(project_name or workspace_root.name, max_cycles=max_cycles)
            atomic_write_json(board_path, board)
            write_dashboard(sdir, board)
            yield board, False
            return

        board = load_and_validate_board(board_path)

        dirty_flag = [False]
        yield board, dirty_flag
        if dirty_flag[0]:
            board["updated_at"] = utc_now()
            atomic_write_json(board_path, board)
            write_dashboard(sdir, board)
    finally:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
        os.close(lock_fd)


def load_board_readonly(workspace_root: Path) -> dict[str, Any]:
    sdir = state_dir_for(workspace_root)
    board_path = sdir / "board.json"
    lock_path = sdir / ".lock"
    if not board_path.exists():
        raise BoardError(
            f"Workflow board not initialized at {sdir}. Run `team_board.py init` first."
        )
    lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_SH)
        return load_and_validate_board(board_path)
    finally:
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
        os.close(lock_fd)


def atomic_write_text(target: Path, content: str) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(target.parent), prefix=f".{target.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, target)
    except Exception:
        with contextlib.suppress(OSError):
            os.unlink(tmp_name)
        raise


def atomic_write_json(target: Path, data: dict[str, Any]) -> None:
    atomic_write_text(target, json.dumps(data, indent=2, sort_keys=False) + "\n")


def next_id(board: dict[str, Any], counter_key: str, prefix: str) -> str:
    board["counters"][counter_key] = int(board["counters"].get(counter_key, 0)) + 1
    return f"{prefix}-{board['counters'][counter_key]:03d}"


def find_by_id(items: list[dict[str, Any]], item_id: str, label: str) -> dict[str, Any]:
    target = item_id.upper()
    for item in items:
        if item["id"].upper() == target:
            return item
    raise BoardError(f"{label} '{item_id}' not found.")


def _matches_revision(record_rev: Any, target_rev: int | None) -> bool:
    if target_rev is None:
        return True
    if isinstance(target_rev, bool) or isinstance(record_rev, bool):
        return False
    return isinstance(record_rev, int) and record_rev == target_rev


def latest_review_for(board: dict[str, Any], ticket_id: str, revision: int | None = None) -> dict[str, Any] | None:
    matches = [
        r for r in board["reviews"]
        if isinstance(r, dict)
        and r.get("ticket_id") == ticket_id
        and _matches_revision(r.get("code_revision"), revision)
    ]
    return matches[-1] if matches else None


def latest_qa_for(board: dict[str, Any], ticket_id: str, revision: int | None = None) -> dict[str, Any] | None:
    matches = [
        q for q in board["qa_runs"]
        if isinstance(q, dict)
        and q.get("ticket_id") == ticket_id
        and _matches_revision(q.get("code_revision"), revision)
    ]
    return matches[-1] if matches else None


def unresolved_blockers(
    board: dict[str, Any],
    ticket: dict[str, Any],
    tickets_by_id: dict[str, dict[str, Any]] | None = None,
) -> list[str]:
    by_id = tickets_by_id if tickets_by_id is not None else {t["id"]: t for t in board["tickets"]}
    blocking = []
    for dep_id in ticket.get("blocked_by", []):
        dep = by_id.get(dep_id)
        if dep is None or dep["status"] != "done":
            blocking.append(dep_id)
    return blocking


def would_create_dependency_cycle(board: dict[str, Any], ticket_id: str, new_blocker_id: str) -> bool:
    if ticket_id == new_blocker_id:
        return True
    by_id = {t["id"]: t for t in board["tickets"]}
    visited: set[str] = set()
    stack = [new_blocker_id]
    while stack:
        curr = stack.pop()
        if curr == ticket_id:
            return True
        if curr in visited:
            continue
        visited.add(curr)
        node = by_id.get(curr)
        if node:
            stack.extend(node.get("blocked_by", []))
    return False


def sanitize_md_cell(value: Any) -> str:
    """Sanitize arbitrary text for safe single-line interpolation in GFM Markdown cells and headers."""
    if value is None:
        return ""
    text = str(value)
    text = re.sub(r"[\r\n\u2028\u2029]+", " ", text)
    text = re.sub(r"(\\*)\|", lambda m: (m.group(1) * 2) + r"\|", text)
    return text


def format_md_code(value: Any) -> str:
    """Wrap sanitized text in a CommonMark-safe inline code span for GFM table cells."""
    safe = sanitize_md_cell(value)
    if not safe:
        return ""
    max_ticks = max((len(m.group(0)) for m in re.finditer(r"`+", safe)), default=0)
    fence = "`" * (max_ticks + 1)
    needs_pad = (
        safe.startswith("`")
        or safe.endswith("`")
        or (bool(safe.strip()) and (safe.startswith(" ") or safe.endswith(" ")))
    )
    if needs_pad:
        return f"{fence} {safe} {fence}"
    return f"{fence}{safe}{fence}"


def _index_latest_records(
    records: list[Any],
) -> tuple[dict[tuple[str, int], dict[str, Any]], dict[str, dict[str, Any]]]:
    """Pre-index latest review/QA records by (ticket_id, code_revision) and by ticket_id in O(N)."""
    by_rev: dict[tuple[str, int], dict[str, Any]] = {}
    any_rev: dict[str, dict[str, Any]] = {}
    for rec in records:
        if not isinstance(rec, dict):
            continue
        tid = rec.get("ticket_id")
        if not isinstance(tid, str):
            continue
        any_rev[tid] = rec
        rec_rev = rec.get("code_revision")
        if isinstance(rec_rev, int) and not isinstance(rec_rev, bool):
            by_rev[(tid, rec_rev)] = rec
    return by_rev, any_rev


def render_dashboard(board: dict[str, Any]) -> str:
    lines: list[str] = []
    project = sanitize_md_cell(board.get("project", "Workspace"))
    schema_version = sanitize_md_cell(board["schema_version"])
    updated_at = board.get("updated_at", "")
    updated_at_md = format_md_code(updated_at) if updated_at else "—"
    max_cycles = board["config"].get("max_cycles", DEFAULT_MAX_CYCLES)
    lines.append(f"# Agent Team Board — {project}")
    lines.append("")
    lines.append(
        f"> Schema v{schema_version} · Updated {updated_at_md} · "
        f"Max review/QA cycles before escalation: {format_md_code(max_cycles)}"
    )
    lines.append("")

    # Summary counts
    tickets = board["tickets"]
    open_reqs = [r for r in board["requests"] if r["status"] == "open"]
    escalated = [t for t in tickets if t.get("escalation_required") and t["status"] in ACTIVE_STATUSES]

    status_counts: dict[str, int] = {}
    for t in tickets:
        status_counts[t["status"]] = status_counts.get(t["status"], 0) + 1

    lines.append("## Snapshot")
    lines.append("")
    lines.append(f"- **Tickets:** {len(tickets)} total ({status_counts.get('done', 0)} done, "
                 f"{sum(1 for t in tickets if t['status'] in ACTIVE_STATUSES)} active)")
    lines.append(f"- **Open Agent Requests (PM Inbox):** {len(open_reqs)}")
    lines.append(f"- **ADRs / API Specs:** {len(board['adrs'])}")
    lines.append(f"- **Escalations Needing Attention:** {len(escalated)}")
    lines.append("")

    if escalated:
        lines.append("## Escalations (Deadlock / Cycle Limit Reached)")
        lines.append("")
        for t in escalated:
            lines.append(
                f"- **{sanitize_md_cell(t['id'])}** ({sanitize_md_cell(t['priority'])}, {format_md_code(t['status'])}): "
                f"{sanitize_md_cell(t['title'])} — "
                f"review cycles: {sanitize_md_cell(t['review_cycles'])}, QA cycles: {sanitize_md_cell(t['qa_cycles'])}"
            )
        lines.append("")

    lines.append("## Tickets")
    lines.append("")
    if not tickets:
        lines.append("_No tickets yet._")
    else:
        latest_reviews_by_rev, latest_reviews_any = _index_latest_records(board["reviews"])
        latest_qa_by_rev, latest_qa_any = _index_latest_records(board["qa_runs"])

        lines.append("| ID | Priority | Type | Status | Rev | Review | QA | Owner | Title |")
        lines.append("| :--- | :--- | :--- | :--- | :---: | :--- | :--- | :--- | :--- |")
        sorted_tickets = sorted(
            tickets,
            key=lambda t: (
                0 if t["status"] in ACTIVE_STATUSES else 1,
                PRIORITY_RANK.get(t["priority"], 99),
                t["id"],
            ),
        )
        for t in sorted_tickets:
            rev = t["code_revision"]
            valid_int_rev = isinstance(rev, int) and not isinstance(rev, bool)
            if valid_int_rev and rev > 0:
                lr = latest_reviews_by_rev.get((t["id"], rev))
                lq = latest_qa_by_rev.get((t["id"], rev))
            else:
                lr = latest_reviews_any.get(t["id"])
                lq = latest_qa_any.get(t["id"])
            rev_label = (
                lr["verdict"].upper()
                if lr and valid_int_rev and _matches_revision(lr.get("code_revision"), rev)
                else ("—" if t["requires_code"] else "N/A")
            )
            qa_label = (
                lq["verdict"].upper()
                if lq and valid_int_rev and _matches_revision(lq.get("code_revision"), rev)
                else ("—" if t["requires_code"] else "N/A")
            )
            owner = t.get("owner") or "unassigned"
            flag = " [ESCALATED]" if t.get("escalation_required") and t["status"] in ACTIVE_STATUSES else ""
            lines.append(
                f"| {format_md_code(t['id'])} | {sanitize_md_cell(t['priority'])} | {sanitize_md_cell(t['type'])} | "
                f"{format_md_code(t['status'])} | r{sanitize_md_cell(rev)} | {sanitize_md_cell(rev_label)} | "
                f"{sanitize_md_cell(qa_label)} | {format_md_code(owner)} | {sanitize_md_cell(t['title'])}{flag} |"
            )
    lines.append("")

    lines.append("## PM Request Inbox")
    lines.append("")
    if not board["requests"]:
        lines.append("_No agent requests submitted yet._")
    else:
        lines.append("| ID | From | Kind | Priority | Status | Linked Ticket | Title |")
        lines.append("| :--- | :--- | :--- | :--- | :--- | :--- | :--- |")
        for r in board["requests"]:
            linked = format_md_code(r["linked_ticket_id"]) if r.get("linked_ticket_id") else "—"
            lines.append(
                f"| {format_md_code(r['id'])} | {format_md_code(r['from_role'])} | {sanitize_md_cell(r['kind'])} | "
                f"{sanitize_md_cell(r['priority'])} | {format_md_code(r['status'])} | {linked} | {sanitize_md_cell(r['title'])} |"
            )
    lines.append("")

    lines.append("## Architecture Decisions & API Specs (ADRs)")
    lines.append("")
    if not board["adrs"]:
        lines.append("_No ADRs authored yet._")
    else:
        lines.append("| ID | Status | Tickets | File | Title |")
        lines.append("| :--- | :--- | :--- | :--- | :--- |")
        for a in board["adrs"]:
            t_links = ", ".join(format_md_code(tid) for tid in a.get("ticket_ids", []) if tid) or "—"
            fpath = format_md_code(a["file"]) if a.get("file") else "—"
            lines.append(
                f"| {format_md_code(a['id'])} | {format_md_code(a['status'])} | {t_links} | {fpath} | {sanitize_md_cell(a['title'])} |"
            )
    lines.append("")

    lines.append("## Recent Inter-Agent Handoffs (Last 15)")
    lines.append("")
    recent_msgs = board["messages"][-15:]
    if not recent_msgs:
        lines.append("_No handoff messages logged yet._")
    else:
        lines.append("| ID | Time | From → To | Intent | Ticket | Summary |")
        lines.append("| :--- | :--- | :--- | :--- | :--- | :--- |")
        for m in reversed(recent_msgs):
            t_col = format_md_code(m["ticket_id"]) if m.get("ticket_id") else "—"
            lines.append(
                f"| {format_md_code(m['id'])} | {format_md_code(m['timestamp'])} | "
                f"{format_md_code(m['from_role'])} → {format_md_code(m['to_role'])} | "
                f"{sanitize_md_cell(m['intent'])} | {t_col} | {sanitize_md_cell(m['summary'])} |"
            )
    lines.append("")
    return "\n".join(lines)


def write_dashboard(sdir: Path, board: dict[str, Any]) -> None:
    atomic_write_text(sdir / "BOARD.md", render_dashboard(board))


def validate_actor(actor: str, allowed: set[str], action: str) -> None:
    if actor not in allowed:
        allowed_str = ", ".join(sorted(allowed))
        raise BoardError(f"Role '{actor}' is not permitted to {action}. Allowed roles: {allowed_str}.")


def emit(data: Any, as_json: bool) -> None:
    if as_json:
        print(json.dumps(data, indent=2))
    else:
        if isinstance(data, str):
            print(data)
        else:
            print(json.dumps(data, indent=2))


# ---------------------------------------------------------------------------
# Command Handlers
# ---------------------------------------------------------------------------

def cmd_init(args: argparse.Namespace, root: Path) -> None:
    if args.max_cycles is not None:
        validate_max_cycles(args.max_cycles)

    sdir = state_dir_for(root)
    board_path = sdir / "board.json"
    initial_max_cycles = args.max_cycles if args.max_cycles is not None else DEFAULT_MAX_CYCLES
    with locked_board(
        root,
        create_if_missing=True,
        project_name=args.project,
        max_cycles=initial_max_cycles,
    ) as (board, dirty):
        existed = isinstance(dirty, list)
        if existed:
            if args.project:
                board["project"] = args.project
                dirty[0] = True
            if args.max_cycles is not None:
                board["config"]["max_cycles"] = args.max_cycles
                dirty[0] = True
        result = {
            "initialized": not existed,
            "state_dir": str(sdir),
            "board_file": str(board_path),
            "dashboard_file": str(sdir / "BOARD.md"),
            "project": board["project"],
            "max_cycles": board["config"].get("max_cycles", DEFAULT_MAX_CYCLES),
        }
    if args.json:
        emit(result, True)
    else:
        verb = "Updated" if existed else "Initialized"
        print(f"{verb} agent team board for '{result['project']}' at {sdir}")
        print(f"Dashboard: {sdir / 'BOARD.md'}")


def cmd_status(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    by_status: dict[str, int] = {}
    for t in board["tickets"]:
        by_status[t["status"]] = by_status.get(t["status"], 0) + 1
    open_requests = [r for r in board["requests"] if r["status"] == "open"]
    escalations = [
        {"id": t["id"], "title": t["title"], "status": t["status"], "review_cycles": t["review_cycles"], "qa_cycles": t["qa_cycles"]}
        for t in board["tickets"]
        if t.get("escalation_required") and t["status"] in ACTIVE_STATUSES
    ]
    summary = {
        "project": board["project"],
        "updated_at": board.get("updated_at", ""),
        "tickets_total": len(board["tickets"]),
        "tickets_by_status": by_status,
        "open_requests": len(open_requests),
        "adrs_total": len(board["adrs"]),
        "escalations": escalations,
    }
    if args.json:
        emit(summary, True)
        return
    print(f"Project: {summary['project']} (updated {summary['updated_at']})")
    print(f"Tickets: {summary['tickets_total']} | Open Requests: {summary['open_requests']} | ADRs: {summary['adrs_total']}")
    if by_status:
        parts = [f"{k}={by_status[k]}" for k in TICKET_STATUSES if k in by_status]
        print("By status: " + ", ".join(parts))
    if escalations:
        print(f"ESCALATIONS ({len(escalations)}):")
        for e in escalations:
            print(f"  - {e['id']} [{e['status']}]: {e['title']} (reviews={e['review_cycles']}, qa={e['qa_cycles']})")


def cmd_render(args: argparse.Namespace, root: Path) -> None:
    with locked_board(root) as (board, dirty):
        write_dashboard(state_dir_for(root), board)
        dirty[0] = False
    print(f"Rendered {state_dir_for(root) / 'BOARD.md'}")


def create_ticket_record(
    board: dict[str, Any],
    *,
    actor: str,
    title: str,
    ticket_type: str,
    priority: str,
    description: str,
    acceptance_criteria: list[str],
    arch_required: bool,
    requires_code: bool,
    blocked_by: list[str],
    requested_by: str,
    initial_status: str | None = None,
    source_request_id: str | None = None,
) -> dict[str, Any]:
    for dep in blocked_by:
        find_by_id(board["tickets"], dep, "Blocker ticket")

    status = initial_status
    if status is None:
        if arch_required:
            status = "arch_review"
        elif acceptance_criteria:
            status = "ready"
        else:
            status = "backlog"

    now = utc_now()
    tid = next_id(board, "ticket", "TKT")
    ticket = {
        "id": tid,
        "title": title.strip(),
        "type": ticket_type,
        "priority": priority,
        "status": status,
        "description": description.strip(),
        "acceptance_criteria": [{"text": c.strip(), "verified": False} for c in acceptance_criteria if c.strip()],
        "arch_required": arch_required,
        "requires_code": requires_code,
        "blocked_by": [d.upper() for d in blocked_by],
        "adr_ids": [],
        "source_request_ids": [source_request_id] if source_request_id else [],
        "requested_by": requested_by,
        "owner": "architect" if status == "arch_review" else None,
        "code_revision": 0,
        "review_cycles": 0,
        "qa_cycles": 0,
        "escalation_required": False,
        "created_at": now,
        "updated_at": now,
        "history": [
            {
                "timestamp": now,
                "actor": actor,
                "event": "created",
                "status": status,
                "note": f"Created {ticket_type} ticket ({priority}) requested by {requested_by}",
            }
        ],
    }
    board["tickets"].append(ticket)
    return ticket


def cmd_ticket_create(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"pm", "coordinator"}, "create tickets (other roles should use `request create`)")
    with locked_board(root) as (board, dirty):
        requires_code = args.requires_code if args.requires_code is not None else (args.type != "architecture")
        arch_required = args.arch_required if args.arch_required is not None else (args.type in ("feature", "architecture"))
        ticket = create_ticket_record(
            board,
            actor=args.actor,
            title=args.title,
            ticket_type=args.type,
            priority=args.priority,
            description=args.desc or "",
            acceptance_criteria=args.ac or [],
            arch_required=arch_required,
            requires_code=requires_code,
            blocked_by=args.blocked_by or [],
            requested_by=args.requested_by or args.actor,
            initial_status=args.status,
        )
        dirty[0] = True
    if args.json:
        emit(ticket, True)
    else:
        print(f"Created {ticket['id']} [{ticket['priority']} {ticket['type']} -> {ticket['status']}]: {ticket['title']}")


def cmd_ticket_list(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    tickets = board["tickets"]
    if args.status:
        tickets = [t for t in tickets if t["status"] == args.status]
    if args.priority:
        tickets = [t for t in tickets if t["priority"] == args.priority]
    if args.type:
        tickets = [t for t in tickets if t["type"] == args.type]
    if args.owner:
        tickets = [t for t in tickets if t.get("owner") == args.owner]
    tickets = sorted(tickets, key=lambda t: (PRIORITY_RANK.get(t["priority"], 99), t["id"]))
    if args.json:
        emit(tickets, True)
        return
    if not tickets:
        print("No matching tickets.")
        return
    tickets_by_id = {t["id"]: t for t in board["tickets"]}
    for t in tickets:
        blockers = unresolved_blockers(board, t, tickets_by_id=tickets_by_id)
        b_str = f" [blocked by {', '.join(blockers)}]" if blockers else ""
        esc = " [ESCALATED]" if t.get("escalation_required") else ""
        print(f"{t['id']} | {t['priority']} | {t['type']:12s} | {t['status']:17s} | r{t['code_revision']} | {t['title']}{b_str}{esc}")


def cmd_ticket_show(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
    reviews = [r for r in board["reviews"] if r["ticket_id"] == ticket["id"]]
    qa_runs = [q for q in board["qa_runs"] if q["ticket_id"] == ticket["id"]]
    payload = {
        "ticket": ticket,
        "unresolved_blockers": unresolved_blockers(board, ticket),
        "reviews": reviews,
        "qa_runs": qa_runs,
    }
    if args.json:
        emit(payload, True)
        return
    print(f"{ticket['id']} — {ticket['title']}")
    print(f"  Status: {ticket['status']} | Priority: {ticket['priority']} | Type: {ticket['type']} | Rev: r{ticket['code_revision']}")
    print(f"  Requested by: {ticket['requested_by']} | Owner: {ticket.get('owner') or 'unassigned'} | Arch required: {ticket['arch_required']} | Requires code: {ticket['requires_code']}")
    if ticket["adr_ids"]:
        print(f"  Linked ADRs: {', '.join(ticket['adr_ids'])}")
    if ticket["blocked_by"]:
        print(f"  Blocked by: {', '.join(ticket['blocked_by'])} (unresolved: {', '.join(payload['unresolved_blockers']) or 'none'})")
    if ticket["description"]:
        print(f"  Description: {ticket['description']}")
    if ticket["acceptance_criteria"]:
        print("  Acceptance Criteria:")
        for idx, ac in enumerate(ticket["acceptance_criteria"], 1):
            mark = "x" if ac["verified"] else " "
            print(f"    {idx}. [{mark}] {ac['text']}")
    if reviews:
        lr = reviews[-1]
        print(f"  Latest Review ({lr['id']}, r{lr['code_revision']}): {lr['verdict'].upper()} — {lr['summary']}")
    if qa_runs:
        lq = qa_runs[-1]
        print(f"  Latest QA ({lq['id']}, r{lq['code_revision']}): {lq['verdict'].upper()} — {lq['summary']}")


def cmd_ticket_update(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"pm", "architect", "developer", "qa", "coordinator"}, "update tickets")
    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
        changes: list[str] = []

        if args.title or args.priority or args.desc or args.add_ac or args.add_blocker or args.remove_blocker:
            validate_actor(args.actor, {"pm", "coordinator", "architect"}, "modify ticket scope/priority/dependencies")

        if args.title:
            ticket["title"] = args.title.strip()
            changes.append("title")
        if args.priority:
            ticket["priority"] = args.priority
            changes.append(f"priority={args.priority}")
        if args.desc is not None:
            ticket["description"] = args.desc.strip()
            changes.append("description")
        if args.owner is not None:
            ticket["owner"] = args.owner or None
            changes.append(f"owner={ticket['owner']}")
        if getattr(args, "branch", None) is not None:
            ticket["branch"] = args.branch.strip() or None
            changes.append(f"branch={ticket['branch']}")
        if getattr(args, "base_commit", None) is not None:
            ticket["base_commit"] = args.base_commit.strip() or None
            changes.append(f"base_commit={ticket['base_commit']}")
        if getattr(args, "worktree_path", None) is not None:
            new_wt = str(Path(args.worktree_path).expanduser().resolve()) if args.worktree_path.strip() else None
            if new_wt and ticket.get("status") == "in_progress":
                for other in board["tickets"]:
                    if other["id"] != ticket["id"] and other.get("status") == "in_progress" and other.get("worktree_path") == new_wt:
                        raise BoardError(
                            f"Worktree collision: '{new_wt}' is already claimed by active ticket {other['id']}."
                        )
            ticket["worktree_path"] = new_wt
            changes.append(f"worktree_path={new_wt}")
        if args.arch_required is not None:
            validate_actor(args.actor, {"pm", "architect", "coordinator"}, "toggle arch_required")
            ticket["arch_required"] = args.arch_required
            changes.append(f"arch_required={args.arch_required}")
        if args.requires_code is not None:
            validate_actor(args.actor, {"pm", "coordinator"}, "toggle requires_code")
            ticket["requires_code"] = args.requires_code
            changes.append(f"requires_code={args.requires_code}")
        for ac in args.add_ac or []:
            if ac.strip():
                ticket["acceptance_criteria"].append({"text": ac.strip(), "verified": False})
                changes.append("added_ac")
        for idx in args.check_ac or []:
            validate_actor(args.actor, {"pm", "qa", "coordinator"}, "verify acceptance criteria")
            if idx < 1 or idx > len(ticket["acceptance_criteria"]):
                raise BoardError(f"Acceptance criterion index {idx} out of range (1..{len(ticket['acceptance_criteria'])}).")
            ticket["acceptance_criteria"][idx - 1]["verified"] = True
            changes.append(f"checked_ac#{idx}")
        for idx in args.uncheck_ac or []:
            validate_actor(args.actor, {"pm", "qa", "coordinator"}, "uncheck acceptance criteria")
            if idx < 1 or idx > len(ticket["acceptance_criteria"]):
                raise BoardError(f"Acceptance criterion index {idx} out of range.")
            ticket["acceptance_criteria"][idx - 1]["verified"] = False
            changes.append(f"unchecked_ac#{idx}")
        for dep in args.add_blocker or []:
            dep_t = find_by_id(board["tickets"], dep, "Blocker ticket")
            if would_create_dependency_cycle(board, ticket["id"], dep_t["id"]):
                raise BoardError(f"Adding blocker {dep_t['id']} to {ticket['id']} would create a dependency cycle.")
            if dep_t["id"] not in ticket["blocked_by"]:
                ticket["blocked_by"].append(dep_t["id"])
                changes.append(f"blocked_by+={dep_t['id']}")
        for dep in args.remove_blocker or []:
            dep_u = dep.upper()
            if dep_u in ticket["blocked_by"]:
                ticket["blocked_by"].remove(dep_u)
                changes.append(f"blocked_by-={dep_u}")
        for adr_id in args.link_adr or []:
            adr = find_by_id(board["adrs"], adr_id, "ADR")
            if adr["id"] not in ticket["adr_ids"]:
                ticket["adr_ids"].append(adr["id"])
            if ticket["id"] not in adr["ticket_ids"]:
                adr["ticket_ids"].append(ticket["id"])
            changes.append(f"linked_{adr['id']}")

        if not changes:
            raise BoardError("No updates specified.")

        now = utc_now()
        ticket["updated_at"] = now
        ticket["history"].append({
            "timestamp": now,
            "actor": args.actor,
            "event": "updated",
            "status": ticket["status"],
            "note": ", ".join(changes),
        })
        dirty[0] = True
    if args.json:
        emit(ticket, True)
    else:
        print(f"Updated {ticket['id']}: {', '.join(changes)}")


def cmd_ticket_transition(args: argparse.Namespace, root: Path) -> None:
    target = args.to
    validate_actor(args.actor, TRANSITION_ROLES[target], f"transition a ticket to '{target}'")

    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
        current = ticket["status"]

        if current == target:
            raise BoardError(f"Ticket {ticket['id']} is already in status '{target}'.")

        if target not in ALLOWED_TRANSITIONS.get(current, set()):
            if not (args.force and args.actor == "coordinator" and args.reason):
                raise BoardError(
                    f"Illegal state transition for {ticket['id']}: '{current}' -> '{target}'. "
                    f"Allowed from '{current}': {sorted(ALLOWED_TRANSITIONS.get(current, set()))}."
                )

        # Gate 1: Cannot start implementation if blocked by unfinished tickets or missing arch sign-off
        if target == "in_progress":
            blockers = unresolved_blockers(board, ticket)
            if blockers:
                raise BoardError(
                    f"Cannot start {ticket['id']}: blocked by unfinished tickets {', '.join(blockers)}."
                )
            if ticket["arch_required"] and current == "backlog":
                raise BoardError(
                    f"Ticket {ticket['id']} requires architecture review (`arch_review`) before implementation."
                )
            wt = ticket.get("worktree_path")
            if wt:
                for other in board["tickets"]:
                    if other["id"] != ticket["id"] and other.get("status") == "in_progress" and other.get("worktree_path") == wt:
                        raise BoardError(
                            f"Cannot start {ticket['id']}: worktree '{wt}' is already claimed by active ticket {other['id']}."
                        )
            ticket["owner"] = "developer"

        # Gate 2: Moving arch_review -> ready requires architect or coordinator+force
        if current == "arch_review" and target == "ready":
            validate_actor(args.actor, {"architect", "coordinator"}, "approve architecture review to 'ready'")
            if not ticket["adr_ids"] and not args.note:
                raise BoardError(
                    f"Moving {ticket['id']} from 'arch_review' to 'ready' requires a linked ADR or explicit design --note."
                )

        # Gate 3: Moving to in_review increments code_revision (invalidates prior review/QA)
        if target == "in_review":
            if not ticket["requires_code"]:
                raise BoardError(f"Ticket {ticket['id']} has requires_code=false and does not enter code review.")
            ticket["code_revision"] = int(ticket["code_revision"]) + 1
            ticket["owner"] = "code-reviewer"

        if target == "arch_review":
            ticket["owner"] = "architect"
        elif target == "in_qa":
            ticket["owner"] = "qa"
        elif target == "changes_requested":
            ticket["owner"] = "developer"
        elif target == "qa_passed":
            ticket["owner"] = "pm"

        # Gate 4: Closing as `done` enforces Code Review APPROVE + QA PASS for current revision!
        if target == "done":
            if ticket["requires_code"]:
                rev = ticket["code_revision"]
                lr = latest_review_for(board, ticket["id"], rev) if rev > 0 else None
                lq = latest_qa_for(board, ticket["id"], rev) if rev > 0 else None
                missing = []
                if rev == 0:
                    missing.append("no code revision submitted (`in_review`)")
                if not lr or lr["verdict"] != "approve":
                    missing.append(f"Code Reviewer APPROVE on r{rev}")
                if not lq or lq["verdict"] != "pass":
                    missing.append(f"QA PASS on r{rev}")
                if missing:
                    if not (args.force and args.actor == "coordinator" and args.reason):
                        raise BoardError(
                            f"Cannot close {ticket['id']} as 'done': missing {'; '.join(missing)}. "
                            f"Only Coordinator may override with `--force --reason` after user approval."
                        )
            ticket["escalation_required"] = False
            ticket["owner"] = "pm"

        if target == "wont_fix":
            ticket["escalation_required"] = False

        now = utc_now()
        ticket["status"] = target
        ticket["updated_at"] = now
        note = args.note or ""
        if args.force and args.reason:
            note = f"[FORCED: {args.reason}] {note}".strip()
        ticket["history"].append({
            "timestamp": now,
            "actor": args.actor,
            "event": "transition",
            "from": current,
            "status": target,
            "code_revision": ticket["code_revision"],
            "note": note,
        })
        dirty[0] = True

    if args.json:
        emit(ticket, True)
    else:
        print(f"{ticket['id']}: {current} -> {target} (r{ticket['code_revision']})")


def cmd_ticket_next(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    role_status_map = {
        "pm": {"intake", "backlog", "qa_passed"},
        "architect": {"arch_review"},
        "developer": {"changes_requested", "ready", "in_progress"},
        "code-reviewer": {"in_review"},
        "qa": {"in_qa"},
        "coordinator": ACTIVE_STATUSES,
    }
    wanted = role_status_map.get(args.role or "coordinator", ACTIVE_STATUSES)
    tickets_by_id = {t["id"]: t for t in board["tickets"]}
    candidates = []
    for t in board["tickets"]:
        if t["status"] not in wanted:
            continue
        if t["status"] in ("ready", "changes_requested") and unresolved_blockers(board, t, tickets_by_id=tickets_by_id):
            continue
        candidates.append(t)
    candidates.sort(key=lambda t: (0 if t["status"] == "changes_requested" else 1, PRIORITY_RANK.get(t["priority"], 99), t["id"]))
    if args.json:
        emit(candidates, True)
        return
    if not candidates:
        print(f"No actionable tickets for role '{args.role or 'coordinator'}'.")
        return
    for t in candidates:
        print(f"{t['id']} | {t['priority']} | {t['status']:17s} | r{t['code_revision']} | {t['title']}")


def cmd_next_step(args: argparse.Namespace, root: Path) -> None:
    """Return the deterministic next role, recommended tier, and action for a ticket."""
    board = load_board_readonly(root)
    ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
    status = ticket["status"]
    tid = ticket["id"]
    blockers = unresolved_blockers(board, ticket)

    if ticket.get("arch_required") or ticket["type"] in ("feature", "architecture"):
        tier = "full"
    elif ticket["type"] in ("bug", "chore", "qa-gap"):
        tier = "trio"
    else:
        tier = "solo"

    if ticket.get("escalation_required") and status in ACTIVE_STATUSES:
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "coordinator",
            "action": "arbitrate_escalation",
            "reason": f"Escalation limit reached (review_cycles={ticket.get('review_cycles', 0)}, qa_cycles={ticket.get('qa_cycles', 0)}).",
            "suggested_command": f"team_board.py ticket show {tid} --json",
        }
    elif blockers and status in ("ready", "changes_requested"):
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "pm",
            "action": "wait_for_blockers",
            "reason": f"Blocked by unfinished tickets: {', '.join(blockers)}.",
            "suggested_command": f"team_board.py ticket show {blockers[0]} --json",
        }
    elif status in ("intake", "backlog"):
        target = "arch_review" if ticket.get("arch_required") else "ready"
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "pm",
            "action": f"promote_to_{target}",
            "reason": "Refine acceptance criteria and promote ticket out of backlog.",
            "suggested_command": f"team_board.py ticket transition --actor pm {tid} --to {target}",
        }
    elif status == "arch_review":
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "architect",
            "action": "author_adr_and_approve",
            "reason": "Design API/scalability contract, link ADR, and transition to ready.",
            "suggested_command": f"team_board.py ticket transition --actor architect {tid} --to ready --note \"Approved per ADR-XXX\"",
        }
    elif status in ("ready", "changes_requested"):
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "developer",
            "action": "implement_and_submit_review",
            "reason": "Implement scoped changes + unit tests and submit revision to in_review.",
            "suggested_command": f"team_board.py ticket transition --actor developer {tid} --to in_progress",
        }
    elif status == "in_progress":
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "developer",
            "action": "finish_and_submit_review",
            "reason": "Complete implementation/tests and transition to in_review.",
            "suggested_command": f"team_board.py ticket transition --actor developer {tid} --to in_review --note \"Ready for review\"",
        }
    elif status == "in_review":
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "code-reviewer",
            "action": "audit_diff",
            "reason": f"Audit code revision r{ticket.get('code_revision', 0)} (strictly read-only).",
            "suggested_command": f"team_board.py review submit --actor code-reviewer --recorded-by coordinator {tid} --verdict approve --summary \"...\"",
        }
    elif status == "in_qa":
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "qa",
            "action": "verify_and_record_qa",
            "reason": f"Verify code revision r{ticket.get('code_revision', 0)} against acceptance criteria.",
            "suggested_command": f"team_board.py qa submit --actor qa {tid} --verdict pass --summary \"...\"",
        }
    elif status == "qa_passed":
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "pm",
            "action": "close_ticket",
            "reason": "All review & QA gates passed; close ticket as done.",
            "suggested_command": f"team_board.py ticket transition --actor pm {tid} --to done",
        }
    elif status == "blocked":
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "coordinator",
            "action": "unblock_ticket",
            "reason": "Resolve external/technical blocker before resuming.",
            "suggested_command": f"team_board.py ticket show {tid} --json",
        }
    else:
        step = {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": "none",
            "action": "terminal",
            "reason": f"Ticket is in terminal status '{status}'.",
            "suggested_command": None,
        }

    if args.json:
        emit(step, True)
    else:
        print(f"{tid} [{status} | tier={tier}] -> next_role={step['next_role']} action={step['action']}")
        print(f"  Reason: {step['reason']}")
        if step["suggested_command"]:
            print(f"  Command: {step['suggested_command']}")


def cmd_request_create(args: argparse.Namespace, root: Path) -> None:
    with locked_board(root) as (board, dirty):
        if args.ticket:
            find_by_id(board["tickets"], args.ticket, "Ticket")
        now = utc_now()
        rid = next_id(board, "request", "REQ")
        req = {
            "id": rid,
            "from_role": args.from_role,
            "kind": args.kind,
            "priority": args.priority,
            "title": args.title.strip(),
            "details": (args.details or "").strip(),
            "related_ticket_id": args.ticket.upper() if args.ticket else None,
            "linked_ticket_id": None,
            "status": "open",
            "triage_note": None,
            "created_at": now,
            "updated_at": now,
        }
        board["requests"].append(req)
        dirty[0] = True
    if args.json:
        emit(req, True)
    else:
        print(f"Submitted {req['id']} from {req['from_role']} [{req['kind']} {req['priority']}]: {req['title']}")


def cmd_request_list(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    reqs = board["requests"]
    if args.status:
        reqs = [r for r in reqs if r["status"] == args.status]
    if args.json:
        emit(reqs, True)
        return
    if not reqs:
        print("No matching requests.")
        return
    for r in reqs:
        linked = f" -> {r['linked_ticket_id']}" if r.get("linked_ticket_id") else ""
        print(f"{r['id']} | {r['status']:8s} | {r['priority']} | {r['kind']:13s} | from={r['from_role']:13s} | {r['title']}{linked}")


def cmd_request_triage(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"pm", "coordinator"}, "triage agent requests")
    with locked_board(root) as (board, dirty):
        req = find_by_id(board["requests"], args.request_id, "Request")
        if req["status"] != "open":
            raise BoardError(f"Request {req['id']} is already '{req['status']}'.")

        created_ticket = None
        if args.decision == "accept":
            kind_to_type = {
                "feature": "feature",
                "bug": "bug",
                "architecture": "architecture",
                "tech-debt": "chore",
                "qa-gap": "qa-gap",
                "clarification": "chore",
            }
            t_type = args.type or kind_to_type.get(req["kind"], "feature")
            arch_req = args.arch_required if args.arch_required is not None else (t_type in ("feature", "architecture"))
            requires_code = args.requires_code if args.requires_code is not None else (t_type != "architecture")
            created_ticket = create_ticket_record(
                board,
                actor=args.actor,
                title=args.title or req["title"],
                ticket_type=t_type,
                priority=args.priority or req["priority"],
                description=req["details"],
                acceptance_criteria=args.ac or [],
                arch_required=arch_req,
                requires_code=requires_code,
                blocked_by=args.blocked_by or [],
                requested_by=req["from_role"],
                source_request_id=req["id"],
            )
            req["status"] = "accepted"
            req["linked_ticket_id"] = created_ticket["id"]
        elif args.decision == "merge":
            if not args.ticket:
                raise BoardError("`--decision merge` requires `--ticket <TKT-ID>`.")
            target_ticket = find_by_id(board["tickets"], args.ticket, "Ticket")
            if req["id"] not in target_ticket["source_request_ids"]:
                target_ticket["source_request_ids"].append(req["id"])
            req["status"] = "merged"
            req["linked_ticket_id"] = target_ticket["id"]
            now = utc_now()
            target_ticket["updated_at"] = now
            target_ticket["history"].append({
                "timestamp": now,
                "actor": args.actor,
                "event": "merged_request",
                "status": target_ticket["status"],
                "note": f"Merged {req['id']} from {req['from_role']}: {req['title']}",
            })
        elif args.decision == "decline":
            if not args.note:
                raise BoardError("`--decision decline` requires `--note` explaining the rationale.")
            req["status"] = "declined"

        req["triage_note"] = args.note
        req["updated_at"] = utc_now()
        dirty[0] = True

    result = {"request": req, "created_ticket": created_ticket}
    if args.json:
        emit(result, True)
    else:
        if created_ticket:
            print(f"Triaged {req['id']} -> ACCEPTED as {created_ticket['id']} ({created_ticket['status']})")
        elif req["status"] == "merged":
            print(f"Triaged {req['id']} -> MERGED into {req['linked_ticket_id']}")
        else:
            print(f"Triaged {req['id']} -> DECLINED ({req['triage_note']})")


def cmd_adr_create(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"architect", "coordinator"}, "author ADRs/API specs")
    with locked_board(root) as (board, dirty):
        linked_tickets = []
        for tid in args.ticket or []:
            t = find_by_id(board["tickets"], tid, "Ticket")
            linked_tickets.append(t)

        now = utc_now()
        adr_id = next_id(board, "adr", "ADR")
        rel_file = args.file
        if not rel_file:
            rel_file = f".agent-team/specs/{adr_id}-{slugify(args.title)}.md"
            abs_file = root / rel_file
            if not abs_file.exists():
                stub = (
                    f"# {adr_id}: {args.title.strip()}\n\n"
                    f"- **Status:** {args.status}\n"
                    f"- **Author:** `{args.actor}`\n"
                    f"- **Created:** `{now}`\n"
                    f"- **Linked Tickets:** {', '.join(t['id'] for t in linked_tickets) or 'None'}\n\n"
                    f"## Context & Problem\n\n{args.summary or '_Describe the problem and constraints._'}\n\n"
                    f"## Proposed API & Module Boundaries\n\n_Specify public interfaces, types, schemas, and invariants._\n\n"
                    f"## Scalability, Concurrency & Failure Modes\n\n_Analyze throughput, state isolation, backward compatibility, and edge cases._\n\n"
                    f"## Non-Goals & Trade-offs\n\n_Explicitly state what is out of scope and alternatives rejected._\n"
                )
                atomic_write_text(abs_file, stub)

        adr = {
            "id": adr_id,
            "title": args.title.strip(),
            "status": args.status,
            "author": args.actor,
            "summary": (args.summary or "").strip(),
            "file": rel_file,
            "ticket_ids": [t["id"] for t in linked_tickets],
            "created_at": now,
            "updated_at": now,
        }
        board["adrs"].append(adr)
        for t in linked_tickets:
            if adr_id not in t["adr_ids"]:
                t["adr_ids"].append(adr_id)
            t["updated_at"] = now
            t["history"].append({
                "timestamp": now,
                "actor": args.actor,
                "event": "adr_linked",
                "status": t["status"],
                "note": f"Linked {adr_id}: {adr['title']}",
            })
        dirty[0] = True

    if args.json:
        emit(adr, True)
    else:
        print(f"Created {adr['id']} [{adr['status']}]: {adr['title']} ({adr['file']})")


def cmd_adr_update(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"architect", "coordinator"}, "update ADRs")
    with locked_board(root) as (board, dirty):
        adr = find_by_id(board["adrs"], args.adr_id, "ADR")
        if args.status:
            adr["status"] = args.status
        if args.summary is not None:
            adr["summary"] = args.summary.strip()
        for tid in args.ticket or []:
            t = find_by_id(board["tickets"], tid, "Ticket")
            if t["id"] not in adr["ticket_ids"]:
                adr["ticket_ids"].append(t["id"])
            if adr["id"] not in t["adr_ids"]:
                t["adr_ids"].append(adr["id"])
        adr["updated_at"] = utc_now()
        dirty[0] = True
    if args.json:
        emit(adr, True)
    else:
        print(f"Updated {adr['id']} [{adr['status']}]: {adr['title']}")


def cmd_adr_list(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    if args.json:
        emit(board["adrs"], True)
        return
    if not board["adrs"]:
        print("No ADRs authored yet.")
        return
    for a in board["adrs"]:
        t_str = ",".join(a["ticket_ids"]) or "-"
        print(f"{a['id']} | {a['status']:10s} | tickets={t_str} | {a['title']} ({a['file']})")


def parse_findings(raw_findings: list[str]) -> list[dict[str, str]]:
    parsed = []
    for item in raw_findings:
        parts = [p.strip() for p in item.split("|", 2)]
        if len(parts) == 3:
            sev, loc, msg = parts
        elif len(parts) == 2:
            sev, loc, msg = parts[0], "general", parts[1]
        else:
            sev, loc, msg = "MAJOR", "general", parts[0]
        parsed.append({"severity": sev.upper(), "location": loc, "message": msg})
    return parsed


def cmd_review_submit(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"code-reviewer"}, "submit a code review verdict (Coordinator may pass --actor code-reviewer --recorded-by coordinator)")
    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
        if ticket["status"] != "in_review":
            raise BoardError(
                f"Cannot submit code review for {ticket['id']}: ticket is in '{ticket['status']}', expected 'in_review'."
            )
        rev = int(ticket["code_revision"])
        if rev <= 0:
            raise BoardError(f"Ticket {ticket['id']} has code_revision=0; Developer must submit code for review first.")

        now = utc_now()
        rev_id = next_id(board, "review", "REV")
        findings = parse_findings(args.finding or [])
        if args.verdict == "request_changes" and not findings and not args.summary.strip():
            raise BoardError("`request_changes` requires findings or an actionable summary.")

        review = {
            "id": rev_id,
            "ticket_id": ticket["id"],
            "code_revision": rev,
            "actor": args.actor,
            "recorded_by": args.recorded_by or args.actor,
            "verdict": args.verdict,
            "summary": args.summary.strip(),
            "findings": findings,
            "files_reviewed": args.files_reviewed or [],
            "timestamp": now,
        }
        board["reviews"].append(review)

        max_cycles = int(board["config"].get("max_cycles", 3))
        if args.verdict == "approve":
            ticket["status"] = "in_qa"
            ticket["owner"] = "qa"
        else:
            ticket["review_cycles"] = int(ticket["review_cycles"]) + 1
            ticket["status"] = "changes_requested"
            ticket["owner"] = "developer"
            if ticket["review_cycles"] >= max_cycles:
                ticket["escalation_required"] = True

        ticket["updated_at"] = now
        ticket["history"].append({
            "timestamp": now,
            "actor": args.actor,
            "event": "code_review",
            "review_id": rev_id,
            "code_revision": rev,
            "verdict": args.verdict,
            "status": ticket["status"],
            "note": args.summary.strip(),
        })
        dirty[0] = True

    result = {"review": review, "ticket_status": ticket["status"], "escalation_required": ticket["escalation_required"]}
    if args.json:
        emit(result, True)
    else:
        esc = " [ESCALATION TRIGGERED]" if ticket["escalation_required"] else ""
        print(f"{rev_id} ({ticket['id']} r{rev}): {args.verdict.upper()} -> {ticket['status']}{esc}")


def parse_qa_checks(raw_checks: list[str]) -> list[dict[str, str]]:
    parsed = []
    for item in raw_checks:
        parts = [p.strip() for p in item.split("|", 2)]
        if len(parts) == 3:
            st, crit, ev = parts
        elif len(parts) == 2:
            st, crit, ev = parts[0], parts[1], ""
        else:
            st, crit, ev = "PASS", parts[0], ""
        parsed.append({"status": st.upper(), "criterion": crit, "evidence": ev})
    return parsed


def cmd_qa_submit(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"qa"}, "submit a QA verdict (Coordinator may pass --actor qa --recorded-by coordinator)")
    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
        if ticket["status"] != "in_qa":
            raise BoardError(
                f"Cannot submit QA run for {ticket['id']}: ticket is in '{ticket['status']}', expected 'in_qa'."
            )
        rev = int(ticket["code_revision"])
        lr = latest_review_for(board, ticket["id"], rev)
        if ticket["requires_code"] and (not lr or lr["verdict"] != "approve"):
            raise BoardError(
                f"Ticket {ticket['id']} r{rev} does not have an active Code Reviewer APPROVE verdict."
            )

        now = utc_now()
        qa_id = next_id(board, "qa", "QA")
        checks = parse_qa_checks(args.check or [])
        qa_run = {
            "id": qa_id,
            "ticket_id": ticket["id"],
            "code_revision": rev,
            "actor": args.actor,
            "recorded_by": args.recorded_by or args.actor,
            "verdict": args.verdict,
            "summary": args.summary.strip(),
            "checks": checks,
            "commands": args.qa_commands or [],
            "timestamp": now,
        }
        board["qa_runs"].append(qa_run)

        max_cycles = int(board["config"].get("max_cycles", 3))
        auto_bug = None
        if args.verdict == "pass":
            ticket["status"] = "qa_passed"
            ticket["owner"] = "pm"
            for ac in ticket["acceptance_criteria"]:
                ac["verified"] = True
        elif args.verdict == "fail":
            ticket["qa_cycles"] = int(ticket["qa_cycles"]) + 1
            ticket["status"] = "changes_requested"
            ticket["owner"] = "developer"
            if ticket["qa_cycles"] >= max_cycles:
                ticket["escalation_required"] = True
            if args.auto_file_bug:
                rid = next_id(board, "request", "REQ")
                auto_bug = {
                    "id": rid,
                    "from_role": "qa",
                    "kind": "bug",
                    "priority": ticket["priority"],
                    "title": f"QA failure on {ticket['id']} (r{rev}): {ticket['title']}",
                    "details": args.summary.strip(),
                    "related_ticket_id": ticket["id"],
                    "linked_ticket_id": None,
                    "status": "open",
                    "triage_note": None,
                    "created_at": now,
                    "updated_at": now,
                }
                board["requests"].append(auto_bug)
        else:  # blocked
            ticket["status"] = "blocked"
            ticket["owner"] = "coordinator"

        ticket["updated_at"] = now
        ticket["history"].append({
            "timestamp": now,
            "actor": args.actor,
            "event": "qa_run",
            "qa_id": qa_id,
            "code_revision": rev,
            "verdict": args.verdict,
            "status": ticket["status"],
            "note": args.summary.strip(),
        })
        dirty[0] = True

    result = {
        "qa_run": qa_run,
        "ticket_status": ticket["status"],
        "escalation_required": ticket["escalation_required"],
        "auto_bug_request": auto_bug,
    }
    if args.json:
        emit(result, True)
    else:
        esc = " [ESCALATION TRIGGERED]" if ticket["escalation_required"] else ""
        bug = f" (filed {auto_bug['id']})" if auto_bug else ""
        print(f"{qa_id} ({ticket['id']} r{rev}): {args.verdict.upper()} -> {ticket['status']}{esc}{bug}")


def cmd_message_log(args: argparse.Namespace, root: Path) -> None:
    with locked_board(root) as (board, dirty):
        if args.ticket:
            find_by_id(board["tickets"], args.ticket, "Ticket")
        now = utc_now()
        mid = next_id(board, "message", "MSG")
        msg = {
            "id": mid,
            "timestamp": now,
            "from_role": args.from_role,
            "to_role": args.to_role,
            "intent": args.intent,
            "ticket_id": args.ticket.upper() if args.ticket else None,
            "ref": args.ref,
            "summary": args.summary.strip(),
        }
        board["messages"].append(msg)
        dirty[0] = True
    if args.json:
        emit(msg, True)
    else:
        print(f"Logged {mid}: {msg['from_role']} -> {msg['to_role']} [{msg['intent']}] {msg['summary']}")


def cmd_message_list(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    msgs = board["messages"]
    if args.ticket:
        tu = args.ticket.upper()
        msgs = [m for m in msgs if m.get("ticket_id") == tu]
    if args.role:
        msgs = [m for m in msgs if m["from_role"] == args.role or m["to_role"] == args.role]
    if args.last:
        msgs = msgs[-args.last:]
    if args.json:
        emit(msgs, True)
        return
    if not msgs:
        print("No matching messages.")
        return
    for m in msgs:
        t_part = f" ({m['ticket_id']})" if m.get("ticket_id") else ""
        print(f"{m['id']} | {m['timestamp']} | {m['from_role']} -> {m['to_role']} [{m['intent']}]{t_part}: {m['summary']}")


def cmd_audit(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    errors: list[str] = []
    warnings: list[str] = []

    loaded_major, loaded_minor = parse_schema_version(board["schema_version"])
    current_major, current_minor = parse_schema_version(SCHEMA_VERSION)
    if loaded_major == current_major and loaded_minor > current_minor:
        warnings.append(
            f"Board schema_version '{board['schema_version']}' is newer than CLI schema '{SCHEMA_VERSION}' "
            f"(forward-compatible minor-version read)."
        )

    config = board["config"]
    if "max_cycles" not in config:
        errors.append("config.max_cycles: missing required integer >= 1")
    else:
        max_cycles = config["max_cycles"]
        if isinstance(max_cycles, bool) or not isinstance(max_cycles, int) or max_cycles < 1:
            errors.append(
                f"config.max_cycles: expected integer >= 1, got {max_cycles!r} ({type(max_cycles).__name__})"
            )

    for counter_key, counter_val in board["counters"].items():
        if isinstance(counter_val, bool) or not isinstance(counter_val, int) or counter_val < 0:
            errors.append(
                f"counters.{counter_key}: expected non-negative integer, got {counter_val!r} ({type(counter_val).__name__})"
            )

    valid_collections: dict[str, list[dict[str, Any]]] = {}
    for coll_name in ("tickets", "requests", "adrs", "reviews", "qa_runs", "messages"):
        valid_items: list[dict[str, Any]] = []
        for idx, item in enumerate(board[coll_name]):
            if not isinstance(item, dict):
                errors.append(
                    f"{coll_name}[{idx}]: expected object (dict), got {_describe_actual_type(item)}"
                )
                continue
            item_id = item.get("id")
            if not isinstance(item_id, str) or not item_id.strip():
                errors.append(
                    f"{coll_name}[{idx}]: missing or invalid non-empty string 'id' (got {item_id!r})"
                )
                continue
            valid_items.append(item)
        valid_collections[coll_name] = valid_items

    valid_tickets = valid_collections["tickets"]
    valid_adrs = valid_collections["adrs"]
    valid_requests = valid_collections["requests"]

    ticket_ids = {t["id"] for t in valid_tickets}
    adr_ids = {a["id"] for a in valid_adrs}
    latest_reviews_by_rev, _ = _index_latest_records(board["reviews"])
    latest_qa_by_rev, _ = _index_latest_records(board["qa_runs"])

    for t in valid_tickets:
        blocked_by = t.get("blocked_by", [])
        if isinstance(blocked_by, list):
            for idx, dep in enumerate(blocked_by):
                if not isinstance(dep, str):
                    errors.append(
                        f"{t['id']}: blocked_by[{idx}] must be a string, got {_describe_actual_type(dep)}"
                    )
                elif dep not in ticket_ids:
                    errors.append(f"{t['id']}: broken blocker reference '{dep}'")
        else:
            errors.append(f"{t['id']}: 'blocked_by' must be a list, got {_describe_actual_type(blocked_by)}")

        t_adr_ids = t.get("adr_ids", [])
        if isinstance(t_adr_ids, list):
            for idx, aid in enumerate(t_adr_ids):
                if not isinstance(aid, str):
                    errors.append(
                        f"{t['id']}: adr_ids[{idx}] must be a string, got {_describe_actual_type(aid)}"
                    )
                elif aid not in adr_ids:
                    errors.append(f"{t['id']}: broken ADR reference '{aid}'")
        else:
            errors.append(f"{t['id']}: 'adr_ids' must be a list, got {_describe_actual_type(t_adr_ids)}")

        t_status = t.get("status")
        if t_status == "done" and t.get("requires_code"):
            history = t.get("history", [])
            forced = isinstance(history, list) and any(
                isinstance(h, dict)
                and h.get("status") == "done"
                and isinstance(h.get("note"), str)
                and "[FORCED:" in h["note"]
                for h in history
            )
            rev = t.get("code_revision", 0)
            if not forced:
                if isinstance(rev, bool) or not isinstance(rev, int) or rev < 1:
                    errors.append(
                        f"{t['id']}: marked done with invalid code_revision {rev!r} (expected integer >= 1)"
                    )
                else:
                    lr = latest_reviews_by_rev.get((t["id"], rev))
                    lq = latest_qa_by_rev.get((t["id"], rev))
                    if not lr or lr.get("verdict") != "approve":
                        errors.append(f"{t['id']}: marked done without Code Reviewer APPROVE on r{rev}")
                    if not lq or lq.get("verdict") != "pass":
                        errors.append(f"{t['id']}: marked done without QA PASS on r{rev}")
            elif isinstance(rev, bool) or not isinstance(rev, int) or rev < 0:
                errors.append(
                    f"{t['id']}: invalid code_revision {rev!r} (expected non-negative integer)"
                )
        if t.get("escalation_required") and isinstance(t_status, str) and t_status in ACTIVE_STATUSES:
            warnings.append(
                f"{t['id']}: escalation flag active (review_cycles={t.get('review_cycles', 0)}, qa_cycles={t.get('qa_cycles', 0)})"
            )

    # Cycle detection across entire dependency graph (3-color DFS)
    adj = {
        t["id"]: [dep for dep in t["blocked_by"] if isinstance(dep, str)]
        if isinstance(t.get("blocked_by"), list)
        else []
        for t in valid_tickets
    }
    color: dict[str, int] = {}

    def dfs(node: str) -> bool:
        color[node] = 1
        for nxt in adj.get(node, []):
            if nxt not in adj:
                continue
            if color.get(nxt, 0) == 1:
                return True
            if color.get(nxt, 0) == 0 and dfs(nxt):
                return True
        color[node] = 2
        return False

    for tid in adj:
        if color.get(tid, 0) == 0 and dfs(tid):
            errors.append(f"Dependency cycle detected involving {tid}")
            break

    open_reqs = [r["id"] for r in valid_requests if r.get("status") == "open"]
    if open_reqs:
        warnings.append(f"{len(open_reqs)} untriaged request(s) in PM inbox: {', '.join(open_reqs)}")

    report = {
        "ok": len(errors) == 0,
        "schema_version": board["schema_version"],
        "errors": errors,
        "warnings": warnings,
    }
    if args.json:
        emit(report, True)
    else:
        print(f"Board audit: {'OK' if report['ok'] else 'FAILED'} ({len(errors)} errors, {len(warnings)} warnings)")
        for e in errors:
            print(f"  ERROR: {e}")
        for w in warnings:
            print(f"  WARN:  {w}")
    if not report["ok"]:
        sys.exit(1)


# ---------------------------------------------------------------------------
# Argument Parser
# ---------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="team_board.py",
        description="Shared ticket board, request inbox, ADR registry, and workflow engine for the 6-agent team.",
    )
    parser.add_argument("--root", help="Target project workspace root (defaults to git root or CWD).")
    sub = parser.add_subparsers(dest="top_command", required=True)

    # init
    p_init = sub.add_parser("init", help="Initialize .agent-team/ workflow state.")
    p_init.add_argument("--project", help="Display name of the project.")
    p_init.add_argument(
        "--max-cycles",
        type=int,
        default=None,
        help="Review/QA rejection limit before escalation (>= 1; default: 3 on new board, preserved on re-init).",
    )
    p_init.add_argument("--json", action="store_true")

    # status
    p_status = sub.add_parser("status", help="Show executive summary of the board.")
    p_status.add_argument("--json", action="store_true")

    # render
    sub.add_parser("render", help="Re-render .agent-team/BOARD.md from board.json.")

    # audit
    p_audit = sub.add_parser("audit", help="Validate board state, references, gates, and dependency graph.")
    p_audit.add_argument("--json", action="store_true")

    # next-step
    p_ns = sub.add_parser("next-step", help="Return deterministic next role, tier, and command for a ticket.")
    p_ns.add_argument("ticket_id")
    p_ns.add_argument("--json", action="store_true")

    # ticket
    p_tkt = sub.add_parser("ticket", help="Create, inspect, update, and transition tickets.")
    tkt_sub = p_tkt.add_subparsers(dest="ticket_cmd", required=True)

    p_tc = tkt_sub.add_parser("create", help="Create a new ticket (PM / Coordinator).")
    p_tc.add_argument("--actor", required=True, choices=ROLES)
    p_tc.add_argument("--title", required=True)
    p_tc.add_argument("--type", default="feature", choices=TICKET_TYPES)
    p_tc.add_argument("--priority", default="P1", choices=PRIORITIES)
    p_tc.add_argument("--desc", default="")
    p_tc.add_argument("--ac", action="append", help="Acceptance criterion (repeatable).")
    p_tc.add_argument("--arch-required", type=parse_bool, default=None)
    p_tc.add_argument("--requires-code", type=parse_bool, default=None)
    p_tc.add_argument("--blocked-by", action="append", help="Blocking ticket ID (repeatable).")
    p_tc.add_argument("--requested-by", choices=ROLES)
    p_tc.add_argument("--status", choices=("intake", "backlog", "arch_review", "ready"))
    p_tc.add_argument("--json", action="store_true")

    p_tl = tkt_sub.add_parser("list", help="List tickets.")
    p_tl.add_argument("--status", choices=TICKET_STATUSES)
    p_tl.add_argument("--priority", choices=PRIORITIES)
    p_tl.add_argument("--type", choices=TICKET_TYPES)
    p_tl.add_argument("--owner", choices=AGENT_ROLES)
    p_tl.add_argument("--json", action="store_true")

    p_ts = tkt_sub.add_parser("show", help="Show full ticket details.")
    p_ts.add_argument("ticket_id")
    p_ts.add_argument("--json", action="store_true")

    p_tu = tkt_sub.add_parser("update", help="Update ticket metadata, criteria, or links.")
    p_tu.add_argument("--actor", required=True, choices=ROLES)
    p_tu.add_argument("ticket_id")
    p_tu.add_argument("--title")
    p_tu.add_argument("--priority", choices=PRIORITIES)
    p_tu.add_argument("--desc")
    p_tu.add_argument("--owner")
    p_tu.add_argument("--branch", help="Optional git branch assigned to this ticket (additive v1.1).")
    p_tu.add_argument("--worktree-path", help="Optional linked git worktree path (unique among in_progress tickets).")
    p_tu.add_argument("--base-commit", help="Optional base commit SHA for per-worktree diffs.")
    p_tu.add_argument("--arch-required", type=parse_bool, default=None)
    p_tu.add_argument("--requires-code", type=parse_bool, default=None)
    p_tu.add_argument("--add-ac", action="append")
    p_tu.add_argument("--check-ac", type=int, action="append")
    p_tu.add_argument("--uncheck-ac", type=int, action="append")
    p_tu.add_argument("--add-blocker", action="append")
    p_tu.add_argument("--remove-blocker", action="append")
    p_tu.add_argument("--link-adr", action="append")
    p_tu.add_argument("--json", action="store_true")

    p_tt = tkt_sub.add_parser("transition", help="Move a ticket through the enforced state machine.")
    p_tt.add_argument("--actor", required=True, choices=ROLES)
    p_tt.add_argument("ticket_id")
    p_tt.add_argument("--to", required=True, choices=TICKET_STATUSES)
    p_tt.add_argument("--note", default="")
    p_tt.add_argument("--force", action="store_true", help="Coordinator-only override (requires --reason).")
    p_tt.add_argument("--reason", default="", help="Reason for --force override.")
    p_tt.add_argument("--json", action="store_true")

    p_tn = tkt_sub.add_parser("next", help="Show next actionable unblocked tickets for a role.")
    p_tn.add_argument("--role", choices=AGENT_ROLES, default="coordinator")
    p_tn.add_argument("--json", action="store_true")

    # request
    p_req = sub.add_parser("request", help="Submit or triage inter-agent requests into PM's inbox.")
    req_sub = p_req.add_subparsers(dest="request_cmd", required=True)

    p_rc = req_sub.add_parser("create", help="Submit a feature/bug/API/tech-debt request to PM.")
    p_rc.add_argument("--from", dest="from_role", required=True, choices=ROLES)
    p_rc.add_argument("--kind", required=True, choices=REQUEST_KINDS)
    p_rc.add_argument("--title", required=True)
    p_rc.add_argument("--priority", default="P1", choices=PRIORITIES)
    p_rc.add_argument("--details", default="")
    p_rc.add_argument("--ticket", help="Related ticket ID, if any.")
    p_rc.add_argument("--json", action="store_true")

    p_rl = req_sub.add_parser("list", help="List requests in PM inbox.")
    p_rl.add_argument("--status", choices=REQUEST_STATUSES)
    p_rl.add_argument("--json", action="store_true")

    p_rt = req_sub.add_parser("triage", help="PM triages an open request (accept, merge, or decline).")
    p_rt.add_argument("--actor", required=True, choices=ROLES)
    p_rt.add_argument("request_id")
    p_rt.add_argument("--decision", required=True, choices=("accept", "merge", "decline"))
    p_rt.add_argument("--ticket", help="Existing ticket ID (required for merge).")
    p_rt.add_argument("--title", help="Override ticket title (for accept).")
    p_rt.add_argument("--type", choices=TICKET_TYPES)
    p_rt.add_argument("--priority", choices=PRIORITIES)
    p_rt.add_argument("--arch-required", type=parse_bool, default=None)
    p_rt.add_argument("--requires-code", type=parse_bool, default=None)
    p_rt.add_argument("--ac", action="append", help="Acceptance criterion (for accept).")
    p_rt.add_argument("--blocked-by", action="append")
    p_rt.add_argument("--note", default="")
    p_rt.add_argument("--json", action="store_true")

    # adr
    p_adr = sub.add_parser("adr", help="Manage Architecture Decision Records & API specs.")
    adr_sub = p_adr.add_subparsers(dest="adr_cmd", required=True)

    p_ac = adr_sub.add_parser("create", help="Create and link an ADR/API spec.")
    p_ac.add_argument("--actor", required=True, choices=ROLES)
    p_ac.add_argument("--title", required=True)
    p_ac.add_argument("--status", default="proposed", choices=ADR_STATUSES)
    p_ac.add_argument("--summary", default="")
    p_ac.add_argument("--file", help="Path to existing spec file (relative to workspace root).")
    p_ac.add_argument("--ticket", action="append", help="Link ADR to ticket ID (repeatable).")
    p_ac.add_argument("--json", action="store_true")

    p_au = adr_sub.add_parser("update", help="Update an ADR's status or ticket links.")
    p_au.add_argument("--actor", required=True, choices=ROLES)
    p_au.add_argument("adr_id")
    p_au.add_argument("--status", choices=ADR_STATUSES)
    p_au.add_argument("--summary")
    p_au.add_argument("--ticket", action="append")
    p_au.add_argument("--json", action="store_true")

    p_al = adr_sub.add_parser("list", help="List ADRs.")
    p_al.add_argument("--json", action="store_true")

    # review
    p_rev = sub.add_parser("review", help="Submit structured Code Reviewer verdicts.")
    rev_sub = p_rev.add_subparsers(dest="review_cmd", required=True)

    p_rs = rev_sub.add_parser("submit", help="Record a Code Review verdict against current revision.")
    p_rs.add_argument("--actor", required=True, choices=ROLES)
    p_rs.add_argument("--recorded-by", choices=ROLES)
    p_rs.add_argument("ticket_id")
    p_rs.add_argument("--verdict", required=True, choices=("approve", "request_changes"))
    p_rs.add_argument("--summary", required=True)
    p_rs.add_argument("--finding", action="append", help="SEVERITY|FILE:LINE|MESSAGE (repeatable).")
    p_rs.add_argument("--files-reviewed", action="append")
    p_rs.add_argument("--json", action="store_true")

    # qa
    p_qa = sub.add_parser("qa", help="Submit structured QA verification runs.")
    qa_sub = p_qa.add_subparsers(dest="qa_cmd", required=True)

    p_qs = qa_sub.add_parser("submit", help="Record a QA verdict against current revision.")
    p_qs.add_argument("--actor", required=True, choices=ROLES)
    p_qs.add_argument("--recorded-by", choices=ROLES)
    p_qs.add_argument("ticket_id")
    p_qs.add_argument("--verdict", required=True, choices=("pass", "fail", "blocked"))
    p_qs.add_argument("--summary", required=True)
    p_qs.add_argument("--check", action="append", help="STATUS|CRITERION|EVIDENCE (repeatable).")
    p_qs.add_argument("--command", dest="qa_commands", action="append", help="Verification command run (repeatable).")
    p_qs.add_argument("--auto-file-bug", action="store_true", help="Automatically file a bug request in PM inbox on fail.")
    p_qs.add_argument("--json", action="store_true")

    # message
    p_msg = sub.add_parser("message", help="Log and inspect inter-agent handoffs.")
    msg_sub = p_msg.add_subparsers(dest="message_cmd", required=True)

    p_mlog = msg_sub.add_parser("log", help="Log a routed inter-agent message.")
    p_mlog.add_argument("--from", dest="from_role", required=True, choices=ROLES)
    p_mlog.add_argument("--to", dest="to_role", required=True, choices=ROLES)
    p_mlog.add_argument("--intent", required=True, choices=MESSAGE_INTENTS)
    p_mlog.add_argument("--summary", required=True)
    p_mlog.add_argument("--ticket")
    p_mlog.add_argument("--ref")
    p_mlog.add_argument("--json", action="store_true")

    p_mlist = msg_sub.add_parser("list", help="List routed handoff messages.")
    p_mlist.add_argument("--ticket")
    p_mlist.add_argument("--role", choices=ROLES)
    p_mlist.add_argument("--last", type=int)
    p_mlist.add_argument("--json", action="store_true")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    root = detect_workspace_root(args.root)

    try:
        cmd = args.top_command
        if cmd == "init":
            cmd_init(args, root)
        elif cmd == "status":
            cmd_status(args, root)
        elif cmd == "render":
            cmd_render(args, root)
        elif cmd == "audit":
            cmd_audit(args, root)
        elif cmd == "next-step":
            cmd_next_step(args, root)
        elif cmd == "ticket":
            {
                "create": cmd_ticket_create,
                "list": cmd_ticket_list,
                "show": cmd_ticket_show,
                "update": cmd_ticket_update,
                "transition": cmd_ticket_transition,
                "next": cmd_ticket_next,
            }[args.ticket_cmd](args, root)
        elif cmd == "request":
            {
                "create": cmd_request_create,
                "list": cmd_request_list,
                "triage": cmd_request_triage,
            }[args.request_cmd](args, root)
        elif cmd == "adr":
            {
                "create": cmd_adr_create,
                "update": cmd_adr_update,
                "list": cmd_adr_list,
            }[args.adr_cmd](args, root)
        elif cmd == "review":
            cmd_review_submit(args, root)
        elif cmd == "qa":
            cmd_qa_submit(args, root)
        elif cmd == "message":
            {
                "log": cmd_message_log,
                "list": cmd_message_list,
            }[args.message_cmd](args, root)
        else:
            raise BoardError(f"Unknown command: {cmd}")
        return 0
    except BoardError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
