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
import copy
import datetime as dt
import errno
import fcntl
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, NamedTuple

SCHEMA_VERSION = "1.1"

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

# Ratchet review git range: '<ref>..<ref>' (exactly two dots, no whitespace, refs not starting with '-' or '.')
DIFF_RANGE_RE = re.compile(r"^(?!.*\.\.\.)(?!-)(?!\.)(?:(?!\.\.)\S)+\.\.(?!-)(?!\.)(?:(?!\.\.)\S)+$")

# ADR-003 (schema 1.1): model routing, approval gates, failed attempts, brief
MODEL_TIERS = ("inherit", "flash_lite", "flash", "pro")
ROUTABLE_ROLES = AGENT_ROLES  # 6 agent roles; "user" is never routable
DEFAULT_ROUTING: dict[str, str] = {
    "coordinator": "inherit",
    "pm": "flash",
    "architect": "pro",
    "developer": "inherit",
    "code-reviewer": "pro",
    "qa": "inherit",
}

GATE_NAME_RE = re.compile(r"^[a-z][a-z0-9_]{0,39}$", re.ASCII)
DEFAULT_APPROVAL_GATES: dict[str, list[str]] = {
    "pause": ["schema_migration", "auth_permissions", "breaking_api", "push_to_main", "release_tag"],
    "auto": ["unit_tests", "docs", "chore"],
}

FAILED_ATTEMPT_MAX_CHARS = 280
FAILED_ATTEMPT_ACTORS = {"developer", "qa", "coordinator"}
BRIEF_DEFAULT_MAX_BYTES = 1500
BRIEF_MIN_MAX_BYTES = 512
GIT_TIMEOUT_SECONDS = 2.0
BASE_COMMIT_RE = re.compile(r"^[0-9A-Za-z._/@^~-]{1,100}$", re.ASCII)
TERMINAL_STATUSES = {"done", "wont_fix"}

# ADR-005 (TKT-015): hidden git checkpoints
CHECKPOINT_REF_RE = re.compile(r"^refs/agent-team/[A-Z0-9]+-[0-9]+/r(0|[1-9][0-9]*)$", re.ASCII)
REVISION_KEY_RE = re.compile(r"^(0|[1-9][0-9]*)$", re.ASCII)
REVISION_LABEL_RE = re.compile(r"^r?(0|[1-9][0-9]*)$", re.ASCII)
HEX_SHA_RE = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$", re.ASCII)
CHECKPOINT_GIT_TIMEOUT_SECONDS = 5.0
CHECKPOINT_ACTORS = {"developer", "coordinator"}
DIFF_DEFAULT_MAX_BYTES = 65536
DIFF_MIN_MAX_BYTES = 256

# ADR-005 (TKT-016): ANSI & control characters
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
MULTILINE_DISALLOWED_CTRL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\x80-\x9f]")
SINGLELINE_DISALLOWED_CTRL_RE = re.compile(r"[\x00-\x1f\x7f\x80-\x9f\u2028\u2029]")

# ADR-005 §2.7: ASCII, case-sensitive, linear-time secret rules (anthropic before openai).
_PEM_HEADER_RE = re.compile(r"-----BEGIN (?:[A-Z0-9]{1,16} ){0,4}PRIVATE KEY(?: BLOCK)?-----", re.ASCII)
_PEM_FOOTER_RE = re.compile(r"-----END (?:[A-Z0-9]{1,16} ){0,4}PRIVATE KEY(?: BLOCK)?-----", re.ASCII)
_PEM_CONT_LINE_RE = re.compile(r"^(?:[A-Za-z0-9+/=]{16,}[ \t]*|(?:Proc-Type|DEK-Info):.*)$", re.ASCII)
_SECRET_TOKEN_RULES: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("anthropic_api_key", re.compile(r"(?<![A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-]{20,}(?![A-Za-z0-9_-])", re.ASCII)),
    ("openai_api_key", re.compile(r"(?<![A-Za-z0-9_-])sk-(?:(?:proj|svcacct|admin)-[A-Za-z0-9_-]{20,}|(?!ant-)[A-Za-z0-9]{20,})(?![A-Za-z0-9_-])", re.ASCII)),
    ("github_token", re.compile(r"(?<![A-Za-z0-9_-])(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})(?![A-Za-z0-9_-])", re.ASCII)),
    ("aws_access_key", re.compile(r"(?<![A-Za-z0-9_-])AKIA[0-9A-Z]{16}(?![A-Za-z0-9_-])", re.ASCII)),
    ("slack_token", re.compile(r"(?<![A-Za-z0-9_-])xox[baprs]-[A-Za-z0-9-]{16,}(?![A-Za-z0-9_-])", re.ASCII)),
)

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


def _utc_now_dt() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


def utc_now() -> str:
    return _utc_now_dt().replace(microsecond=0).isoformat().replace("+00:00", "Z")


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

# ADR-007 (TKT-017): checked-in project config (.agent-team.json) & `config` CLI
PROJECT_CONFIG_FILENAME = ".agent-team.json"
PROJECT_CONFIG_MAX_BYTES = 262_144  # 256 KiB hard read cap (prevents memory DoS)

DEFAULT_STALE_DAYS = 7
STALE_DAYS_MIN = 1
STALE_DAYS_MAX = 3650
STALE_EXCLUDED_STATUSES = {"intake", "backlog", "done", "wont_fix"}

DEFAULT_CONTEXT_BUDGET_BYTES = BRIEF_DEFAULT_MAX_BYTES  # 1500
CONTEXT_BUDGET_MIN_BYTES = BRIEF_MIN_MAX_BYTES          # 512
CONTEXT_BUDGET_MAX_BYTES = 65_536                       # 64 KiB

PROJECT_CONFIG_ALLOWED_KEYS = frozenset({
    "test_command",
    "routing",
    "approval_gates",
    "worktree_setup",
    "worktree_cleanup",
    "max_cycles",
    "stale_days",
    "context_budget_bytes",
})
PROJECT_COMMAND_KEYS = ("test_command", "worktree_setup", "worktree_cleanup")
CONFIG_SET_ALLOWED_ACTORS = frozenset({"coordinator", "user"})

CONTEXT_PAYLOAD_KINDS = ("brief", "compact_run", "review_prompt", "handoff")


class ProjectConfigLoadResult(NamedTuple):
    path: Path
    exists: bool
    status: str  # "missing" | "ok" | "malformed"
    data: dict[str, Any]
    errors: list[str]
    warnings: list[str]


def _parse_payload_args(
    args: argparse.Namespace,
    default_role: str,
) -> tuple[int, str, str] | None:
    """Validate optional --payload-bytes / --payload-kind / --payload-role before lock acquisition."""
    raw_bytes = getattr(args, "payload_bytes", None)
    raw_kind = getattr(args, "payload_kind", None)
    raw_role = getattr(args, "payload_role", None)
    if raw_bytes is None:
        if raw_kind is not None or raw_role is not None:
            raise BoardError("--payload-kind / --payload-role requires --payload-bytes.")
        return None
    if isinstance(raw_bytes, bool) or not isinstance(raw_bytes, int) or raw_bytes < 0:
        raise BoardError(f"Invalid --payload-bytes value {raw_bytes!r}: must be a non-negative integer.")
    kind = raw_kind or "handoff"
    if kind not in CONTEXT_PAYLOAD_KINDS:
        raise BoardError(
            f"Invalid --payload-kind '{kind}': must be one of {', '.join(CONTEXT_PAYLOAD_KINDS)}."
        )
    role = raw_role or default_role
    if role not in ROLES:
        raise BoardError(f"Invalid --payload-role '{role}': must be one of {', '.join(ROLES)}.")
    return raw_bytes, kind, role


def _attach_payload(
    entry: dict[str, Any],
    payload: tuple[int, str, str] | None,
    revision: int,
) -> None:
    """Attach optional context-budget fields to a ticket history entry."""
    if payload is None:
        return
    pbytes, kind, role = payload
    entry["payload_bytes"] = pbytes
    entry["payload_kind"] = kind
    entry["payload_role"] = role
    entry.setdefault("code_revision", revision)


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
            # ADR-003 §2.1(4): lazy version stamp on write; never downgrade a newer minor.
            loaded_major, loaded_minor = parse_schema_version(board["schema_version"])
            if (loaded_major, loaded_minor) < parse_schema_version(SCHEMA_VERSION):
                board["schema_version"] = SCHEMA_VERSION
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


# ---------------------------------------------------------------------------
# ADR-003 pure helpers (text truncation, routing, approval gates, next-step)
# ---------------------------------------------------------------------------

_MULTI_SPACE_RE = re.compile(r" {2,}")


def _find_pem_spans(text: str) -> list[tuple[int, int]]:
    """Linear-time scanner for PEM private key blocks (complete or truncated)."""
    headers = list(_PEM_HEADER_RE.finditer(text))
    if not headers:
        return []
    footers = list(_PEM_FOOTER_RE.finditer(text))
    spans: list[tuple[int, int]] = []
    fi = 0
    num_headers = len(headers)
    num_footers = len(footers)
    for hi, hdr in enumerate(headers):
        while fi < num_footers and footers[fi].start() < hdr.end():
            fi += 1
        next_hdr_start = headers[hi + 1].start() if hi + 1 < num_headers else len(text)
        if fi < num_footers and footers[fi].start() < next_hdr_start:
            spans.append((hdr.start(), footers[fi].end()))
            fi += 1
            continue
        nl = text.find("\n", hdr.end(), next_hdr_start)
        if nl == -1:
            spans.append((hdr.start(), next_hdr_start))
            continue
        end_pos = nl
        cursor = nl + 1
        while cursor < next_hdr_start:
            line_nl = text.find("\n", cursor, next_hdr_start)
            line_end = line_nl if line_nl != -1 else next_hdr_start
            line = text[cursor:line_end].rstrip("\r")
            if not line or _PEM_CONT_LINE_RE.fullmatch(line) is None:
                break
            end_pos = line_end
            if line_nl == -1:
                break
            cursor = line_nl + 1
        spans.append((hdr.start(), end_pos))
    return spans


def _prepare_for_secret_scan(text: str) -> str:
    if not isinstance(text, str):
        text = "" if text is None else str(text)
    cleaned = ANSI_ESCAPE_RE.sub("", text)
    cleaned = cleaned.replace("\r\n", "\n").replace("\r", "\n")
    return MULTILINE_DISALLOWED_CTRL_RE.sub("", cleaned)


def _redact_pem_private_keys(text: str) -> tuple[str, bool]:
    spans = _find_pem_spans(text)
    if not spans:
        return text, False
    parts: list[str] = []
    cursor = 0
    for start, end in spans:
        parts.append(text[cursor:start])
        parts.append("[REDACTED:pem_private_key]")
        cursor = end
    parts.append(text[cursor:])
    return "".join(parts), True


def detect_secrets(text: str) -> list[str]:
    """Strip ANSI CSI/OSC sequences and drop non-whitespace controls (MULTILINE_DISALLOWED_CTRL_RE)
    before scanning so colored or NUL-split tokens cannot bypass detection in single-line or multiline
    mode. Return deduplicated rule labels in canonical order. Never returns secret text."""
    prepared = _prepare_for_secret_scan(text)
    found: list[str] = []
    working, has_pem = _redact_pem_private_keys(prepared)
    if has_pem:
        found.append("pem_private_key")
    for rule, pattern in _SECRET_TOKEN_RULES:
        if pattern.search(working):
            found.append(rule)
    return found


def redact_secrets(text: str) -> str:
    """Strip ANSI CSI/OSC sequences and drop non-whitespace controls before matching, then replace
    every secret match with '[REDACTED:<rule>]' (idempotent, linear time)."""
    prepared = _prepare_for_secret_scan(text)
    redacted, _ = _redact_pem_private_keys(prepared)
    for rule, pattern in _SECRET_TOKEN_RULES:
        redacted = pattern.sub(f"[REDACTED:{rule}]", redacted)
    return redacted


def normalize_single_line(text: str) -> str:
    """Strip ANSI CSI/OSC sequences first, then replace CR/LF/TAB, C0/DEL/C1 controls, and
    U+2028/U+2029 with space; collapse runs of spaces; strip."""
    if not isinstance(text, str):
        text = "" if text is None else str(text)
    cleaned = ANSI_ESCAPE_RE.sub("", text)
    return _MULTI_SPACE_RE.sub(" ", SINGLELINE_DISALLOWED_CTRL_RE.sub(" ", cleaned)).strip()


def strip_control_chars(text: str, *, multiline: bool = False) -> str:
    """Strip ANSI CSI/OSC sequences first.
    If multiline=True: normalize CRLF/CR -> LF, strip MULTILINE_DISALLOWED_CTRL_RE (keep LF/TAB).
    If multiline=False: delegate to normalize_single_line()."""
    if not isinstance(text, str):
        text = "" if text is None else str(text)
    if not multiline:
        return normalize_single_line(text)
    cleaned = ANSI_ESCAPE_RE.sub("", text)
    cleaned = cleaned.replace("\r\n", "\n").replace("\r", "\n")
    return MULTILINE_DISALLOWED_CTRL_RE.sub("", cleaned)


def scrub_write_text(
    text: str,
    field_name: str,
    *,
    multiline: bool = False,
    reject_controls: bool = False,
) -> str:
    """Write-path guard (ADR-005 §2.8): reject controls when strict, strip ANSI/controls,
    and reject any detected secret without echoing its value."""
    if reject_controls and (ANSI_ESCAPE_RE.search(text) or SINGLELINE_DISALLOWED_CTRL_RE.search(text)):
        raise BoardError(f"Invalid {field_name}: must not contain control or ANSI escape characters.")
    # Check secrets on raw text before single-line control->space conversion so NUL-split tokens fuse.
    matches = detect_secrets(text)
    if matches:
        raise BoardError(
            f"Rejected {field_name}: detected potential secret matching rule(s) "
            f"{', '.join(matches)} (value not logged). Remove or redact it before retrying."
        )
    cleaned = strip_control_chars(text, multiline=multiline)
    return cleaned


def truncate_text(text: str, limit: int) -> str:
    """normalize_single_line, then if len > limit: text[:limit-1] + '…' (U+2026). limit counts code points."""
    norm = normalize_single_line(text)
    if len(norm) > limit:
        return norm[: max(limit - 1, 0)] + "\u2026"
    return norm


def truncate_path(path: str, limit: int) -> str:
    """Tail-preserving: '…' + path[-(limit-1):] when too long."""
    norm = normalize_single_line(path)
    if len(norm) > limit:
        return "\u2026" + (norm[-(limit - 1):] if limit > 1 else "")
    return norm


def validate_positive_int_config(
    value: Any,
    *,
    key: str,
    min_value: int = 1,
    max_value: int | None = None,
) -> list[str]:
    """Shared validator for positive integer config keys (used by audit, project config, and config set)."""
    if isinstance(value, bool) or not isinstance(value, int) or value < min_value:
        if max_value is None:
            return [f"{key}: expected integer >= {min_value}, got {value!r} ({type(value).__name__})"]
        return [f"{key}: expected integer in [{min_value}, {max_value}], got {value!r} ({type(value).__name__})"]
    if max_value is not None and value > max_value:
        return [f"{key}: expected integer in [{min_value}, {max_value}], got {value!r} ({type(value).__name__})"]
    return []


def validate_routing_config(routing_cfg: Any, *, prefix: str = "config.routing") -> list[str]:
    """Shared validator for routing config dicts."""
    if not isinstance(routing_cfg, dict):
        return [f"{prefix}: expected object, got {_describe_actual_type(routing_cfg)}"]
    errs: list[str] = []
    for r_role, r_tier in routing_cfg.items():
        if r_role not in ROUTABLE_ROLES:
            errs.append(f"{prefix}: unknown role '{r_role}'")
        elif not isinstance(r_tier, str) or r_tier not in MODEL_TIERS:
            errs.append(f"{prefix}.{r_role}: invalid tier '{r_tier}'")
    return errs


def _valid_gate_list(value: Any) -> bool:
    return isinstance(value, list) and all(isinstance(g, str) and GATE_NAME_RE.fullmatch(g) for g in value)


def validate_approval_gates_config(
    gates_cfg: Any,
    *,
    prefix: str = "config.approval_gates",
    fallback_pause: list[str] | None = None,
    fallback_auto: list[str] | None = None,
    reject_unknown_keys: bool = False,
) -> list[str]:
    """Shared validator for approval_gates dicts (valid names, no duplicates, no pause/auto overlap)."""
    if not isinstance(gates_cfg, dict):
        return [f"{prefix}: expected object, got {_describe_actual_type(gates_cfg)}"]
    errs: list[str] = []
    if reject_unknown_keys:
        for k in gates_cfg:
            if k not in ("pause", "auto"):
                errs.append(f"{prefix}: unknown key '{k}' (allowed: pause, auto)")
    for key in ("pause", "auto"):
        if key not in gates_cfg:
            continue
        if not _valid_gate_list(gates_cfg[key]):
            errs.append(f"{prefix}.{key}: expected list of gate names matching {GATE_NAME_RE.pattern}")
        elif len(set(gates_cfg[key])) != len(gates_cfg[key]):
            errs.append(f"{prefix}.{key}: duplicate gate names")
    fb_pause = DEFAULT_APPROVAL_GATES["pause"] if fallback_pause is None else fallback_pause
    fb_auto = DEFAULT_APPROVAL_GATES["auto"] if fallback_auto is None else fallback_auto
    pause_list = (
        fb_pause
        if "pause" not in gates_cfg
        else (gates_cfg["pause"] if _valid_gate_list(gates_cfg["pause"]) else None)
    )
    auto_list = (
        fb_auto
        if "auto" not in gates_cfg
        else (gates_cfg["auto"] if _valid_gate_list(gates_cfg["auto"]) else None)
    )
    if pause_list is not None and auto_list is not None:
        overlap = sorted(set(pause_list) & set(auto_list))
        if overlap:
            errs.append(f"{prefix}: gate(s) in both pause and auto: {', '.join(overlap)}")
    return errs


def validate_project_command(value: Any, *, key: str) -> list[str]:
    """Validate a display-only command entry in .agent-team.json (never executed)."""
    if value is None:
        return []
    if isinstance(value, str):
        if "\x00" in value:
            return [f"{key}: must not contain NUL byte"]
        if not value.strip():
            return [f"{key}: must be a non-empty string"]
        if len(value) > 1024:
            return [f"{key}: exceeds 1024-character limit ({len(value)})"]
        return []
    if isinstance(value, list):
        if not value:
            return [f"{key}: command list must not be empty"]
        if len(value) > 64:
            return [f"{key}: command list exceeds 64-token limit ({len(value)})"]
        for idx, tok in enumerate(value):
            if not isinstance(tok, str):
                return [f"{key}[{idx}]: expected string token, got {_describe_actual_type(tok)}"]
            if "\x00" in tok:
                return [f"{key}[{idx}]: must not contain NUL byte"]
            if not tok.strip():
                return [f"{key}[{idx}]: token must not be empty"]
        joined_len = len(" ".join(value))
        if joined_len > 2048:
            return [f"{key}: joined command length exceeds 2048 characters ({joined_len})"]
        return []
    return [f"{key}: expected non-empty string or list of strings, got {_describe_actual_type(value)}"]


