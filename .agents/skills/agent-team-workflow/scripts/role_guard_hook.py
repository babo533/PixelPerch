#!/usr/bin/env python3
"""PreToolUse lifecycle hook enforcing write-scope boundaries for the 6-agent team.

Reads Antigravity hook payload JSON from stdin and checks the active role from
`AGENT_TEAM_ROLE` (or optional `<repo>/.agent-team/active_role`). When no role
is set, fails open (emits `{}` and exits 0) so normal sessions are unaffected.

Policy:
  - code-reviewer : denies ALL file write/edit tools.
  - pm            : allows writes ONLY inside `.agent-team/`.
  - architect     : allows writes inside `.agent-team/` or `ARCHITECTURE.md`.
  - qa            : allows writes inside `.agent-team/`, `Tests/`, or `/tmp/`.
  - developer     : allowed (sole production code writer).
  - coordinator   : allowed.
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path
from typing import Any

WRITE_TOOLS = {
    "write_to_file",
    "replace_file_content",
    "multi_replace_file_content",
    "edit_file",
    "create_file",
    "delete_file",
}


def _extract_target_path(payload: dict[str, Any]) -> str | None:
    tool_input = payload.get("tool_input") or payload.get("arguments") or {}
    if not isinstance(tool_input, dict):
        return None
    for key in ("TargetFile", "target_file", "path", "file_path", "AbsolutePath"):
        val = tool_input.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    return None


def _active_role(cwd: Path) -> str | None:
    env_role = os.environ.get("AGENT_TEAM_ROLE", "").strip().lower()
    if env_role:
        return env_role
    role_file = cwd / ".agent-team" / "active_role"
    if role_file.is_file():
        try:
            content = role_file.read_text(encoding="utf-8").strip().lower()
            return content or None
        except OSError:
            return None
    return None


def _is_within(path: Path, base: Path) -> bool:
    try:
        path.resolve().relative_to(base.resolve())
        return True
    except ValueError:
        return False


def evaluate_hook(payload: dict[str, Any], role: str | None, repo_root: Path) -> dict[str, Any]:
    """Return hook decision dict (`{}` for allow, `{"decision": "block", "reason": ...}` for deny)."""
    if not role or role in ("developer", "coordinator"):
        return {}

    tool_name = str(payload.get("tool_name") or payload.get("tool") or "").strip().lower()
    if tool_name not in WRITE_TOOLS:
        return {}

    if role == "code-reviewer":
        return {
            "decision": "block",
            "reason": "Role 'code-reviewer' is strictly read-only and may not invoke file write/edit tools.",
        }

    raw_target = _extract_target_path(payload)
    if not raw_target:
        return {
            "decision": "block",
            "reason": f"Role '{role}' write denied: unable to determine target file path for '{tool_name}'.",
        }

    target = Path(raw_target)
    if not target.is_absolute():
        target = repo_root / target

    agent_team_dir = repo_root / ".agent-team"
    if role == "pm":
        if _is_within(target, agent_team_dir):
            return {}
        return {
            "decision": "block",
            "reason": f"Role 'pm' may only write inside .agent-team/ (blocked: {raw_target}).",
        }

    if role == "architect":
        arch_doc = repo_root / "ARCHITECTURE.md"
        if _is_within(target, agent_team_dir) or target.resolve() == arch_doc.resolve():
            return {}
        return {
            "decision": "block",
            "reason": f"Role 'architect' may only write specs inside .agent-team/ or ARCHITECTURE.md (blocked: {raw_target}).",
        }

    if role == "qa":
        tests_dir = repo_root / "Tests"
        tmp_dir = Path("/tmp")
        if _is_within(target, repo_root):
            if _is_within(target, agent_team_dir) or _is_within(target, tests_dir):
                return {}
            return {
                "decision": "block",
                "reason": f"Role 'qa' may only write inside .agent-team/ or Tests/ within the repo (blocked: {raw_target}).",
            }
        if _is_within(target, tmp_dir):
            return {}
        return {
            "decision": "block",
            "reason": f"Role 'qa' may only write inside .agent-team/, Tests/, or /tmp/ (blocked: {raw_target}).",
        }

    return {}


def main() -> int:
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except (json.JSONDecodeError, OSError):
        print("{}")
        return 0

    if not isinstance(payload, dict):
        print("{}")
        return 0

    cwd_raw = payload.get("cwd") or os.getcwd()
    repo_root = Path(str(cwd_raw)).resolve()
    role = _active_role(repo_root)
    decision = evaluate_hook(payload, role, repo_root)
    print(json.dumps(decision))
    return 0


if __name__ == "__main__":
    sys.exit(main())
