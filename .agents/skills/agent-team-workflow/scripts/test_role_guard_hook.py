#!/usr/bin/env python3
"""Unit tests for role_guard_hook.py."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HOOK_SCRIPT = Path(__file__).resolve().parent / "role_guard_hook.py"
sys.path.insert(0, str(HOOK_SCRIPT.parent))
import role_guard_hook  # noqa: E402


class RoleGuardHookTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_unset_role_fails_open(self) -> None:
        payload = {"tool_name": "write_to_file", "tool_input": {"TargetFile": str(self.root / "Sources/App.swift")}}
        self.assertEqual(role_guard_hook.evaluate_hook(payload, None, self.root), {})

    def test_code_reviewer_blocks_all_writes(self) -> None:
        payload = {"tool_name": "replace_file_content", "tool_input": {"TargetFile": str(self.root / ".agent-team/BOARD.md")}}
        res = role_guard_hook.evaluate_hook(payload, "code-reviewer", self.root)
        self.assertEqual(res.get("decision"), "block")

    def test_pm_allows_board_blocks_source(self) -> None:
        ok = {"tool_name": "write_to_file", "tool_input": {"TargetFile": str(self.root / ".agent-team/notes.md")}}
        bad = {"tool_name": "replace_file_content", "tool_input": {"TargetFile": str(self.root / "Sources/Core.swift")}}
        self.assertEqual(role_guard_hook.evaluate_hook(ok, "pm", self.root), {})
        self.assertEqual(role_guard_hook.evaluate_hook(bad, "pm", self.root).get("decision"), "block")

    def test_architect_allows_specs_and_architecture_md_blocks_source(self) -> None:
        spec = {"tool_name": "write_to_file", "tool_input": {"TargetFile": str(self.root / ".agent-team/specs/ADR-001.md")}}
        arch = {"tool_name": "replace_file_content", "tool_input": {"TargetFile": str(self.root / "ARCHITECTURE.md")}}
        src = {"tool_name": "write_to_file", "tool_input": {"TargetFile": str(self.root / "Sources/Core.swift")}}
        self.assertEqual(role_guard_hook.evaluate_hook(spec, "architect", self.root), {})
        self.assertEqual(role_guard_hook.evaluate_hook(arch, "architect", self.root), {})
        self.assertEqual(role_guard_hook.evaluate_hook(src, "architect", self.root).get("decision"), "block")

    def test_qa_allows_tests_tmp_board_blocks_source(self) -> None:
        tst = {"tool_name": "write_to_file", "tool_input": {"TargetFile": str(self.root / "Tests/FooTests.swift")}}
        tmp = {"tool_name": "write_to_file", "tool_input": {"TargetFile": "/tmp/qa_probe.py"}}
        src = {"tool_name": "write_to_file", "tool_input": {"TargetFile": str(self.root / "Sources/Core.swift")}}
        self.assertEqual(role_guard_hook.evaluate_hook(tst, "qa", self.root), {})
        self.assertEqual(role_guard_hook.evaluate_hook(tmp, "qa", self.root), {})
        self.assertEqual(role_guard_hook.evaluate_hook(src, "qa", self.root).get("decision"), "block")

    def test_developer_and_coordinator_allowed(self) -> None:
        src = {"tool_name": "write_to_file", "tool_input": {"TargetFile": str(self.root / "Sources/Core.swift")}}
        self.assertEqual(role_guard_hook.evaluate_hook(src, "developer", self.root), {})
        self.assertEqual(role_guard_hook.evaluate_hook(src, "coordinator", self.root), {})

    def test_cli_stdin_contract(self) -> None:
        payload = json.dumps({
            "cwd": str(self.root),
            "tool_name": "write_to_file",
            "tool_input": {"TargetFile": str(self.root / "Sources/Bad.swift")},
        })
        env = {"PATH": "/usr/bin:/bin", "AGENT_TEAM_ROLE": "pm"}
        proc = subprocess.run([sys.executable, str(HOOK_SCRIPT)], input=payload, text=True, capture_output=True, env=env, check=True)
        parsed = json.loads(proc.stdout)
        self.assertEqual(parsed.get("decision"), "block")


if __name__ == "__main__":
    unittest.main(verbosity=2)