def validate_project_config_dict(data: Any) -> tuple[list[str], list[str]]:
    """Validate parsed .agent-team.json object; returns (errors, warnings)."""
    if not isinstance(data, dict):
        return ([f"{PROJECT_CONFIG_FILENAME}: expected top-level JSON object, got {_describe_actual_type(data)}"], [])
    errs: list[str] = []
    warns: list[str] = []
    for k in data:
        if k not in PROJECT_CONFIG_ALLOWED_KEYS:
            warns.append(f"{PROJECT_CONFIG_FILENAME}: unknown key '{k}'")
    for cmd_key in PROJECT_COMMAND_KEYS:
        if cmd_key in data:
            errs.extend(validate_project_command(data[cmd_key], key=f"{PROJECT_CONFIG_FILENAME}.{cmd_key}"))
    if "routing" in data:
        errs.extend(validate_routing_config(data["routing"], prefix=f"{PROJECT_CONFIG_FILENAME}.routing"))
    if "approval_gates" in data:
        errs.extend(
            validate_approval_gates_config(
                data["approval_gates"],
                prefix=f"{PROJECT_CONFIG_FILENAME}.approval_gates",
                reject_unknown_keys=True,
            )
        )
    if "max_cycles" in data:
        errs.extend(
            validate_positive_int_config(
                data["max_cycles"],
                key=f"{PROJECT_CONFIG_FILENAME}.max_cycles",
                min_value=1,
            )
        )
    if "stale_days" in data:
        errs.extend(
            validate_positive_int_config(
                data["stale_days"],
                key=f"{PROJECT_CONFIG_FILENAME}.stale_days",
                min_value=STALE_DAYS_MIN,
                max_value=STALE_DAYS_MAX,
            )
        )
    if "context_budget_bytes" in data:
        errs.extend(
            validate_positive_int_config(
                data["context_budget_bytes"],
                key=f"{PROJECT_CONFIG_FILENAME}.context_budget_bytes",
                min_value=CONTEXT_BUDGET_MIN_BYTES,
                max_value=CONTEXT_BUDGET_MAX_BYTES,
            )
        )
    return errs, warns


def load_project_config(root: Path) -> ProjectConfigLoadResult:
    """Strictly read-only loader for <root>/.agent-team.json. Never executes commands,
    never acquires board locks, never raises on missing/malformed files."""
    cfg_path = root / PROJECT_CONFIG_FILENAME
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd: int | None = None
    try:
        try:
            fd = os.open(str(cfg_path), flags)
        except FileNotFoundError:
            return ProjectConfigLoadResult(
                path=cfg_path, exists=False, status="missing", data={}, errors=[], warnings=[]
            )
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                err_msg = f"{PROJECT_CONFIG_FILENAME}: symlinks are not allowed"
            elif isinstance(exc, IsADirectoryError):
                err_msg = f"{PROJECT_CONFIG_FILENAME}: expected regular file, got directory"
            else:
                err_msg = f"{PROJECT_CONFIG_FILENAME}: unreadable ({exc})"
            return ProjectConfigLoadResult(
                path=cfg_path,
                exists=True,
                status="malformed",
                data={},
                errors=[err_msg],
                warnings=[],
            )
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return ProjectConfigLoadResult(
                    path=cfg_path,
                    exists=True,
                    status="malformed",
                    data={},
                    errors=[f"{PROJECT_CONFIG_FILENAME}: expected regular file"],
                    warnings=[],
                )
            with os.fdopen(fd, "rb") as fh:
                fd = None
                raw = fh.read(PROJECT_CONFIG_MAX_BYTES + 1)
        except OSError as exc:
            return ProjectConfigLoadResult(
                path=cfg_path,
                exists=True,
                status="malformed",
                data={},
                errors=[f"{PROJECT_CONFIG_FILENAME}: unreadable ({exc})"],
                warnings=[],
            )
    finally:
        if fd is not None:
            with contextlib.suppress(OSError):
                os.close(fd)
    if len(raw) > PROJECT_CONFIG_MAX_BYTES:
        return ProjectConfigLoadResult(
            path=cfg_path,
            exists=True,
            status="malformed",
            data={},
            errors=[f"{PROJECT_CONFIG_FILENAME}: exceeds {PROJECT_CONFIG_MAX_BYTES}-byte size limit"],
            warnings=[],
        )
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        return ProjectConfigLoadResult(
            path=cfg_path,
            exists=True,
            status="malformed",
            data={},
            errors=[f"{PROJECT_CONFIG_FILENAME}: invalid UTF-8 ({exc.reason})"],
            warnings=[],
        )
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError as exc:
        return ProjectConfigLoadResult(
            path=cfg_path,
            exists=True,
            status="malformed",
            data={},
            errors=[f"{PROJECT_CONFIG_FILENAME}: invalid JSON ({exc.msg} at line {exc.lineno}, col {exc.colno})"],
            warnings=[],
        )
    if not isinstance(parsed, dict):
        return ProjectConfigLoadResult(
            path=cfg_path,
            exists=True,
            status="malformed",
            data={},
            errors=[f"{PROJECT_CONFIG_FILENAME}: expected top-level JSON object, got {_describe_actual_type(parsed)}"],
            warnings=[],
        )
    errs, warns = validate_project_config_dict(parsed)
    return ProjectConfigLoadResult(
        path=cfg_path,
        exists=True,
        status="malformed" if errs else "ok",
        data=parsed,
        errors=errs,
        warnings=warns,
    )


def _valid_int_in_range(value: Any, min_value: int, max_value: int | None = None) -> bool:
    if isinstance(value, bool) or not isinstance(value, int) or value < min_value:
        return False
    if max_value is not None and value > max_value:
        return False
    return True


def effective_routing(
    board: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
    *,
    canonical_source: bool = False,
) -> dict[str, tuple[str, str]]:
    """role -> (tier, source).
    Precedence: board.json > .agent-team.json > built-in defaults.
    canonical_source=False (default, cmd_route compat): source in {"config", "project_file", "default"}.
    canonical_source=True (config show): source in {"board", "project_file", "default"}."""
    config = board.get("config")
    board_routing = config.get("routing") if isinstance(config, dict) else None
    if not isinstance(board_routing, dict):
        board_routing = {}
    proj_routing = project_cfg.get("routing") if isinstance(project_cfg, dict) else None
    if not isinstance(proj_routing, dict):
        proj_routing = {}
    board_src = "board" if canonical_source else "config"
    result: dict[str, tuple[str, str]] = {}
    for role in ROUTABLE_ROLES:
        b_tier = board_routing.get(role)
        if isinstance(b_tier, str) and b_tier in MODEL_TIERS:
            result[role] = (b_tier, board_src)
            continue
        p_tier = proj_routing.get(role)
        if isinstance(p_tier, str) and p_tier in MODEL_TIERS:
            result[role] = (p_tier, "project_file")
            continue
        result[role] = (DEFAULT_ROUTING[role], "default")
    return result


def effective_approval_gates_with_sources(
    board: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
) -> dict[str, tuple[list[str], str]]:
    """{"pause": ([...], source), "auto": ([...], source)} with 3-layer precedence
    (board > project_file > default), order-preserving dedupe, and fail-closed overlap stripping."""
    config = board.get("config")
    board_gates = config.get("approval_gates") if isinstance(config, dict) else None
    if not isinstance(board_gates, dict):
        board_gates = {}
    proj_gates = project_cfg.get("approval_gates") if isinstance(project_cfg, dict) else None
    if not isinstance(proj_gates, dict):
        proj_gates = {}
    result: dict[str, tuple[list[str], str]] = {}
    for key in ("pause", "auto"):
        b_val = board_gates.get(key)
        if _valid_gate_list(b_val):
            result[key] = (list(dict.fromkeys(b_val)), "board")
            continue
        p_val = proj_gates.get(key)
        if _valid_gate_list(p_val):
            result[key] = (list(dict.fromkeys(p_val)), "project_file")
            continue
        result[key] = (list(DEFAULT_APPROVAL_GATES[key]), "default")
    # Fail-closed invariant: pause ∩ auto = ∅ (raw config overlap is still flagged by audit).
    pause_set = set(result["pause"][0])
    auto_list, auto_src = result["auto"]
    result["auto"] = ([g for g in auto_list if g not in pause_set], auto_src)
    return result


def effective_approval_gates(
    board: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
) -> dict[str, list[str]]:
    """{"pause": [...], "auto": [...]}; 3-layer fallback (board > project_file > default)."""
    resolved = effective_approval_gates_with_sources(board, project_cfg)
    return {"pause": resolved["pause"][0], "auto": resolved["auto"][0]}


def effective_max_cycles(
    board: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
) -> tuple[int, str]:
    config = board.get("config")
    b_val = config.get("max_cycles") if isinstance(config, dict) else None
    if _valid_int_in_range(b_val, 1):
        return b_val, "board"
    p_val = project_cfg.get("max_cycles") if isinstance(project_cfg, dict) else None
    if _valid_int_in_range(p_val, 1):
        return p_val, "project_file"
    return DEFAULT_MAX_CYCLES, "default"


def effective_stale_days(
    board: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
) -> tuple[int, str]:
    config = board.get("config")
    b_val = config.get("stale_days") if isinstance(config, dict) else None
    if _valid_int_in_range(b_val, STALE_DAYS_MIN, STALE_DAYS_MAX):
        return b_val, "board"
    p_val = project_cfg.get("stale_days") if isinstance(project_cfg, dict) else None
    if _valid_int_in_range(p_val, STALE_DAYS_MIN, STALE_DAYS_MAX):
        return p_val, "project_file"
    return DEFAULT_STALE_DAYS, "default"


def effective_context_budget_bytes(
    board: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
) -> tuple[int, str]:
    config = board.get("config")
    b_val = config.get("context_budget_bytes") if isinstance(config, dict) else None
    if _valid_int_in_range(b_val, CONTEXT_BUDGET_MIN_BYTES, CONTEXT_BUDGET_MAX_BYTES):
        return b_val, "board"
    p_val = project_cfg.get("context_budget_bytes") if isinstance(project_cfg, dict) else None
    if _valid_int_in_range(p_val, CONTEXT_BUDGET_MIN_BYTES, CONTEXT_BUDGET_MAX_BYTES):
        return p_val, "project_file"
    return DEFAULT_CONTEXT_BUDGET_BYTES, "default"


def _effective_project_command(
    project_cfg: dict[str, Any] | None,
    key: str,
) -> tuple[str | list[str] | None, str]:
    """Return display-only command metadata from .agent-team.json (never executed)."""
    if isinstance(project_cfg, dict) and key in project_cfg and project_cfg[key] is not None:
        val = project_cfg[key]
        if not validate_project_command(val, key=key):
            return (list(val) if isinstance(val, list) else val, "project_file")
    return None, "default"


def _ticket_gates(ticket: dict[str, Any]) -> list[str]:
    """Unique string gate tags in ticket order; absent/malformed list -> []."""
    raw = ticket.get("gates")
    if not isinstance(raw, list):
        return []
    seen: list[str] = []
    for g in raw:
        if isinstance(g, str) and g not in seen:
            seen.append(g)
    return seen


def _user_approved_gates(ticket: dict[str, Any]) -> dict[str, str]:
    """gate -> approval timestamp for approvals recorded with actor == 'user'."""
    raw = ticket.get("gate_approvals")
    approved: dict[str, str] = {}
    if isinstance(raw, list):
        for a in raw:
            if isinstance(a, dict) and a.get("actor") == "user" and isinstance(a.get("gate"), str):
                approved.setdefault(a["gate"], str(a.get("at", "")))
    return approved


def pending_pause_gates(
    board: dict[str, Any],
    ticket: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
) -> list[str]:
    """Tagged gates (in ticket order) that are NOT in effective auto list and have no
    gate_approvals entry with actor == "user". Tolerates absent/malformed lists (-> [])."""
    auto = set(effective_approval_gates(board, project_cfg)["auto"])
    approved = _user_approved_gates(ticket)
    return [g for g in _ticket_gates(ticket) if g not in auto and g not in approved]


