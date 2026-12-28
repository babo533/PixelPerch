#!/usr/bin/env python3
"""Unit tests for orchestrate_workflow.py.

Note on compilation: Antigravity's `run_workflow` runtime executes workflow scripts
with top-level `await`, so raw `py_compile` rejects the script with a SyntaxError.
These tests compile the script with `ast.PyCF_ALLOW_TOP_LEVEL_AWAIT` and execute
the resulting coroutine via `asyncio.run(eval(code, ns))` against mocked runtime
globals (`args`, `phase`, `log`, `agent`) and `subprocess.run`.
"""

from __future__ import annotations

import ast
import asyncio
import json
import subprocess
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

SCRIPT = Path(__file__).resolve().parent / "orchestrate_workflow.py"


class OrchestrateWorkflowTest(unittest.TestCase):
    def _compile_script(self) -> Any:
        src = SCRIPT.read_text(encoding="utf-8")
        tree = ast.parse(src, filename=str(SCRIPT), mode="exec")
        has_top_level_await = any(
            isinstance(node, ast.Expr) and isinstance(node.value, ast.Await)
            for node in tree.body
        )
        self.assertTrue(has_top_level_await, "orchestrate_workflow.py must keep top-level await")
        for node in ast.walk(tree):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
                is_asyncio_run = (
                    isinstance(node.func.value, ast.Name)
                    and node.func.value.id == "asyncio"
                    and node.func.attr == "run"
                )
                self.assertFalse(is_asyncio_run, "orchestrate_workflow.py must not call asyncio.run()")
        return compile(src, str(SCRIPT), "exec", flags=ast.PyCF_ALLOW_TOP_LEVEL_AWAIT)

    def _run_workflow(
        self,
        *,
        wf_args: dict[str, Any],
        routes: dict[str, str] | None = None,
        brief_text: str = "# TKT-001 · in_progress · P1 · r1 — Capsule\n## Objective\nCompact capsule.\n",
        next_step_seq: list[dict[str, Any]] | None = None,
        verify_responses: list[dict[str, Any]] | None = None,
        brief_returncode: int = 0,
        route_returncode: int = 0,
    ) -> dict[str, Any]:
        routes = routes if routes is not None else {
            "developer": "inherit",
            "code-reviewer": "pro",
            "qa": "flash",
        }
        next_steps = list(next_step_seq) if next_step_seq is not None else [
            {"next_role": "developer", "human_approval_required": False, "pending_gates": []}
        ]
        verifies = list(verify_responses) if verify_responses is not None else []
        phases: list[str] = []
        logs: list[str] = []
        agent_calls: list[dict[str, Any]] = []
        dev_prompts: list[str] = []
        subproc_calls: list[tuple[list[str], dict[str, Any]]] = []

        def fake_agent(prompt: str, **kwargs: Any) -> Any:
            record = {"prompt": prompt, **kwargs}
            agent_calls.append(record)
            if kwargs.get("role") == "Developer":
                async def dev_turn(turn_prompt: str, schema: Any) -> str:
                    dev_prompts.append(turn_prompt)
                    return "implemented and transitioned to in_review"
                return dev_turn

            async def one_shot() -> dict[str, Any]:
                return verifies.pop(0) if verifies else {"verdict": "PASS", "summary": "ok"}
            return one_shot()

        def fake_run(cmd: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
            subproc_calls.append((list(cmd), dict(kwargs)))
            # cmd format: [python, team_board.py, --root, repo_root, <subcmd>, ...]
            subcmd = cmd[4]
            if subcmd == "next-step":
                payload = next_steps.pop(0) if len(next_steps) > 1 else next_steps[0]
                return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr="")
            if subcmd == "route":
                role = cmd[5]
                if route_returncode != 0:
                    return subprocess.CompletedProcess(cmd, route_returncode, stdout="", stderr="err")
                tier = routes.get(role, "invalid_tier")
                return subprocess.CompletedProcess(
                    cmd, 0, stdout=json.dumps({"role": role, "tier": tier, "source": "config"}), stderr=""
                )
            if subcmd == "brief":
                if brief_returncode != 0:
                    return subprocess.CompletedProcess(cmd, brief_returncode, stdout="", stderr="err")
                return subprocess.CompletedProcess(cmd, 0, stdout=brief_text, stderr="")
            raise AssertionError(f"Unexpected board command: {cmd}")

        code = self._compile_script()
        ns: dict[str, Any] = {
            "args": wf_args,
            "phase": phases.append,
            "log": logs.append,
            "agent": fake_agent,
        }
        with mock.patch("subprocess.run", side_effect=fake_run):
            asyncio.run(eval(code, ns))

        return {
            "phases": phases,
            "logs": logs,
            "agent_calls": agent_calls,
            "dev_prompts": dev_prompts,
            "subproc_calls": subproc_calls,
        }

    def test_compiles_with_top_level_await(self) -> None:
        code = self._compile_script()
        self.assertIsNotNone(code)

    def test_full_tier_routing_brief_injection_and_cycle1_review(self) -> None:
        res = self._run_workflow(
            wf_args={"repo_root": "/tmp/repo", "ticket_id": "TKT-001", "tier": "full", "max_cycles": 3},
            routes={"developer": "flash_lite", "code-reviewer": "pro", "qa": "flash"},
            verify_responses=[
                {"verdict": "APPROVE", "summary": "clean"},
                {"verdict": "PASS", "summary": "all green"},
            ],
        )
        # All subprocess calls use list args, shell=False, and timeout=15.
        self.assertTrue(res["subproc_calls"])
        for cmd, kw in res["subproc_calls"]:
            self.assertIsInstance(cmd, list)
            self.assertIs(kw.get("shell"), False)
            self.assertEqual(kw.get("timeout"), 15)

        # Routed model tiers passed to agent() for developer, code-reviewer, and qa.
        roles_models = [(c["role"], c.get("model")) for c in res["agent_calls"]]
        self.assertEqual(roles_models, [
            ("Developer", "flash_lite"),
            ("Code Reviewer", "pro"),
            ("QA Engineer", "flash"),
        ])

        # Compact brief capsule injected into all three prompts.
        self.assertIn("Compact capsule.", res["dev_prompts"][0])
        self.assertIn("Compact capsule.", res["agent_calls"][1]["prompt"])
        self.assertIn("Compact capsule.", res["agent_calls"][2]["prompt"])

        # Cycle 1 uses standard review prompt, not ratchet instructions.
        self.assertNotIn("Ratchet review", res["agent_calls"][1]["prompt"])
        self.assertNotIn("--base-revision", res["agent_calls"][1]["prompt"])
        self.assertTrue(any("passed Review + QA on cycle 1" in line for line in res["logs"]))

    def test_cycle2_uses_ratchet_review_prompt_with_base_revision(self) -> None:
        res = self._run_workflow(
            wf_args={"repo_root": "/tmp/repo", "ticket_id": "TKT-007", "tier": "full", "max_cycles": 3},
            verify_responses=[
                {"verdict": "REQUEST_CHANGES", "summary": "fix null check", "findings": ["MAJOR|a.py:1|null check"]},
                {"verdict": "APPROVE", "summary": "resolved"},
                {"verdict": "PASS", "summary": "verified"},
            ],
        )
        rev1 = res["agent_calls"][1]["prompt"]
        rev2 = res["agent_calls"][2]["prompt"]
        self.assertNotIn("Ratchet review", rev1)
        self.assertIn("Ratchet review", rev2)
        self.assertIn("BLOCKER/MAJOR", rev2)
        self.assertIn("incremental diff", rev2)
        self.assertIn("--base-revision 1", rev2)
        # Prior feedback forwarded to developer on cycle 2.
        self.assertIn("fix null check", res["dev_prompts"][1])
        self.assertTrue(any("passed Review + QA on cycle 2" in line for line in res["logs"]))

    def test_stops_immediately_on_human_approval_required(self) -> None:
        res = self._run_workflow(
            wf_args={"repo_root": "/tmp/repo", "ticket_id": "TKT-011", "tier": "full"},
            next_step_seq=[{
                "next_role": "user",
                "human_approval_required": True,
                "pending_gates": ["schema_migration"],
                "suggested_command": "team_board.py ticket update --actor user TKT-011 --approve-gate schema_migration",
            }],
        )
        self.assertEqual(res["agent_calls"], [])
        self.assertEqual(res["phases"], [])
        joined = "\n".join(res["logs"])
        self.assertIn("PAUSED", joined)
        self.assertIn("schema_migration", joined)
        self.assertIn("--approve-gate schema_migration", joined)

    def test_stops_mid_loop_if_approval_gate_becomes_pending(self) -> None:
        res = self._run_workflow(
            wf_args={"repo_root": "/tmp/repo", "ticket_id": "TKT-011", "tier": "full"},
            next_step_seq=[
                {"next_role": "developer", "human_approval_required": False, "pending_gates": []},
                {
                    "next_role": "user",
                    "human_approval_required": True,
                    "pending_gates": ["breaking_api"],
                    "suggested_command": "team_board.py ticket update --actor user TKT-011 --approve-gate breaking_api",
                },
            ],
        )
        # Only Developer spawned; Reviewer and QA must NOT run once pause gate appears.
        self.assertEqual([c["role"] for c in res["agent_calls"]], ["Developer"])
        self.assertTrue(any("breaking_api" in line and "PAUSED" in line for line in res["logs"]))

    def test_trio_tier_routing_brief_and_approval_stop(self) -> None:
        res = self._run_workflow(
            wf_args={"repo_root": "/tmp/repo", "ticket_id": "TKT-009", "tier": "trio", "max_cycles": 2},
            routes={"developer": "inherit", "code-reviewer": "pro"},
            verify_responses=[
                {"verdict": "REQUEST_CHANGES", "summary": "missing test"},
                {"verdict": "APPROVE", "summary": "looks good"},
            ],
        )
        self.assertEqual(
            [(c["role"], c.get("model")) for c in res["agent_calls"]],
            [("Developer", "inherit"), ("Reviewer + QA", "pro"), ("Reviewer + QA", "pro")],
        )
        self.assertIn("Compact capsule.", res["agent_calls"][1]["prompt"])
        self.assertIn("--base-revision 1", res["agent_calls"][2]["prompt"])
        self.assertTrue(any("passed Trio verification on cycle 2" in line for line in res["logs"]))

        paused = self._run_workflow(
            wf_args={"repo_root": "/tmp/repo", "ticket_id": "TKT-009", "tier": "trio"},
            next_step_seq=[{"next_role": "user", "human_approval_required": True, "pending_gates": ["release_tag"]}],
        )
        self.assertEqual(paused["agent_calls"], [])
        self.assertTrue(any("release_tag" in line for line in paused["logs"]))

    def test_max_cycles_escalation_and_cli_fallbacks(self) -> None:
        res = self._run_workflow(
            wf_args={"repo_root": "/tmp/repo", "ticket_id": "TKT-014", "tier": "full", "max_cycles": 2},
            route_returncode=2,
            brief_returncode=2,
            verify_responses=[
                {"verdict": "REQUEST_CHANGES", "summary": "cycle 1 fail"},
                {"verdict": "REQUEST_CHANGES", "summary": "cycle 2 fail"},
            ],
        )
        # Route failure falls back to "inherit"; brief failure falls back gracefully.
        self.assertTrue(all(c.get("model") == "inherit" for c in res["agent_calls"]))
        self.assertIn("brief unavailable", res["dev_prompts"][0])
        self.assertTrue(any("ESCALATION: TKT-014 reached max_cycles=2" in line for line in res["logs"]))


if __name__ == "__main__":
    unittest.main(verbosity=2)