def compute_next_step(
    board: dict[str, Any],
    ticket: dict[str, Any],
    project_cfg: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Pure extraction of the next-step decision tree + ADR-003 §2.7 additions.
    cmd_next_step and cmd_brief MUST both call this; no duplicated routing logic."""
    status = ticket["status"]
    tid = ticket["id"]
    blockers = unresolved_blockers(board, ticket)
    is_terminal = status in TERMINAL_STATUSES
    pending = [] if is_terminal else pending_pause_gates(board, ticket, project_cfg)

    if ticket.get("arch_required") or ticket["type"] in ("feature", "architecture"):
        tier = "full"
    elif ticket["type"] in ("bug", "chore", "qa-gap"):
        tier = "trio"
    else:
        tier = "solo"

    def mk(next_role: str, action: str, reason: str, suggested_command: str | None) -> dict[str, Any]:
        return {
            "ticket_id": tid,
            "status": status,
            "tier": tier,
            "next_role": next_role,
            "action": action,
            "reason": reason,
            "suggested_command": suggested_command,
        }

    if ticket.get("escalation_required") and status in ACTIVE_STATUSES:
        step = mk(
            "coordinator",
            "arbitrate_escalation",
            f"Escalation limit reached (review_cycles={ticket.get('review_cycles', 0)}, qa_cycles={ticket.get('qa_cycles', 0)}).",
            f"team_board.py ticket show {tid} --json",
        )
    elif pending and status in ACTIVE_STATUSES:
        step = mk(
            "user",
            "approve_gates",
            f"Human approval required for pause gate(s): {', '.join(pending)}.",
            f"team_board.py ticket update --actor user {tid} --approve-gate {pending[0]}",
        )
    elif blockers and status in ("ready", "changes_requested"):
        step = mk(
            "pm",
            "wait_for_blockers",
            f"Blocked by unfinished tickets: {', '.join(blockers)}.",
            f"team_board.py ticket show {blockers[0]} --json",
        )
    elif status in ("intake", "backlog"):
        target = "arch_review" if ticket.get("arch_required") else "ready"
        step = mk(
            "pm",
            f"promote_to_{target}",
            "Refine acceptance criteria and promote ticket out of backlog.",
            f"team_board.py ticket transition --actor pm {tid} --to {target}",
        )
    elif status == "arch_review":
        step = mk(
            "architect",
            "author_adr_and_approve",
            "Design API/scalability contract, link ADR, and transition to ready.",
            f"team_board.py ticket transition --actor architect {tid} --to ready --note \"Approved per ADR-XXX\"",
        )
    elif status in ("ready", "changes_requested"):
        step = mk(
            "developer",
            "implement_and_submit_review",
            "Implement scoped changes + unit tests and submit revision to in_review.",
            f"team_board.py ticket transition --actor developer {tid} --to in_progress",
        )
    elif status == "in_progress":
        step = mk(
            "developer",
            "finish_and_submit_review",
            "Complete implementation/tests and transition to in_review.",
            f"team_board.py ticket transition --actor developer {tid} --to in_review --note \"Ready for review\"",
        )
    elif status == "in_review":
        step = mk(
            "code-reviewer",
            "audit_diff",
            f"Audit code revision r{ticket.get('code_revision', 0)} (strictly read-only).",
            f"team_board.py review submit --actor code-reviewer --recorded-by coordinator {tid} --verdict approve --summary \"...\"",
        )
    elif status == "in_qa":
        step = mk(
            "qa",
            "verify_and_record_qa",
            f"Verify code revision r{ticket.get('code_revision', 0)} against acceptance criteria.",
            f"team_board.py qa submit --actor qa {tid} --verdict pass --summary \"...\"",
        )
    elif status == "qa_passed":
        step = mk(
            "pm",
            "close_ticket",
            "All review & QA gates passed; close ticket as done.",
            f"team_board.py ticket transition --actor pm {tid} --to done",
        )
    elif status == "blocked":
        step = mk(
            "coordinator",
            "unblock_ticket",
            "Resolve external/technical blocker before resuming.",
            f"team_board.py ticket show {tid} --json",
        )
    else:
        step = mk("none", "terminal", f"Ticket is in terminal status '{status}'.", None)

    routing = effective_routing(board, project_cfg)
    step["model_tier"] = routing[step["next_role"]][0] if step["next_role"] in routing else None
    step["human_approval_required"] = bool(pending) and not is_terminal
    step["pending_gates"] = list(pending)
    return step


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
            pending = pending_pause_gates(board, t) if (t["status"] in ACTIVE_STATUSES and t.get("gates")) else []
            gate_badge = f" \u23f8 {sanitize_md_cell(', '.join(pending))}" if pending else ""
            flag = (" [ESCALATED]" if t.get("escalation_required") and t["status"] in ACTIVE_STATUSES else "") + gate_badge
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

    project_cfg = load_project_config(root).data
    sdir = state_dir_for(root)
    board_path = sdir / "board.json"
    initial_max_cycles = (
        args.max_cycles
        if args.max_cycles is not None
        else effective_max_cycles({"config": {}}, project_cfg)[0]
    )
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
    project_cfg = load_project_config(root).data
    by_status: dict[str, int] = {}
    for t in board["tickets"]:
        by_status[t["status"]] = by_status.get(t["status"], 0) + 1
    open_requests = [r for r in board["requests"] if r["status"] == "open"]
    escalations = [
        {"id": t["id"], "title": t["title"], "status": t["status"], "review_cycles": t["review_cycles"], "qa_cycles": t["qa_cycles"]}
        for t in board["tickets"]
        if t.get("escalation_required") and t["status"] in ACTIVE_STATUSES
    ]
    awaiting_approval = sum(
        1 for t in board["tickets"]
        if isinstance(t.get("status"), str) and t["status"] in ACTIVE_STATUSES and t.get("gates") and pending_pause_gates(board, t, project_cfg)
    )
    summary = {
        "project": board["project"],
        "updated_at": board.get("updated_at", ""),
        "tickets_total": len(board["tickets"]),
        "tickets_by_status": by_status,
        "open_requests": len(open_requests),
        "adrs_total": len(board["adrs"]),
        "escalations": escalations,
        "awaiting_human_approval": awaiting_approval,
    }
    if args.json:
        emit(summary, True)
        return
    print(f"Project: {summary['project']} (updated {summary['updated_at']})")
    print(f"Tickets: {summary['tickets_total']} | Open Requests: {summary['open_requests']} | ADRs: {summary['adrs_total']}")
    print(f"Awaiting human approval: {awaiting_approval}")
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
    clean_title = scrub_write_text(args.title, "title", multiline=False)
    clean_desc = scrub_write_text(args.desc or "", "desc", multiline=True)
    clean_acs = [scrub_write_text(c, "ac", multiline=True) for c in (args.ac or [])]
    with locked_board(root) as (board, dirty):
        requires_code = args.requires_code if args.requires_code is not None else (args.type != "architecture")
        arch_required = args.arch_required if args.arch_required is not None else (args.type in ("feature", "architecture"))
        ticket = create_ticket_record(
            board,
            actor=args.actor,
            title=clean_title,
            ticket_type=args.type,
            priority=args.priority,
            description=clean_desc,
            acceptance_criteria=clean_acs,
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
    tagged = _ticket_gates(ticket)
    if tagged:
        project_cfg = load_project_config(root).data
        pending = pending_pause_gates(board, ticket, project_cfg)
        print(f"  Gates: {', '.join(tagged)} (pending human approval: {', '.join(pending) or 'none'})")


def _append_lazy(ticket: dict[str, Any], key: str, item: Any) -> None:
    """Append to an optional 1.1 list field, creating it on first append only (ADR-003 §2.1(5))."""
    current = ticket.get(key)
    if current is None:
        ticket[key] = [item]
    elif isinstance(current, list):
        current.append(item)
    else:
        raise BoardError(f"{ticket['id']}.{key} is malformed ({_describe_actual_type(current)}); repair board.json (see `audit`).")


def _user_flag_violations(args: argparse.Namespace) -> list[str]:
    """Names of non-gate ticket update flags supplied (actor 'user' may only approve/remove gates)."""
    checks = {
        "--title": args.title is not None,
        "--priority": args.priority,
        "--desc": args.desc is not None,
        "--owner": args.owner is not None,
        "--branch": getattr(args, "branch", None) is not None,
        "--base-commit": getattr(args, "base_commit", None) is not None,
        "--worktree-path": getattr(args, "worktree_path", None) is not None,
        "--arch-required": args.arch_required is not None,
        "--requires-code": args.requires_code is not None,
        "--add-ac": args.add_ac,
        "--check-ac": args.check_ac,
        "--uncheck-ac": args.uncheck_ac,
        "--add-blocker": args.add_blocker,
        "--remove-blocker": args.remove_blocker,
        "--link-adr": args.link_adr,
        "--add-failed-attempt": getattr(args, "add_failed_attempt", None),
        "--add-gate": getattr(args, "add_gate", None),
        "--payload-bytes": getattr(args, "payload_bytes", None) is not None,
        "--payload-kind": getattr(args, "payload_kind", None) is not None,
        "--payload-role": getattr(args, "payload_role", None) is not None,
    }
    return [flag for flag, value in checks.items() if value]


def cmd_ticket_update(args: argparse.Namespace, root: Path) -> None:
    validate_actor(args.actor, {"pm", "architect", "developer", "qa", "coordinator", "user"}, "update tickets")
    if args.actor == "user" and _user_flag_violations(args):
        raise BoardError(
            f"user may only approve or remove gates via ticket update (got {', '.join(_user_flag_violations(args))})."
        )
    # ADR-005 §2.9: validate & scrub before acquiring the board lock so rejections never touch disk.
    clean_title = scrub_write_text(args.title, "title", multiline=False) if args.title is not None else None
    clean_desc = scrub_write_text(args.desc, "desc", multiline=True) if args.desc is not None else None
    clean_owner = scrub_write_text(args.owner, "owner", multiline=False) if args.owner is not None else None
    raw_branch = getattr(args, "branch", None)
    clean_branch = scrub_write_text(raw_branch, "branch", multiline=False) if raw_branch is not None else None
    raw_base_commit = getattr(args, "base_commit", None)
    clean_base_commit = (
        scrub_write_text(raw_base_commit, "base_commit", multiline=False, reject_controls=True)
        if raw_base_commit is not None
        else None
    )
    raw_wt = getattr(args, "worktree_path", None)
    clean_wt = (
        scrub_write_text(raw_wt, "worktree_path", multiline=False, reject_controls=True)
        if raw_wt is not None
        else None
    )
    clean_add_ac = [scrub_write_text(ac, "add_ac", multiline=True) for ac in (args.add_ac or [])]
    raw_attempts = getattr(args, "add_failed_attempt", None) or []
    clean_attempts: list[str] = []
    if raw_attempts:
        validate_actor(args.actor, FAILED_ATTEMPT_ACTORS, "record failed attempts")
        clean_attempts = [scrub_write_text(a, "add_failed_attempt", multiline=False) for a in raw_attempts]
    payload = _parse_payload_args(args, default_role=args.actor)
    project_cfg = load_project_config(root).data

    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
        changes: list[str] = []

        if args.title or args.priority or args.desc or args.add_ac or args.add_blocker or args.remove_blocker:
            validate_actor(args.actor, {"pm", "coordinator", "architect"}, "modify ticket scope/priority/dependencies")

        if clean_title:
            ticket["title"] = clean_title.strip()
            changes.append("title")
        if args.priority:
            ticket["priority"] = args.priority
            changes.append(f"priority={args.priority}")
        if clean_desc is not None:
            ticket["description"] = clean_desc.strip()
            changes.append("description")
        if clean_owner is not None:
            ticket["owner"] = clean_owner or None
            changes.append(f"owner={ticket['owner']}")
        if clean_branch is not None:
            ticket["branch"] = clean_branch.strip() or None
            changes.append(f"branch={ticket['branch']}")
        if clean_base_commit is not None:
            ticket["base_commit"] = clean_base_commit.strip() or None
            changes.append(f"base_commit={ticket['base_commit']}")
        if clean_wt is not None:
            new_wt = str(Path(clean_wt).expanduser().resolve()) if clean_wt.strip() else None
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
        for ac in clean_add_ac:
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

        # ADR-003 §2.5 (processing order: add-failed-attempt -> add-gate -> approve-gate -> remove-gate, after existing flags)
        stamp = utc_now()
        for summary in clean_attempts:
            if not summary:
                raise BoardError("Failed attempt summary must not be empty.")
            if len(summary) > FAILED_ATTEMPT_MAX_CHARS:
                raise BoardError(
                    f"Failed attempt summary is {len(summary)} characters, exceeding the {FAILED_ATTEMPT_MAX_CHARS}-character limit."
                )
            rev = ticket.get("code_revision", 0)
            if isinstance(rev, bool) or not isinstance(rev, int) or rev < 0:
                raise BoardError(
                    f"{ticket['id']}.code_revision is malformed ({rev!r}); repair board.json (see `audit`)."
                )
            _append_lazy(
                ticket,
                "failed_attempts",
                {"at": stamp, "actor": args.actor, "revision": rev, "summary": summary},
            )
            changes.append("failed_attempt+1")
        gate_policy = effective_approval_gates(board, project_cfg)
        auto_gates = set(gate_policy["auto"])
        known_gates = set(gate_policy["pause"]) | auto_gates
        for raw_gate in getattr(args, "add_gate", None) or []:
            validate_actor(args.actor, {"pm", "architect", "coordinator", "developer", "qa"}, "tag approval gates")
            gate = raw_gate.strip()
            if not GATE_NAME_RE.fullmatch(gate) or gate not in known_gates:
                raise BoardError(
                    f"Unknown gate '{gate}'. Known gates: pause=[{', '.join(gate_policy['pause'])}], "
                    f"auto=[{', '.join(gate_policy['auto'])}]."
                )
            if gate in _ticket_gates(ticket):
                changes.append(f"gate_already_tagged:{gate}")
            else:
                _append_lazy(ticket, "gates", gate)
                changes.append(f"gate+={gate}")
        for raw_gate in getattr(args, "approve_gate", None) or []:
            validate_actor(args.actor, {"user"}, "approve gates")
            gate = raw_gate.strip()
            if gate not in _ticket_gates(ticket):
                raise BoardError(f"Gate '{gate}' is not tagged on {ticket['id']}; nothing to approve.")
            if gate in auto_gates:
                raise BoardError(f"Gate '{gate}' is an auto gate and never needs approval.")
            approved = _user_approved_gates(ticket)
            if gate in approved:
                raise BoardError(f"Gate '{gate}' on {ticket['id']} is already approved at {approved[gate]}.")
            _append_lazy(ticket, "gate_approvals", {"gate": gate, "at": stamp, "actor": "user"})
            changes.append(f"gate_approved:{gate}")
        for raw_gate in getattr(args, "remove_gate", None) or []:
            validate_actor(args.actor, {"user"}, "remove gates")
            gate = raw_gate.strip()
            if gate not in _ticket_gates(ticket):
                raise BoardError(f"Gate '{gate}' is not tagged on {ticket['id']}; nothing to remove.")
            # Approvals are kept (append-only audit trail).
            ticket["gates"] = [g for g in ticket["gates"] if g != gate]
            changes.append(f"gate-={gate}")

        if payload is not None:
            changes.append(f"payload_bytes={payload[0]}({payload[1]})")

        if not changes:
            raise BoardError("No updates specified.")

        now = utc_now()
        ticket["updated_at"] = now
        raw_rev = ticket.get("code_revision", 0)
        rev_int = raw_rev if isinstance(raw_rev, int) and not isinstance(raw_rev, bool) and raw_rev >= 0 else 0
        hist_entry: dict[str, Any] = {
            "timestamp": now,
            "actor": args.actor,
            "event": "updated",
            "status": ticket["status"],
            "note": ", ".join(changes),
        }
        _attach_payload(hist_entry, payload, rev_int)
        ticket["history"].append(hist_entry)
        dirty[0] = True
    if args.json:
        emit(ticket, True)
    else:
        print(f"Updated {ticket['id']}: {', '.join(changes)}")


def cmd_ticket_transition(args: argparse.Namespace, root: Path) -> None:
    target = args.to
    validate_actor(args.actor, TRANSITION_ROLES[target], f"transition a ticket to '{target}'")
    clean_note = scrub_write_text(args.note or "", "note", multiline=True)
    clean_reason = scrub_write_text(args.reason or "", "reason", multiline=True)
    payload = _parse_payload_args(args, default_role=args.actor)
    project_cfg = load_project_config(root).data if target == "done" else None

    # Phase 1: commit transition under brief LOCK_EX; capture snapshot target and release lock before git.
    tid = ""
    new_rev = 0
    wt_path: str | None = None
    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
        current = ticket["status"]

        if current == target:
            raise BoardError(f"Ticket {ticket['id']} is already in status '{target}'.")

        if target not in ALLOWED_TRANSITIONS.get(current, set()):
            if not (args.force and args.actor == "coordinator" and clean_reason):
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
            if not ticket["adr_ids"] and not clean_note:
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
            # ADR-003 §2.8: unapproved pause gates block closeout; --force does NOT bypass this gate.
            raw_gates = ticket.get("gates")
            if raw_gates is not None and not isinstance(raw_gates, list):
                raise BoardError(
                    f"Cannot close {ticket['id']} as 'done': malformed 'gates' field "
                    f"({_describe_actual_type(raw_gates)}). A human must inspect and repair or remove it."
                )
            pending_gates = pending_pause_gates(board, ticket, project_cfg)
            if pending_gates:
                raise BoardError(
                    f"Cannot close {ticket['id']} as 'done': unapproved pause gate(s): {', '.join(pending_gates)}. "
                    f"A human must run: team_board.py ticket update --actor user {ticket['id']} --approve-gate <gate>"
                )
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
                    if not (args.force and args.actor == "coordinator" and clean_reason):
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
        note = clean_note
        if args.force and clean_reason:
            note = f"[FORCED: {clean_reason}] {note}".strip()
        hist_entry: dict[str, Any] = {
            "timestamp": now,
            "actor": args.actor,
            "event": "transition",
            "from": current,
            "status": target,
            "code_revision": ticket["code_revision"],
            "note": note,
        }
        _attach_payload(hist_entry, payload, int(ticket["code_revision"]))
        ticket["history"].append(hist_entry)
        tid = ticket["id"]
        new_rev = int(ticket["code_revision"])
        wt_path = ticket.get("worktree_path")
        dirty[0] = True

    # Phase 2 (no lock held): create hidden git checkpoint on transition into in_review (fail-open).
    if target == "in_review":
        cwd = Path(wt_path) if isinstance(wt_path, str) and wt_path.strip() and Path(wt_path).is_dir() else root
        record, err_code, detail, _head_sha = _create_git_checkpoint(
            cwd, tid, new_rev, f"transition {current}->in_review"
        )
        if record is None:
            print(
                f"WARNING: skipped git checkpoint for {tid} r{new_rev}: {detail or err_code}",
                file=sys.stderr,
            )
        else:
            # Phase 3 (brief LOCK_EX): record revision_refs[str(new_rev)] only if still absent.
            with locked_board(root) as (board, dirty):
                refreshed = next((cand for cand in board["tickets"] if cand.get("id") == tid), None)
                if refreshed is not None:
                    raw_refs = refreshed.get("revision_refs")
                    if raw_refs is None:
                        refreshed["revision_refs"] = {}
                        raw_refs = refreshed["revision_refs"]
                    if not isinstance(raw_refs, dict):
                        print(
                            f"WARNING: skipped saving git checkpoint for {tid} r{new_rev}: "
                            f"malformed revision_refs ({_describe_actual_type(raw_refs)})",
                            file=sys.stderr,
                        )
                    elif str(new_rev) not in raw_refs:
                        raw_refs[str(new_rev)] = record
                        refreshed["history"].append({
                            "timestamp": record["at"],
                            "actor": args.actor,
                            "event": "checkpoint",
                            "code_revision": new_rev,
                            "ref": record["ref"],
                            "commit": record["commit"],
                            "note": f"checkpoint r{new_rev} -> {record['ref']} ({record['commit'][:12]})",
                        })
                        refreshed["updated_at"] = record["at"]
                        dirty[0] = True
                        ticket = refreshed
                    else:
                        ticket = refreshed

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
    project_cfg = load_project_config(root).data
    ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
    step = compute_next_step(board, ticket, project_cfg)

    if args.json:
        emit(step, True)
    else:
        model = f" model={step['model_tier']}" if step["model_tier"] else ""
        print(
            f"{step['ticket_id']} [{step['status']} | tier={step['tier']}] -> "
            f"next_role={step['next_role']} action={step['action']}{model}"
        )
        print(f"  Reason: {step['reason']}")
        if step["suggested_command"]:
            print(f"  Command: {step['suggested_command']}")
        if step["human_approval_required"]:
            print(f"  Human approval required: {', '.join(step['pending_gates'])}")


def _routing_rows(board: dict[str, Any], project_cfg: dict[str, Any] | None = None) -> list[dict[str, str]]:
    eff = effective_routing(board, project_cfg)
    return [{"role": role, "tier": eff[role][0], "source": eff[role][1]} for role in AGENT_ROLES]


def cmd_route(args: argparse.Namespace, root: Path) -> None:
    """Report (read-only) or set (coordinator/user) the model tier routed to each agent role."""
    project_cfg = load_project_config(root).data
    if args.set:
        if args.actor not in ("coordinator", "user"):
            raise BoardError(
                f"Role '{args.actor}' is not permitted to set model routing. Allowed roles: coordinator, user "
                f"(pass --actor)."
            )
        if args.role:
            raise BoardError("`route ROLE` cannot be combined with `--set`; use `--set ROLE=TIER`.")
        updates: list[tuple[str, str]] = []
        for pair in args.set:
            role, sep, tier = pair.partition("=")
            role, tier = role.strip(), tier.strip()
            if not sep or not role or not tier:
                raise BoardError(f"Malformed --set value {pair!r}: expected ROLE=TIER.")
            if role not in ROUTABLE_ROLES:
                raise BoardError(f"Unknown role {role!r} in --set. Routable roles: {', '.join(ROUTABLE_ROLES)}.")
            if tier not in MODEL_TIERS:
                raise BoardError(f"Invalid tier {tier!r} for role {role!r}. Allowed tiers: {', '.join(MODEL_TIERS)}.")
            updates.append((role, tier))
        with locked_board(root) as (board, dirty):
            routing = board["config"].setdefault("routing", {})
            if not isinstance(routing, dict):
                raise BoardError(
                    "config.routing is malformed (not an object); repair board.json (see `audit`) before using --set."
                )
            for role, tier in updates:
                routing[role] = tier
            dirty[0] = True
            rows = _routing_rows(board, project_cfg)
    else:
        board = load_board_readonly(root)
        rows = _routing_rows(board, project_cfg)
        if args.role:
            row = next(r for r in rows if r["role"] == args.role)
            if args.json:
                emit(row, True)
            else:
                print(f"{row['role']}: {row['tier']} ({row['source']})")
            return
    if args.json:
        emit({"routing": rows}, True)
    else:
        for row in rows:
            print(f"{row['role']}: {row['tier']} ({row['source']})")


def _build_config_payload(
    board: dict[str, Any],
    project_res: ProjectConfigLoadResult,
) -> dict[str, Any]:
    """Assemble the canonical ADR-007 §2.6 JSON payload for `config show` and `config set`."""
    project_cfg = project_res.data
    mc_val, mc_src = effective_max_cycles(board, project_cfg)
    sd_val, sd_src = effective_stale_days(board, project_cfg)
    cb_val, cb_src = effective_context_budget_bytes(board, project_cfg)
    routing = effective_routing(board, project_cfg, canonical_source=True)
    gates = effective_approval_gates_with_sources(board, project_cfg)
    tc_val, tc_src = _effective_project_command(project_cfg, "test_command")
    ws_val, ws_src = _effective_project_command(project_cfg, "worktree_setup")
    wc_val, wc_src = _effective_project_command(project_cfg, "worktree_cleanup")
    return {
        "schema_version": board["schema_version"],
        "project_config": {
            "path": PROJECT_CONFIG_FILENAME,
            "exists": project_res.exists,
            "status": project_res.status,
            "errors": list(project_res.errors),
        },
        "effective": {
            "max_cycles": {"value": mc_val, "source": mc_src},
            "stale_days": {"value": sd_val, "source": sd_src},
            "context_budget_bytes": {"value": cb_val, "source": cb_src},
            "routing": {
                role: {"value": tier, "source": src}
                for role, (tier, src) in routing.items()
            },
            "approval_gates": {
                "pause": {"value": gates["pause"][0], "source": gates["pause"][1]},
                "auto": {"value": gates["auto"][0], "source": gates["auto"][1]},
            },
        },
        "project_commands": {
            "display_only": True,
            "auto_execute": False,
            "test_command": {"value": tc_val, "source": tc_src},
            "worktree_setup": {"value": ws_val, "source": ws_src},
            "worktree_cleanup": {"value": wc_val, "source": wc_src},
        },
    }


def _print_config_payload(payload: dict[str, Any]) -> None:
    pc = payload["project_config"]
    eff = payload["effective"]
    cmds = payload["project_commands"]
    print(f"Project config ({pc['path']}): {pc['status']}")
    for err in pc["errors"]:
        print(f"  ERROR: {err}")
    print(f"max_cycles: {eff['max_cycles']['value']} [{eff['max_cycles']['source']}]")
    print(f"stale_days: {eff['stale_days']['value']} [{eff['stale_days']['source']}]")
    print(f"context_budget_bytes: {eff['context_budget_bytes']['value']} [{eff['context_budget_bytes']['source']}]")
    print("routing:")
    for role in ROUTABLE_ROLES:
        r = eff["routing"][role]
        print(f"  {role}: {r['value']} [{r['source']}]")
    print("approval_gates:")
    for k in ("pause", "auto"):
        g = eff["approval_gates"][k]
        print(f"  {k}: {', '.join(g['value'])} [{g['source']}]")
    print("Project commands (display-only, never auto-executed):")
    for k in PROJECT_COMMAND_KEYS:
        entry = cmds[k]
        val = entry["value"]
        if isinstance(val, list):
            clean_val = [
                normalize_single_line(redact_secrets(item)) if isinstance(item, str) else item
                for item in val
            ]
            val_str = json.dumps(clean_val)
        elif isinstance(val, str):
            val_str = normalize_single_line(redact_secrets(val)) or "unset"
        else:
            val_str = "unset"
        print(f"  {k}: {val_str} [{entry['source']}]")


def cmd_config_show(args: argparse.Namespace, root: Path) -> None:
    """Strictly read-only display of effective workflow configuration and sources (ADR-007 §2.6)."""
    board = load_board_readonly(root)
    project_res = load_project_config(root)
    payload = _build_config_payload(board, project_res)
    if args.json:
        emit(payload, True)
    else:
        _print_config_payload(payload)


def _project_gate_fallbacks(project_cfg: dict[str, Any] | None) -> tuple[list[str], list[str]]:
    proj_gates = project_cfg.get("approval_gates") if isinstance(project_cfg, dict) else None
    if not isinstance(proj_gates, dict):
        proj_gates = {}
    fb_pause = proj_gates["pause"] if _valid_gate_list(proj_gates.get("pause")) else DEFAULT_APPROVAL_GATES["pause"]
    fb_auto = proj_gates["auto"] if _valid_gate_list(proj_gates.get("auto")) else DEFAULT_APPROVAL_GATES["auto"]
    return fb_pause, fb_auto


def cmd_config_set(args: argparse.Namespace, root: Path) -> None:
    """Safely mutate board['config'] under LOCK_EX with copy-on-write validation (ADR-007 §2.6)."""
    if args.actor not in CONFIG_SET_ALLOWED_ACTORS:
        raise BoardError(
            f"Role '{args.actor}' is not permitted to run `config set`. Allowed roles: coordinator, user."
        )
    key = args.key.strip()
    if key in PROJECT_COMMAND_KEYS:
        raise BoardError(
            f"{key} is a project-file-only display command; edit {PROJECT_CONFIG_FILENAME} directly."
        )

    scalar_keys = {"max_cycles", "stale_days", "context_budget_bytes"}
    valid_key = key in (scalar_keys | {"routing", "approval_gates", "approval_gates.pause", "approval_gates.auto"})
    routing_role: str | None = None
    if not valid_key and key.startswith("routing."):
        candidate_role = key.split(".", 1)[1]
        if candidate_role in ROUTABLE_ROLES:
            valid_key = True
            routing_role = candidate_role
    if not valid_key:
        raise BoardError(
            f"Unsupported config key '{key}'. Allowed keys: max_cycles, stale_days, context_budget_bytes, "
            f"routing, routing.<role>, approval_gates, approval_gates.pause, approval_gates.auto."
        )

    try:
        parsed_value = json.loads(args.value)
    except json.JSONDecodeError as exc:
        raise BoardError(f"Invalid JSON value for '{key}': {exc.msg}.") from exc

    if key == "max_cycles" and parsed_value is None:
        raise BoardError("config.max_cycles cannot be null; expected integer >= 1.")

    project_res = load_project_config(root)
    fb_pause, fb_auto = _project_gate_fallbacks(project_res.data)

    with locked_board(root) as (board, dirty):
        candidate = copy.deepcopy(board["config"])

        if key == "max_cycles":
            candidate["max_cycles"] = parsed_value
        elif key in ("stale_days", "context_budget_bytes"):
            if parsed_value is None:
                candidate.pop(key, None)
            else:
                candidate[key] = parsed_value
        elif key == "routing":
            if parsed_value is None:
                candidate.pop("routing", None)
            else:
                candidate["routing"] = parsed_value
        elif routing_role is not None:
            if "routing" in candidate and not isinstance(candidate["routing"], dict):
                raise BoardError(
                    "config.routing is malformed (not an object); repair board.json (see `audit`) first."
                )
            if parsed_value is None:
                if isinstance(candidate.get("routing"), dict):
                    candidate["routing"].pop(routing_role, None)
                    if not candidate["routing"]:
                        candidate.pop("routing", None)
            else:
                candidate.setdefault("routing", {})[routing_role] = parsed_value
        elif key == "approval_gates":
            if parsed_value is None:
                candidate.pop("approval_gates", None)
            else:
                candidate["approval_gates"] = parsed_value
        elif key in ("approval_gates.pause", "approval_gates.auto"):
            subkey = key.split(".", 1)[1]
            if "approval_gates" in candidate and not isinstance(candidate["approval_gates"], dict):
                raise BoardError(
                    "config.approval_gates is malformed (not an object); repair board.json (see `audit`) first."
                )
            if parsed_value is None:
                if isinstance(candidate.get("approval_gates"), dict):
                    candidate["approval_gates"].pop(subkey, None)
                    if not candidate["approval_gates"]:
                        candidate.pop("approval_gates", None)
            else:
                candidate.setdefault("approval_gates", {})[subkey] = parsed_value

        # Validate full candidate config using shared validators before committing.
        errs: list[str] = []
        errs.extend(validate_positive_int_config(candidate.get("max_cycles"), key="config.max_cycles", min_value=1))
        if "stale_days" in candidate:
            errs.extend(
                validate_positive_int_config(
                    candidate["stale_days"],
                    key="config.stale_days",
                    min_value=STALE_DAYS_MIN,
                    max_value=STALE_DAYS_MAX,
                )
            )
        if "context_budget_bytes" in candidate:
            errs.extend(
                validate_positive_int_config(
                    candidate["context_budget_bytes"],
                    key="config.context_budget_bytes",
                    min_value=CONTEXT_BUDGET_MIN_BYTES,
                    max_value=CONTEXT_BUDGET_MAX_BYTES,
                )
            )
        if "routing" in candidate:
            errs.extend(validate_routing_config(candidate["routing"], prefix="config.routing"))
        if "approval_gates" in candidate:
            # Explicit cross-layer overlap guard for approval_gates.auto per ADR-007 §2.6.
            cand_gates = candidate["approval_gates"]
            if (
                isinstance(cand_gates, dict)
                and key in ("approval_gates", "approval_gates.auto")
                and _valid_gate_list(cand_gates.get("auto"))
            ):
                eff_pause = (
                    cand_gates["pause"]
                    if "pause" in cand_gates and _valid_gate_list(cand_gates.get("pause"))
                    else fb_pause
                )
                auto_overlap = sorted(set(cand_gates["auto"]) & set(eff_pause))
                if auto_overlap:
                    errs.append(
                        f"Cannot place pause gate(s) in approval_gates.auto: {', '.join(auto_overlap)}. "
                        f"Remove from approval_gates.pause first."
                    )
            gate_errs = validate_approval_gates_config(
                cand_gates,
                prefix="config.approval_gates",
                fallback_pause=fb_pause,
                fallback_auto=fb_auto,
                reject_unknown_keys=True,
            )
            for ge in gate_errs:
                if "gate(s) in both pause and auto:" in ge and any(
                    e.startswith("Cannot place pause gate(s) in approval_gates.auto:") for e in errs
                ):
                    continue
                errs.append(ge)

        if errs:
            raise BoardError("; ".join(errs))

        board["config"] = candidate
        dirty[0] = True
        payload = _build_config_payload(board, project_res)

    if args.json:
        emit(payload, True)
    else:
        print(f"Updated config.{key} (actor={args.actor}).")
        _print_config_payload(payload)


def _is_valid_base_commit(base_commit: Any) -> bool:
    return (
        isinstance(base_commit, str)
        and not base_commit.startswith("-")
        and BASE_COMMIT_RE.fullmatch(base_commit) is not None
    )


def _git_repo_state(cwd: Path, base_commit: str | None) -> dict[str, Any]:
    """Probe git read-only using list args, optional-lock suppression, and timeout."""
    env = {
        **os.environ,
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_TERMINAL_PROMPT": "0",
        "LC_ALL": "C",
    }
    head_sha: str | None = None
    git_branch: str | None = None
    changed: set[str] = set()
    git_error: str | None = None

    def run_git(cmd: list[str]) -> subprocess.CompletedProcess[str] | None:
        nonlocal git_error
        try:
            return subprocess.run(
                cmd,
                cwd=str(cwd),
                capture_output=True,
                text=True,
                errors="replace",
                timeout=GIT_TIMEOUT_SECONDS,
                check=False,
                env=env,
            )
        except FileNotFoundError:
            git_error = "git_not_found"
            return None
        except subprocess.TimeoutExpired:
            git_error = "timeout"
            return None
        except OSError:
            git_error = "not_a_repo"
            return None

    res = run_git(["git", "rev-parse", "HEAD"])
    if res is None:
        return {
            "head_sha": None,
            "git_branch": None,
            "changed_files": [],
            "git_available": False,
            "git_error": git_error,
        }
    if res.returncode != 0 or not res.stdout.strip():
        return {
            "head_sha": None,
            "git_branch": None,
            "changed_files": [],
            "git_available": False,
            "git_error": "not_a_repo",
        }
    head_sha = res.stdout.strip()

    res = run_git(["git", "rev-parse", "--abbrev-ref", "HEAD"])
    if res is None:
        return {
            "head_sha": head_sha,
            "git_branch": None,
            "changed_files": [],
            "git_available": True,
            "git_error": git_error,
        }
    if res.returncode == 0 and res.stdout.strip():
        git_branch = res.stdout.strip()

    if base_commit is not None and base_commit != "":
        if not _is_valid_base_commit(base_commit):
            git_error = "invalid_base_commit"
        else:
            res = run_git(["git", "diff", "--name-only", f"{base_commit}..HEAD", "--"])
            if res is None:
                return {
                    "head_sha": head_sha,
                    "git_branch": git_branch,
                    "changed_files": sorted(changed),
                    "git_available": True,
                    "git_error": git_error,
                }
            if res.returncode != 0:
                git_error = "bad_base_commit"
            else:
                changed.update(line for line in res.stdout.splitlines() if line)

    res = run_git(["git", "diff", "--name-only", "HEAD", "--"])
    if res is not None and res.returncode == 0:
        changed.update(line for line in res.stdout.splitlines() if line)

    return {
        "head_sha": head_sha,
        "git_branch": git_branch,
        "changed_files": sorted(changed),
        "git_available": True,
        "git_error": git_error,
    }


def _render_brief_markdown(
    *,
    tid: str,
    status: str,
    priority: str,
    code_revision: Any,
    board_updated_at: str,
    title_raw: str,
    objective_raw: str,
    unchecked_items: list[tuple[int, str]],
    unchecked_total: int,
    adr_ids: list[str],
    pending_gates: list[str],
    branch: str | None,
    base_commit: str | None,
    head_sha: str | None,
    all_changed_files: list[str],
    git_available: bool,
    git_error: str | None,
    recent_attempts: list[dict[str, Any]],
    failed_total: int,
    latest_rev: dict[str, Any] | None,
    bm_findings: list[dict[str, Any]],
    next_role: str,
    next_action: str,
    model_tier: str | None,
    suggested_command: str | None,
    title_cap: int = 80,
    objective_cap: int = 200,
    ac_cap: int = 100,
    failed_cap: int = 120,
    finding_cap: int = 120,
    loc_cap: int = 40,
    files_max: int = 10,
    path_cap: int = 60,
    cmd_cap: int = 160,
) -> str:
    head_short = head_sha[:12] if isinstance(head_sha, str) and head_sha else "none"
    base_short = base_commit[:12] if isinstance(base_commit, str) and base_commit else "none"
    fresh_board = normalize_single_line(board_updated_at) or "none"

    lines = [
        f"# {normalize_single_line(tid)} \u00b7 {normalize_single_line(status)} \u00b7 "
        f"{normalize_single_line(priority)} \u00b7 r{code_revision} \u2014 {truncate_text(title_raw, title_cap)}",
        f"fresh: board {fresh_board} \u00b7 HEAD {head_short}",
        "## Objective",
        truncate_text(objective_raw, objective_cap) or "none",
        "## Invariants",
    ]

    inv_lines: list[str] = []
    for idx, text in unchecked_items:
        inv_lines.append(f"- [ ] AC{idx}: {truncate_text(text, ac_cap)}")
    if unchecked_total > len(unchecked_items):
        inv_lines.append(f"- \u2026 (+{unchecked_total - len(unchecked_items)} more)")
    meta_parts: list[str] = []
    if adr_ids:
        meta_parts.append(f"ADRs: {', '.join(normalize_single_line(a) for a in adr_ids)}")
    if pending_gates:
        meta_parts.append(f"Gates pending: {', '.join(normalize_single_line(g) for g in pending_gates)}")
    if meta_parts:
        inv_lines.append(f"- {' \u00b7 '.join(meta_parts)}")
    lines.extend(inv_lines if inv_lines else ["none"])

    lines.append("## Repo")
    if not git_available:
        lines.append(f"git unavailable ({git_error or 'unknown'})")
    else:
        changed_total = len(all_changed_files)
        if changed_total == 0:
            changed_str = "changed 0"
        else:
            shown = [truncate_path(p, path_cap) for p in all_changed_files[:files_max]]
            more = changed_total - len(shown)
            more_str = f", \u2026 (+{more} more)" if more > 0 else ""
            changed_str = f"changed {changed_total}: {', '.join(shown)}{more_str}"
        branch_str = normalize_single_line(branch) if branch else "none"
        lines.append(f"branch {branch_str} \u00b7 base {base_short} \u00b7 HEAD {head_short} \u00b7 {changed_str}")

    if failed_total == 0:
        lines.append("## Failed attempts")
        lines.append("none")
    else:
        lines.append(f"## Failed attempts (last {len(recent_attempts)} of {failed_total})")
        for a in recent_attempts:
            a_rev = a.get("revision", "?")
            a_actor = normalize_single_line(a.get("actor", ""))
            a_summary = truncate_text(a.get("summary", ""), failed_cap)
            lines.append(f"- r{a_rev} {a_actor}: {a_summary}")

    if latest_rev is None:
        lines.append("## Open findings")
        lines.append("none")
    else:
        rev_id = normalize_single_line(latest_rev.get("id", ""))
        rev_num = latest_rev.get("code_revision", "?")
        lines.append(f"## Open findings ({rev_id} r{rev_num})")
        listed_findings = bm_findings[:5]
        if not listed_findings:
            lines.append("none")
        else:
            for f in listed_findings:
                sev = normalize_single_line(f.get("severity", "")).upper()
                loc = truncate_text(f.get("location", ""), loc_cap)
                msg = truncate_text(f.get("message", ""), finding_cap)
                lines.append(f"- {sev} {loc} \u2014 {msg}")
            if len(bm_findings) > len(listed_findings):
                lines.append(f"- \u2026 (+{len(bm_findings) - len(listed_findings)} more)")

    lines.append("## Next")
    model_part = f" [model={model_tier}]" if model_tier else ""
    if suggested_command is not None:
        lines.append(
            f"{normalize_single_line(next_role)} \u2192 {normalize_single_line(next_action)}"
            f"{model_part}: `{truncate_text(suggested_command, cmd_cap)}`"
        )
    else:
        lines.append(f"{normalize_single_line(next_role)} \u2192 {normalize_single_line(next_action)}{model_part}")
    return "\n".join(lines) + "\n"


def build_brief(
    board: dict[str, Any],
    ticket: dict[str, Any],
    repo_root: Path,
    max_bytes: int = BRIEF_DEFAULT_MAX_BYTES,
    project_cfg: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Build compact JSON and byte-capped Markdown handoff capsules (ADR-003 §2.9)."""
    if isinstance(max_bytes, bool) or not isinstance(max_bytes, int) or max_bytes < BRIEF_MIN_MAX_BYTES:
        raise BoardError(f"Invalid --max-bytes {max_bytes}: must be an integer >= {BRIEF_MIN_MAX_BYTES}.")

    def scrub_str(val: Any) -> str:
        # ADR-005 §2.9: redact_secrets drops ANSI/non-ws controls BEFORE matching and BEFORE
        # normalize_single_line / Stage 1-2-3 truncation so secrets cannot leak across boundaries.
        return normalize_single_line(redact_secrets("" if val is None else str(val)))

    tid = scrub_str(ticket["id"])
    status = scrub_str(ticket["status"])
    priority = scrub_str(ticket["priority"])
    t_type = scrub_str(ticket["type"])
    code_revision = ticket.get("code_revision", 0)
    board_updated_at = scrub_str(board.get("updated_at", ""))
    title_raw = scrub_str(ticket.get("title", ""))
    objective_raw = scrub_str(ticket.get("description", ""))

    wt = ticket.get("worktree_path")
    cwd = Path(wt) if isinstance(wt, str) and wt.strip() and Path(wt).is_dir() else repo_root
    raw_base = ticket.get("base_commit")
    if raw_base is None:
        base_commit: str | None = None
        git_base: str | None = None
    elif isinstance(raw_base, str):
        stripped = raw_base.strip()
        base_commit = scrub_str(stripped) if stripped else None
        git_base = stripped or None
    else:
        base_commit = scrub_str(raw_base) or None
        git_base = str(raw_base)

    git_state = _git_repo_state(cwd, git_base)
    head_sha = scrub_str(git_state["head_sha"]) if git_state["head_sha"] is not None else None
    raw_branch = ticket.get("branch")
    ticket_branch = scrub_str(raw_branch) if isinstance(raw_branch, str) else ""
    git_branch_clean = scrub_str(git_state["git_branch"]) if isinstance(git_state["git_branch"], str) else ""
    branch = ticket_branch or git_branch_clean or None
    all_changed_files = [scrub_str(p) for p in git_state["changed_files"]]

    step = compute_next_step(board, ticket, project_cfg)

    truncated = False

    def cap_text(val: Any, limit: int) -> str:
        nonlocal truncated
        raw = scrub_str(val)
        out = truncate_text(raw, limit)
        if out != raw:
            truncated = True
        return out

    def cap_path(val: Any, limit: int) -> str:
        nonlocal truncated
        raw = scrub_str(val)
        out = truncate_path(raw, limit)
        if out != raw:
            truncated = True
        return out

    title_s1 = cap_text(title_raw, 80)
    objective_s1 = cap_text(objective_raw, 200)

    raw_acs = ticket.get("acceptance_criteria")
    unchecked_all: list[tuple[int, str]] = []
    if isinstance(raw_acs, list):
        for idx, ac in enumerate(raw_acs, 1):
            if isinstance(ac, dict) and not ac.get("verified"):
                unchecked_all.append((idx, scrub_str(ac.get("text", ""))))
    unchecked_listed = unchecked_all[:5]
    if len(unchecked_all) > 5:
        truncated = True
    json_acs = [{"index": idx, "text": cap_text(text, 100)} for idx, text in unchecked_listed]

    raw_adrs = ticket.get("adr_ids")
    adr_ids = [scrub_str(a) for a in raw_adrs if isinstance(a, str)] if isinstance(raw_adrs, list) else []
    pending_gates = [scrub_str(g) for g in step["pending_gates"]]

    if len(all_changed_files) > 50:
        truncated = True
    json_changed = [cap_path(p, 60) for p in all_changed_files[:50]]

    raw_attempts = ticket.get("failed_attempts")
    attempts = [a for a in raw_attempts if isinstance(a, dict)] if isinstance(raw_attempts, list) else []
    failed_total = len(attempts)
    if failed_total > 3:
        truncated = True
    recent_attempts = [
        {
            "at": scrub_str(a.get("at")) if a.get("at") is not None else None,
            "actor": scrub_str(a.get("actor")) if a.get("actor") is not None else None,
            "revision": a.get("revision"),
            "summary": scrub_str(a.get("summary", "")),
        }
        for a in attempts[-3:]
    ]
    json_attempts = [
        {
            "at": a["at"],
            "actor": a["actor"],
            "revision": a["revision"],
            "summary": cap_text(a["summary"], 120),
        }
        for a in recent_attempts
    ]

    raw_tid = ticket["id"]
    latest_rev: dict[str, Any] | None = None
    for rv in reversed(board.get("reviews", [])):
        if isinstance(rv, dict) and rv.get("ticket_id") == raw_tid:
            latest_rev = rv
            break

    bm_findings: list[dict[str, Any]] = []
    open_findings: dict[str, Any] | None = None
    if latest_rev is not None:
        raw_findings = latest_rev.get("findings")
        if isinstance(raw_findings, list):
            bm_findings = [
                {
                    "severity": scrub_str(f.get("severity", "")).upper(),
                    "location": scrub_str(f.get("location", "")),
                    "message": scrub_str(f.get("message", "")),
                }
                for f in raw_findings
                if isinstance(f, dict) and str(f.get("severity", "")).upper() in ("BLOCKER", "MAJOR")
            ]
        if len(bm_findings) > 5:
            truncated = True
        raw_diff_range = latest_rev.get("diff_range")
        open_findings = {
            "review_id": scrub_str(latest_rev.get("id")) if latest_rev.get("id") is not None else None,
            "code_revision": latest_rev.get("code_revision"),
            "verdict": scrub_str(latest_rev.get("verdict")) if latest_rev.get("verdict") is not None else None,
            "base_revision": latest_rev.get("base_revision"),
            "diff_range": scrub_str(raw_diff_range) if raw_diff_range is not None else None,
            "items": [
                {
                    "severity": f["severity"],
                    "location": cap_text(f["location"], 40),
                    "message": cap_text(f["message"], 120),
                }
                for f in bm_findings[:5]
            ],
        }

    raw_cmd = step["suggested_command"]
    cmd_clean = scrub_str(raw_cmd) if raw_cmd is not None else None
    cmd_s1 = cap_text(cmd_clean, 160) if cmd_clean is not None else None

    json_payload: dict[str, Any] = {
        "brief_version": 1,
        "ticket_id": tid,
        "title": title_s1,
        "status": status,
        "priority": priority,
        "type": t_type,
        "code_revision": code_revision,
        "freshness": {
            "board_updated_at": board_updated_at,
            "head_sha": head_sha,
        },
        "objective": objective_s1,
        "invariants": {
            "unchecked_acceptance_criteria": json_acs,
            "unchecked_total": len(unchecked_all),
            "adr_ids": adr_ids,
            "pending_gates": pending_gates,
        },
        "repo_state": {
            "branch": branch,
            "base_commit": base_commit,
            "head_sha": head_sha,
            "changed_files": json_changed,
            "changed_files_total": len(all_changed_files),
            "git_available": git_state["git_available"],
            "git_error": git_state["git_error"],
        },
        "failed_attempts": json_attempts,
        "failed_attempts_total": failed_total,
        "open_findings": open_findings,
        "next_action": {
            "next_role": scrub_str(step["next_role"]),
            "action": scrub_str(step["action"]),
            "model_tier": step["model_tier"],
            "human_approval_required": step["human_approval_required"],
            "suggested_command": cmd_s1,
        },
        "truncated": truncated,
    }

    caps: dict[str, int] = {
        "title_cap": 80,
        "objective_cap": 200,
        "ac_cap": 100,
        "failed_cap": 120,
        "finding_cap": 120,
        "loc_cap": 40,
        "files_max": 10,
        "path_cap": 60,
        "cmd_cap": 160,
    }
    render_kwargs: dict[str, Any] = {
        "tid": tid,
        "status": status,
        "priority": priority,
        "code_revision": code_revision,
        "board_updated_at": board_updated_at,
        "title_raw": title_raw,
        "objective_raw": objective_raw,
        "unchecked_items": unchecked_listed,
        "unchecked_total": len(unchecked_all),
        "adr_ids": adr_ids,
        "pending_gates": pending_gates,
        "branch": branch,
        "base_commit": base_commit,
        "head_sha": head_sha,
        "all_changed_files": all_changed_files,
        "git_available": git_state["git_available"],
        "git_error": git_state["git_error"],
        "recent_attempts": recent_attempts,
        "failed_total": failed_total,
        "latest_rev": (
            {"id": open_findings["review_id"], "code_revision": open_findings["code_revision"]}
            if open_findings is not None
            else None
        ),
        "bm_findings": bm_findings,
        "next_role": scrub_str(step["next_role"]),
        "next_action": scrub_str(step["action"]),
        "model_tier": step["model_tier"],
        "suggested_command": cmd_clean,
    }

    md = _render_brief_markdown(**render_kwargs, **caps)
    ladder = (
        ("files_max", 3),
        ("ac_cap", 60),
        ("failed_cap", 60),
        ("finding_cap", 60),
        ("objective_cap", 100),
        ("title_cap", 40),
    )
    for key, new_val in ladder:
        if len(md.encode("utf-8")) <= max_bytes:
            break
        caps[key] = new_val
        md = _render_brief_markdown(**render_kwargs, **caps)

    encoded = md.encode("utf-8")
    if len(encoded) > max_bytes:
        suffix = "\u2026\n".encode("utf-8")
        budget = max(max_bytes - len(suffix), 0)
        md = encoded[:budget].decode("utf-8", "ignore") + "\u2026\n"

    return {"json": json_payload, "markdown": md}


def cmd_brief(args: argparse.Namespace, root: Path) -> None:
    """Emit a compact, read-only handoff capsule for a ticket (ADR-003 §2.9)."""
    if args.max_bytes is not None and args.max_bytes < BRIEF_MIN_MAX_BYTES:
        raise BoardError(
            f"Invalid --max-bytes {args.max_bytes}: must be >= {BRIEF_MIN_MAX_BYTES}."
        )
    # Release LOCK_SH before build_brief invokes git so slow git never blocks writers.
    board = load_board_readonly(root)
    project_cfg = load_project_config(root).data
    ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
    max_bytes = (
        args.max_bytes
        if args.max_bytes is not None
        else effective_context_budget_bytes(board, project_cfg)[0]
    )
    brief = build_brief(board, ticket, root, max_bytes, project_cfg=project_cfg)
    if args.json:
        emit(brief["json"], True)
    else:
        sys.stdout.write(brief["markdown"])


# ---------------------------------------------------------------------------
# ADR-005 (TKT-015): hidden git checkpoints, diff, rewind --dry-run
# ---------------------------------------------------------------------------

def _git_env() -> dict[str, str]:
    return {
        **os.environ,
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_TERMINAL_PROMPT": "0",
        "LC_ALL": "C",
    }


def _resolve_ticket_cwd(ticket: dict[str, Any], workspace_root: Path) -> Path:
    wt = ticket.get("worktree_path")
    if isinstance(wt, str) and wt.strip() and Path(wt).is_dir():
        return Path(wt)
    return workspace_root


def _sanitize_git_detail(raw: str | bytes) -> str:
    text = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else raw
    return redact_secrets(strip_control_chars(text, multiline=False))


def _run_checkpoint_git(
    cmd: list[str],
    cwd: Path,
    *,
    env: dict[str, str],
    binary: bool = False,
) -> tuple[subprocess.CompletedProcess[Any] | None, str | None, str]:
    try:
        res = subprocess.run(
            cmd,
            cwd=str(cwd),
            capture_output=True,
            text=not binary,
            errors="replace" if not binary else None,
            timeout=CHECKPOINT_GIT_TIMEOUT_SECONDS,
            check=False,
            shell=False,
            env=env,
        )
        return res, None, ""
    except FileNotFoundError:
        return None, "git_not_found", "git executable not found"
    except subprocess.TimeoutExpired:
        return None, "timeout", f"git timed out after {CHECKPOINT_GIT_TIMEOUT_SECONDS}s"
    except OSError as exc:
        return None, "not_a_repo", _sanitize_git_detail(str(exc))


def _create_git_checkpoint(
    cwd: Path,
    ticket_id: str,
    rev: int,
    reason: str,
) -> tuple[dict[str, str] | None, str | None, str, str | None]:
    """Snapshot working tree (excluding .agent-team/) into refs/agent-team/<TKT-ID>/r<N>
    using an ephemeral GIT_INDEX_FILE so the real index, HEAD, branches, and tree stay untouched."""
    tid = ticket_id.upper()
    if isinstance(rev, bool) or not isinstance(rev, int) or rev < 0:
        return None, "invalid_ref", f"Invalid checkpoint revision {rev!r}", None
    ref_name = f"refs/agent-team/{tid}/r{rev}"
    if CHECKPOINT_REF_RE.fullmatch(ref_name) is None:
        return None, "invalid_ref", f"Invalid checkpoint ref '{ref_name}'", None

    env = _git_env()
    res, err_code, detail = _run_checkpoint_git(["git", "rev-parse", "--is-bare-repository"], cwd, env=env)
    if res is None:
        return None, err_code, detail, None
    if res.returncode != 0:
        return None, "not_a_repo", _sanitize_git_detail(res.stderr) or "not a git repository", None
    if res.stdout.strip().lower() == "true":
        return None, "bare_repo", "cannot checkpoint a bare repository", None

    res, err_code, detail = _run_checkpoint_git(["git", "rev-parse", "--show-toplevel"], cwd, env=env)
    if res is None:
        return None, err_code, detail, None
    if res.returncode != 0 or not res.stdout.strip():
        return None, "not_a_repo", _sanitize_git_detail(res.stderr) or "unable to determine git worktree root", None
    worktree_root = Path(res.stdout.strip()).resolve()

    res, err_code, detail = _run_checkpoint_git(["git", "rev-parse", "--verify", "-q", "HEAD"], worktree_root, env=env)
    if res is None:
        return None, err_code, detail, None
    head_candidate = res.stdout.strip()
    head_sha = head_candidate if res.returncode == 0 and HEX_SHA_RE.fullmatch(head_candidate) else None

    with tempfile.TemporaryDirectory(prefix="agent-team-idx-") as tmpdir:
        temp_index = Path(tmpdir) / "index"
        idx_env = {**env, "GIT_INDEX_FILE": str(temp_index)}
        if head_sha is not None:
            res, err_code, detail = _run_checkpoint_git(["git", "read-tree", head_sha], worktree_root, env=idx_env)
            if res is None:
                return None, err_code, detail, head_sha
            if res.returncode != 0:
                return None, "git_error", _sanitize_git_detail(res.stderr) or "git read-tree failed", head_sha

        # Git exits 1 if a pathspec (even ':!.agent-team') names a path ignored in .gitignore.
        # --no-index ensures check-ignore still returns 0 when .agent-team/ is also tracked in HEAD.
        ign_res, err_code, detail = _run_checkpoint_git(
            ["git", "check-ignore", "-q", "--no-index", ".agent-team"], worktree_root, env=env
        )
        if ign_res is None:
            return None, err_code, detail, head_sha
        add_cmd = ["git", "add", "-A", "--", "."] if ign_res.returncode == 0 else ["git", "add", "-A", "--", ".", ":!.agent-team"]
        res, err_code, detail = _run_checkpoint_git(add_cmd, worktree_root, env=idx_env)
        if res is None:
            return None, err_code, detail, head_sha
        if res.returncode != 0:
            return None, "git_error", _sanitize_git_detail(res.stderr) or "git add failed", head_sha
        rm_res, err_code, detail = _run_checkpoint_git(
            ["git", "rm", "-r", "--cached", "--ignore-unmatch", "-q", "--", ".agent-team"],
            worktree_root,
            env=idx_env,
        )
        if rm_res is None:
            return None, err_code, detail, head_sha
        if rm_res.returncode != 0:
            return None, "git_error", _sanitize_git_detail(rm_res.stderr) or "git rm --cached failed", head_sha

        res, err_code, detail = _run_checkpoint_git(["git", "write-tree"], worktree_root, env=idx_env)
        if res is None:
            return None, err_code, detail, head_sha
        tree_sha = res.stdout.strip()
        if res.returncode != 0 or HEX_SHA_RE.fullmatch(tree_sha) is None:
            return None, "git_error", _sanitize_git_detail(res.stderr) or "git write-tree failed", head_sha

    at = utc_now()
    clean_reason = redact_secrets(strip_control_chars(reason, multiline=False))
    commit_env = {
        **env,
        "GIT_AUTHOR_NAME": "agent-team",
        "GIT_AUTHOR_EMAIL": "agent-team@local",
        "GIT_COMMITTER_NAME": "agent-team",
        "GIT_COMMITTER_EMAIL": "agent-team@local",
        "GIT_AUTHOR_DATE": at,
        "GIT_COMMITTER_DATE": at,
    }
    commit_cmd = ["git", "commit-tree", tree_sha]
    if head_sha is not None:
        commit_cmd.extend(["-p", head_sha])
    commit_cmd.extend(["-m", f"agent-team checkpoint {tid} r{rev}: {clean_reason}"])
    res, err_code, detail = _run_checkpoint_git(commit_cmd, worktree_root, env=commit_env)
    if res is None:
        return None, err_code, detail, head_sha
    commit_sha = res.stdout.strip()
    if res.returncode != 0 or HEX_SHA_RE.fullmatch(commit_sha) is None or len(commit_sha) != len(tree_sha):
        return None, "git_error", _sanitize_git_detail(res.stderr) or "git commit-tree failed", head_sha

    res, err_code, detail = _run_checkpoint_git(
        ["git", "update-ref", "-m", f"agent-team checkpoint {tid} r{rev}", "--no-deref", ref_name, commit_sha],
        worktree_root,
        env=env,
    )
    if res is None:
        return None, err_code, detail, head_sha
    if res.returncode != 0:
        return None, "git_error", _sanitize_git_detail(res.stderr) or "git update-ref failed", head_sha

    record = {
        "ref": ref_name,
        "commit": commit_sha,
        "tree": tree_sha,
        "at": at,
        "worktree": str(worktree_root),
    }
    return record, None, "", head_sha


def _parse_revision_arg(value: str, flag_name: str) -> int:
    if not isinstance(value, str) or value.startswith("-") or REVISION_LABEL_RE.fullmatch(value) is None:
        raise BoardError(
            f"Invalid {flag_name} value {value!r}: expected revision label like 'r1' or '1'."
        )
    return int(value[1:] if value.startswith("r") else value)


def _validated_revision_refs(ticket: dict[str, Any]) -> dict[int, dict[str, Any]]:
    tid = ticket["id"]
    raw_refs = ticket.get("revision_refs")
    if raw_refs is None:
        return {}
    if not isinstance(raw_refs, dict):
        raise BoardError(f"{tid}.revision_refs is malformed ({_describe_actual_type(raw_refs)}); run `audit`.")
    parsed: dict[int, dict[str, Any]] = {}
    for k, entry in raw_refs.items():
        if not isinstance(k, str) or REVISION_KEY_RE.fullmatch(k) is None or not isinstance(entry, dict):
            raise BoardError(f"{tid}.revision_refs[{k!r}] is malformed; run `audit`.")
        parsed[int(k)] = entry
    return parsed


def _validated_checkpoint_commit(tid: str, rev: int, entry: dict[str, Any]) -> str:
    commit = entry.get("commit")
    if not isinstance(commit, str) or commit.startswith("-") or HEX_SHA_RE.fullmatch(commit) is None:
        raise BoardError(f"{tid}.revision_refs[{rev}].commit is invalid; run `audit`.")
    return commit


def _truncate_utf8_with_suffix(text: str, max_bytes: int) -> str:
    encoded = text.encode("utf-8")
    total = len(encoded)
    if total <= max_bytes:
        return text
    # Iteratively fit prefix + byte-count suffix inside max_bytes on a valid UTF-8 boundary.
    budget = max(max_bytes - len(f"\n... [truncated: showing {total} of {total} bytes]\n".encode("utf-8")), 0)
    prefix = encoded[:budget].decode("utf-8", "ignore")
    shown = len(prefix.encode("utf-8"))
    suffix = f"\n... [truncated: showing {shown} of {total} bytes]\n"
    while shown > 0 and shown + len(suffix.encode("utf-8")) > max_bytes:
        prefix = prefix[:-1]
        shown = len(prefix.encode("utf-8"))
        suffix = f"\n... [truncated: showing {shown} of {total} bytes]\n"
    return prefix + suffix


def cmd_checkpoint(args: argparse.Namespace, root: Path) -> None:
    """Create/update hidden git ref refs/agent-team/<TKT-ID>/r<N> outside all board locks."""
    validate_actor(args.actor, CHECKPOINT_ACTORS, "create git checkpoints")
    board = load_board_readonly(root)
    ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
    tid = ticket["id"]
    rev = ticket.get("code_revision", 0)
    if isinstance(rev, bool) or not isinstance(rev, int) or rev < 0:
        raise BoardError(f"{tid}.code_revision is malformed ({rev!r}); repair board.json (see `audit`).")
    cwd = _resolve_ticket_cwd(ticket, root)

    record, err_code, detail, head_sha = _create_git_checkpoint(
        cwd, tid, rev, f"manual checkpoint by {args.actor}"
    )
    if record is None:
        raise BoardError(f"Failed to create checkpoint for {tid} r{rev} ({err_code}): {detail or err_code}")

    overwrote_existing = False
    with locked_board(root) as (w_board, dirty):
        w_ticket = find_by_id(w_board["tickets"], tid, "Ticket")
        existing = w_ticket.get("revision_refs")
        if existing is None:
            w_ticket["revision_refs"] = {}
            existing = w_ticket["revision_refs"]
        elif not isinstance(existing, dict):
            raise BoardError(
                f"{tid}.revision_refs is malformed ({_describe_actual_type(existing)}); repair board.json (see `audit`)."
            )
        overwrote_existing = str(rev) in existing
        existing[str(rev)] = record
        w_ticket["history"].append({
            "timestamp": record["at"],
            "actor": args.actor,
            "event": "checkpoint",
            "code_revision": rev,
            "ref": record["ref"],
            "commit": record["commit"],
            "note": f"checkpoint r{rev} -> {record['ref']} ({record['commit'][:12]})",
        })
        w_ticket["updated_at"] = record["at"]
        dirty[0] = True

    payload = {
        "ticket_id": tid,
        "code_revision": rev,
        "revision_label": f"r{rev}",
        "ref": record["ref"],
        "commit": record["commit"],
        "tree": record["tree"],
        "at": record["at"],
        "worktree": record["worktree"],
        "head_sha": head_sha,
        "overwrote_existing": overwrote_existing,
    }
    if args.json:
        emit(payload, True)
    else:
        print(f"Checkpointed {tid} r{rev} -> {record['ref']} ({record['commit'][:12]})")


def cmd_diff(args: argparse.Namespace, root: Path) -> None:
    """Emit read-only incremental diff between stored checkpoint refs (ADR-005 §2.4)."""
    if isinstance(args.max_bytes, bool) or not isinstance(args.max_bytes, int) or args.max_bytes < DIFF_MIN_MAX_BYTES:
        raise BoardError(f"Invalid --max-bytes {args.max_bytes}: must be an integer >= {DIFF_MIN_MAX_BYTES}.")
    req_from = _parse_revision_arg(args.from_rev, "--from") if args.from_rev is not None else None
    req_to = _parse_revision_arg(args.to_rev, "--to") if args.to_rev is not None else None

    board = load_board_readonly(root)  # release LOCK_SH before invoking git
    ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
    tid = ticket["id"]
    refs = _validated_revision_refs(ticket)
    if not refs:
        raise BoardError(f"No checkpoints recorded for {tid}. Run `team_board.py checkpoint {tid}` first.")

    if req_to is not None:
        if req_to not in refs:
            raise BoardError(f"Checkpoint r{req_to} not found for {tid}. Available: {', '.join(f'r{r}' for r in sorted(refs))}.")
        to_rev = req_to
    else:
        to_rev = max(refs)

    if req_from is not None:
        if req_from not in refs:
            raise BoardError(f"Checkpoint r{req_from} not found for {tid}. Available: {', '.join(f'r{r}' for r in sorted(refs))}.")
        from_rev: int | None = req_from
    else:
        earlier = [r for r in refs if r < to_rev]
        from_rev = max(earlier) if earlier else None

    if from_rev is not None and from_rev > to_rev:
        raise BoardError(f"Invalid revision range for {tid}: --from r{from_rev} is greater than --to r{to_rev}.")

    to_commit = _validated_checkpoint_commit(tid, to_rev, refs[to_rev])
    from_commit = _validated_checkpoint_commit(tid, from_rev, refs[from_rev]) if from_rev is not None else None
    if from_rev == to_rev:
        return

    stored_wt = refs[to_rev].get("worktree")
    cwd = Path(stored_wt) if isinstance(stored_wt, str) and stored_wt.strip() and Path(stored_wt).is_dir() else _resolve_ticket_cwd(ticket, root)
    env = _git_env()

    if from_commit is not None:
        cmd = ["git", "diff", "--no-ext-diff", "--no-textconv", "--no-color"]
        if args.stat:
            cmd.append("--stat")
        cmd.extend([from_commit, to_commit, "--"])
    else:
        res, err_code, detail = _run_checkpoint_git(
            ["git", "rev-parse", "--verify", "-q", f"{to_commit}^1"], cwd, env=env
        )
        if res is None:
            raise BoardError(f"Unable to diff checkpoint for {tid} ({err_code}): {detail or err_code}")
        parent = res.stdout.strip()
        if res.returncode == 0 and HEX_SHA_RE.fullmatch(parent):
            cmd = ["git", "diff", "--no-ext-diff", "--no-textconv", "--no-color"]
            if args.stat:
                cmd.append("--stat")
            cmd.extend([parent, to_commit, "--"])
        else:
            cmd = ["git", "diff-tree", "--root", "--no-commit-id", "--no-ext-diff", "--no-textconv", "--no-color"]
            cmd.append("--stat" if args.stat else "-p")
            cmd.extend([to_commit, "--"])

    res, err_code, detail = _run_checkpoint_git(cmd, cwd, env=env)
    if res is None:
        raise BoardError(f"Unable to diff checkpoint for {tid} ({err_code}): {detail or err_code}")
    if res.returncode != 0:
        raise BoardError(f"git diff failed for {tid}: {_sanitize_git_detail(res.stderr) or 'unknown git error'}")

    cleaned = redact_secrets(strip_control_chars(res.stdout, multiline=True))
    sys.stdout.write(_truncate_utf8_with_suffix(cleaned, args.max_bytes))


def _decode_z_paths(raw: bytes) -> list[str]:
    return [chunk.decode("utf-8", "replace") for chunk in raw.split(b"\x00") if chunk]


def _sanitize_display_path(path: str) -> str:
    return redact_secrets(strip_control_chars(path, multiline=False))


def cmd_rewind(args: argparse.Namespace, root: Path) -> None:
    """Strictly read-only rewind preview (`--dry-run` required in v1; ADR-005 §2.4)."""
    if not args.dry_run:
        raise BoardError("Destructive rewind is disabled in v1; pass --dry-run to preview restore changes.")
    target_rev = _parse_revision_arg(args.to_rev, "--to")

    board = load_board_readonly(root)  # release LOCK_SH before invoking git
    ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
    tid = ticket["id"]
    refs = _validated_revision_refs(ticket)
    if target_rev not in refs:
        avail = ", ".join(f"r{r}" for r in sorted(refs)) or "none"
        raise BoardError(f"Checkpoint r{target_rev} not found for {tid}. Available: {avail}.")
    entry = refs[target_rev]
    target_commit = _validated_checkpoint_commit(tid, target_rev, entry)
    expected_ref = f"refs/agent-team/{tid}/r{target_rev}"
    raw_ref = entry.get("ref")
    target_ref = raw_ref if isinstance(raw_ref, str) and CHECKPOINT_REF_RE.fullmatch(raw_ref) else expected_ref

    cwd = _resolve_ticket_cwd(ticket, root)
    env = _git_env()

    res, err_code, detail = _run_checkpoint_git(["git", "rev-parse", "--is-bare-repository"], cwd, env=env)
    if res is None:
        raise BoardError(f"Unable to preview rewind for {tid} ({err_code}): {detail or err_code}")
    if res.returncode != 0:
        raise BoardError(f"Unable to preview rewind for {tid} (not_a_repo): {_sanitize_git_detail(res.stderr) or 'not a git repository'}")
    if res.stdout.strip().lower() == "true":
        raise BoardError(f"Unable to preview rewind for {tid} (bare_repo): bare repository has no working tree.")

    res, err_code, detail = _run_checkpoint_git(["git", "rev-parse", "--show-toplevel"], cwd, env=env)
    if res is None or res.returncode != 0 or not res.stdout.strip():
        raise BoardError(f"Unable to preview rewind for {tid}: {detail or _sanitize_git_detail(res.stderr if res else '')}")
    worktree_root = Path(res.stdout.strip()).resolve()

    res, err_code, detail = _run_checkpoint_git(
        ["git", "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--name-status", "-z", target_commit, "--", ".", ":!.agent-team"],
        worktree_root,
        env=env,
        binary=True,
    )
    if res is None:
        raise BoardError(f"Unable to preview rewind for {tid} ({err_code}): {detail or err_code}")
    if res.returncode != 0:
        raise BoardError(f"git diff failed for rewind preview of {tid}: {_sanitize_git_detail(res.stderr) or 'unknown git error'}")

    added: set[str] = set()
    modified: set[str] = set()
    deleted: set[str] = set()
    tokens = res.stdout.split(b"\x00")
    i = 0
    while i < len(tokens):
        st_bytes = tokens[i]
        i += 1
        if not st_bytes or i >= len(tokens):
            continue
        code = st_bytes.decode("ascii", "replace")[:1]
        path_str = tokens[i].decode("utf-8", "replace")
        i += 1
        if code == "D":
            added.add(path_str)
        elif code in ("M", "T"):
            modified.add(path_str)
        elif code == "A":
            deleted.add(path_str)

    res, err_code, detail = _run_checkpoint_git(
        ["git", "ls-files", "--others", "--exclude-standard", "-z", "--", ".", ":!.agent-team"],
        worktree_root,
        env=env,
        binary=True,
    )
    if res is None or res.returncode != 0:
        raise BoardError(f"git ls-files failed for rewind preview of {tid}: {detail or _sanitize_git_detail(res.stderr if res else '')}")
    untracked = _decode_z_paths(res.stdout)

    res, err_code, detail = _run_checkpoint_git(
        ["git", "ls-tree", "-r", "--name-only", "-z", target_commit],
        worktree_root,
        env=env,
        binary=True,
    )
    if res is None or res.returncode != 0:
        raise BoardError(f"git ls-tree failed for rewind preview of {tid}: {detail or _sanitize_git_detail(res.stderr if res else '')}")
    target_paths = set(_decode_z_paths(res.stdout))

    untracked_preserved: set[str] = set()
    for p in untracked:
        if p in target_paths:
            added.discard(p)
            modified.add(p)
        else:
            untracked_preserved.add(p)

    payload = {
        "ticket_id": tid,
        "target_revision": target_rev,
        "target_label": f"r{target_rev}",
        "target_ref": target_ref,
        "target_commit": target_commit,
        "worktree": _sanitize_display_path(str(worktree_root)),
        "dry_run": True,
        "mutated": False,
        "added": [_sanitize_display_path(p) for p in sorted(added)],
        "modified": [_sanitize_display_path(p) for p in sorted(modified)],
        "deleted": [_sanitize_display_path(p) for p in sorted(deleted)],
        "untracked_preserved": [_sanitize_display_path(p) for p in sorted(untracked_preserved)],
    }
    if args.json:
        emit(payload, True)
        return
    print(f"DRY RUN (no files, index, refs, or board.json modified): rewind {tid} -> r{target_rev} ({target_commit[:12]})")
    if not any((payload["added"], payload["modified"], payload["deleted"], payload["untracked_preserved"])):
        print(f"Already matches checkpoint r{target_rev}.")
        return
    for heading, key in (
        ("Added", "added"),
        ("Modified", "modified"),
        ("Deleted", "deleted"),
        ("Untracked (preserved)", "untracked_preserved"),
    ):
        items = payload[key]
        if items:
            print(f"{heading} ({len(items)}):")
            for item in items:
                print(f"  - {item}")


def cmd_request_create(args: argparse.Namespace, root: Path) -> None:
    clean_title = scrub_write_text(args.title, "title", multiline=False)
    clean_details = scrub_write_text(args.details or "", "details", multiline=True)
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
            "title": clean_title.strip(),
            "details": clean_details.strip(),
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
    clean_title = scrub_write_text(args.title, "title", multiline=False) if args.title is not None else None
    clean_acs = [scrub_write_text(c, "ac", multiline=True) for c in (args.ac or [])]
    clean_note = scrub_write_text(args.note or "", "note", multiline=True)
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
                title=clean_title if clean_title else req["title"],
                ticket_type=t_type,
                priority=args.priority or req["priority"],
                description=req["details"],
                acceptance_criteria=clean_acs,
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
            if not clean_note:
                raise BoardError("`--decision decline` requires `--note` explaining the rationale.")
            req["status"] = "declined"

        req["triage_note"] = clean_note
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
    clean_title = scrub_write_text(args.title, "title", multiline=False)
    clean_summary = scrub_write_text(args.summary or "", "summary", multiline=True)
    clean_file = (
        scrub_write_text(args.file, "file", multiline=False, reject_controls=True)
        if args.file is not None
        else None
    )
    with locked_board(root) as (board, dirty):
        linked_tickets = []
        for tid in args.ticket or []:
            t = find_by_id(board["tickets"], tid, "Ticket")
            linked_tickets.append(t)

        now = utc_now()
        adr_id = next_id(board, "adr", "ADR")
        rel_file = clean_file
        if not rel_file:
            rel_file = f".agent-team/specs/{adr_id}-{slugify(clean_title)}.md"
            abs_file = root / rel_file
            if not abs_file.exists():
                stub = (
                    f"# {adr_id}: {clean_title.strip()}\n\n"
                    f"- **Status:** {args.status}\n"
                    f"- **Author:** `{args.actor}`\n"
                    f"- **Created:** `{now}`\n"
                    f"- **Linked Tickets:** {', '.join(t['id'] for t in linked_tickets) or 'None'}\n\n"
                    f"## Context & Problem\n\n{clean_summary or '_Describe the problem and constraints._'}\n\n"
                    f"## Proposed API & Module Boundaries\n\n_Specify public interfaces, types, schemas, and invariants._\n\n"
                    f"## Scalability, Concurrency & Failure Modes\n\n_Analyze throughput, state isolation, backward compatibility, and edge cases._\n\n"
                    f"## Non-Goals & Trade-offs\n\n_Explicitly state what is out of scope and alternatives rejected._\n"
                )
                atomic_write_text(abs_file, stub)

        adr = {
            "id": adr_id,
            "title": clean_title.strip(),
            "status": args.status,
            "author": args.actor,
            "summary": clean_summary.strip(),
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
    clean_summary = scrub_write_text(args.summary, "summary", multiline=True) if args.summary is not None else None
    with locked_board(root) as (board, dirty):
        adr = find_by_id(board["adrs"], args.adr_id, "ADR")
        if args.status:
            adr["status"] = args.status
        if clean_summary is not None:
            adr["summary"] = clean_summary.strip()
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


def validate_diff_range(value: Any) -> str | None:
    """Return an error message if value is not a '<ref>..<ref>' git range, else None."""
    if not isinstance(value, str):
        return f"diff_range must be a string '<ref>..<ref>', got {_describe_actual_type(value)}"
    if ANSI_ESCAPE_RE.search(value) or SINGLELINE_DISALLOWED_CTRL_RE.search(value):
        return "diff_range must not contain control or ANSI escape characters"
    if DIFF_RANGE_RE.fullmatch(value) is None:
        return (
            f"invalid diff_range {value!r}: expected '<ref>..<ref>' "
            f"(two non-empty refs joined by exactly '..', no whitespace, refs must not start with '-' or '.')"
        )
    return None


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
    # ADR-005 §2.9: scrub/validate all inputs before acquiring lock or mutating board.
    clean_summary = scrub_write_text(args.summary, "summary", multiline=True).strip()
    diff_range = getattr(args, "diff_range", None)
    if diff_range is not None:
        diff_range = scrub_write_text(diff_range, "diff_range", multiline=False, reject_controls=True)
        err = validate_diff_range(diff_range)
        if err:
            raise BoardError(f"Invalid --diff-range: {err}.")
    clean_files = [
        scrub_write_text(f, "files_reviewed", multiline=False, reject_controls=True)
        for f in (args.files_reviewed or [])
    ]
    raw_findings = parse_findings(args.finding or [])
    findings = [
        {
            "severity": scrub_write_text(f["severity"], "finding.severity", multiline=False),
            "location": scrub_write_text(f["location"], "finding.location", multiline=False),
            "message": scrub_write_text(f["message"], "finding.message", multiline=True),
        }
        for f in raw_findings
    ]
    payload = _parse_payload_args(args, default_role=args.actor)
    project_cfg = load_project_config(root).data
    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket_id, "Ticket")
        if ticket["status"] != "in_review":
            raise BoardError(
                f"Cannot submit code review for {ticket['id']}: ticket is in '{ticket['status']}', expected 'in_review'."
            )
        rev = int(ticket["code_revision"])
        if rev <= 0:
            raise BoardError(f"Ticket {ticket['id']} has code_revision=0; Developer must submit code for review first.")
        base_revision = getattr(args, "base_revision", None)
        if base_revision is not None and not (0 <= base_revision < rev):
            raise BoardError(
                f"Invalid --base-revision {base_revision} for {ticket['id']}: must be an integer in [0, {rev}) "
                f"(strictly less than the reviewed code_revision r{rev})."
            )

        now = utc_now()
        rev_id = next_id(board, "review", "REV")
        if args.verdict == "request_changes" and not findings and not clean_summary:
            raise BoardError("`request_changes` requires findings or an actionable summary.")

        review = {
            "id": rev_id,
            "ticket_id": ticket["id"],
            "code_revision": rev,
            "actor": args.actor,
            "recorded_by": args.recorded_by or args.actor,
            "verdict": args.verdict,
            "summary": clean_summary,
            "findings": findings,
            "files_reviewed": clean_files,
            "timestamp": now,
        }
        # Ratchet (incremental) review metadata: only stored when supplied (backward compatible).
        if base_revision is not None:
            review["base_revision"] = base_revision
        if diff_range is not None:
            review["diff_range"] = diff_range
        board["reviews"].append(review)

        max_cycles = effective_max_cycles(board, project_cfg)[0]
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
        hist_entry: dict[str, Any] = {
            "timestamp": now,
            "actor": args.actor,
            "event": "code_review",
            "review_id": rev_id,
            "code_revision": rev,
            "verdict": args.verdict,
            "status": ticket["status"],
            "note": clean_summary,
        }
        _attach_payload(hist_entry, payload, rev)
        ticket["history"].append(hist_entry)
        dirty[0] = True

    result = {"review": review, "ticket_status": ticket["status"], "escalation_required": ticket["escalation_required"]}
    if args.json:
        emit(result, True)
    else:
        esc = " [ESCALATION TRIGGERED]" if ticket["escalation_required"] else ""
        print(f"{rev_id} ({ticket['id']} r{rev}): {args.verdict.upper()} -> {ticket['status']}{esc}")


def cmd_review_list(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    reviews = [r for r in board["reviews"] if isinstance(r, dict)]
    if args.ticket:
        tu = args.ticket.upper()
        reviews = [r for r in reviews if r.get("ticket_id") == tu]
    if args.json:
        emit(reviews, True)
        return
    if not reviews:
        print("No matching reviews.")
        return
    for r in reviews:
        ratchet = ""
        if r.get("base_revision") is not None:
            ratchet += f" base=r{r['base_revision']}"
        if r.get("diff_range"):
            ratchet += f" diff={r['diff_range']}"
        print(
            f"{r.get('id')} | {r.get('ticket_id')} r{r.get('code_revision')} | "
            f"{str(r.get('verdict', '')).upper()}{ratchet} | {r.get('summary', '')}"
        )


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
    # ADR-005 §2.9: scrub summary/checks/commands BEFORE acquiring lock or creating auto_bug.
    clean_summary = scrub_write_text(args.summary, "summary", multiline=True).strip()
    raw_checks = parse_qa_checks(args.check or [])
    checks = [
        {
            "status": scrub_write_text(c["status"], "check.status", multiline=False),
            "criterion": scrub_write_text(c["criterion"], "check.criterion", multiline=True),
            "evidence": scrub_write_text(c["evidence"], "check.evidence", multiline=True),
        }
        for c in raw_checks
    ]
    clean_commands = [scrub_write_text(c, "command", multiline=False) for c in (args.qa_commands or [])]
    payload = _parse_payload_args(args, default_role=args.actor)
    project_cfg = load_project_config(root).data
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
        qa_run = {
            "id": qa_id,
            "ticket_id": ticket["id"],
            "code_revision": rev,
            "actor": args.actor,
            "recorded_by": args.recorded_by or args.actor,
            "verdict": args.verdict,
            "summary": clean_summary,
            "checks": checks,
            "commands": clean_commands,
            "timestamp": now,
        }
        board["qa_runs"].append(qa_run)

        max_cycles = effective_max_cycles(board, project_cfg)[0]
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
                    "details": clean_summary,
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
        hist_entry: dict[str, Any] = {
            "timestamp": now,
            "actor": args.actor,
            "event": "qa_run",
            "qa_id": qa_id,
            "code_revision": rev,
            "verdict": args.verdict,
            "status": ticket["status"],
            "note": clean_summary,
        }
        _attach_payload(hist_entry, payload, rev)
        ticket["history"].append(hist_entry)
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
    clean_summary = scrub_write_text(args.summary, "summary", multiline=True).strip()
    clean_ref = (
        scrub_write_text(args.ref, "ref", multiline=False, reject_controls=True)
        if args.ref is not None
        else None
    )
    payload = _parse_payload_args(args, default_role=args.to_role)
    if payload is not None and not args.ticket:
        raise BoardError("--payload-bytes on message log requires --ticket.")
    with locked_board(root) as (board, dirty):
        ticket = find_by_id(board["tickets"], args.ticket, "Ticket") if args.ticket else None
        now = utc_now()
        mid = next_id(board, "message", "MSG")
        msg: dict[str, Any] = {
            "id": mid,
            "timestamp": now,
            "from_role": args.from_role,
            "to_role": args.to_role,
            "intent": args.intent,
            "ticket_id": args.ticket.upper() if args.ticket else None,
            "ref": clean_ref,
            "summary": clean_summary,
        }
        if payload is not None:
            msg["payload_bytes"] = payload[0]
            msg["payload_kind"] = payload[1]
            msg["payload_role"] = payload[2]
        board["messages"].append(msg)
        if payload is not None and ticket is not None:
            raw_rev = ticket.get("code_revision", 0)
            rev_int = raw_rev if isinstance(raw_rev, int) and not isinstance(raw_rev, bool) and raw_rev >= 0 else 0
            hist_entry: dict[str, Any] = {
                "timestamp": now,
                "actor": args.from_role,
                "event": "context_handoff",
                "message_id": mid,
                "status": ticket["status"],
                "code_revision": rev_int,
                "note": clean_summary,
            }
            _attach_payload(hist_entry, payload, rev_int)
            ticket["history"].append(hist_entry)
            ticket["updated_at"] = now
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


def _ticket_last_activity(ticket: dict[str, Any]) -> dt.datetime | None:
    """Return latest valid UTC timestamp across ticket.updated_at and history[*].timestamp (fallback created_at)."""
    stamps: list[dt.datetime] = []
    upd = _parse_ts(ticket.get("updated_at"))
    if upd is not None:
        stamps.append(upd)
    raw_history = ticket.get("history")
    if isinstance(raw_history, list):
        for entry in raw_history:
            if isinstance(entry, dict):
                ts = _parse_ts(entry.get("timestamp"))
                if ts is not None:
                    stamps.append(ts)
    if not stamps:
        created = _parse_ts(ticket.get("created_at"))
        if created is not None:
            stamps.append(created)
    return max(stamps) if stamps else None


def audit_board(
    board: dict[str, Any],
    *,
    now: dt.datetime | None = None,
    project_res: ProjectConfigLoadResult | None = None,
) -> dict[str, Any]:
    errors: list[str] = []
    warnings: list[str] = []
    ref_now = now if now is not None else _utc_now_dt()
    if ref_now.tzinfo is None:
        ref_now = ref_now.replace(tzinfo=dt.timezone.utc)
    project_cfg = project_res.data if project_res is not None else None
    if project_res is not None and project_res.exists:
        errors.extend(project_res.errors)
        warnings.extend(project_res.warnings)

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
        errors.extend(validate_positive_int_config(config["max_cycles"], key="config.max_cycles", min_value=1))

    # TKT-018 / ADR-007: optional config.stale_days (effective 3-layer fallback)
    stale_days: int | None
    if "stale_days" in config:
        sd_errs = validate_positive_int_config(
            config["stale_days"],
            key="config.stale_days",
            min_value=STALE_DAYS_MIN,
            max_value=STALE_DAYS_MAX,
        )
        if sd_errs:
            errors.extend(sd_errs)
            stale_days = None
        else:
            stale_days = config["stale_days"]
    else:
        stale_days = effective_stale_days(board, project_cfg)[0]

    # TKT-023 / ADR-007: optional config.context_budget_bytes (warns only when explicitly configured in board or project file)
    context_budget_bytes: int | None = None
    if "context_budget_bytes" in config:
        cb_errs = validate_positive_int_config(
            config["context_budget_bytes"],
            key="config.context_budget_bytes",
            min_value=CONTEXT_BUDGET_MIN_BYTES,
            max_value=CONTEXT_BUDGET_MAX_BYTES,
        )
        if cb_errs:
            errors.extend(cb_errs)
        else:
            context_budget_bytes = config["context_budget_bytes"]
    else:
        eff_cb, eff_cb_src = effective_context_budget_bytes(board, project_cfg)
        if eff_cb_src == "project_file":
            context_budget_bytes = eff_cb

    # ADR-003 §2.10 / ADR-007: optional config.routing (reusing shared validator)
    if "routing" in config:
        errors.extend(validate_routing_config(config["routing"], prefix="config.routing"))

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

    # ADR-003 §2.10 / ADR-007: optional config.approval_gates and per-ticket gates / approvals
    if "approval_gates" in config:
        fb_pause, fb_auto = _project_gate_fallbacks(project_cfg)
        errors.extend(
            validate_approval_gates_config(
                config["approval_gates"],
                prefix="config.approval_gates",
                fallback_pause=fb_pause,
                fallback_auto=fb_auto,
            )
        )
    gate_policy = effective_approval_gates(board, project_cfg)
    known_gates = set(gate_policy["pause"]) | set(gate_policy["auto"])
    for t in valid_tickets:
        tid = t["id"]
        raw_gates = t.get("gates")
        if raw_gates is not None:
            if not isinstance(raw_gates, list) or not all(isinstance(g, str) for g in raw_gates):
                errors.append(f"{tid}: gates must be a list of strings")
            else:
                for g in dict.fromkeys(raw_gates):
                    if g not in known_gates:
                        errors.append(f"{tid}: unknown gate '{g}'")
                if len(set(raw_gates)) != len(raw_gates):
                    warnings.append(f"{tid}: duplicate gate tags")
        raw_approvals = t.get("gate_approvals")
        if raw_approvals is not None:
            if not isinstance(raw_approvals, list):
                errors.append(f"{tid}: gate_approvals must be a list")
            else:
                tagged = set(_ticket_gates(t))
                seen_user_approvals: set[str] = set()
                for idx, appr in enumerate(raw_approvals):
                    if not isinstance(appr, dict):
                        errors.append(f"{tid}: gate_approvals[{idx}] must be an object")
                        continue
                    g = appr.get("gate")
                    valid_gate_name = isinstance(g, str) and bool(g)
                    if not valid_gate_name:
                        errors.append(
                            f"{tid}: gate_approvals[{idx}] gate must be a non-empty string, "
                            f"got {_describe_actual_type(g)}"
                        )
                    at = appr.get("at")
                    if not isinstance(at, str) or not at.strip():
                        errors.append(f"{tid}: gate_approvals[{idx}] missing or empty 'at' timestamp")
                    if appr.get("actor") != "user":
                        errors.append(f"{tid}: gate approval for '{g}' by non-user actor '{appr.get('actor')}'")
                    elif valid_gate_name:
                        if g in seen_user_approvals:
                            errors.append(f"{tid}: duplicate user approval for gate '{g}'")
                        else:
                            seen_user_approvals.add(g)
                    if valid_gate_name and g not in tagged:
                        warnings.append(f"{tid}: gate approval for '{g}' which is not currently tagged")
        pending = pending_pause_gates(board, t, project_cfg)
        t_status = t.get("status")
        if pending and t_status == "done":
            errors.append(f"{tid}: closed as done with unapproved pause gate(s): {', '.join(pending)}")
        elif pending and isinstance(t_status, str) and t_status in ACTIVE_STATUSES:
            warnings.append(f"{tid}: awaiting human approval for {', '.join(pending)}")

        # TKT-018: stale active-ticket warning (exempting intake/backlog/done/wont_fix and tickets awaiting human approval)
        if (
            stale_days is not None
            and isinstance(t_status, str)
            and t_status in ACTIVE_STATUSES
            and t_status not in STALE_EXCLUDED_STATUSES
        ):
            awaiting_human = bool(pending) or t.get("human_approval_required") is True
            if not awaiting_human:
                last_ts = _ticket_last_activity(t)
                if last_ts is not None and (ref_now - last_ts) > dt.timedelta(days=stale_days):
                    last_str = last_ts.astimezone(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
                    warnings.append(
                        f"{tid}: stale active ticket ({t_status}, untouched > {stale_days}d; last activity {last_str})"
                    )

        # TKT-023: validate recorded handoff payload_bytes on ticket history and warn if > config.context_budget_bytes
        raw_hist = t.get("history")
        if isinstance(raw_hist, list):
            running_rev = 0
            for idx, h in enumerate(raw_hist):
                if not isinstance(h, dict):
                    continue
                h_rev = h.get("code_revision")
                if isinstance(h_rev, int) and not isinstance(h_rev, bool) and h_rev >= 0:
                    running_rev = h_rev
                if "payload_bytes" not in h or h["payload_bytes"] is None:
                    continue
                pbytes = h["payload_bytes"]
                if isinstance(pbytes, bool) or not isinstance(pbytes, int) or pbytes < 0:
                    errors.append(
                        f"{tid}: history[{idx}].payload_bytes must be a non-negative integer, "
                        f"got {pbytes!r} ({type(pbytes).__name__})"
                    )
                    continue
                pkind = h.get("payload_kind")
                if pkind is not None and (not isinstance(pkind, str) or pkind not in CONTEXT_PAYLOAD_KINDS):
                    errors.append(
                        f"{tid}: history[{idx}].payload_kind invalid ({pkind!r}); "
                        f"expected one of {', '.join(CONTEXT_PAYLOAD_KINDS)}"
                    )
                if context_budget_bytes is not None and pbytes > context_budget_bytes:
                    kind_label = pkind if isinstance(pkind, str) and pkind else "handoff"
                    raw_role = h.get("payload_role") or h.get("actor")
                    role_label = raw_role if isinstance(raw_role, str) and raw_role.strip() else "unknown"
                    warnings.append(
                        f"{tid}: handoff payload ({kind_label}, role={role_label}, r{running_rev}) "
                        f"is {pbytes} bytes > config.context_budget_bytes ({context_budget_bytes})"
                    )

        # ADR-003 §2.10: optional ticket.failed_attempts
        raw_attempts = t.get("failed_attempts")
        if raw_attempts is not None:
            if not isinstance(raw_attempts, list):
                errors.append(f"{tid}: failed_attempts must be a list")
            else:
                if len(raw_attempts) > 50:
                    warnings.append(
                        f"{tid}: {len(raw_attempts)} failed_attempts recorded; consider splitting the ticket"
                    )
                for idx, entry in enumerate(raw_attempts):
                    if not isinstance(entry, dict):
                        errors.append(f"{tid}: failed_attempts[{idx}] must be an object")
                        continue
                    missing = [k for k in ("at", "actor", "revision", "summary") if k not in entry]
                    if missing:
                        errors.append(
                            f"{tid}: failed_attempts[{idx}] missing required field(s): {', '.join(missing)}"
                        )
                    if "actor" in entry:
                        a_actor = entry.get("actor")
                        if not isinstance(a_actor, str) or a_actor not in FAILED_ATTEMPT_ACTORS:
                            errors.append(
                                f"{tid}: failed_attempts[{idx}] invalid actor '{a_actor}'"
                            )
                    if "revision" in entry:
                        a_rev = entry.get("revision")
                        if isinstance(a_rev, bool) or not isinstance(a_rev, int) or a_rev < 0:
                            errors.append(
                                f"{tid}: failed_attempts[{idx}] revision must be an integer >= 0, got {a_rev!r}"
                            )
                    if "summary" in entry:
                        a_sum = entry.get("summary")
                        if not isinstance(a_sum, str) or not normalize_single_line(a_sum):
                            errors.append(f"{tid}: failed_attempts[{idx}] summary must be a non-empty string")
                        elif len(a_sum) > FAILED_ATTEMPT_MAX_CHARS:
                            errors.append(
                                f"{tid}: failed_attempts[{idx}] summary exceeds {FAILED_ATTEMPT_MAX_CHARS} characters ({len(a_sum)})"
                            )

    # Ratchet review metadata (optional, additive): base_revision < code_revision; diff_range '<ref>..<ref>'.
    for rv in valid_collections["reviews"]:
        if rv.get("base_revision") is not None:
            base = rv["base_revision"]
            rv_rev = rv.get("code_revision")
            if isinstance(base, bool) or not isinstance(base, int) or base < 0:
                errors.append(
                    f"{rv['id']}: base_revision must be a non-negative integer, got {base!r} ({type(base).__name__})"
                )
            elif isinstance(rv_rev, int) and not isinstance(rv_rev, bool) and base >= rv_rev:
                errors.append(
                    f"{rv['id']}: base_revision r{base} must be < code_revision r{rv_rev}"
                )
        if rv.get("diff_range") is not None:
            err = validate_diff_range(rv["diff_range"])
            if err:
                errors.append(f"{rv['id']}: {err}")

    # ADR-005 §2.6: strictly offline validation of optional ticket.revision_refs.
    for t in valid_tickets:
        tid = t["id"]
        raw_refs = t.get("revision_refs")
        if raw_refs is None:
            continue
        if not isinstance(raw_refs, dict):
            errors.append(f"{tid}: revision_refs must be an object, got {_describe_actual_type(raw_refs)}")
            continue
        t_rev = t.get("code_revision")
        valid_t_rev = isinstance(t_rev, int) and not isinstance(t_rev, bool)
        for rev_key, entry in raw_refs.items():
            valid_key = isinstance(rev_key, str) and REVISION_KEY_RE.fullmatch(rev_key) is not None
            if not valid_key:
                errors.append(f"{tid}: revision_refs key {rev_key!r} must be a canonical non-negative integer string")
            if not isinstance(entry, dict):
                errors.append(f"{tid}: revision_refs[{rev_key!r}] must be an object")
                continue
            missing = [k for k in ("ref", "commit", "tree", "at", "worktree") if k not in entry]
            if missing:
                errors.append(f"{tid}: revision_refs[{rev_key!r}] missing required field(s): {', '.join(missing)}")
            if "ref" in entry:
                e_ref = entry.get("ref")
                expected_ref = f"refs/agent-team/{tid}/r{rev_key}" if valid_key else None
                if (
                    not isinstance(e_ref, str)
                    or CHECKPOINT_REF_RE.fullmatch(e_ref) is None
                    or (expected_ref is not None and e_ref != expected_ref)
                ):
                    errors.append(f"{tid}: revision_refs[{rev_key!r}].ref invalid or mismatched")
            e_commit = entry.get("commit")
            e_tree = entry.get("tree")
            valid_commit = isinstance(e_commit, str) and HEX_SHA_RE.fullmatch(e_commit) is not None
            valid_tree = isinstance(e_tree, str) and HEX_SHA_RE.fullmatch(e_tree) is not None
            if "commit" in entry and not valid_commit:
                errors.append(f"{tid}: revision_refs[{rev_key!r}].commit must be a 40- or 64-char lowercase hex SHA")
            if "tree" in entry and not valid_tree:
                errors.append(f"{tid}: revision_refs[{rev_key!r}].tree must be a 40- or 64-char lowercase hex SHA")
            if valid_commit and valid_tree and len(e_commit) != len(e_tree):
                errors.append(f"{tid}: revision_refs[{rev_key!r}] commit/tree SHA length mismatch")
            if "at" in entry:
                e_at = entry.get("at")
                if not isinstance(e_at, str) or not e_at.strip():
                    errors.append(f"{tid}: revision_refs[{rev_key!r}].at must be a non-empty string")
                elif _parse_ts(e_at) is None:
                    warnings.append(f"{tid}: revision_refs[{rev_key!r}].at is not a valid ISO-8601 timestamp")
            if "worktree" in entry:
                e_wt = entry.get("worktree")
                if not isinstance(e_wt, str) or not e_wt.strip():
                    errors.append(f"{tid}: revision_refs[{rev_key!r}].worktree must be a non-empty string")
            if valid_key and valid_t_rev and int(rev_key) > t_rev:
                warnings.append(f"{tid}: revision_refs[{rev_key!r}] exceeds current code_revision r{t_rev}")

    # ADR-005 §2.9: non-echoing secret & control/ANSI warnings across all persisted strings.
    def _scan_strings(obj: Any, path: str) -> None:
        if isinstance(obj, str):
            for rule in detect_secrets(obj):
                warnings.append(f"{path}: potential unredacted secret ({rule})")
            if ANSI_ESCAPE_RE.search(obj) or MULTILINE_DISALLOWED_CTRL_RE.search(obj):
                warnings.append(f"{path}: contains disallowed control/ANSI characters")
        elif isinstance(obj, dict):
            for k, v in obj.items():
                _scan_strings(v, f"{path}.{k}")
        elif isinstance(obj, list):
            for idx, v in enumerate(obj):
                _scan_strings(v, f"{path}[{idx}]")

    for coll_name in ("tickets", "requests", "adrs", "reviews", "qa_runs", "messages"):
        for item in valid_collections[coll_name]:
            _scan_strings(item, item["id"])
    if project_res is not None and project_res.exists and isinstance(project_res.data, dict):
        _scan_strings(project_res.data, PROJECT_CONFIG_FILENAME)

    open_reqs = [r["id"] for r in valid_requests if r.get("status") == "open"]
    if open_reqs:
        warnings.append(f"{len(open_reqs)} untriaged request(s) in PM inbox: {', '.join(open_reqs)}")

    return {
        "ok": len(errors) == 0,
        "schema_version": board["schema_version"],
        "errors": errors,
        "warnings": warnings,
    }


def cmd_audit(args: argparse.Namespace, root: Path) -> None:
    board = load_board_readonly(root)
    project_res = load_project_config(root)
    report = audit_board(board, project_res=project_res)
    errors = report["errors"]
    warnings = report["warnings"]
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
# Metrics (read-only)
# ---------------------------------------------------------------------------

def _parse_ts(value: Any) -> dt.datetime | None:
    """Parse an ISO-8601 board timestamp ('...Z' or offset); return None if missing/invalid."""
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed


def _rate(num: int, den: int) -> float | None:
    return round(num / den, 4) if den else None


def _mean(values: list[float]) -> float | None:
    return round(sum(values) / len(values), 3) if values else None


def _median(values: list[float]) -> float | None:
    if not values:
        return None
    s = sorted(values)
    mid = len(s) // 2
    return float(s[mid]) if len(s) % 2 else round((s[mid - 1] + s[mid]) / 2, 3)


def _int_field(t: dict[str, Any], key: str) -> int | None:
    val = t.get(key)
    return val if isinstance(val, int) and not isinstance(val, bool) else None


def compute_metrics(board: dict[str, Any]) -> dict[str, Any]:
    """Derive flow/quality metrics from board state without mutating it.

    Definitions:
      - lead time: ticket created_at -> timestamp of the last history entry entering 'done'.
      - stage dwell: seconds between consecutive history entries whose status differs
        (time spent in the earlier status); the still-open current stage is excluded.
      - first-pass approval rate: tickets whose FIRST review verdict is 'approve' / tickets with >= 1 review.
      - QA bounce rate: tickets with >= 1 QA 'fail' / tickets with >= 1 QA run.
      - avg review/QA cycles: mean of review_cycles / qa_cycles over tickets with code_revision >= 1.
      - escalation count: active tickets with escalation_required=true.
      - WIP: tickets per active (non-terminal) status.
    """
    tickets = [t for t in board.get("tickets", []) if isinstance(t, dict) and isinstance(t.get("id"), str)]

    lead_per_ticket: list[dict[str, Any]] = []
    lead_values: list[float] = []
    lead_skipped: list[str] = []
    dwell_per_ticket: dict[str, dict[str, float] | None] = {}
    dwell_skipped: list[str] = []
    dwell_totals: dict[str, float] = {}
    dwell_intervals: dict[str, int] = {}

    for t in tickets:
        tid = t["id"]
        raw_history = t.get("history")
        history = [
            (ts, h["status"])
            for h in (raw_history if isinstance(raw_history, list) else [])
            if isinstance(h, dict) and isinstance(h.get("status"), str)
            for ts in [_parse_ts(h.get("timestamp"))]
            if ts is not None
        ]

        # Lead time (done tickets only)
        if t.get("status") == "done":
            created = _parse_ts(t.get("created_at")) or (history[0][0] if history else None)
            done_ts = None
            prev_status = None
            for ts, st in history:
                if st == "done" and prev_status != "done":
                    done_ts = ts
                prev_status = st
            if created is not None and done_ts is not None and done_ts >= created:
                secs = (done_ts - created).total_seconds()
                lead_per_ticket.append({"id": tid, "lead_time_seconds": secs})
                lead_values.append(secs)
            else:
                lead_per_ticket.append({"id": tid, "lead_time_seconds": None})
                lead_skipped.append(tid)

        # Stage dwell
        if not history:
            dwell_per_ticket[tid] = None
            dwell_skipped.append(tid)
            continue
        per: dict[str, float] = {}
        cur_status, since = history[0][1], history[0][0]
        for ts, st in history[1:]:
            if st == cur_status:
                continue
            secs = max((ts - since).total_seconds(), 0.0)
            per[cur_status] = per.get(cur_status, 0.0) + secs
            dwell_totals[cur_status] = dwell_totals.get(cur_status, 0.0) + secs
            dwell_intervals[cur_status] = dwell_intervals.get(cur_status, 0) + 1
            cur_status, since = st, ts
        dwell_per_ticket[tid] = per

    dwell_aggregate = {
        st: {
            "total_seconds": dwell_totals[st],
            "intervals": dwell_intervals[st],
            "mean_seconds": round(dwell_totals[st] / dwell_intervals[st], 3),
        }
        for st in TICKET_STATUSES
        if st in dwell_totals
    }

    # Review / QA quality
    first_verdict: dict[str, Any] = {}
    for r in board.get("reviews", []):
        if isinstance(r, dict) and isinstance(r.get("ticket_id"), str) and r["ticket_id"] not in first_verdict:
            first_verdict[r["ticket_id"]] = r.get("verdict")
    first_pass = sum(1 for v in first_verdict.values() if v == "approve")

    qa_tested: set[str] = set()
    qa_bounced: set[str] = set()
    for q in board.get("qa_runs", []):
        if isinstance(q, dict) and isinstance(q.get("ticket_id"), str):
            qa_tested.add(q["ticket_id"])
            if q.get("verdict") == "fail":
                qa_bounced.add(q["ticket_id"])

    coded = [t for t in tickets if (_int_field(t, "code_revision") or 0) >= 1]
    review_cycles = [float(v) for t in coded for v in [_int_field(t, "review_cycles")] if v is not None]
    qa_cycles = [float(v) for t in coded for v in [_int_field(t, "qa_cycles")] if v is not None]

    wip: dict[str, int] = {}
    for t in tickets:
        st = t.get("status")
        if isinstance(st, str) and st in ACTIVE_STATUSES:
            wip[st] = wip.get(st, 0) + 1
    wip_by_status = {st: wip[st] for st in TICKET_STATUSES if st in wip}

    # TKT-023: context budget aggregation across ticket history entries with payload_bytes
    all_payload_bytes: list[int] = []
    bytes_by_role: dict[str, list[int]] = {}
    bytes_by_cycle: dict[int, list[int]] = {}
    for t in tickets:
        raw_history = t.get("history")
        if not isinstance(raw_history, list):
            continue
        running_rev = 0
        for h in raw_history:
            if not isinstance(h, dict):
                continue
            h_rev = h.get("code_revision")
            if isinstance(h_rev, int) and not isinstance(h_rev, bool) and h_rev >= 0:
                running_rev = h_rev
            if "payload_bytes" not in h or h["payload_bytes"] is None:
                continue
            pbytes = h["payload_bytes"]
            if isinstance(pbytes, bool) or not isinstance(pbytes, int) or pbytes < 0:
                continue
            raw_role = h.get("payload_role") or h.get("actor")
            role = raw_role if isinstance(raw_role, str) and raw_role.strip() else "unknown"
            all_payload_bytes.append(pbytes)
            bytes_by_role.setdefault(role, []).append(pbytes)
            bytes_by_cycle.setdefault(running_rev, []).append(pbytes)

    context_budget = {
        "samples": len(all_payload_bytes),
        "avg_bytes": _mean([float(v) for v in all_payload_bytes]),
        "max_bytes": max(all_payload_bytes) if all_payload_bytes else None,
        "by_role": {
            role: {
                "count": len(vals),
                "avg_bytes": _mean([float(v) for v in vals]),
                "max_bytes": max(vals),
            }
            for role, vals in sorted(bytes_by_role.items())
        },
        "by_cycle": {
            f"r{rev}": {
                "count": len(vals),
                "avg_bytes": _mean([float(v) for v in vals]),
                "max_bytes": max(vals),
            }
            for rev, vals in sorted(bytes_by_cycle.items())
        },
    }

    return {
        "tickets_total": len(tickets),
        "lead_time": {
            "per_ticket": lead_per_ticket,
            "count": len(lead_values),
            "mean_seconds": _mean(lead_values),
            "median_seconds": _median(lead_values),
            "min_seconds": min(lead_values) if lead_values else None,
            "max_seconds": max(lead_values) if lead_values else None,
        },
        "stage_dwell": {
            "per_ticket": dwell_per_ticket,
            "aggregate": dwell_aggregate,
        },
        "review": {
            "tickets_reviewed": len(first_verdict),
            "first_pass_approved": first_pass,
            "first_pass_approval_rate": _rate(first_pass, len(first_verdict)),
            "avg_review_cycles": _mean(review_cycles),
        },
        "qa": {
            "tickets_tested": len(qa_tested),
            "tickets_bounced": len(qa_bounced),
            "bounce_rate": _rate(len(qa_bounced), len(qa_tested)),
            "avg_qa_cycles": _mean(qa_cycles),
        },
        "escalation_count": sum(
            1 for t in tickets if t.get("escalation_required") is True and t.get("status") in ACTIVE_STATUSES
        ),
        "wip_by_status": wip_by_status,
        "wip_total": sum(wip_by_status.values()),
        "context_budget": context_budget,
        "skipped": {"lead_time": lead_skipped, "stage_dwell": dwell_skipped},
    }


def _fmt_secs(value: float | None) -> str:
    if value is None:
        return "n/a"
    if value >= 86400:
        return f"{value / 86400:.2f}d"
    if value >= 3600:
        return f"{value / 3600:.2f}h"
    if value >= 60:
        return f"{value / 60:.1f}m"
    return f"{value:.0f}s"


def cmd_metrics(args: argparse.Namespace, root: Path) -> None:
    m = compute_metrics(load_board_readonly(root))
    if args.json:
        emit(m, True)
        return
    lt = m["lead_time"]
    print(f"Tickets: {m['tickets_total']} | WIP: {m['wip_total']} | Escalations: {m['escalation_count']}")
    print(
        f"Lead time (done={lt['count']}): mean {_fmt_secs(lt['mean_seconds'])}, median {_fmt_secs(lt['median_seconds'])}, "
        f"min {_fmt_secs(lt['min_seconds'])}, max {_fmt_secs(lt['max_seconds'])}"
    )
    rv, qa = m["review"], m["qa"]
    fpr = "n/a" if rv["first_pass_approval_rate"] is None else f"{rv['first_pass_approval_rate']:.0%}"
    br = "n/a" if qa["bounce_rate"] is None else f"{qa['bounce_rate']:.0%}"
    print(f"Review first-pass approval: {fpr} ({rv['first_pass_approved']}/{rv['tickets_reviewed']}), avg cycles {rv['avg_review_cycles']}")
    print(f"QA bounce rate: {br} ({qa['tickets_bounced']}/{qa['tickets_tested']}), avg cycles {qa['avg_qa_cycles']}")
    if m["stage_dwell"]["aggregate"]:
        parts = [f"{st}={_fmt_secs(v['mean_seconds'])}" for st, v in m["stage_dwell"]["aggregate"].items()]
        print("Mean stage dwell: " + ", ".join(parts))
    if m["wip_by_status"]:
        print("WIP by status: " + ", ".join(f"{k}={v}" for k, v in m["wip_by_status"].items()))
    cb = m["context_budget"]
    if cb["samples"]:
        print(f"Context budget (samples={cb['samples']}): avg {cb['avg_bytes']}B, max {cb['max_bytes']}B")
        if cb["by_role"]:
            parts = [f"{r}=avg {v['avg_bytes']}B/max {v['max_bytes']}B (n={v['count']})" for r, v in cb["by_role"].items()]
            print("  By role: " + ", ".join(parts))
        if cb["by_cycle"]:
            parts = [f"{c}=avg {v['avg_bytes']}B/max {v['max_bytes']}B (n={v['count']})" for c, v in cb["by_cycle"].items()]
            print("  By cycle: " + ", ".join(parts))
    else:
        print("Context budget: n/a (0 samples)")
    skipped = m["skipped"]["lead_time"] + m["skipped"]["stage_dwell"]
    if skipped:
        print(f"Skipped (missing history/timestamps): {', '.join(sorted(set(skipped)))}")


# ---------------------------------------------------------------------------
# Argument Parser
# ---------------------------------------------------------------------------

def _add_payload_args(p: argparse.ArgumentParser) -> None:
    p.add_argument(
        "--payload-bytes",
        type=int,
        default=None,
        metavar="N",
        help="Optional handoff payload byte size (>= 0) recorded on ticket history for context-budget metrics.",
    )
    p.add_argument(
        "--payload-kind",
        choices=CONTEXT_PAYLOAD_KINDS,
        default=None,
        help="Optional handoff payload kind (requires --payload-bytes; default: handoff).",
    )
    p.add_argument(
        "--payload-role",
        choices=ROLES,
        default=None,
        help="Optional role attributed to the payload (requires --payload-bytes; defaults to actor or recipient).",
    )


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

    # metrics
    p_metrics = sub.add_parser("metrics", help="Read-only flow & quality metrics derived from board history.")
    p_metrics.add_argument("--json", action="store_true")

    # next-step
    p_ns = sub.add_parser("next-step", help="Return deterministic next role, tier, and command for a ticket.")
    p_ns.add_argument("ticket_id")
    p_ns.add_argument("--json", action="store_true")

    # route
    p_route = sub.add_parser("route", help="Show or set the model tier routed to each agent role.")
    p_route.add_argument("role", nargs="?", choices=ROUTABLE_ROLES)
    p_route.add_argument("--set", action="append", metavar="ROLE=TIER", help="Set a role's tier (repeatable; coordinator/user only).")
    p_route.add_argument("--actor", choices=ROLES, help="Required with --set (coordinator or user).")
    p_route.add_argument("--json", action="store_true")

    # config (ADR-007 / TKT-017)
    p_cfg = sub.add_parser("config", help="Inspect effective workflow config or safely update board.json config.")
    cfg_sub = p_cfg.add_subparsers(dest="config_cmd", required=True)

    p_cfg_show = cfg_sub.add_parser("show", help="Show effective config and per-key sources (read-only).")
    p_cfg_show.add_argument("--json", action="store_true")

    p_cfg_set = cfg_sub.add_parser("set", help="Set a board.json config key safely under lock (coordinator/user only).")
    p_cfg_set.add_argument("key", help="Dotted key (max_cycles, stale_days, context_budget_bytes, routing, routing.<role>, approval_gates, approval_gates.pause, approval_gates.auto).")
    p_cfg_set.add_argument("value", help="JSON-encoded value (use null to clear optional board overrides).")
    p_cfg_set.add_argument("--actor", required=True, choices=ROLES, help="Allowed: coordinator or user.")
    p_cfg_set.add_argument("--json", action="store_true")

    # brief
    p_brief = sub.add_parser("brief", help="Emit a compact, read-only handoff capsule for a ticket.")
    p_brief.add_argument("ticket_id")
    p_brief.add_argument("--json", action="store_true")
    p_brief.add_argument(
        "--max-bytes",
        type=int,
        default=None,
        help=f"Maximum UTF-8 byte length for Markdown output (default: effective context_budget_bytes / {BRIEF_DEFAULT_MAX_BYTES}, min: {BRIEF_MIN_MAX_BYTES}).",
    )

    # checkpoint (TKT-015)
    p_cp = sub.add_parser("checkpoint", help="Create or update a hidden git checkpoint ref for a ticket revision.")
    p_cp.add_argument("ticket_id")
    p_cp.add_argument("--actor", choices=ROLES, default="developer", help="Allowed: developer or coordinator.")
    p_cp.add_argument("--json", action="store_true")

    # diff (TKT-015)
    p_diff = sub.add_parser("diff", help="Show read-only incremental diff between stored checkpoint refs.")
    p_diff.add_argument("ticket_id")
    p_diff.add_argument("--from", dest="from_rev", default=None, help="Starting revision label (e.g., r1 or 1).")
    p_diff.add_argument("--to", dest="to_rev", default=None, help="Ending revision label (e.g., r2 or 2).")
    p_diff.add_argument("--stat", action="store_true", help="Show diffstat summary instead of patch.")
    p_diff.add_argument(
        "--max-bytes",
        type=int,
        default=DIFF_DEFAULT_MAX_BYTES,
        help=f"Maximum UTF-8 byte length (default: {DIFF_DEFAULT_MAX_BYTES}, min: {DIFF_MIN_MAX_BYTES}).",
    )

    # rewind (TKT-015)
    p_rw = sub.add_parser("rewind", help="Preview restoring working tree to a checkpoint (--dry-run only in v1).")
    p_rw.add_argument("ticket_id")
    p_rw.add_argument("--to", dest="to_rev", required=True, help="Target revision label (e.g., r1 or 1).")
    p_rw.add_argument("--dry-run", action="store_true", help="Required in v1: read-only preview with zero mutations.")
    p_rw.add_argument("--json", action="store_true")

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
    p_tu.add_argument(
        "--add-failed-attempt",
        action="append",
        metavar="TEXT",
        help="Append a failed-attempt summary (<=280 chars; developer/qa/coordinator only).",
    )
    p_tu.add_argument("--add-gate", action="append", metavar="NAME", help="Tag an approval gate (pause|auto policy names).")
    p_tu.add_argument("--approve-gate", action="append", metavar="NAME", help="Approve a tagged pause gate (actor user only).")
    p_tu.add_argument("--remove-gate", action="append", metavar="NAME", help="Remove a tagged gate (actor user only).")
    _add_payload_args(p_tu)
    p_tu.add_argument("--json", action="store_true")

    p_tt = tkt_sub.add_parser("transition", help="Move a ticket through the enforced state machine.")
    p_tt.add_argument("--actor", required=True, choices=ROLES)
    p_tt.add_argument("ticket_id")
    p_tt.add_argument("--to", required=True, choices=TICKET_STATUSES)
    p_tt.add_argument("--note", default="")
    p_tt.add_argument("--force", action="store_true", help="Coordinator-only override (requires --reason).")
    p_tt.add_argument("--reason", default="", help="Reason for --force override.")
    _add_payload_args(p_tt)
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
    p_rs.add_argument(
        "--base-revision",
        type=int,
        default=None,
        help="Ratchet review: prior reviewed revision N this incremental review builds on (must be < current code_revision).",
    )
    p_rs.add_argument(
        "--diff-range",
        default=None,
        help="Ratchet review: git range '<ref>..<ref>' covering only the incremental diff reviewed.",
    )
    _add_payload_args(p_rs)
    p_rs.add_argument("--json", action="store_true")

    p_rlist = rev_sub.add_parser("list", help="List recorded Code Review verdicts (read-only).")
    p_rlist.add_argument("--ticket", help="Filter by ticket ID.")
    p_rlist.add_argument("--json", action="store_true")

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
    _add_payload_args(p_qs)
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
    _add_payload_args(p_mlog)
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
        elif cmd == "metrics":
            cmd_metrics(args, root)
        elif cmd == "next-step":
            cmd_next_step(args, root)
        elif cmd == "route":
            cmd_route(args, root)
        elif cmd == "config":
            {
                "show": cmd_config_show,
                "set": cmd_config_set,
            }[args.config_cmd](args, root)
        elif cmd == "brief":
            cmd_brief(args, root)
        elif cmd == "checkpoint":
            cmd_checkpoint(args, root)
        elif cmd == "diff":
            cmd_diff(args, root)
        elif cmd == "rewind":
            cmd_rewind(args, root)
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
            {
                "submit": cmd_review_submit,
                "list": cmd_review_list,
            }[args.review_cmd](args, root)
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
