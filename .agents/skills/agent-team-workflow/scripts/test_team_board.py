#!/usr/bin/env python3
"""Unit, integration, RBAC, state-machine, and concurrency tests for team_board.py."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

SCRIPT = Path(__file__).resolve().parent / "team_board.py"


class TeamBoardTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def run_cli(self, *args: str, expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
        cmd = [sys.executable, str(SCRIPT), "--root", str(self.root), *args]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if expect_ok and proc.returncode != 0:
            self.fail(f"Command failed ({proc.returncode}): {cmd}\nSTDOUT: {proc.stdout}\nSTDERR: {proc.stderr}")
        if not expect_ok and proc.returncode == 0:
            self.fail(f"Expected failure, but succeeded: {cmd}\nSTDOUT: {proc.stdout}")
        return proc

    def run_json(self, *args: str) -> dict | list:
        proc = self.run_cli(*args, "--json")
        return json.loads(proc.stdout)

    def test_full_six_agent_happy_path(self) -> None:
        init_res = self.run_json("init", "--project", "DemoApp", "--max-cycles", "2")
        self.assertTrue(init_res["initialized"])
        self.assertTrue((self.root / ".agent-team" / "BOARD.md").exists())

        # 1. Architect files a scalability request to PM
        req = self.run_json(
            "request", "create",
            "--from", "architect",
            "--kind", "architecture",
            "--priority", "P0",
            "--title", "Add schema versioning API",
            "--details", "Version board payloads for forward compatibility.",
        )
        self.assertEqual(req["id"], "REQ-001")
        self.assertEqual(req["status"], "open")

        # 2. PM triages request -> creates ticket requiring architecture review + code
        triage = self.run_json(
            "request", "triage",
            "--actor", "pm",
            "REQ-001",
            "--decision", "accept",
            "--type", "feature",
            "--arch-required", "true",
            "--requires-code", "true",
            "--ac", "Schema version field validated on load",
            "--ac", "Backward compatible migration helper exists",
        )
        tkt = triage["created_ticket"]
        self.assertEqual(tkt["id"], "TKT-001")
        self.assertEqual(tkt["status"], "arch_review")

        # 3. Architect authors ADR and moves ticket to ready
        adr = self.run_json(
            "adr", "create",
            "--actor", "architect",
            "--title", "Board Schema Versioning",
            "--status", "accepted",
            "--summary", "Major.minor version checks on load.",
            "--ticket", "TKT-001",
        )
        self.assertEqual(adr["id"], "ADR-001")
        self.assertTrue((self.root / adr["file"]).exists())

        t_ready = self.run_json("ticket", "transition", "--actor", "architect", "TKT-001", "--to", "ready", "--note", "Approved per ADR-001")
        self.assertEqual(t_ready["status"], "ready")

        # 4. Developer picks up ticket and submits revision 1 for review
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        t_rev = self.run_json("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review", "--note", "Implemented schema check + tests")
        self.assertEqual(t_rev["code_revision"], 1)
        self.assertEqual(t_rev["status"], "in_review")

        # 5. Code Reviewer rejects revision 1 -> changes_requested
        rev1 = self.run_json(
            "review", "submit",
            "--actor", "code-reviewer",
            "--recorded-by", "coordinator",
            "TKT-001",
            "--verdict", "request_changes",
            "--summary", "Missing unsupported major version error test",
            "--finding", "MAJOR|loader.py:42|Raise explicit error on major version > 1",
        )
        self.assertEqual(rev1["ticket_status"], "changes_requested")

        # 6. Developer fixes and submits revision 2
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        t_rev2 = self.run_json("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.assertEqual(t_rev2["code_revision"], 2)

        # 7. Code Reviewer approves revision 2 -> in_qa
        rev2 = self.run_json(
            "review", "submit",
            "--actor", "code-reviewer",
            "--recorded-by", "coordinator",
            "TKT-001",
            "--verdict", "approve",
            "--summary", "Clean error handling and full test coverage.",
        )
        self.assertEqual(rev2["ticket_status"], "in_qa")

        # 8. QA verifies revision 2 -> qa_passed
        qa1 = self.run_json(
            "qa", "submit",
            "--actor", "qa",
            "TKT-001",
            "--verdict", "pass",
            "--summary", "All acceptance criteria and boundary cases verified.",
            "--check", "PASS|Schema version field validated on load|Tested v1.0 and v2.0 inputs",
            "--command", "python3 -m unittest",
        )
        self.assertEqual(qa1["ticket_status"], "qa_passed")

        # 9. PM closes ticket -> done
        done = self.run_json("ticket", "transition", "--actor", "pm", "TKT-001", "--to", "done", "--note", "Shipped")
        self.assertEqual(done["status"], "done")

        # 10. Log handoff message and run integrity audit
        msg = self.run_json(
            "message", "log",
            "--from", "coordinator",
            "--to", "user",
            "--intent", "status",
            "--ticket", "TKT-001",
            "--summary", "TKT-001 completed end-to-end.",
        )
        self.assertEqual(msg["id"], "MSG-001")

        audit = self.run_json("audit")
        self.assertTrue(audit["ok"])
        self.assertEqual(audit["errors"], [])

        dashboard = (self.root / ".agent-team" / "BOARD.md").read_text(encoding="utf-8")
        self.assertIn("TKT-001", dashboard)
        self.assertIn("ADR-001", dashboard)
        self.assertIn("APPROVE", dashboard)
        self.assertIn("PASS", dashboard)

    def test_rbac_and_gate_enforcement(self) -> None:
        self.run_cli("init", "--project", "GateTest")
        # Developer cannot create a ticket directly (must use `request create`)
        self.run_cli("ticket", "create", "--actor", "developer", "--title", "Sneaky", expect_ok=False)

        # PM creates code ticket
        self.run_cli(
            "ticket", "create",
            "--actor", "pm",
            "--title", "Fix crash",
            "--type", "bug",
            "--arch-required", "false",
            "--ac", "No crash on empty input",
        )
        # PM cannot skip review/QA and mark done directly
        self.run_cli("ticket", "transition", "--actor", "pm", "TKT-001", "--to", "done", expect_ok=False)

        # Developer starts and moves to in_review
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")

        # Developer cannot self-approve code review!
        self.run_cli(
            "review", "submit",
            "--actor", "developer",
            "TKT-001",
            "--verdict", "approve",
            "--summary", "Looks great to me!",
            expect_ok=False,
        )

        # QA cannot test while ticket is still in_review
        self.run_cli(
            "qa", "submit",
            "--actor", "qa",
            "TKT-001",
            "--verdict", "pass",
            "--summary", "Skipped review",
            expect_ok=False,
        )

        # Code reviewer approves r1 -> in_qa
        self.run_cli("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "approve", "--summary", "LGTM")

        # PM still cannot close before QA passes!
        self.run_cli("ticket", "transition", "--actor", "pm", "TKT-001", "--to", "done", expect_ok=False)

        # QA fails r1 with --auto-file-bug
        qa_fail = self.run_json(
            "qa", "submit",
            "--actor", "qa",
            "TKT-001",
            "--verdict", "fail",
            "--summary", "Crashes on whitespace-only input",
            "--auto-file-bug",
        )
        self.assertEqual(qa_fail["ticket_status"], "changes_requested")
        self.assertIsNotNone(qa_fail["auto_bug_request"])

        # Developer pushes r2 -> old r1 review is stale; QA cannot run until r2 is reviewed!
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.run_cli(
            "qa", "submit",
            "--actor", "qa",
            "TKT-001",
            "--verdict", "pass",
            "--summary", "Trying to skip r2 review",
            expect_ok=False,
        )

    def test_dependency_blocking_and_cycle_prevention(self) -> None:
        self.run_cli("init", "--project", "DepsTest")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Base API", "--arch-required", "false", "--ac", "Exists")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Consumer", "--arch-required", "false", "--blocked-by", "TKT-001", "--ac", "Works")

        # Consumer cannot start while TKT-001 is unfinished
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-002", "--to", "in_progress", expect_ok=False)

        # Cannot add TKT-002 as blocker of TKT-001 (cycle!)
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--add-blocker", "TKT-002", expect_ok=False)

        # `ticket next --role developer` only returns unblocked TKT-001
        nxt = self.run_json("ticket", "next", "--role", "developer")
        self.assertEqual([t["id"] for t in nxt], ["TKT-001"])

    def test_escalation_threshold_after_repeated_rejections(self) -> None:
        self.run_cli("init", "--project", "EscTest", "--max-cycles", "2")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Tricky concurrency bug", "--type", "bug", "--arch-required", "false", "--ac", "Thread-safe")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")

        # Rejection 1
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        r1 = self.run_json("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes", "--summary", "Race 1")
        self.assertFalse(r1["escalation_required"])

        # Rejection 2 -> hits max_cycles=2 -> triggers escalation!
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        r2 = self.run_json("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes", "--summary", "Race 2")
        self.assertTrue(r2["escalation_required"])

        status = self.run_json("status")
        self.assertEqual(len(status["escalations"]), 1)

    def test_concurrent_multiprocess_writes_preserve_all_records(self) -> None:
        self.run_cli("init", "--project", "ConcurrencyTest")
        roles = ["architect", "developer", "code-reviewer", "qa", "pm"]

        def submit_one(idx: int) -> str:
            role = roles[idx % len(roles)]
            proc = self.run_cli(
                "request", "create",
                "--from", role,
                "--kind", "tech-debt",
                "--title", f"Parallel request #{idx}",
                "--json",
            )
            return json.loads(proc.stdout)["id"]

        total = 20
        with ThreadPoolExecutor(max_workers=8) as pool:
            ids = list(pool.map(submit_one, range(total)))

        self.assertEqual(len(set(ids)), total)
        reqs = self.run_json("request", "list")
        self.assertEqual(len(reqs), total)
        audit = self.run_json("audit")
        self.assertTrue(audit["ok"])

    def test_non_code_architecture_ticket_can_close_without_review_qa(self) -> None:
        self.run_cli("init", "--project", "ArchOnly")
        tkt = self.run_json(
            "ticket", "create",
            "--actor", "pm",
            "--title", "Design v2 Plugin Protocol",
            "--type", "architecture",
            "--requires-code", "false",
            "--arch-required", "true",
            "--ac", "ADR accepted",
        )
        self.assertEqual(tkt["status"], "arch_review")
        self.run_cli("adr", "create", "--actor", "architect", "--title", "v2 Plugin Protocol", "--status", "accepted", "--ticket", "TKT-001")
        self.run_cli("ticket", "transition", "--actor", "architect", "TKT-001", "--to", "ready", "--note", "ADR-001 published")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        done = self.run_json("ticket", "transition", "--actor", "pm", "TKT-001", "--to", "done", "--note", "Design finalized")
        self.assertEqual(done["status"], "done")
        audit = self.run_json("audit")
        self.assertTrue(audit["ok"])
        self.assertEqual(audit["schema_version"], "1.1")

    # ------------------------------------------------------------------
    # ADR-001: Board Schema Versioning & Safe Load Validation Tests
    # ------------------------------------------------------------------

    def _board_path(self) -> Path:
        return self.root / ".agent-team" / "board.json"

    def _dashboard_path(self) -> Path:
        return self.root / ".agent-team" / "BOARD.md"

    def _lock_path(self) -> Path:
        return self.root / ".agent-team" / ".lock"

    def _init_and_load_raw(self) -> dict:
        self.run_cli("init", "--project", "SchemaTest")
        return json.loads(self._board_path().read_text(encoding="utf-8"))

    def _write_board_json(self, payload: object) -> None:
        self._board_path().write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    def _assert_board_error_cli(
        self,
        args: tuple[str, ...],
        *expected_substrings: str,
    ) -> subprocess.CompletedProcess[str]:
        proc = self.run_cli(*args, expect_ok=False)
        self.assertEqual(
            proc.returncode,
            2,
            f"Expected exit code 2 for {args}, got {proc.returncode}.\nSTDOUT: {proc.stdout}\nSTDERR: {proc.stderr}",
        )
        self.assertEqual(proc.stdout, "", f"Expected empty stdout on BoardError for {args}, got: {proc.stdout!r}")
        self.assertTrue(
            proc.stderr.startswith("ERROR: "),
            f"Expected stderr to start with 'ERROR: ', got: {proc.stderr!r}",
        )
        self.assertNotIn("Traceback (most recent call last)", proc.stderr)
        lowered = proc.stderr.lower()
        for sub in expected_substrings:
            self.assertIn(sub.lower(), lowered, f"Expected {sub!r} in stderr: {proc.stderr!r}")
        return proc

    def test_malformed_json_and_empty_file_fail_safely(self) -> None:
        self.run_cli("init", "--project", "CorruptTest")
        board_path = self._board_path()

        # Truncated / malformed JSON across read and write commands
        board_path.write_text('{"schema_version": "1.0", "tickets": [', encoding="utf-8")
        commands = [
            ("status",),
            ("audit",),
            ("render",),
            ("init", "--project", "ShouldNotOverwrite"),
            ("ticket", "create", "--actor", "pm", "--title", "Blocked"),
            ("request", "create", "--from", "developer", "--kind", "bug", "--title", "Blocked"),
        ]
        for cmd in commands:
            self._assert_board_error_cli(cmd, str(board_path), "restore")

        # Empty file (0 bytes)
        board_path.write_text("", encoding="utf-8")
        self._assert_board_error_cli(("status",), str(board_path))
        self._assert_board_error_cli(("audit",), str(board_path))

    def test_invalid_utf8_bytes_fail_safely(self) -> None:
        self.run_cli("init", "--project", "Utf8Test")
        board_path = self._board_path()
        board_path.write_bytes(b"\xff\xfe\x00\x80")

        self._assert_board_error_cli(("status",), str(board_path), "utf-8")
        self._assert_board_error_cli(
            ("request", "create", "--from", "qa", "--kind", "bug", "--title", "Fail"),
            str(board_path),
            "utf-8",
        )

    def test_non_object_json_roots_rejected(self) -> None:
        self.run_cli("init", "--project", "RootTypeTest")
        board_path = self._board_path()
        for raw_json in ("[]", "null", '"hello"', "42", "true"):
            board_path.write_text(raw_json, encoding="utf-8")
            self._assert_board_error_cli(("status",), str(board_path), "json object")

    def test_same_major_minor_versions_compatible_and_preserved(self) -> None:
        for version in ("1.0", "1.2", "1.2.3"):
            with self.subTest(schema_version=version):
                board = self._init_and_load_raw()
                board["schema_version"] = version
                self._write_board_json(board)

                # Read works
                status = self.run_json("status")
                self.assertEqual(status["project"], "SchemaTest")

                # Write mutation preserves original schema_version on disk (no downgrade)
                self.run_cli(
                    "request", "create",
                    "--from", "developer",
                    "--kind", "tech-debt",
                    "--title", f"Mutation under {version}",
                )
                reloaded = json.loads(self._board_path().read_text(encoding="utf-8"))
                # ADR-003 §2.1(4): an older minor (1.0) is lazily stamped to the CLI schema on write;
                # a newer minor is preserved (never downgraded).
                expected = "1.1" if version == "1.0" else version
                self.assertEqual(reloaded["schema_version"], expected)

                # Audit passes; a newer minor than the CLI produces a forward-compatibility warning
                audit = self.run_json("audit")
                self.assertTrue(audit["ok"])
                self.assertEqual(audit["schema_version"], expected)
                minor_warnings = [w for w in audit["warnings"] if "schema_version" in w]
                if version == "1.0":
                    self.assertEqual(minor_warnings, [])
                else:
                    self.assertEqual(len(minor_warnings), 1)
                    self.assertIn(version, minor_warnings[0])

    def test_incompatible_major_versions_rejected(self) -> None:
        board = self._init_and_load_raw()
        board_path = self._board_path()
        for bad_ver in ("2.0", "2.1.0", "0.9", "0.0"):
            with self.subTest(schema_version=bad_ver):
                payload = dict(board, schema_version=bad_ver)
                self._write_board_json(payload)
                self._assert_board_error_cli(("status",), str(board_path), bad_ver, "1.1", "incompatible")
                self._assert_board_error_cli(("init", "--project", "OverwriteAttempt"), str(board_path), bad_ver)

    def test_missing_or_malformed_schema_version_rejected(self) -> None:
        board = self._init_and_load_raw()
        board_path = self._board_path()

        # Missing schema_version key
        missing = dict(board)
        del missing["schema_version"]
        self._write_board_json(missing)
        self._assert_board_error_cli(("status",), str(board_path), "schema_version")

        # Non-string and malformed schema_version values
        bad_values: list[object] = [
            None,
            1.0,
            1,
            True,
            [],
            {},
            "",
            "v1.0",
            "1",
            "1.",
            "01.0",
            "1.01",
            "1.0-alpha",
            " 1.0 ",
            "1.0\n",
            "1\u0662.0",
            "\u0661.0",
        ]
        for bad_val in bad_values:
            with self.subTest(schema_version=bad_val):
                payload = dict(board, schema_version=bad_val)
                self._write_board_json(payload)
                self._assert_board_error_cli(("status",), str(board_path), "schema_version")

    def test_missing_and_wrong_typed_required_top_level_keys_rejected(self) -> None:
        board = self._init_and_load_raw()
        board_path = self._board_path()

        required_non_version_keys = (
            "project",
            "config",
            "counters",
            "tickets",
            "requests",
            "adrs",
            "reviews",
            "qa_runs",
            "messages",
        )
        for key in required_non_version_keys:
            with self.subTest(missing_key=key):
                payload = dict(board)
                del payload[key]
                self._write_board_json(payload)
                self._assert_board_error_cli(("status",), str(board_path), key, "missing")

        wrong_types: list[tuple[str, object, str]] = [
            ("project", 123, "string"),
            ("config", [], "object"),
            ("counters", "bad", "object"),
            ("tickets", {}, "array"),
            ("requests", "none", "array"),
            ("adrs", 42, "array"),
            ("reviews", False, "array"),
            ("qa_runs", {}, "array"),
            ("messages", None, "array"),
        ]
        for field, bad_value, expected_json_type in wrong_types:
            with self.subTest(field=field, bad_value=bad_value):
                payload = dict(board)
                payload[field] = bad_value
                self._write_board_json(payload)
                self._assert_board_error_cli(("status",), str(board_path), field, expected_json_type)

    def test_non_destructive_failure_and_clean_lock_release(self) -> None:
        import fcntl
        import os

        self.run_cli("init", "--project", "NonDestructive")
        board_path = self._board_path()
        dash_path = self._dashboard_path()
        sdir = self.root / ".agent-team"

        orig_dashboard_bytes = dash_path.read_bytes()

        failure_payloads = [
            b'{"schema_version": "1.0", "tickets": [',
            b"\xff\xfe\x00\x80",
            json.dumps({**json.loads(board_path.read_text(encoding="utf-8")), "schema_version": "2.0"}).encode("utf-8"),
        ]
        write_cmds = [
            ("request", "create", "--from", "developer", "--kind", "bug", "--title", "Should not mutate"),
            ("ticket", "create", "--actor", "pm", "--title", "Should not mutate"),
            ("init", "--project", "ShouldNotOverwrite"),
            ("render",),
        ]

        for raw_bytes in failure_payloads:
            board_path.write_bytes(raw_bytes)
            for cmd in write_cmds:
                with self.subTest(cmd=cmd, payload_prefix=raw_bytes[:24]):
                    self._assert_board_error_cli(cmd, str(board_path))
                    self.assertEqual(board_path.read_bytes(), raw_bytes)
                    self.assertEqual(dash_path.read_bytes(), orig_dashboard_bytes)
                    tmp_files = [p for p in sdir.iterdir() if p.name.endswith(".tmp")]
                    self.assertEqual(tmp_files, [], f"Unexpected leftover .tmp files: {tmp_files}")

                    # Verify .lock is not left held
                    lock_fd = os.open(str(self._lock_path()), os.O_CREAT | os.O_RDWR, 0o600)
                    try:
                        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    finally:
                        fcntl.flock(lock_fd, fcntl.LOCK_UN)
                        os.close(lock_fd)

    def test_cmd_audit_deep_structural_checks(self) -> None:
        base_board = self._init_and_load_raw()

        # (a) config.max_cycles missing, 0, non-int, bool
        for bad_cfg in ({}, {"max_cycles": 0}, {"max_cycles": -2}, {"max_cycles": "three"}, {"max_cycles": True}):
            with self.subTest(config=bad_cfg):
                payload = dict(base_board, config=bad_cfg)
                self._write_board_json(payload)
                proc = self.run_cli("audit", "--json", expect_ok=False)
                self.assertEqual(proc.returncode, 1)
                report = json.loads(proc.stdout)
                self.assertFalse(report["ok"])
                self.assertEqual(report["schema_version"], "1.1")
                self.assertTrue(any("max_cycles" in e for e in report["errors"]), report["errors"])

        # (b) counters negative, bool, or non-int
        for bad_counters in ({"ticket": -1}, {"ticket": True}, {"ticket": "0"}):
            with self.subTest(counters=bad_counters):
                payload = dict(base_board, counters=bad_counters)
                self._write_board_json(payload)
                proc = self.run_cli("audit", "--json", expect_ok=False)
                self.assertEqual(proc.returncode, 1)
                report = json.loads(proc.stdout)
                self.assertFalse(report["ok"])
                self.assertTrue(any("counters.ticket" in e for e in report["errors"]), report["errors"])

        # (c) malformed collection elements across all collections (no unhandled KeyError/TypeError)
        malformed_board = dict(base_board)
        malformed_board["tickets"] = ["not-a-dict", {}, {"id": ""}, {"id": "TKT-999", "status": "done", "requires_code": True}]
        malformed_board["requests"] = ["bad-req", {"id": "   "}]
        malformed_board["adrs"] = [{"id": 123}]
        malformed_board["reviews"] = ["bad-review"]
        malformed_board["qa_runs"] = [None]
        malformed_board["messages"] = [42]
        self._write_board_json(malformed_board)

        proc = self.run_cli("audit", "--json", expect_ok=False)
        self.assertEqual(proc.returncode, 1)
        self.assertNotIn("Traceback", proc.stderr)
        report = json.loads(proc.stdout)
        self.assertFalse(report["ok"])
        self.assertEqual(report["schema_version"], "1.1")
        for coll in ("tickets[0]", "tickets[1]", "tickets[2]", "requests[0]", "requests[1]", "adrs[0]", "reviews[0]", "qa_runs[0]", "messages[0]"):
            self.assertTrue(any(coll in e for e in report["errors"]), f"Missing error for {coll}: {report['errors']}")

    def test_cmd_audit_malformed_nested_ticket_fields_and_revision_gates(self) -> None:
        base_board = self._init_and_load_raw()

        # 1. Malformed nested fields inside valid-ID tickets must never crash with TypeError
        nested_bad = dict(base_board)
        nested_bad["tickets"] = [
            {
                "id": "TKT-001",
                "status": "done",
                "requires_code": True,
                "code_revision": 1,
                "blocked_by": [{"bad": 1}, ["nested"], None, 42],
                "adr_ids": [{"bad": 2}, None, 99],
                "history": [
                    {"status": "done", "note": 123},
                    {"status": "done", "note": True},
                ],
                "escalation_required": False,
            },
            {
                "id": "TKT-002",
                "status": ["unhashable_status"],
                "requires_code": False,
                "blocked_by": [],
                "adr_ids": [],
                "escalation_required": True,
            },
            {
                "id": "TKT-003",
                "status": {"unhashable": True},
                "requires_code": False,
                "blocked_by": [],
                "adr_ids": [],
                "escalation_required": True,
            },
        ]
        self._write_board_json(nested_bad)
        proc = self.run_cli("audit", "--json", expect_ok=False)
        self.assertEqual(proc.returncode, 1)
        self.assertNotIn("Traceback", proc.stderr)
        report = json.loads(proc.stdout)
        self.assertFalse(report["ok"])
        self.assertTrue(any("blocked_by[0]" in e for e in report["errors"]), report["errors"])
        self.assertTrue(any("adr_ids[0]" in e for e in report["errors"]), report["errors"])

        # 2. Done code ticket with code_revision=None or True must NOT bypass audit gate
        for bad_rev in (None, True, False, 0, -1, "1"):
            with self.subTest(bad_code_revision=bad_rev):
                bypass_board = dict(base_board)
                bypass_board["tickets"] = [
                    {
                        "id": "TKT-001",
                        "status": "done",
                        "requires_code": True,
                        "code_revision": bad_rev,
                        "blocked_by": [],
                        "adr_ids": [],
                        "history": [],
                    }
                ]
                bypass_board["reviews"] = [
                    {
                        "id": "REV-001",
                        "ticket_id": "TKT-001",
                        "code_revision": 1,
                        "verdict": "approve",
                    }
                ]
                bypass_board["qa_runs"] = [
                    {
                        "id": "QA-001",
                        "ticket_id": "TKT-001",
                        "code_revision": 1,
                        "verdict": "pass",
                    }
                ]
                self._write_board_json(bypass_board)
                proc = self.run_cli("audit", "--json", expect_ok=False)
                self.assertEqual(proc.returncode, 1)
                self.assertNotIn("Traceback", proc.stderr)
                report = json.loads(proc.stdout)
                self.assertFalse(report["ok"])
                self.assertTrue(
                    any("code_revision" in e for e in report["errors"]),
                    f"Expected code_revision error for {bad_rev!r}, got: {report['errors']}",
                )

    def test_extra_forward_compatible_keys_and_minimal_valid_board(self) -> None:
        # 1. Extra forward-compatible keys on a 1.1 board survive mutations
        board = self._init_and_load_raw()
        board["schema_version"] = "1.1"
        board["extensions"] = {"foo": "bar", "nested": [1, 2, 3]}
        self._write_board_json(board)

        self.run_cli("request", "create", "--from", "architect", "--kind", "feature", "--title", "Keep extensions")
        reloaded = json.loads(self._board_path().read_text(encoding="utf-8"))
        self.assertEqual(reloaded["schema_version"], "1.1")
        self.assertEqual(reloaded["extensions"], {"foo": "bar", "nested": [1, 2, 3]})

        # 2. Minimal valid 1.0 board (no updated_at, empty config) works with status and render
        minimal = {
            "schema_version": "1.0",
            "project": "MinimalBoard",
            "config": {},
            "counters": {},
            "tickets": [],
            "requests": [],
            "adrs": [],
            "reviews": [],
            "qa_runs": [],
            "messages": [],
        }
        self._write_board_json(minimal)
        status = self.run_json("status")
        self.assertEqual(status["project"], "MinimalBoard")
        self.assertEqual(status["updated_at"], "")
        self.run_cli("render")
        self.assertIn("MinimalBoard", self._dashboard_path().read_text(encoding="utf-8"))

    def test_direct_helper_contracts(self) -> None:
        import fcntl
        import importlib.util
        import os

        spec = importlib.util.spec_from_file_location("team_board_under_test", SCRIPT)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        # parse_schema_version valid cases
        self.assertEqual(mod.parse_schema_version("1.0"), (1, 0))
        self.assertEqual(mod.parse_schema_version("1.2"), (1, 2))
        self.assertEqual(mod.parse_schema_version("1.2.3"), (1, 2))
        self.assertEqual(mod.parse_schema_version("0.0.0"), (0, 0))

        # parse_schema_version invalid cases (including non-ASCII Unicode digits)
        for bad in (None, 1, 1.0, True, "", "v1.0", "1", "1.", "01.0", "1.0-alpha", " 1.0 ", "1.0\n", "1\u0662.0", "\u0661.0"):
            with self.assertRaises(mod.BoardError):
                mod.parse_schema_version(bad, source=Path("/tmp/board.json"))

        # validate_board_data returns data unmodified and preserves schema_version & extra keys
        payload = {
            "schema_version": "1.5.2",
            "project": "DirectTest",
            "config": {"max_cycles": 3},
            "counters": {},
            "tickets": [],
            "requests": [],
            "adrs": [],
            "reviews": [],
            "qa_runs": [],
            "messages": [],
            "future_flag": True,
        }
        validated = mod.validate_board_data(payload)
        self.assertIs(validated, payload)
        self.assertEqual(validated["schema_version"], "1.5.2")
        self.assertTrue(validated["future_flag"])

        # latest_review_for / latest_qa_for must never match bool against int revision
        rev_board = {
            "reviews": [
                {"id": "REV-001", "ticket_id": "TKT-001", "code_revision": 1, "verdict": "approve"},
                {"id": "REV-002", "ticket_id": "TKT-002", "code_revision": True, "verdict": "approve"},
            ],
            "qa_runs": [
                {"id": "QA-001", "ticket_id": "TKT-001", "code_revision": 1, "verdict": "pass"},
                {"id": "QA-002", "ticket_id": "TKT-002", "code_revision": True, "verdict": "pass"},
            ],
        }
        self.assertIsNone(mod.latest_review_for(rev_board, "TKT-001", True))
        self.assertIsNone(mod.latest_review_for(rev_board, "TKT-002", 1))
        self.assertIsNotNone(mod.latest_review_for(rev_board, "TKT-001", 1))
        self.assertIsNone(mod.latest_qa_for(rev_board, "TKT-001", True))
        self.assertIsNone(mod.latest_qa_for(rev_board, "TKT-002", 1))
        self.assertIsNotNone(mod.latest_qa_for(rev_board, "TKT-001", 1))

        # load_and_validate_board raises BoardError on OSError (e.g. directory path)
        with self.assertRaises(mod.BoardError) as ctx:
            mod.load_and_validate_board(self.root)
        self.assertIn(str(self.root), str(ctx.exception))

        # In-process lock release proof: locked_board() and load_board_readonly() must
        # release .lock in finally: even within the same process after BoardError
        self.run_cli("init", "--project", "InProcessLockTest")
        self._board_path().write_text('{"schema_version": "1.0", "tickets": [', encoding="utf-8")

        with self.assertRaises(mod.BoardError):
            with mod.locked_board(self.root):
                pass
        lock_fd = os.open(str(self._lock_path()), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
            os.close(lock_fd)

        with self.assertRaises(mod.BoardError):
            mod.load_board_readonly(self.root)
        lock_fd = os.open(str(self._lock_path()), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
            os.close(lock_fd)

    # ------------------------------------------------------------------
    # TKT-002: Markdown Sanitization & O(N) Render/Query Scans
    # ------------------------------------------------------------------

    @staticmethod
    def _load_module():
        import importlib.util

        spec = importlib.util.spec_from_file_location("team_board_under_test", SCRIPT)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    @staticmethod
    def _split_gfm_row(line: str) -> list[str]:
        """Split a GFM Markdown table row on unescaped pipes (honoring backslash runs)."""
        assert line.startswith("|") and line.endswith("|"), f"Not a table row: {line!r}"
        inner = line[1:-1]
        cells: list[str] = []
        buf: list[str] = []
        backslashes = 0
        for ch in inner:
            if ch == "\\":
                backslashes += 1
                buf.append(ch)
            elif ch == "|":
                if backslashes % 2 == 0:
                    cells.append("".join(buf).strip())
                    buf = []
                else:
                    buf.append(ch)
                backslashes = 0
            else:
                backslashes = 0
                buf.append(ch)
        cells.append("".join(buf).strip())
        return cells

    def test_markdown_sanitization_helpers_pipes_newlines_and_backticks(self) -> None:
        mod = self._load_module()

        self.assertEqual(mod.sanitize_md_cell(None), "")
        self.assertEqual(mod.sanitize_md_cell("plain text"), "plain text")
        self.assertEqual(mod.sanitize_md_cell("A | B | C"), r"A \| B \| C")
        self.assertEqual(mod.sanitize_md_cell("a|b"), r"a\|b")
        # Preceding backslash before pipe must keep an odd number of backslashes before '|'
        self.assertEqual(mod.sanitize_md_cell(r"a\|b"), r"a\\\|b")
        self.assertEqual(mod.sanitize_md_cell(r"a\\|b"), r"a\\\\\|b")
        # Backslash without pipe is left intact
        self.assertEqual(mod.sanitize_md_cell(r"C:\path\file.txt"), r"C:\path\file.txt")
        # Line breaks collapsed to single spaces
        self.assertEqual(mod.sanitize_md_cell("line1\nline2"), "line1 line2")
        self.assertEqual(mod.sanitize_md_cell("line1\r\nline2"), "line1 line2")
        self.assertEqual(mod.sanitize_md_cell("line1\rline2"), "line1 line2")
        self.assertEqual(mod.sanitize_md_cell("line1\r\n\nline2\rline3"), "line1 line2 line3")

        # Inline code span formatting
        self.assertEqual(mod.format_md_code(""), "")
        self.assertEqual(mod.format_md_code("TKT-001"), "`TKT-001`")
        self.assertEqual(mod.format_md_code("a`b"), "``a`b``")
        self.assertEqual(mod.format_md_code("a``b"), "```a``b```")
        self.assertEqual(mod.format_md_code("`edge`"), "`` `edge` ``")
        self.assertEqual(mod.format_md_code(" padded "), "`  padded  `")
        self.assertEqual(mod.format_md_code(" "), "` `")
        self.assertEqual(mod.format_md_code("dir/a|b`c\r\nd"), r"``dir/a\|b`c d``")

    def test_render_dashboard_sanitizes_all_interpolated_fields(self) -> None:
        self.run_cli("init", "--project", "Proj | Name\r\nLine2", "--max-cycles", "1")

        # Create ticket with pipes, newlines, and backticks, then escalate it so it renders in Escalations + Tickets
        tkt = self.run_json(
            "ticket", "create",
            "--actor", "pm",
            "--title", "Fix `parser` | edge\r\ncase\npart3\rpart4",
            "--type", "bug",
            "--arch-required", "false",
            "--ac", "Valid GFM table",
        )
        self.run_cli("ticket", "transition", "--actor", "developer", tkt["id"], "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", tkt["id"], "--to", "in_review")
        self.run_cli(
            "review", "submit",
            "--actor", "code-reviewer",
            tkt["id"],
            "--verdict", "request_changes",
            "--summary", "Triggers escalation at max_cycles=1",
        )

        # Request with pipes, newlines, and backticks
        self.run_cli(
            "request", "create",
            "--from", "qa",
            "--kind", "bug",
            "--title", "Req | with `ticks`\r\nand\nnewlines",
        )

        # ADR with pipes, newlines, and backticks in both title and file path.
        # ADR-005 §2.9 rejects control chars on `adr create --file`, so inject the legacy `\n`
        # into board.json before calling `render` to keep verifying dashboard sanitization.
        adr = self.run_json(
            "adr", "create",
            "--actor", "architect",
            "--title", "ADR | Title\nWith `Code`",
            "--file", "specs/ADR|001`weird`name.md",
            "--ticket", tkt["id"],
        )
        raw_board = json.loads(self._board_path().read_text(encoding="utf-8"))
        raw_board["adrs"][0]["file"] = "specs/ADR|001`weird`\nname.md"
        self._write_board_json(raw_board)
        self.assertEqual(adr["id"], "ADR-001")

        # Handoff message with pipes, newlines, and backticks
        self.run_cli(
            "message", "log",
            "--from", "developer",
            "--to", "coordinator",
            "--intent", "handoff",
            "--ticket", tkt["id"],
            "--summary", "Done | part1\r\npart2\rpart3 `ok`",
        )

        self.run_cli("render")
        dashboard = self._dashboard_path().read_text(encoding="utf-8")
        lines = dashboard.splitlines()

        # Project header stays single-line with escaped pipe & collapsed newline
        self.assertEqual(lines[0], r"# Agent Team Board — Proj \| Name Line2")

        # Escalation bullet stays single-line with escaped pipe & collapsed newlines
        esc_lines = [ln for ln in lines if ln.startswith("- **TKT-001**")]
        self.assertEqual(len(esc_lines), 1)
        self.assertIn(r"Fix `parser` \| edge case part3 part4", esc_lines[0])

        # Verify every table section has strictly consistent column counts on all rows
        expected_cols_by_section = {
            "## Tickets": 9,
            "## PM Request Inbox": 7,
            "## Architecture Decisions & API Specs (ADRs)": 5,
            "## Recent Inter-Agent Handoffs (Last 15)": 6,
        }
        seen_data_rows = {sec: 0 for sec in expected_cols_by_section}
        current_section: str | None = None
        for ln in lines:
            if ln.startswith("## "):
                current_section = ln
                continue
            if current_section in expected_cols_by_section and ln.startswith("|"):
                cells = self._split_gfm_row(ln)
                self.assertEqual(
                    len(cells),
                    expected_cols_by_section[current_section],
                    f"Broken GFM table row in {current_section}: {ln!r} -> {cells}",
                )
                if not ln.startswith("| ID ") and not ln.startswith("| :---"):
                    seen_data_rows[current_section] += 1

        for sec, count in seen_data_rows.items():
            self.assertEqual(count, 1, f"Expected 1 data row in {sec}, got {count}")

        # Verify ADR file path with backticks & pipe & newline is safely double-backtick wrapped
        self.assertIn(r"``specs/ADR\|001`weird` name.md``", dashboard)
        # Verify handoff message summary is sanitized
        self.assertIn(r"Done \| part1 part2 part3 `ok`", dashboard)

    def test_render_dashboard_preindexed_reviews_qa_equivalence_and_scale(self) -> None:
        import time

        mod = self._load_module()
        board = mod.default_board("RenderEquivTest")
        board["tickets"] = [
            {
                "id": "TKT-001", "title": "Code rev0", "type": "feature", "priority": "P1",
                "status": "ready", "requires_code": True, "code_revision": 0,
                "owner": None, "review_cycles": 0, "qa_cycles": 0, "escalation_required": False,
            },
            {
                "id": "TKT-002", "title": "Non-code rev0", "type": "architecture", "priority": "P1",
                "status": "ready", "requires_code": False, "code_revision": 0,
                "owner": "architect", "review_cycles": 0, "qa_cycles": 0, "escalation_required": False,
            },
            {
                "id": "TKT-003", "title": "Approved and passed r1", "type": "bug", "priority": "P0",
                "status": "qa_passed", "requires_code": True, "code_revision": 1,
                "owner": "pm", "review_cycles": 1, "qa_cycles": 0, "escalation_required": False,
            },
            {
                "id": "TKT-004", "title": "Stale r1 on r2", "type": "bug", "priority": "P2",
                "status": "in_review", "requires_code": True, "code_revision": 2,
                "owner": "code-reviewer", "review_cycles": 1, "qa_cycles": 1, "escalation_required": False,
            },
            {
                "id": "TKT-005", "title": "Bool rev ignored", "type": "chore", "priority": "P3",
                "status": "in_review", "requires_code": True, "code_revision": 1,
                "owner": "code-reviewer", "review_cycles": 0, "qa_cycles": 0, "escalation_required": False,
            },
        ]
        board["reviews"] = [
            "malformed-non-dict",
            {"id": "REV-001", "ticket_id": "TKT-003", "code_revision": 1, "verdict": "request_changes"},
            {"id": "REV-002", "ticket_id": "TKT-003", "code_revision": 1, "verdict": "approve"},
            {"id": "REV-003", "ticket_id": "TKT-004", "code_revision": 1, "verdict": "approve"},
            {"id": "REV-004", "ticket_id": "TKT-005", "code_revision": True, "verdict": "approve"},
        ]
        board["qa_runs"] = [
            None,
            {"id": "QA-001", "ticket_id": "TKT-003", "code_revision": 1, "verdict": "fail"},
            {"id": "QA-002", "ticket_id": "TKT-003", "code_revision": 1, "verdict": "pass"},
            {"id": "QA-003", "ticket_id": "TKT-004", "code_revision": 1, "verdict": "pass"},
            {"id": "QA-004", "ticket_id": "TKT-005", "code_revision": True, "verdict": "pass"},
        ]

        rendered = mod.render_dashboard(board)
        row_by_id: dict[str, list[str]] = {}
        for ln in rendered.splitlines():
            if ln.startswith("| `TKT-"):
                cells = self._split_gfm_row(ln)
                row_by_id[cells[0].strip("`")] = cells

        # Columns: 0=ID, 1=Priority, 2=Type, 3=Status, 4=Rev, 5=Review, 6=QA, 7=Owner, 8=Title
        self.assertEqual((row_by_id["TKT-001"][5], row_by_id["TKT-001"][6]), ("—", "—"))
        self.assertEqual((row_by_id["TKT-002"][5], row_by_id["TKT-002"][6]), ("N/A", "N/A"))
        self.assertEqual((row_by_id["TKT-003"][5], row_by_id["TKT-003"][6]), ("APPROVE", "PASS"))
        self.assertEqual((row_by_id["TKT-004"][5], row_by_id["TKT-004"][6]), ("—", "—"))
        self.assertEqual((row_by_id["TKT-005"][5], row_by_id["TKT-005"][6]), ("—", "—"))

        # Large-board O(T + R + Q) sanity check (500 tickets, 1000 reviews, 1000 QA runs)
        large = mod.default_board("ScaleTest")
        n_tickets = 500
        for i in range(1, n_tickets + 1):
            tid = f"TKT-{i:04d}"
            large["tickets"].append({
                "id": tid, "title": f"Ticket {i}", "type": "chore", "priority": "P2",
                "status": "done", "requires_code": True, "code_revision": 2,
                "owner": "pm", "review_cycles": 1, "qa_cycles": 0, "escalation_required": False,
                "blocked_by": [f"TKT-{i - 1:04d}"] if i > 1 else [],
            })
            large["reviews"].append({"id": f"REV-{i:04d}A", "ticket_id": tid, "code_revision": 1, "verdict": "request_changes"})
            large["reviews"].append({"id": f"REV-{i:04d}B", "ticket_id": tid, "code_revision": 2, "verdict": "approve"})
            large["qa_runs"].append({"id": f"QA-{i:04d}A", "ticket_id": tid, "code_revision": 1, "verdict": "fail"})
            large["qa_runs"].append({"id": f"QA-{i:04d}B", "ticket_id": tid, "code_revision": 2, "verdict": "pass"})

        t0 = time.monotonic()
        md = mod.render_dashboard(large)
        elapsed = time.monotonic() - t0
        self.assertLess(elapsed, 2.0, f"render_dashboard took too long on 500 tickets: {elapsed:.3f}s")
        self.assertIn("| `TKT-0500` | P2 | chore | `done` | r2 | APPROVE | PASS | `pm` | Ticket 500 |", md)

    def test_unresolved_blockers_optional_map_and_list_next_equivalence(self) -> None:
        mod = self._load_module()
        board = mod.default_board("BlockerMapTest")
        t1 = {"id": "TKT-001", "status": "done", "blocked_by": []}
        t2 = {"id": "TKT-002", "status": "in_progress", "blocked_by": []}
        t3 = {"id": "TKT-003", "status": "ready", "blocked_by": ["TKT-001", "TKT-002", "TKT-999"]}
        board["tickets"] = [t1, t2, t3]

        # Backward-compatible 2-argument call
        self.assertEqual(mod.unresolved_blockers(board, t3), ["TKT-002", "TKT-999"])
        # Prebuilt map 3-argument call returns identical result
        by_id = {t["id"]: t for t in board["tickets"]}
        self.assertEqual(mod.unresolved_blockers(board, t3, tickets_by_id=by_id), ["TKT-002", "TKT-999"])
        # Explicitly empty prebuilt map is respected (not ignored via falsiness)
        self.assertEqual(mod.unresolved_blockers(board, t3, tickets_by_id={}), ["TKT-001", "TKT-002", "TKT-999"])

        # CLI verification: `ticket list` with status filter still resolves blockers outside filter, and `ticket next` excludes blocked
        self.run_cli("init", "--project", "ListNextTest")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Dep", "--type", "chore", "--arch-required", "false", "--requires-code", "false", "--ac", "Done")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Blocked", "--type", "chore", "--arch-required", "false", "--blocked-by", "TKT-001", "--ac", "Unblocked")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")

        # TKT-002 is `ready`, TKT-001 is `in_progress`; filtering `--status ready` must still report TKT-001 as blocker
        listed = self.run_cli("ticket", "list", "--status", "ready").stdout
        self.assertIn("TKT-002", listed)
        self.assertIn("[blocked by TKT-001]", listed)

        # `ticket next --role developer` must return TKT-001 (in_progress) and exclude blocked TKT-002
        nxt = self.run_json("ticket", "next", "--role", "developer")
        self.assertEqual([t["id"] for t in nxt], ["TKT-001"])

        # Once TKT-001 is done, TKT-002 becomes unblocked in both `ticket list` and `ticket next`
        self.run_cli("ticket", "transition", "--actor", "pm", "TKT-001", "--to", "done")
        listed_after = self.run_cli("ticket", "list", "--status", "ready").stdout
        self.assertIn("TKT-002", listed_after)
        self.assertNotIn("[blocked by", listed_after)
        nxt_after = self.run_json("ticket", "next", "--role", "developer")
        self.assertEqual([t["id"] for t in nxt_after], ["TKT-002"])

    # ------------------------------------------------------------------
    # TKT-003: --max-cycles Validation & Re-init Preservation
    # ------------------------------------------------------------------

    def test_init_max_cycles_validation_fresh_and_existing_non_destructive(self) -> None:
        mod = self._load_module()

        # 1. Fresh workspace: 0 and negative values rejected with exit code 2 without creating .agent-team/
        for bad in ("0", "-1", "-42"):
            with self.subTest(fresh_bad_max_cycles=bad):
                self._assert_board_error_cli(("init", "--project", "BadFresh", "--max-cycles", bad), "max-cycles")
                self.assertFalse((self.root / ".agent-team").exists(), f".agent-team should not be created for --max-cycles {bad}")

        # 2. Existing workspace: invalid values rejected without mutating board.json or BOARD.md byte-for-byte
        self.run_cli("init", "--project", "KeepIntact", "--max-cycles", "5")
        board_path = self._board_path()
        dash_path = self._dashboard_path()
        orig_board_bytes = board_path.read_bytes()
        orig_dash_bytes = dash_path.read_bytes()

        for args in (
            ("init", "--max-cycles", "0"),
            ("init", "--max-cycles", "-1"),
            ("init", "--project", "ShouldNotMutate", "--max-cycles", "0"),
            ("init", "--project", "ShouldNotMutate", "--max-cycles", "-7"),
        ):
            with self.subTest(existing_invalid_args=args):
                self._assert_board_error_cli(args, "max-cycles")
                self.assertEqual(board_path.read_bytes(), orig_board_bytes)
                self.assertEqual(dash_path.read_bytes(), orig_dash_bytes)

        # 3. Direct helper validation rejects 0, negatives, booleans, and non-ints
        for bad_val in (0, -1, -100, True, False, "3", 1.5, None):
            with self.subTest(direct_bad_val=bad_val):
                with self.assertRaises(mod.BoardError):
                    mod.validate_max_cycles(bad_val)
                with self.assertRaises(mod.BoardError):
                    mod.default_board("InvalidBoard", max_cycles=bad_val)

        # Direct locked_board(create_if_missing=True, max_cycles=0) does not create .agent-team/
        fresh_dir = self.root / "fresh_direct"
        fresh_dir.mkdir()
        with self.assertRaises(mod.BoardError):
            with mod.locked_board(fresh_dir, create_if_missing=True, max_cycles=0):
                pass
        self.assertFalse((fresh_dir / ".agent-team").exists())

    def test_init_max_cycles_default_preservation_and_override(self) -> None:
        # 1. Fresh init without --max-cycles defaults to 3
        fresh_root = self.root / "fresh_default"
        fresh_root.mkdir()
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(fresh_root), "init", "--project", "DefaultProj", "--json"],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        res = json.loads(proc.stdout)
        self.assertTrue(res["initialized"])
        self.assertEqual(res["max_cycles"], 3)
        disk_default = json.loads((fresh_root / ".agent-team" / "board.json").read_text(encoding="utf-8"))
        self.assertEqual(disk_default["config"]["max_cycles"], 3)

        # 2. Fresh init with custom --max-cycles 5
        init5 = self.run_json("init", "--project", "CustomProj", "--max-cycles", "5")
        self.assertTrue(init5["initialized"])
        self.assertEqual(init5["max_cycles"], 5)

        # 3. Re-init without --max-cycles preserves custom max_cycles=5
        reinit_plain = self.run_json("init")
        self.assertFalse(reinit_plain["initialized"])
        self.assertEqual(reinit_plain["project"], "CustomProj")
        self.assertEqual(reinit_plain["max_cycles"], 5)
        self.assertEqual(json.loads(self._board_path().read_text(encoding="utf-8"))["config"]["max_cycles"], 5)

        # 4. Re-init with --project only preserves custom max_cycles=5
        reinit_rename = self.run_json("init", "--project", "RenamedProj")
        self.assertFalse(reinit_rename["initialized"])
        self.assertEqual(reinit_rename["project"], "RenamedProj")
        self.assertEqual(reinit_rename["max_cycles"], 5)
        self.assertEqual(json.loads(self._board_path().read_text(encoding="utf-8"))["config"]["max_cycles"], 5)
        self.assertIn("Max review/QA cycles before escalation: `5`", self._dashboard_path().read_text(encoding="utf-8"))

        # 5. Explicit --max-cycles N (N >= 1) updates existing board cleanly (including boundary N = 1)
        for new_cycles in (7, 1):
            with self.subTest(override_max_cycles=new_cycles):
                updated = self.run_json("init", "--max-cycles", str(new_cycles))
                self.assertFalse(updated["initialized"])
                self.assertEqual(updated["project"], "RenamedProj")
                self.assertEqual(updated["max_cycles"], new_cycles)
                self.assertEqual(
                    json.loads(self._board_path().read_text(encoding="utf-8"))["config"]["max_cycles"],
                    new_cycles,
                )
                self.assertIn(
                    f"Max review/QA cycles before escalation: `{new_cycles}`",
                    self._dashboard_path().read_text(encoding="utf-8"),
                )


    def test_cmd_audit_preindexed_reviews_qa_parity(self) -> None:
        base_board = self._init_and_load_raw()
        board = dict(base_board)
        board["tickets"] = [
            # 1. Valid done ticket: earlier rejection superseded by latest approve/pass on r2
            {
                "id": "TKT-001", "status": "done", "requires_code": True,
                "code_revision": 2, "blocked_by": [], "adr_ids": [], "history": [],
            },
            # 2. Superseded approval: approve/pass on r1 followed by request_changes/fail on r1
            {
                "id": "TKT-002", "status": "done", "requires_code": True,
                "code_revision": 1, "blocked_by": [], "adr_ids": [], "history": [],
            },
            # 3. Stale approval: approve/pass on r1 while ticket is at r2
            {
                "id": "TKT-003", "status": "done", "requires_code": True,
                "code_revision": 2, "blocked_by": [], "adr_ids": [], "history": [],
            },
            # 4. Missing review and QA records on r1
            {
                "id": "TKT-004", "status": "done", "requires_code": True,
                "code_revision": 1, "blocked_by": [], "adr_ids": [], "history": [],
            },
            # 5. Bool/None code_revision on review/QA records must NOT match integer r1
            {
                "id": "TKT-005", "status": "done", "requires_code": True,
                "code_revision": 1, "blocked_by": [], "adr_ids": [], "history": [],
            },
            # 6. Malformed non-dict entries + dict missing id (still matches latest like latest_review_for)
            {
                "id": "TKT-006", "status": "done", "requires_code": True,
                "code_revision": 1, "blocked_by": [], "adr_ids": [], "history": [],
            },
            # 7. Forced done ticket with rev 0 is allowed without review/QA
            {
                "id": "TKT-007", "status": "done", "requires_code": True,
                "code_revision": 0, "blocked_by": [], "adr_ids": [],
                "history": [{"status": "done", "note": "[FORCED: emergency release]"}],
            },
            # 8. Non-forced done ticket with rev 0 reports invalid code_revision
            {
                "id": "TKT-008", "status": "done", "requires_code": True,
                "code_revision": 0, "blocked_by": [], "adr_ids": [], "history": [],
            },
            # 9. Active ticket with escalation_required emits warning + participates in cycle check
            {
                "id": "TKT-009", "status": "in_progress", "requires_code": True,
                "code_revision": 0, "blocked_by": ["TKT-010"], "adr_ids": [],
                "escalation_required": True, "review_cycles": 3, "qa_cycles": 1,
            },
            {
                "id": "TKT-010", "status": "in_progress", "requires_code": True,
                "code_revision": 0, "blocked_by": ["TKT-009"], "adr_ids": [],
                "escalation_required": False,
            },
        ]
        board["reviews"] = [
            "malformed-non-dict",
            None,
            {"id": "REV-001", "ticket_id": "TKT-001", "code_revision": 2, "verdict": "request_changes"},
            {"id": "REV-002", "ticket_id": "TKT-001", "code_revision": 2, "verdict": "approve"},
            {"id": "REV-003", "ticket_id": "TKT-002", "code_revision": 1, "verdict": "approve"},
            {"id": "REV-004", "ticket_id": "TKT-002", "code_revision": 1, "verdict": "request_changes"},
            {"id": "REV-005", "ticket_id": "TKT-003", "code_revision": 1, "verdict": "approve"},
            {"id": "REV-006", "ticket_id": "TKT-005", "code_revision": True, "verdict": "approve"},
            {"id": "REV-007", "ticket_id": "TKT-005", "code_revision": None, "verdict": "approve"},
            {"ticket_id": "TKT-006", "code_revision": 1, "verdict": "approve"},
            {"id": "REV-BAD-TID", "ticket_id": 123, "code_revision": 1, "verdict": "approve"},
        ]
        board["qa_runs"] = [
            42,
            None,
            {"id": "QA-001", "ticket_id": "TKT-001", "code_revision": 2, "verdict": "fail"},
            {"id": "QA-002", "ticket_id": "TKT-001", "code_revision": 2, "verdict": "pass"},
            {"id": "QA-003", "ticket_id": "TKT-002", "code_revision": 1, "verdict": "pass"},
            {"id": "QA-004", "ticket_id": "TKT-002", "code_revision": 1, "verdict": "fail"},
            {"id": "QA-005", "ticket_id": "TKT-003", "code_revision": 1, "verdict": "pass"},
            {"id": "QA-006", "ticket_id": "TKT-005", "code_revision": True, "verdict": "pass"},
            {"id": "QA-007", "ticket_id": "TKT-005", "code_revision": None, "verdict": "pass"},
            {"ticket_id": "TKT-006", "code_revision": 1, "verdict": "pass"},
            {"id": "QA-BAD-TID", "ticket_id": ["TKT-005"], "code_revision": 1, "verdict": "pass"},
        ]
        self._write_board_json(board)

        proc = self.run_cli("audit", "--json", expect_ok=False)
        self.assertEqual(proc.returncode, 1)
        self.assertNotIn("Traceback", proc.stderr)
        report = json.loads(proc.stdout)
        self.assertFalse(report["ok"])
        errors = report["errors"]
        warnings = report["warnings"]

        # Valid TKT-001, malformed-id-matched TKT-006, and forced TKT-007 produce no gate errors
        for ok_tid in ("TKT-001", "TKT-006", "TKT-007"):
            self.assertFalse(any(e.startswith(f"{ok_tid}:") for e in errors), f"Unexpected error for {ok_tid}: {errors}")

        # Expected errors for TKT-002..TKT-005, TKT-008, malformed review/qa entries, and cycle
        expected_error_substrings = [
            "TKT-002: marked done without Code Reviewer APPROVE on r1",
            "TKT-002: marked done without QA PASS on r1",
            "TKT-003: marked done without Code Reviewer APPROVE on r2",
            "TKT-003: marked done without QA PASS on r2",
            "TKT-004: marked done without Code Reviewer APPROVE on r1",
            "TKT-004: marked done without QA PASS on r1",
            "TKT-005: marked done without Code Reviewer APPROVE on r1",
            "TKT-005: marked done without QA PASS on r1",
            "TKT-008: marked done with invalid code_revision 0 (expected integer >= 1)",
            "reviews[0]: expected object (dict)",
            "reviews[1]: expected object (dict)",
            "reviews[9]: missing or invalid non-empty string 'id'",
            "qa_runs[0]: expected object (dict)",
            "qa_runs[1]: expected object (dict)",
            "qa_runs[9]: missing or invalid non-empty string 'id'",
            "Dependency cycle detected involving",
        ]
        for sub in expected_error_substrings:
            self.assertTrue(any(sub in e for e in errors), f"Missing expected error {sub!r} in {errors}")

        self.assertTrue(
            any("TKT-009: escalation flag active (review_cycles=3, qa_cycles=1)" in w for w in warnings),
            warnings,
        )

    def test_cmd_audit_scale_benchmark_slo(self) -> None:
        import argparse
        import contextlib
        import io
        import time

        mod = self._load_module()
        board = mod.default_board("AuditScaleTest")
        n_tickets = 500
        for i in range(1, n_tickets + 1):
            tid = f"TKT-{i:04d}"
            board["tickets"].append({
                "id": tid, "title": f"Ticket {i}", "type": "chore", "priority": "P2",
                "status": "done", "requires_code": True, "code_revision": 2,
                "owner": "pm", "review_cycles": 1, "qa_cycles": 1, "escalation_required": False,
                "blocked_by": [f"TKT-{i - 1:04d}"] if i > 1 else [],
                "adr_ids": [],
                "history": [],
            })
            board["reviews"].extend([
                {"id": f"REV-{i:04d}A", "ticket_id": tid, "code_revision": 1, "verdict": "request_changes"},
                {"id": f"REV-{i:04d}B", "ticket_id": tid, "code_revision": 1, "verdict": "approve"},
                {"id": f"REV-{i:04d}C", "ticket_id": tid, "code_revision": 2, "verdict": "request_changes"},
                {"id": f"REV-{i:04d}D", "ticket_id": tid, "code_revision": 2, "verdict": "approve"},
            ])
            board["qa_runs"].extend([
                {"id": f"QA-{i:04d}A", "ticket_id": tid, "code_revision": 1, "verdict": "fail"},
                {"id": f"QA-{i:04d}B", "ticket_id": tid, "code_revision": 1, "verdict": "pass"},
                {"id": f"QA-{i:04d}C", "ticket_id": tid, "code_revision": 2, "verdict": "fail"},
                {"id": f"QA-{i:04d}D", "ticket_id": tid, "code_revision": 2, "verdict": "pass"},
            ])
        self.assertEqual(len(board["tickets"]), 500)
        self.assertEqual(len(board["reviews"]), 2000)
        self.assertEqual(len(board["qa_runs"]), 2000)

        self._board_path().parent.mkdir(parents=True, exist_ok=True)
        self._write_board_json(board)
        args = argparse.Namespace(json=True)
        samples_ms: list[float] = []
        last_out = ""
        for _ in range(10):
            buf = io.StringIO()
            t0 = time.perf_counter()
            with contextlib.redirect_stdout(buf):
                mod.cmd_audit(args, self.root)
            samples_ms.append((time.perf_counter() - t0) * 1000.0)
            last_out = buf.getvalue()

        report = json.loads(last_out)
        self.assertTrue(report["ok"], report)
        self.assertEqual(report["errors"], [])
        samples_ms.sort()
        p95_ms = samples_ms[int(0.95 * (len(samples_ms) - 1))]
        self.assertLessEqual(
            p95_ms,
            120.0,
            f"cmd_audit p95 exceeded ADR-002 §6.3 SLO (120 ms): p95={p95_ms:.2f} ms, samples={samples_ms}",
        )

    def test_detect_workspace_root_shares_git_worktree_common_dir(self) -> None:
        mod = self._load_module()
        repo = self.root / "main_repo"
        wt = self.root / "linked_wt"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.com"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
        (repo / "README.md").write_text("hi\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(repo), "add", "README.md"], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
        subprocess.run(["git", "-C", str(repo), "worktree", "add", "-q", "-b", "wt-branch", str(wt)], check=True)

        import os
        old_cwd = os.getcwd()
        env_backup = os.environ.pop("AGENT_TEAM_ROOT", None)
        try:
            os.chdir(wt)
            resolved = mod.detect_workspace_root(None)
            self.assertEqual(resolved, repo.resolve())
        finally:
            os.chdir(old_cwd)
            if env_backup is not None:
                os.environ["AGENT_TEAM_ROOT"] = env_backup
            subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(wt)], check=False)

    def test_worktree_collision_prevention(self) -> None:
        self.run_cli("init", "--project", "WorktreeTest")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Task A", "--arch-required", "false", "--ac", "Done A")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Task B", "--arch-required", "false", "--ac", "Done B")

        wt1 = str(self.root / "wt-a")
        wt2 = str(self.root / "wt-b")
        self.run_cli("ticket", "update", "--actor", "developer", "TKT-001", "--branch", "feat/a", "--worktree-path", wt1, "--base-commit", "abc123")
        self.run_cli("ticket", "update", "--actor", "developer", "TKT-002", "--branch", "feat/b", "--worktree-path", wt1)
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")

        # Starting TKT-002 on the same worktree path MUST fail.
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-002", "--to", "in_progress", expect_ok=False)

        # Assigning a distinct worktree lets TKT-002 proceed in parallel.
        self.run_cli("ticket", "update", "--actor", "developer", "TKT-002", "--worktree-path", wt2)
        t2 = self.run_json("ticket", "transition", "--actor", "developer", "TKT-002", "--to", "in_progress")
        self.assertEqual(t2["status"], "in_progress")

    def test_next_step_deterministic_router(self) -> None:
        self.run_cli("init", "--project", "RouterTest")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Feature X", "--type", "feature", "--arch-required", "true", "--ac", "Works")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Bug Y", "--type", "bug", "--arch-required", "false", "--ac", "Fixed")

        s1 = self.run_json("next-step", "TKT-001")
        self.assertEqual(s1["tier"], "full")
        self.assertEqual(s1["next_role"], "architect")

        s2 = self.run_json("next-step", "TKT-002")
        self.assertEqual(s2["tier"], "trio")
        self.assertEqual(s2["next_role"], "developer")

        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-002", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-002", "--to", "in_review")
        s2_rev = self.run_json("next-step", "TKT-002")
        self.assertEqual(s2_rev["next_role"], "code-reviewer")

    def _ticket_in_review_r2(self) -> None:
        self.run_cli("init", "--project", "RatchetTest")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Bug Z", "--type", "bug", "--arch-required", "false", "--ac", "Fixed")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.run_cli(
            "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes",
            "--summary", "Fix it", "--finding", "MAJOR|a.py:1|bug",
        )
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")

    def test_ratchet_review_fields_stored_listed_and_backward_compatible(self) -> None:
        self._ticket_in_review_r2()
        res = self.run_json(
            "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "approve",
            "--summary", "Prior MAJOR resolved", "--base-revision", "1", "--diff-range", "abc1234..HEAD~0",
        )
        self.assertEqual(res["review"]["base_revision"], 1)
        self.assertEqual(res["review"]["diff_range"], "abc1234..HEAD~0")
        self.assertEqual(res["review"]["code_revision"], 2)

        listed = self.run_json("review", "list", "--ticket", "tkt-001")
        self.assertEqual([r["id"] for r in listed], ["REV-001", "REV-002"])
        # Omitted values remain absent (backward compatible record shape).
        self.assertNotIn("base_revision", listed[0])
        self.assertNotIn("diff_range", listed[0])
        self.assertEqual(listed[1]["base_revision"], 1)
        self.assertEqual(listed[1]["diff_range"], "abc1234..HEAD~0")
        text = self.run_cli("review", "list").stdout
        self.assertIn("base=r1 diff=abc1234..HEAD~0", text)
        self.assertEqual(self.run_json("review", "list", "--ticket", "TKT-999"), [])
        self.assertTrue(self.run_json("audit")["ok"])

    def test_ratchet_review_rejects_bad_diff_range_and_base_revision(self) -> None:
        self._ticket_in_review_r2()
        for bad in ("abc", "a...b", "..b", "a..", "a b..c", "a..b..c", "-x..b", "a..-p", ".a..b", ""):
            proc = self.run_cli(
                "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "approve",
                "--summary", "s", f"--diff-range={bad}", expect_ok=False,
            )
            self.assertEqual(proc.returncode, 2, bad)
            self.assertIn("Invalid --diff-range", proc.stderr, bad)
            self.assertNotIn("Traceback", proc.stderr)
        for bad_base in ("2", "3", "-1"):
            proc = self.run_cli(
                "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "approve",
                "--summary", "s", f"--base-revision={bad_base}", expect_ok=False,
            )
            self.assertIn("Invalid --base-revision", proc.stderr)
        # Nothing was recorded by the rejected submissions.
        self.assertEqual(len(self.run_json("review", "list")), 1)

        mod = self._load_module()
        for good in ("a..b", "aaa4702..HEAD", "origin/main..feat/x", "v1.0..v1.1", "HEAD~2..HEAD"):
            self.assertIsNone(mod.validate_diff_range(good), good)
        self.assertIsNotNone(mod.validate_diff_range(12))

    def test_audit_validates_ratchet_base_revision_and_diff_range(self) -> None:
        self._ticket_in_review_r2()
        self.run_cli(
            "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "approve",
            "--summary", "ok", "--base-revision", "1",
        )
        board_path = self.root / ".agent-team" / "board.json"
        board = json.loads(board_path.read_text(encoding="utf-8"))
        self.assertTrue(self.run_json("audit")["ok"])  # valid: base 1 < rev 2; REV-001 absent base

        cases = [
            (2, None, "base_revision r2 must be < code_revision r2"),
            (5, None, "base_revision r5 must be < code_revision r2"),
            (True, None, "base_revision must be a non-negative integer"),
            ("1", None, "base_revision must be a non-negative integer"),
            (1, "not-a-range", "invalid diff_range"),
        ]
        for base, rng, expected in cases:
            board["reviews"][1]["base_revision"] = base
            if rng is None:
                board["reviews"][1].pop("diff_range", None)
            else:
                board["reviews"][1]["diff_range"] = rng
            board_path.write_text(json.dumps(board), encoding="utf-8")
            proc = self.run_cli("audit", "--json", expect_ok=False)
            report = json.loads(proc.stdout)
            self.assertFalse(report["ok"])
            self.assertTrue(any(expected in e and "REV-002" in e for e in report["errors"]), (base, rng, report))

        # Explicit null values are treated as absent.
        board["reviews"][1]["base_revision"] = None
        board["reviews"][1]["diff_range"] = None
        board_path.write_text(json.dumps(board), encoding="utf-8")
        self.assertTrue(self.run_json("audit")["ok"])

    # ------------------------------------------------------------------
    # TKT-012: metrics [--json]
    # ------------------------------------------------------------------

    @staticmethod
    def _h(ts: str, status: str, event: str = "transition") -> dict:
        return {"timestamp": ts, "actor": "coordinator", "event": event, "status": status, "note": ""}

    def _write_metrics_fixture(self) -> Path:
        self.run_cli("init", "--project", "MetricsTest")
        board_path = self.root / ".agent-team" / "board.json"
        board = json.loads(board_path.read_text(encoding="utf-8"))
        h = self._h
        d1, d2, d3 = "2026-01-01T", "2026-01-02T", "2026-01-03T"

        def tkt(tid: str, status: str, history, **kw) -> dict:
            t = {"id": tid, "title": tid, "type": "bug", "priority": "P1", "status": status,
                 "requires_code": True, "blocked_by": [], "adr_ids": [], "code_revision": 0,
                 "review_cycles": 0, "qa_cycles": 0, "escalation_required": False}
            if history is not None:
                t["history"] = history
            t.update(kw)
            return t

        board["tickets"] = [
            tkt("TKT-001", "done", [
                h(d1 + "00:00:00Z", "ready", "created"), h(d1 + "01:00:00Z", "in_progress"),
                h(d1 + "03:00:00Z", "in_review"), h(d1 + "04:00:00Z", "in_qa", "code_review"),
                h(d1 + "06:00:00Z", "qa_passed", "qa_run"), h(d1 + "10:00:00Z", "done"),
            ], created_at=d1 + "00:00:00Z", code_revision=1),
            tkt("TKT-002", "done", [
                h(d2 + "00:00:00Z", "ready", "created"), h(d2 + "00:30:00Z", "in_progress"),
                h(d2 + "00:45:00Z", "in_progress", "updated"), h(d2 + "01:00:00Z", "in_review"),
                h(d2 + "02:00:00Z", "changes_requested", "code_review"), h(d2 + "02:30:00Z", "in_progress"),
                h(d2 + "03:00:00Z", "in_review"), h(d2 + "03:30:00Z", "in_qa", "code_review"),
                h(d2 + "04:00:00Z", "changes_requested", "qa_run"), h(d2 + "05:00:00Z", "in_review"),
                h(d2 + "05:10:00Z", "in_qa", "code_review"), h(d2 + "05:20:00Z", "qa_passed", "qa_run"),
                h(d2 + "06:00:00Z", "done"),
            ], created_at=d2 + "00:00:00Z", code_revision=3, review_cycles=1, qa_cycles=1),
            tkt("TKT-003", "in_review", [
                h(d3 + "00:00:00Z", "ready", "created"), h(d3 + "01:00:00Z", "in_progress"),
                h(d3 + "02:00:00Z", "in_review"),
            ], created_at=d3 + "00:00:00Z", code_revision=1, escalation_required=True),
            tkt("TKT-004", "done", None),  # missing history + created_at
            tkt("TKT-005", "backlog", [{"timestamp": "garbage", "status": "backlog"}, "not-a-dict"]),
        ]
        board["reviews"] = [
            {"id": "REV-001", "ticket_id": "TKT-001", "code_revision": 1, "verdict": "approve"},
            {"id": "REV-002", "ticket_id": "TKT-002", "code_revision": 1, "verdict": "request_changes"},
            {"id": "REV-003", "ticket_id": "TKT-002", "code_revision": 2, "verdict": "approve"},
            {"id": "REV-004", "ticket_id": "TKT-002", "code_revision": 3, "verdict": "approve"},
        ]
        board["qa_runs"] = [
            {"id": "QA-001", "ticket_id": "TKT-001", "code_revision": 1, "verdict": "pass"},
            {"id": "QA-002", "ticket_id": "TKT-002", "code_revision": 2, "verdict": "fail"},
            {"id": "QA-003", "ticket_id": "TKT-002", "code_revision": 3, "verdict": "pass"},
        ]
        board_path.write_text(json.dumps(board, indent=2), encoding="utf-8")
        return board_path

    def test_metrics_exact_values_from_fixed_timestamps(self) -> None:
        self._write_metrics_fixture()
        m = self.run_json("metrics")
        self.assertEqual(m["tickets_total"], 5)

        lt = m["lead_time"]
        self.assertEqual(lt["per_ticket"], [
            {"id": "TKT-001", "lead_time_seconds": 36000.0},
            {"id": "TKT-002", "lead_time_seconds": 21600.0},
            {"id": "TKT-004", "lead_time_seconds": None},
        ])
        self.assertEqual(
            (lt["count"], lt["mean_seconds"], lt["median_seconds"], lt["min_seconds"], lt["max_seconds"]),
            (2, 28800.0, 28800.0, 21600.0, 36000.0),
        )

        dwell = m["stage_dwell"]
        self.assertEqual(dwell["per_ticket"]["TKT-001"], {
            "ready": 3600.0, "in_progress": 7200.0, "in_review": 3600.0, "in_qa": 7200.0, "qa_passed": 14400.0,
        })
        self.assertEqual(dwell["per_ticket"]["TKT-002"], {
            "ready": 1800.0, "in_progress": 3600.0, "in_review": 6000.0,
            "changes_requested": 5400.0, "in_qa": 2400.0, "qa_passed": 2400.0,
        })
        # Current open stage (in_review) of TKT-003 is excluded.
        self.assertEqual(dwell["per_ticket"]["TKT-003"], {"ready": 3600.0, "in_progress": 3600.0})
        self.assertIsNone(dwell["per_ticket"]["TKT-004"])
        self.assertIsNone(dwell["per_ticket"]["TKT-005"])
        self.assertEqual(dwell["aggregate"], {
            "ready": {"total_seconds": 9000.0, "intervals": 3, "mean_seconds": 3000.0},
            "in_progress": {"total_seconds": 14400.0, "intervals": 4, "mean_seconds": 3600.0},
            "in_review": {"total_seconds": 9600.0, "intervals": 4, "mean_seconds": 2400.0},
            "changes_requested": {"total_seconds": 5400.0, "intervals": 2, "mean_seconds": 2700.0},
            "in_qa": {"total_seconds": 9600.0, "intervals": 3, "mean_seconds": 3200.0},
            "qa_passed": {"total_seconds": 16800.0, "intervals": 2, "mean_seconds": 8400.0},
        })

        self.assertEqual(m["review"], {
            "tickets_reviewed": 2, "first_pass_approved": 1, "first_pass_approval_rate": 0.5,
            "avg_review_cycles": 0.333,
        })
        self.assertEqual(m["qa"], {
            "tickets_tested": 2, "tickets_bounced": 1, "bounce_rate": 0.5, "avg_qa_cycles": 0.333,
        })
        self.assertEqual(m["escalation_count"], 1)
        self.assertEqual(m["wip_by_status"], {"backlog": 1, "in_review": 1})
        self.assertEqual(m["wip_total"], 2)
        self.assertEqual(m["skipped"], {"lead_time": ["TKT-004"], "stage_dwell": ["TKT-004", "TKT-005"]})

        text = self.run_cli("metrics").stdout
        self.assertIn("Lead time (done=2): mean 8.00h, median 8.00h, min 6.00h, max 10.00h", text)
        self.assertIn("Review first-pass approval: 50% (1/2)", text)
        self.assertIn("QA bounce rate: 50% (1/2)", text)
        self.assertIn("WIP by status: backlog=1, in_review=1", text)
        self.assertIn("Skipped (missing history/timestamps): TKT-004, TKT-005", text)

    def test_metrics_is_read_only_and_handles_empty_board(self) -> None:
        board_path = self._write_metrics_fixture()
        dash_path = self.root / ".agent-team" / "BOARD.md"
        before = (board_path.read_bytes(), board_path.stat().st_mtime_ns, dash_path.read_bytes())
        self.run_cli("metrics")
        self.run_cli("metrics", "--json")
        after = (board_path.read_bytes(), board_path.stat().st_mtime_ns, dash_path.read_bytes())
        self.assertEqual(before, after)

        # Fresh/empty board: all aggregates null/zero, no exception.
        empty_root = tempfile.TemporaryDirectory()
        self.addCleanup(empty_root.cleanup)
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", empty_root.name, "init"], capture_output=True, text=True, check=True
        )
        self.assertEqual(proc.returncode, 0)
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", empty_root.name, "metrics", "--json"],
            capture_output=True, text=True, check=True,
        )
        m = json.loads(proc.stdout)
        self.assertEqual(m["tickets_total"], 0)
        self.assertIsNone(m["lead_time"]["mean_seconds"])
        self.assertIsNone(m["review"]["first_pass_approval_rate"])
        self.assertIsNone(m["qa"]["bounce_rate"])
        self.assertEqual((m["wip_total"], m["escalation_count"]), (0, 0))

    # ------------------------------------------------------------------
    # ADR-003 foundation + TKT-009: schema 1.1, routing, route
    # ------------------------------------------------------------------

    def _write_frozen_1_0_board(self) -> Path:
        self.run_cli("init", "--project", "Legacy10")  # creates .agent-team dir/lock
        board_path = self._board_path()
        board_path.write_text(json.dumps(FROZEN_1_0_BOARD, indent=2) + "\n", encoding="utf-8")
        return board_path

    def _snapshot(self, path: Path) -> tuple[bytes, int]:
        return path.read_bytes(), path.stat().st_mtime_ns

    def test_schema_1_1_init_and_lazy_stamp_rules(self) -> None:
        init_board = self._init_and_load_raw()
        self.assertEqual(init_board["schema_version"], "1.1")
        self.assertNotIn("routing", init_board["config"])  # defaults live in code, not materialized
        self.assertNotIn("approval_gates", init_board["config"])

        board_path = self._write_frozen_1_0_board()
        before = self._snapshot(board_path)
        for args in (("next-step", "TKT-001"), ("route",), ("route", "pm"), ("audit",), ("status",), ("ticket", "show", "TKT-001")):
            self.run_cli(*args, "--json")
        self.run_cli("next-step", "TKT-001")
        self.run_cli("route")
        self.assertEqual(self._snapshot(board_path), before, "read paths must not write a 1.0 board")
        self.assertTrue(self.run_json("audit")["ok"])
        self.run_cli("render")
        self.assertEqual(board_path.read_bytes(), before[0])

        # First mutating command stamps 1.1 without transforming any field.
        self.run_cli("request", "create", "--from", "qa", "--kind", "bug", "--title", "stamp me")
        stamped = json.loads(board_path.read_text(encoding="utf-8"))
        self.assertEqual(stamped["schema_version"], "1.1")
        self.assertEqual(stamped["tickets"], FROZEN_1_0_BOARD["tickets"])
        self.assertNotIn("routing", stamped["config"])

        # A newer minor is never downgraded and audit warns.
        stamped["schema_version"] = "1.3"
        self._write_board_json(stamped)
        self.run_cli("request", "create", "--from", "qa", "--kind", "bug", "--title", "keep 1.3")
        self.assertEqual(json.loads(board_path.read_text(encoding="utf-8"))["schema_version"], "1.3")
        audit = self.run_json("audit")
        self.assertTrue(any("1.3" in w for w in audit["warnings"]))

    def test_route_defaults_partial_config_and_text_output(self) -> None:
        self.run_cli("init", "--project", "Routing")
        res = self.run_json("route")
        self.assertEqual(res, {"routing": [
            {"role": "coordinator", "tier": "inherit", "source": "default"},
            {"role": "pm", "tier": "flash", "source": "default"},
            {"role": "architect", "tier": "pro", "source": "default"},
            {"role": "developer", "tier": "inherit", "source": "default"},
            {"role": "code-reviewer", "tier": "pro", "source": "default"},
            {"role": "qa", "tier": "inherit", "source": "default"},
        ]})
        board = json.loads(self._board_path().read_text(encoding="utf-8"))
        board["config"]["routing"] = {"pm": "flash_lite", "qa": "bogus"}  # partial + one invalid entry
        self._write_board_json(board)
        self.assertEqual(self.run_json("route", "pm"), {"role": "pm", "tier": "flash_lite", "source": "config"})
        self.assertEqual(self.run_json("route", "architect"), {"role": "architect", "tier": "pro", "source": "default"})
        self.assertEqual(self.run_json("route", "qa"), {"role": "qa", "tier": "inherit", "source": "default"})
        text = self.run_cli("route").stdout
        self.assertIn("pm: flash_lite (config)", text)
        self.assertIn("architect: pro (default)", text)
        self.assertEqual(self.run_cli("route", "architect").stdout.strip(), "architect: pro (default)")
        self.run_cli("route", "user", expect_ok=False)  # user is never routable

    def test_route_set_authorization_and_validation_leave_board_unchanged(self) -> None:
        self.run_cli("init", "--project", "RoutingSet")
        board_path = self._board_path()
        res = self.run_json("route", "--set", "pm=flash_lite", "--actor", "coordinator")
        self.assertIn({"role": "pm", "tier": "flash_lite", "source": "config"}, res["routing"])
        self.run_cli("route", "--set", "architect=flash", "--set", "qa=pro", "--actor", "user")
        cfg = json.loads(board_path.read_text(encoding="utf-8"))["config"]["routing"]
        self.assertEqual(cfg, {"pm": "flash_lite", "architect": "flash", "qa": "pro"})

        before = self._snapshot(board_path)
        bad_invocations = [
            ("route", "--set", "pm=pro", "--actor", "pm"),
            ("route", "--set", "pm=pro", "--actor", "developer"),
            ("route", "--set", "pm=pro"),
            ("route", "--set", "foo=pro", "--actor", "coordinator"),
            ("route", "--set", "user=pro", "--actor", "coordinator"),
            ("route", "--set", "pm=gpt", "--actor", "coordinator"),
            ("route", "--set", "pm", "--actor", "coordinator"),
            ("route", "--set", "=pro", "--actor", "coordinator"),
            ("route", "--set", "developer=flash", "--set", "pm=nope", "--actor", "user"),
            ("route", "pm", "--set", "pm=pro", "--actor", "user"),
        ]
        for args in bad_invocations:
            with self.subTest(args=args):
                proc = self.run_cli(*args, expect_ok=False)
                self.assertEqual(proc.returncode, 2)
                self.assertNotIn("Traceback", proc.stderr)
                self.assertEqual(self._snapshot(board_path), before)

    def test_audit_flags_invalid_routing_config(self) -> None:
        board = self._init_and_load_raw()
        board["config"]["routing"] = {"pm": "gpt", "intern": "pro", "qa": "flash"}
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertFalse(report["ok"])
        self.assertIn("config.routing.pm: invalid tier 'gpt'", report["errors"])
        self.assertIn("config.routing: unknown role 'intern'", report["errors"])
        self.assertFalse(any("config.routing.qa" in e for e in report["errors"]))
        board["config"]["routing"] = ["pm"]
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertTrue(any(e.startswith("config.routing: expected object") for e in report["errors"]))
        # Runtime still falls back to defaults on a malformed section.
        self.assertEqual(self.run_json("route", "pm")["source"], "default")

    def test_next_step_reports_model_tier_and_keeps_workflow_tier(self) -> None:
        self.run_cli("init", "--project", "NSModel")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Bug", "--type", "bug", "--arch-required", "false", "--ac", "x")
        step = self.run_json("next-step", "TKT-001")
        self.assertEqual(list(step), [
            "ticket_id", "status", "tier", "next_role", "action", "reason", "suggested_command",
            "model_tier", "human_approval_required", "pending_gates",
        ])
        self.assertEqual((step["tier"], step["next_role"], step["model_tier"]), ("trio", "developer", "inherit"))
        self.assertEqual((step["human_approval_required"], step["pending_gates"]), (False, []))
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.assertEqual(self.run_json("next-step", "TKT-001")["model_tier"], "pro")
        self.run_cli("route", "--set", "code-reviewer=flash", "--actor", "user")
        self.assertEqual(self.run_json("next-step", "TKT-001")["model_tier"], "flash")
        text = self.run_cli("next-step", "TKT-001").stdout
        self.assertIn("next_role=code-reviewer action=audit_diff model=flash", text)
        self.assertNotIn("Human approval required", text)

        mod = self._load_module()
        done = {"id": "TKT-9", "status": "done", "type": "bug", "blocked_by": []}
        step = mod.compute_next_step({"tickets": [done], "config": {}}, done)
        self.assertEqual((step["next_role"], step["model_tier"], step["human_approval_required"]), ("none", None, False))

    def test_truncation_helpers(self) -> None:
        mod = self._load_module()
        self.assertEqual(mod.normalize_single_line("  a\r\n\tb\x1b[31m  c\x7f\u2028d  "), "a b c d")
        self.assertEqual(mod.truncate_text("abcdef", 4), "abc\u2026")
        self.assertEqual(mod.truncate_text("abcd", 4), "abcd")
        self.assertEqual(mod.truncate_text("\U0001F600" * 5, 3), "\U0001F600\U0001F600\u2026")
        self.assertEqual(mod.truncate_path("src/very/long/path/file.py", 10), "\u2026h/file.py")
        self.assertEqual(mod.truncate_path("a.py", 10), "a.py")

    # ------------------------------------------------------------------
    # TKT-011: approval gates
    # ------------------------------------------------------------------

    def _gate_ticket(self, ticket_type: str = "bug") -> None:
        self.run_cli("init", "--project", "Gates")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Gate me", "--type", ticket_type,
                     "--arch-required", "false", "--ac", "x")

    def _to_qa_passed(self, tid: str = "TKT-001") -> None:
        self.run_cli("ticket", "transition", "--actor", "developer", tid, "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", tid, "--to", "in_review")
        self.run_cli("review", "submit", "--actor", "code-reviewer", tid, "--verdict", "approve", "--summary", "ok")
        self.run_cli("qa", "submit", "--actor", "qa", tid, "--verdict", "pass", "--summary", "ok")

    def test_gate_tagging_defaults_and_unknown_rejected(self) -> None:
        self._gate_ticket()
        mod = self._load_module()
        self.assertEqual(mod.effective_approval_gates({"config": {}}), {
            "pause": ["schema_migration", "auth_permissions", "breaking_api", "push_to_main", "release_tag"],
            "auto": ["unit_tests", "docs", "chore"],
        })
        board_path = self._board_path()
        before = self._snapshot(board_path)
        for bad in ("nope", "Schema_Migration", "x" * 41, ""):
            with self.subTest(gate=bad):
                proc = self.run_cli("ticket", "update", "--actor", "developer", "TKT-001", "--add-gate", bad, expect_ok=False)
                self.assertEqual(proc.returncode, 2)
                self.assertEqual(self._snapshot(board_path), before)
        self.assertNotIn("gates", json.loads(board_path.read_text())["tickets"][0])  # lazy creation
        for actor in ("pm", "architect", "coordinator", "developer", "qa"):
            self.run_cli("ticket", "update", "--actor", actor, "TKT-001", "--add-gate", "docs")
        t = self.run_json("ticket", "update", "--actor", "architect", "TKT-001", "--add-gate", "schema_migration")
        self.assertEqual(t["gates"], ["docs", "schema_migration"])
        self.assertIn("gate_already_tagged:docs", t["history"][-2]["note"])
        self.assertEqual(t["history"][-1]["note"], "gate+=schema_migration")
        self.run_cli("ticket", "update", "--actor", "user", "TKT-001", "--add-gate", "docs", expect_ok=False)
        self.run_cli("ticket", "update", "--actor", "code-reviewer", "TKT-001", "--add-gate", "docs", expect_ok=False)
        # Partial config: custom pause list, auto falls back to defaults.
        board = json.loads(board_path.read_text())
        board["config"]["approval_gates"] = {"pause": ["db_wipe"]}
        self._write_board_json(board)
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--add-gate", "db_wipe")
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--add-gate", "push_to_main", expect_ok=False)

    def test_next_step_gating_approval_and_done_gate(self) -> None:
        self._gate_ticket()
        self.run_cli("ticket", "update", "--actor", "architect", "TKT-001", "--add-gate", "schema_migration", "--add-gate", "unit_tests")
        step = self.run_json("next-step", "TKT-001")
        self.assertEqual((step["next_role"], step["action"]), ("user", "approve_gates"))
        self.assertTrue(step["human_approval_required"])
        self.assertEqual(step["pending_gates"], ["schema_migration"])
        self.assertIsNone(step["model_tier"])
        self.assertEqual(step["tier"], "trio")
        self.assertEqual(step["suggested_command"], "team_board.py ticket update --actor user TKT-001 --approve-gate schema_migration")
        text = self.run_cli("next-step", "TKT-001").stdout
        self.assertIn("next_role=user action=approve_gates", text)
        self.assertIn("  Human approval required: schema_migration", text)
        self.assertIn("awaiting human approval for schema_migration", " ".join(self.run_json("audit")["warnings"]))
        self.assertIn("\u23f8 schema_migration", self._dashboard_path().read_text(encoding="utf-8"))
        self.assertIn("Awaiting human approval: 1", self.run_cli("status").stdout)
        self.assertEqual(self.run_json("status")["awaiting_human_approval"], 1)

        self._to_qa_passed()
        board_path = self._board_path()
        before = self._snapshot(board_path)
        proc = self.run_cli("ticket", "transition", "--actor", "pm", "TKT-001", "--to", "done", expect_ok=False)
        self.assertIn("unapproved pause gate(s): schema_migration", proc.stderr)
        self.assertIn("--actor user TKT-001 --approve-gate", proc.stderr)
        proc = self.run_cli("ticket", "transition", "--actor", "coordinator", "TKT-001", "--to", "done",
                            "--force", "--reason", "user said ok", expect_ok=False)
        self.assertIn("unapproved pause gate(s)", proc.stderr)
        self.assertEqual(self._snapshot(board_path), before)

        # Approval: non-user rejected; untagged / auto / repeat rejected.
        for actor in ("coordinator", "pm", "developer", "qa", "architect"):
            self.run_cli("ticket", "update", "--actor", actor, "TKT-001", "--approve-gate", "schema_migration", expect_ok=False)
        self.run_cli("ticket", "update", "--actor", "user", "TKT-001", "--approve-gate", "breaking_api", expect_ok=False)
        self.run_cli("ticket", "update", "--actor", "user", "TKT-001", "--approve-gate", "unit_tests", expect_ok=False)
        self.assertEqual(self._snapshot(board_path), before)
        t = self.run_json("ticket", "update", "--actor", "user", "TKT-001", "--approve-gate", "schema_migration")
        self.assertEqual(list(t["gate_approvals"][0]), ["gate", "at", "actor"])
        self.assertEqual((t["gate_approvals"][0]["gate"], t["gate_approvals"][0]["actor"]), ("schema_migration", "user"))
        proc = self.run_cli("ticket", "update", "--actor", "user", "TKT-001", "--approve-gate", "schema_migration", expect_ok=False)
        self.assertIn("already approved at", proc.stderr)

        step = self.run_json("next-step", "TKT-001")
        self.assertEqual((step["next_role"], step["human_approval_required"], step["pending_gates"]), ("pm", False, []))
        self.assertNotIn("\u23f8", self._dashboard_path().read_text(encoding="utf-8"))
        self.assertEqual(self.run_json("status")["awaiting_human_approval"], 0)
        # Auto gate never blocks; done succeeds after approval.
        done = self.run_json("ticket", "transition", "--actor", "pm", "TKT-001", "--to", "done")
        self.assertEqual(done["status"], "done")
        self.assertTrue(self.run_json("audit")["ok"])

    def test_user_restrictions_remove_gate_and_escalation_precedence(self) -> None:
        self._gate_ticket()
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--add-gate", "push_to_main")
        board_path = self._board_path()
        before = self._snapshot(board_path)
        for flags in (("--title", "x"), ("--add-ac", "y"), ("--desc", ""), ("--check-ac", "1"),
                      ("--approve-gate", "push_to_main", "--title", "z")):
            with self.subTest(flags=flags):
                proc = self.run_cli("ticket", "update", "--actor", "user", "TKT-001", *flags, expect_ok=False)
                self.assertIn("user may only approve or remove gates", proc.stderr)
        self.run_cli("ticket", "update", "--actor", "coordinator", "TKT-001", "--remove-gate", "push_to_main", expect_ok=False)
        self.run_cli("ticket", "update", "--actor", "user", "TKT-001", "--remove-gate", "docs", expect_ok=False)
        self.assertEqual(self._snapshot(board_path), before)

        # Escalation wins over approval routing but approval is still reported truthfully.
        board = json.loads(board_path.read_text())
        board["tickets"][0]["escalation_required"] = True
        self._write_board_json(board)
        step = self.run_json("next-step", "TKT-001")
        self.assertEqual((step["next_role"], step["action"]), ("coordinator", "arbitrate_escalation"))
        self.assertEqual((step["human_approval_required"], step["pending_gates"]), (True, ["push_to_main"]))
        board["tickets"][0]["escalation_required"] = False
        self._write_board_json(board)

        t = self.run_json("ticket", "update", "--actor", "user", "TKT-001", "--remove-gate", "push_to_main")
        self.assertEqual(t["gates"], [])
        self.assertEqual(t["history"][-1]["note"], "gate-=push_to_main")
        step = self.run_json("next-step", "TKT-001")
        self.assertEqual((step["next_role"], step["human_approval_required"]), ("developer", False))

        # Gate tagged during arch_review pauses before ready (applies in every active status).
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Feature", "--type", "feature", "--ac", "x")
        self.run_cli("ticket", "update", "--actor", "architect", "TKT-002", "--add-gate", "breaking_api")
        self.assertEqual(self.run_json("next-step", "TKT-002")["next_role"], "user")

    def test_audit_flags_gate_problems(self) -> None:
        self._gate_ticket()
        board_path = self._board_path()
        board = json.loads(board_path.read_text())
        t = board["tickets"][0]
        t["gates"] = ["schema_migration", "made_up", "schema_migration"]
        t["gate_approvals"] = [
            {"gate": "schema_migration", "at": "2026-01-01T00:00:00Z", "actor": "coordinator"},
            {"gate": "release_tag", "at": "2026-01-01T00:00:00Z", "actor": "user"},
        ]
        board["config"]["approval_gates"] = {"pause": ["docs", "Bad-Name"], "auto": ["docs", "docs"]}
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        errs, warns = report["errors"], report["warnings"]
        self.assertIn("TKT-001: unknown gate 'made_up'", errs)
        self.assertIn("TKT-001: gate approval for 'schema_migration' by non-user actor 'coordinator'", errs)
        self.assertTrue(any(e.startswith("config.approval_gates.pause: expected list") for e in errs))
        self.assertIn("config.approval_gates.auto: duplicate gate names", errs)
        self.assertIn("TKT-001: duplicate gate tags", warns)
        self.assertIn("TKT-001: gate approval for 'release_tag' which is not currently tagged", warns)

        # Non-user approval does not count -> still pending; fail-closed for gate removed from config.
        board["config"]["approval_gates"] = {"pause": ["docs"], "auto": ["unit_tests"]}
        t["gates"] = ["schema_migration"]
        t["status"] = "done"
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertIn("TKT-001: closed as done with unapproved pause gate(s): schema_migration", report["errors"])
        board["config"]["approval_gates"] = {"pause": ["docs"], "auto": ["docs"]}
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertIn("config.approval_gates: gate(s) in both pause and auto: docs", report["errors"])

        # Unhashable gate/status values, missing/empty `at`, and duplicate user approvals must not crash audit.
        board["config"].pop("approval_gates", None)
        t["gates"] = ["schema_migration"]
        t["status"] = ["in_review"]
        t["gate_approvals"] = [
            {"gate": ["schema_migration"], "at": "", "actor": "user"},
            {"gate": {"k": "v"}, "actor": "user"},
            {"gate": "schema_migration", "at": "2026-01-01T00:00:00Z", "actor": "user"},
            {"gate": "schema_migration", "at": "2026-01-02T00:00:00Z", "actor": "user"},
        ]
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        errs = report["errors"]
        self.assertTrue(any("gate_approvals[0] gate must be a non-empty string" in e for e in errs))
        self.assertIn("TKT-001: gate_approvals[0] missing or empty 'at' timestamp", errs)
        self.assertTrue(any("gate_approvals[1] gate must be a non-empty string" in e for e in errs))
        self.assertIn("TKT-001: gate_approvals[1] missing or empty 'at' timestamp", errs)
        self.assertIn("TKT-001: duplicate user approval for gate 'schema_migration'", errs)
        # Also test dict status.
        t["status"] = {"bad": True}
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertTrue(any("gate_approvals[0] gate must be a non-empty string" in e for e in report["errors"]))

    def test_gate_fail_closed_overlap_and_malformed_gates_block_done(self) -> None:
        self._gate_ticket()
        self._to_qa_passed()
        board_path = self._board_path()
        board = json.loads(board_path.read_text(encoding="utf-8"))
        # Partial config puts default pause gate in `auto`: pause wins (pause ∩ auto = ∅).
        board["config"]["approval_gates"] = {"auto": ["schema_migration"]}
        board["tickets"][0]["gates"] = ["schema_migration"]
        self._write_board_json(board)
        mod = self._load_module()
        eff = mod.effective_approval_gates(board)
        self.assertNotIn("schema_migration", eff["auto"])
        self.assertEqual(self.run_json("next-step", "TKT-001")["next_role"], "user")
        before = self._snapshot(board_path)
        proc = self.run_cli(
            "ticket", "transition", "--actor", "coordinator", "TKT-001", "--to", "done",
            "--force", "--reason", "try bypass overlap", expect_ok=False,
        )
        self.assertEqual(proc.returncode, 2)
        self.assertIn("unapproved pause gate(s): schema_migration", proc.stderr)
        self.assertEqual(self._snapshot(board_path), before)

        # Malformed non-list `gates` field fails closed on `done` even with --force.
        board["config"].pop("approval_gates", None)
        board["tickets"][0]["gates"] = "schema_migration"
        self._write_board_json(board)
        before = self._snapshot(board_path)
        proc = self.run_cli(
            "ticket", "transition", "--actor", "coordinator", "TKT-001", "--to", "done",
            "--force", "--reason", "try bypass malformed", expect_ok=False,
        )
        self.assertEqual(proc.returncode, 2)
        self.assertIn("malformed 'gates' field", proc.stderr)
        self.assertEqual(self._snapshot(board_path), before)

    def test_audit_partial_approval_gates_overlap_and_malformed(self) -> None:
        self.run_cli("init", "--project", "PartialGates")
        board_path = self._board_path()
        base = json.loads(board_path.read_text(encoding="utf-8"))

        # 1) Partial auto overriding a default pause gate -> overlap error, ok=False
        board = json.loads(json.dumps(base))
        board["config"]["approval_gates"] = {"auto": ["schema_migration"]}
        self._write_board_json(board)
        proc = self.run_cli("audit", "--json", expect_ok=False)
        report = json.loads(proc.stdout)
        self.assertFalse(report["ok"])
        self.assertIn("config.approval_gates: gate(s) in both pause and auto: schema_migration", report["errors"])

        # 2) Partial pause overriding a default auto gate -> overlap error, ok=False
        board = json.loads(json.dumps(base))
        board["config"]["approval_gates"] = {"pause": ["unit_tests", "custom_pause"]}
        self._write_board_json(board)
        proc = self.run_cli("audit", "--json", expect_ok=False)
        report = json.loads(proc.stdout)
        self.assertFalse(report["ok"])
        self.assertIn("config.approval_gates: gate(s) in both pause and auto: unit_tests", report["errors"])

        # 3) Disjoint valid partial overrides (auto-only, pause-only, empty dict) -> ok=True, 0 errors
        for partial in (
            {"auto": ["lint_only", "unit_tests"]},
            {"pause": ["prod_deploy", "schema_migration"]},
            {},
        ):
            board = json.loads(json.dumps(base))
            board["config"]["approval_gates"] = partial
            self._write_board_json(board)
            report = self.run_json("audit")
            self.assertTrue(report["ok"], f"Expected ok=True for {partial}, got {report}")
            self.assertEqual(report["errors"], [])

        # 4) Malformed / non-dict values -> clean errors, no traceback
        for bad_val in ("schema_migration", ["schema_migration"], 42, None, True, {"auto": "schema_migration"}, {"pause": None}):
            board = json.loads(json.dumps(base))
            board["config"]["approval_gates"] = bad_val
            self._write_board_json(board)
            proc = self.run_cli("audit", "--json", expect_ok=False)
            self.assertEqual(proc.returncode, 1)
            self.assertNotIn("Traceback", proc.stderr)
            report = json.loads(proc.stdout)
            self.assertFalse(report["ok"])
            self.assertTrue(any(e.startswith("config.approval_gates") for e in report["errors"]))

    # ------------------------------------------------------------------
    # TKT-007: failed attempts, brief, frozen 1.1 fixture
    # ------------------------------------------------------------------

    def _init_git_repo(self, path: Path) -> str:
        env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        subprocess.run(["git", "init", "-b", "feat/brief"], cwd=str(path), check=True, capture_output=True, env=env)
        (path / "tracked.py").write_text("v1\n", encoding="utf-8")
        subprocess.run(["git", "add", "tracked.py"], cwd=str(path), check=True, capture_output=True, env=env)
        subprocess.run(["git", "commit", "-m", "init"], cwd=str(path), check=True, capture_output=True, env=env)
        return subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=str(path), check=True, capture_output=True, text=True, env=env
        ).stdout.strip()

    def _commit_file(self, path: Path, rel: str, content: str, msg: str) -> str:
        env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        target = path / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
        subprocess.run(["git", "add", rel], cwd=str(path), check=True, capture_output=True, env=env)
        subprocess.run(["git", "commit", "-m", msg], cwd=str(path), check=True, capture_output=True, env=env)
        return subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=str(path), check=True, capture_output=True, text=True, env=env
        ).stdout.strip()

    def test_frozen_1_1_board_loads_audits_and_read_paths_are_readonly(self) -> None:
        self.run_cli("init", "--project", "Schema11")
        board_path = self._board_path()
        board_path.write_text(json.dumps(FROZEN_1_1_BOARD, indent=2) + "\n", encoding="utf-8")
        before = self._snapshot(board_path)

        audit = self.run_json("audit")
        self.assertTrue(audit["ok"], audit["errors"])
        self.assertEqual(audit["schema_version"], "1.1")
        self.assertEqual(audit["errors"], [])

        for args in (("brief", "TKT-001"), ("brief", "TKT-001", "--json"), ("route", "--json"),
                     ("next-step", "TKT-001", "--json"), ("status", "--json")):
            self.run_cli(*args)
        self.assertEqual(self._snapshot(board_path), before)

    def test_failed_attempts_actor_auth_length_normalization_and_revision(self) -> None:
        self._gate_ticket()
        board_path = self._board_path()
        # Lazy creation: field absent before first append.
        self.assertNotIn("failed_attempts", json.loads(board_path.read_text(encoding="utf-8"))["tickets"][0])

        # Rejected actors leave board unchanged.
        before = self._snapshot(board_path)
        for bad_actor in ("pm", "architect", "code-reviewer", "user"):
            with self.subTest(actor=bad_actor):
                proc = self.run_cli(
                    "ticket", "update", "--actor", bad_actor, "TKT-001",
                    "--add-failed-attempt", "Tried restarting", expect_ok=False,
                )
                self.assertEqual(proc.returncode, 2)
                if bad_actor == "user":
                    self.assertIn("user may only approve or remove gates", proc.stderr)
                self.assertEqual(self._snapshot(board_path), before)

        # Whitespace/control-only and 281-char summaries rejected with length & limit.
        for bad_text in ("", "   ", "\r\n\t\x1b", "a" * 281):
            with self.subTest(text_len=len(bad_text)):
                proc = self.run_cli(
                    "ticket", "update", "--actor", "developer", "TKT-001",
                    "--add-failed-attempt", bad_text, expect_ok=False,
                )
                self.assertEqual(proc.returncode, 2)
                if len(bad_text) == 281:
                    self.assertIn("281", proc.stderr)
                    self.assertIn("280", proc.stderr)
                self.assertEqual(self._snapshot(board_path), before)

        # Allowed actors + exact 280 chars + single-line normalization + revision tracking.
        exact_280 = "x" * 280
        t = self.run_json("ticket", "update", "--actor", "developer", "TKT-001", "--add-failed-attempt", exact_280)
        self.assertEqual(list(t["failed_attempts"][0]), ["at", "actor", "revision", "summary"])
        self.assertEqual(t["failed_attempts"][0]["actor"], "developer")
        self.assertEqual(t["failed_attempts"][0]["revision"], 0)
        self.assertEqual(t["failed_attempts"][0]["summary"], exact_280)
        self.assertIn("failed_attempt+1", t["history"][-1]["note"])

        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        t = self.run_json(
            "ticket", "update", "--actor", "qa", "TKT-001",
            "--add-failed-attempt", "  line1\r\n\tline2\x1b\x7f  end  ",
        )
        self.assertEqual(t["failed_attempts"][1]["actor"], "qa")
        self.assertEqual(t["failed_attempts"][1]["revision"], 1)
        self.assertEqual(t["failed_attempts"][1]["summary"], "line1 line2 end")

        # Coordinator + processing order (add-failed-attempt before add-gate; bad gate aborts atomically).
        before_combo = self._snapshot(board_path)
        proc = self.run_cli(
            "ticket", "update", "--actor", "coordinator", "TKT-001",
            "--add-failed-attempt", "should rollback", "--add-gate", "bogus_gate", expect_ok=False,
        )
        self.assertEqual(proc.returncode, 2)
        self.assertEqual(self._snapshot(board_path), before_combo)

        t = self.run_json(
            "ticket", "update", "--actor", "coordinator", "TKT-001",
            "--add-failed-attempt", "coord note", "--add-gate", "docs",
        )
        self.assertEqual(t["failed_attempts"][2]["actor"], "coordinator")
        self.assertIn("failed_attempt+1, gate+=docs", t["history"][-1]["note"])

    def test_brief_sections_json_key_order_findings_and_readonly(self) -> None:
        base_sha = self._init_git_repo(self.root)
        head_sha = self._commit_file(self.root, "committed.py", "c\n", "commit change")
        # Tracked uncommitted change + untracked file (untracked must be excluded).
        (self.root / "tracked.py").write_text("v2\n", encoding="utf-8")
        (self.root / "untracked.tmp").write_text("ignore me\n", encoding="utf-8")

        self.run_cli("init", "--project", "BriefTest")
        self.run_cli(
            "ticket", "create", "--actor", "pm", "--title", "Brief ticket", "--type", "feature",
            "--desc", "Compact handoff objective.",
            "--ac", "AC one", "--ac", "AC two", "--ac", "AC three",
            "--ac", "AC four", "--ac", "AC five", "--ac", "AC six",
        )
        self.run_cli("adr", "create", "--actor", "architect", "--title", "Spec", "--ticket", "TKT-001")
        self.run_cli("ticket", "transition", "--actor", "architect", "TKT-001", "--to", "ready")
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--base-commit", base_sha)
        self.run_cli("ticket", "update", "--actor", "qa", "TKT-001", "--check-ac", "2")
        self.run_cli("ticket", "update", "--actor", "architect", "TKT-001", "--add-gate", "schema_migration")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        for i in range(1, 6):
            self.run_cli("ticket", "update", "--actor", "developer", "TKT-001", "--add-failed-attempt", f"attempt {i}")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.run_cli(
            "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes",
            "--summary", "Old review", "--finding", "BLOCKER|old.py:1|Should not show",
        )
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.run_cli(
            "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes",
            "--base-revision", "1", "--diff-range", f"{base_sha[:8]}..{head_sha[:8]}",
            "--summary", "Latest review",
            "--finding", "BLOCKER|a.py:10|Must fix crash",
            "--finding", "MAJOR|b.py:20|Check boundary",
            "--finding", "MINOR|c.py:30|Style nit",
        )

        board_path = self._board_path()
        before = self._snapshot(board_path)
        data = self.run_json("brief", "TKT-001")
        md = self.run_cli("brief", "TKT-001").stdout
        self.assertEqual(self._snapshot(board_path), before, "brief must not modify board.json")

        # Exact JSON key order per ADR-003 §2.9.
        self.assertEqual(list(data), [
            "brief_version", "ticket_id", "title", "status", "priority", "type", "code_revision",
            "freshness", "objective", "invariants", "repo_state", "failed_attempts",
            "failed_attempts_total", "open_findings", "next_action", "truncated",
        ])
        self.assertEqual(list(data["freshness"]), ["board_updated_at", "head_sha"])
        self.assertEqual(list(data["invariants"]), [
            "unchecked_acceptance_criteria", "unchecked_total", "adr_ids", "pending_gates",
        ])
        self.assertEqual(list(data["repo_state"]), [
            "branch", "base_commit", "head_sha", "changed_files", "changed_files_total",
            "git_available", "git_error",
        ])
        self.assertEqual(list(data["open_findings"]), [
            "review_id", "code_revision", "verdict", "base_revision", "diff_range", "items",
        ])
        self.assertEqual(list(data["next_action"]), [
            "next_role", "action", "model_tier", "human_approval_required", "suggested_command",
        ])
        self.assertEqual(data["brief_version"], 1)
        self.assertEqual(data["freshness"]["head_sha"], head_sha)
        self.assertEqual(data["repo_state"]["branch"], "feat/brief")
        self.assertEqual(data["repo_state"]["base_commit"], base_sha)
        self.assertEqual(data["repo_state"]["changed_files"], ["committed.py", "tracked.py"])
        self.assertEqual(data["repo_state"]["changed_files_total"], 2)
        self.assertTrue(data["repo_state"]["git_available"])
        self.assertIsNone(data["repo_state"]["git_error"])
        self.assertEqual([a["index"] for a in data["invariants"]["unchecked_acceptance_criteria"]], [1, 3, 4, 5, 6])
        self.assertEqual(data["invariants"]["unchecked_total"], 5)
        self.assertEqual(data["invariants"]["adr_ids"], ["ADR-001"])
        self.assertEqual(data["invariants"]["pending_gates"], ["schema_migration"])
        self.assertEqual([a["summary"] for a in data["failed_attempts"]], ["attempt 3", "attempt 4", "attempt 5"])
        self.assertEqual(data["failed_attempts_total"], 5)
        self.assertEqual(data["open_findings"]["review_id"], "REV-002")
        self.assertEqual(data["open_findings"]["base_revision"], 1)
        self.assertEqual([i["severity"] for i in data["open_findings"]["items"]], ["BLOCKER", "MAJOR"])
        self.assertEqual(data["next_action"]["next_role"], "user")
        self.assertTrue(data["next_action"]["human_approval_required"])
        self.assertTrue(data["truncated"])

        # Fixed Markdown section order and 12-char SHAs.
        positions = [md.index(h) for h in (
            "# TKT-001 \u00b7 ",
            "fresh: board ",
            "## Objective",
            "## Invariants",
            "## Repo",
            "## Failed attempts (last 3 of 5)",
            "## Open findings (REV-002 r2)",
            "## Next",
        )]
        self.assertEqual(positions, sorted(positions))
        self.assertIn(head_sha[:12], md)
        self.assertNotIn(head_sha, md)
        self.assertIn(base_sha[:12], md)
        self.assertIn("Gates pending: schema_migration", md)
        self.assertIn("committed.py, tracked.py", md)
        self.assertNotIn("untracked.tmp", md)
        self.assertNotIn("Style nit", md)
        self.assertNotIn("Should not show", md)
        self.assertLessEqual(len(md.encode("utf-8")), 1500)

        # Empty sections print `none`; unknown ticket and --max-bytes 511 exit 2.
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Empty", "--type", "chore", "--arch-required", "false")
        empty_md = self.run_cli("brief", "TKT-002").stdout
        self.assertEqual(empty_md.count("\nnone\n"), 4)
        self.assertIsNone(self.run_json("brief", "TKT-002")["open_findings"])
        self.assertEqual(self.run_cli("brief", "TKT-999", expect_ok=False).returncode, 2)
        self.assertEqual(self.run_cli("brief", "TKT-001", "--max-bytes", "511", expect_ok=False).returncode, 2)
        self.assertEqual(self.run_cli("brief", "TKT-001", "--max-bytes", "512").returncode, 0)

    def test_brief_typical_fixture_fits_1500_without_stage3(self) -> None:
        base_sha = self._init_git_repo(self.root)
        self._commit_file(self.root, "Sources/Core.swift", "struct Core {}\n", "core")
        self._commit_file(self.root, "Tests/CoreTests.swift", "func test() {}\n", "tests")
        self.run_cli("init", "--project", "Typical")
        self.run_cli(
            "ticket", "create", "--actor", "pm", "--title", "Typical feature ticket with a clear title",
            "--type", "feature",
            "--desc", "Implement compact read-only handoff brief so subagents receive fresh minimal context.",
            "--ac", "Accept only developer, qa, coordinator for failed attempts",
            "--ac", "Brief includes objective, invariants, repo state, attempts, findings",
            "--ac", "Brief includes freshness marker and next action",
            "--ac", "Markdown brief stays under 1500 bytes for typical tickets",
            "--ac", "JSON output preserves exact key order and is read-only",
        )
        self.run_cli("adr", "create", "--actor", "architect", "--title", "ADR-Brief", "--ticket", "TKT-001")
        self.run_cli("ticket", "transition", "--actor", "architect", "TKT-001", "--to", "ready")
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--base-commit", base_sha)
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        for i in range(5):
            attempt_text = (f"Attempt {i}: " + "reproduced timeout under load; " * 10)[:280]
            self.run_cli("ticket", "update", "--actor", "developer", "TKT-001", "--add-failed-attempt", attempt_text)
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.run_cli(
            "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes",
            "--summary", "Fix three items",
            "--finding", "BLOCKER|team_board.py:120|Validate base_commit before invoking git diff range",
            "--finding", "MAJOR|team_board.py:240|Release shared lock prior to spawning git subprocess",
            "--finding", "MAJOR|team_board.py:310|Ensure brief stdout does not append extra newline past cap",
        )
        md = self.run_cli("brief", "TKT-001").stdout
        self.assertLessEqual(len(md.encode("utf-8")), 1500)
        self.assertFalse(md.endswith("\u2026\n"), f"Stage 3 should not trigger on typical fixture:\n{md}")
        self.assertIn("## Next", md)

    def test_brief_pathological_fixture_respects_max_bytes_and_valid_utf8(self) -> None:
        from unittest import mock

        mod = self._load_module()
        many_files = [f"src/deeply/nested/module_{i:03d}/component_file_with_long_name_{i:03d}.py" for i in range(200)]
        ticket = {
            "id": "TKT-001",
            "title": "\U0001F525" * 120,
            "status": "in_progress",
            "priority": "P0",
            "type": "feature",
            "code_revision": 4,
            "description": ("\U0001F680 multibyte description text ") * 200,
            "acceptance_criteria": [{"text": "\u2705 " * 80, "verified": False} for _ in range(8)],
            "adr_ids": ["ADR-003"],
            "gates": ["schema_migration", "breaking_api"],
            "branch": "feat/pathological-\U0001F389",
            "base_commit": "a" * 40,
            "failed_attempts": [
                {"at": "2026-12-26T10:00:00Z", "actor": "developer", "revision": i, "summary": "\u26a0\ufe0f " * 90}
                for i in range(6)
            ],
            "blocked_by": [],
        }
        board = {
            "updated_at": "2026-12-26T12:00:00Z",
            "config": {},
            "tickets": [ticket],
            "reviews": [{
                "id": "REV-099",
                "ticket_id": "TKT-001",
                "code_revision": 4,
                "verdict": "request_changes",
                "findings": [
                    {"severity": "BLOCKER", "location": "very/long/path/" * 5, "message": "\U0001F41B " * 80}
                    for _ in range(7)
                ],
            }],
        }
        fake_git = {
            "head_sha": "b" * 40,
            "git_branch": "feat/ignored",
            "changed_files": many_files,
            "git_available": True,
            "git_error": None,
        }
        with mock.patch.object(mod, "_git_repo_state", return_value=fake_git):
            for cap in (1500, 512):
                with self.subTest(max_bytes=cap):
                    res = mod.build_brief(board, ticket, self.root, max_bytes=cap)
                    raw = res["markdown"].encode("utf-8")
                    self.assertLessEqual(len(raw), cap)
                    self.assertEqual(raw.decode("utf-8", "strict"), res["markdown"])
                    if cap == 512:
                        self.assertTrue(res["markdown"].endswith("\u2026\n"))
                    data = res["json"]
                    self.assertEqual(len(data["repo_state"]["changed_files"]), 50)
                    self.assertEqual(data["repo_state"]["changed_files_total"], 200)
                    self.assertTrue(data["truncated"])

    def test_brief_git_error_degradation_and_option_injection_guard(self) -> None:
        from unittest import mock

        # Non-repo directory -> not_a_repo, exit 0.
        self.run_cli("init", "--project", "NoGit")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "No git", "--type", "chore", "--arch-required", "false")
        res = self.run_json("brief", "TKT-001")
        self.assertFalse(res["repo_state"]["git_available"])
        self.assertEqual(res["repo_state"]["git_error"], "not_a_repo")
        self.assertIn("git unavailable (not_a_repo)", self.run_cli("brief", "TKT-001").stdout)

        # PATH="" -> git_not_found, exit 0.
        env_no_path = {k: v for k, v in os.environ.items() if k != "PATH"}
        env_no_path["PATH"] = ""
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(self.root), "brief", "TKT-001", "--json"],
            capture_output=True, text=True, check=True, env=env_no_path,
        )
        no_git_json = json.loads(proc.stdout)
        self.assertFalse(no_git_json["repo_state"]["git_available"])
        self.assertEqual(no_git_json["repo_state"]["git_error"], "git_not_found")

        # Option-injection guard & bad_base_commit inside a real git repo.
        self._init_git_repo(self.root)
        injected_file = self.root / "should-not-exist.txt"
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", f"--base-commit=--output={injected_file}")
        res = self.run_json("brief", "TKT-001")
        self.assertTrue(res["repo_state"]["git_available"])
        self.assertEqual(res["repo_state"]["git_error"], "invalid_base_commit")
        self.assertFalse(injected_file.exists())

        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--base-commit", "deadbeefdeadbeef")
        res = self.run_json("brief", "TKT-001")
        self.assertTrue(res["repo_state"]["git_available"])
        self.assertEqual(res["repo_state"]["git_error"], "bad_base_commit")

        # Timeout stops at first timeout.
        mod = self._load_module()
        with mock.patch.object(mod.subprocess, "run", side_effect=subprocess.TimeoutExpired(["git"], 2.0)) as mocked:
            state = mod._git_repo_state(self.root, "HEAD~1")
            self.assertEqual(mocked.call_count, 1)
            self.assertFalse(state["git_available"])
            self.assertEqual(state["git_error"], "timeout")

        # Lock release: LOCK_EX must succeed non-blocking inside _git_repo_state during cmd_brief.
        import argparse
        import fcntl
        import io

        lock_path = self.root / ".agent-team" / ".lock"
        lock_acquired = []

        def check_lock_released(cwd: Path, base_commit: str | None) -> dict[str, Any]:
            fd = os.open(str(lock_path), os.O_RDWR)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                lock_acquired.append(True)
                fcntl.flock(fd, fcntl.LOCK_UN)
            except BlockingIOError:
                lock_acquired.append(False)
            finally:
                os.close(fd)
            return {"head_sha": None, "git_branch": None, "changed_files": [], "git_available": False, "git_error": "not_a_repo"}

        with mock.patch.object(mod, "_git_repo_state", side_effect=check_lock_released):
            with mock.patch.object(sys, "stdout", new_callable=io.StringIO):
                mod.cmd_brief(argparse.Namespace(ticket_id="TKT-001", json=True, max_bytes=1500), self.root)
        self.assertEqual(lock_acquired, [True])

        # Non-UTF-8 filenames under core.quotepath=false must not crash brief (errors="replace").
        subprocess.run(["git", "config", "core.quotepath", "false"], cwd=str(self.root), check=True, capture_output=True)
        bad_bytes_path = os.fsencode(self.root) + b"/bad-\xffname.py"
        with open(bad_bytes_path, "wb") as fh:
            fh.write(b"x\n")
        subprocess.run(["git", "add", "--", os.fsdecode(bad_bytes_path)], cwd=str(self.root), check=True, capture_output=True)
        env_git = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        subprocess.run(["git", "commit", "-m", "non-utf8"], cwd=str(self.root), check=True, capture_output=True, env=env_git)
        with open(bad_bytes_path, "wb") as fh:
            fh.write(b"y\n")
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--base-commit", "")
        res = self.run_json("brief", "TKT-001")
        self.assertTrue(res["repo_state"]["git_available"])
        self.assertTrue(any("bad-" in f and "\ufffd" in f for f in res["repo_state"]["changed_files"]))
        # Also verify errors="replace" is passed directly in subprocess.run call.
        seen_kwargs: list[dict[str, Any]] = []
        real_run = subprocess.run

        def spy_run(*args: Any, **kwargs: Any) -> subprocess.CompletedProcess[Any]:
            seen_kwargs.append(kwargs)
            return real_run(*args, **kwargs)

        with mock.patch.object(mod.subprocess, "run", side_effect=spy_run):
            mod._git_repo_state(self.root, None)
        self.assertTrue(seen_kwargs and all(kw.get("errors") == "replace" for kw in seen_kwargs))

    def test_audit_flags_failed_attempts_problems(self) -> None:
        self._gate_ticket()
        board_path = self._board_path()
        board = json.loads(board_path.read_text(encoding="utf-8"))
        t = board["tickets"][0]
        t["failed_attempts"] = "not-a-list"
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertIn("TKT-001: failed_attempts must be a list", report["errors"])

        t["failed_attempts"] = [
            "bad-entry",
            {"at": "2026-01-01T00:00:00Z"},
            {"at": "2026-01-01T00:00:00Z", "actor": "pm", "revision": True, "summary": "   "},
            {"at": "2026-01-01T00:00:00Z", "actor": "developer", "revision": -1, "summary": "x" * 281},
            {"at": "2026-01-01T00:00:00Z", "actor": ["developer"], "revision": 0, "summary": "list actor"},
            {"at": "2026-01-01T00:00:00Z", "actor": {"role": "qa"}, "revision": 0, "summary": "dict actor"},
        ]
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        errs = report["errors"]
        self.assertIn("TKT-001: failed_attempts[0] must be an object", errs)
        self.assertTrue(any("failed_attempts[1] missing required field(s)" in e for e in errs))
        self.assertIn("TKT-001: failed_attempts[2] invalid actor 'pm'", errs)
        self.assertTrue(any("failed_attempts[2] revision must be an integer >= 0" in e for e in errs))
        self.assertIn("TKT-001: failed_attempts[2] summary must be a non-empty string", errs)
        self.assertTrue(any("failed_attempts[3] revision must be an integer >= 0" in e for e in errs))
        self.assertTrue(any("failed_attempts[3] summary exceeds 280 characters (281)" in e for e in errs))
        self.assertTrue(any("failed_attempts[4] invalid actor" in e for e in errs))
        self.assertTrue(any("failed_attempts[5] invalid actor" in e for e in errs))

        # > 50 valid entries -> warning only (ok remains True).
        t["failed_attempts"] = [
            {"at": "2026-01-01T00:00:00Z", "actor": "developer", "revision": 0, "summary": f"attempt {i}"}
            for i in range(51)
        ]
        self._write_board_json(board)
        report = self.run_json("audit")
        self.assertTrue(report["ok"])
        self.assertTrue(any("consider splitting the ticket" in w for w in report["warnings"]))

    # ------------------------------------------------------------------
    # ADR-005: TKT-016 secret/control scrubber + TKT-015 git checkpoints
    # ------------------------------------------------------------------

    def _fake_tokens(self) -> dict[str, str]:
        """Construct synthetic fake tokens dynamically so no realistic literal is committed."""
        return {
            "pem_rsa": "-----BEGIN " + "RSA PRIVATE KEY-----\n" + "A" * 40 + "\n-----END RSA PRIVATE KEY-----",
            "pem_pkcs8": "-----BEGIN " + "PRIVATE KEY-----\n" + "B" * 40 + "\n-----END PRIVATE KEY-----",
            "pem_openssh_trunc": "-----BEGIN " + "OPENSSH PRIVATE KEY-----\n" + "C" * 40,
            "pem_pgp": "-----BEGIN " + "PGP PRIVATE KEY BLOCK-----\n" + "D" * 40 + "\n-----END PGP PRIVATE KEY BLOCK-----",
            "anthropic": "sk-" + "ant-api03-" + "A" * 24,
            "openai_bare": "sk-" + "A" * 24,
            "openai_proj": "sk-" + "proj-" + "A1_b-" * 5,
            "openai_svc": "sk-" + "svcacct-" + "B" * 24,
            "openai_admin": "sk-" + "admin-" + "C" * 24,
            "ghp": "gh" + "p_" + "a1" * 18,
            "gho": "gh" + "o_" + "b2" * 18,
            "ghu": "gh" + "u_" + "c3" * 18,
            "ghs": "gh" + "s_" + "d4" * 18,
            "ghr": "gh" + "r_" + "e5" * 18,
            "github_pat": "github" + "_pat_" + "f6_" * 10,
            "aws": "AK" + "IA" + "0123456789ABCDEF",
            "slack_b": "xox" + "b-" + "111111-222222-AABBCCDD",
            "slack_a": "xox" + "a-" + "111111-222222-AABBCCDD",
            "slack_p": "xox" + "p-" + "111111-222222-AABBCCDD",
            "slack_r": "xox" + "r-" + "111111-222222-AABBCCDD",
            "slack_s": "xox" + "s-" + "111111-222222-AABBCCDD",
        }

    def test_secret_scrubber_tp_fp_ctrl_idempotence_and_perf(self) -> None:
        import time

        mod = self._load_module()
        tok = self._fake_tokens()
        tp_vectors = [
            (tok["pem_rsa"], "pem_private_key"),
            (tok["pem_pkcs8"], "pem_private_key"),
            (tok["pem_openssh_trunc"], "pem_private_key"),
            (tok["pem_pgp"], "pem_private_key"),
            (tok["anthropic"], "anthropic_api_key"),
            (tok["openai_bare"], "openai_api_key"),
            (tok["openai_proj"], "openai_api_key"),
            (tok["openai_svc"], "openai_api_key"),
            (tok["openai_admin"], "openai_api_key"),
            (tok["ghp"], "github_token"),
            (tok["gho"], "github_token"),
            (tok["ghu"], "github_token"),
            (tok["ghs"], "github_token"),
            (tok["ghr"], "github_token"),
            (tok["github_pat"], "github_token"),
            (tok["aws"], "aws_access_key"),
            (tok["slack_b"], "slack_token"),
            (tok["slack_a"], "slack_token"),
            (tok["slack_p"], "slack_token"),
            (tok["slack_r"], "slack_token"),
            (tok["slack_s"], "slack_token"),
            ("\x1b[31m" + ("sk-" + "Z" * 24) + "\x1b[0m", "openai_api_key"),
            ("sk-" + "\x00" + "Z" * 24, "openai_api_key"),
        ]
        for value, expected_rule in tp_vectors:
            with self.subTest(rule=expected_rule, prefix=value[:16]):
                self.assertEqual(mod.detect_secrets(value), [expected_rule])
                redacted = mod.redact_secrets(value)
                self.assertEqual(redacted, f"[REDACTED:{expected_rule}]")
                self.assertEqual(mod.redact_secrets(redacted), redacted)

        # Mixed line with delimiters preserved.
        mixed = f'ANTHROPIC="{tok["anthropic"]}", GH=({tok["ghp"]}), AWS={tok["aws"]}.'
        self.assertEqual(mod.detect_secrets(mixed), ["anthropic_api_key", "github_token", "aws_access_key"])
        self.assertEqual(
            mod.redact_secrets(mixed),
            'ANTHROPIC="[REDACTED:anthropic_api_key]", GH=([REDACTED:github_token]), AWS=[REDACTED:aws_access_key].',
        )

        # False-positive vectors must remain untouched.
        fp_vectors = [
            "sk-short123",
            "sk-ant-short",
            "ghp_example",
            "github_pat_short",
            "xoxb-example",
            "sk-feature-flag-toggle-v2",
            "task-" + "A" * 24,
            "my-sk-" + "C" * 24,
            "my_ghp_" + "A" * 36,
            "AKIA12345",
            "AKIA" + "0" * 17,
            "akia" + "0" * 16,
            "xoxc-111111-222222-AABBCCDD",
            "-----BEGIN " + "PUBLIC KEY-----\n" + "A" * 40 + "\n-----END PUBLIC KEY-----",
            "-----BEGIN ... PRIVATE KEY-----",
            "[REDACTED:openai_api_key]",
            "a1b2c3d4" * 5,
        ]
        for value in fp_vectors:
            with self.subTest(fp=value[:24]):
                self.assertEqual(mod.detect_secrets(value), [])
                self.assertEqual(mod.redact_secrets(value), value)

        # Control/ANSI stripping vectors.
        self.assertEqual(mod.strip_control_chars("\x1b[31merror\x1b[0m"), "error")
        self.assertEqual(mod.strip_control_chars("\x1b[?25lhi\x1b[?25h"), "hi")
        self.assertEqual(mod.strip_control_chars("\x1b]0;title\x07ok"), "ok")
        self.assertEqual(mod.strip_control_chars("\x1b]0;t\x1b\\ok"), "ok")
        ctrl_sample = "a\x00b\x07c\x08d\x0be\x0cf\x1eg\x7fh"
        self.assertEqual(mod.strip_control_chars(ctrl_sample, multiline=True), "abcdefgh")
        self.assertEqual(mod.strip_control_chars(ctrl_sample, multiline=False), "a b c d e f g h")
        self.assertEqual(mod.strip_control_chars("line1\n\tline2\r\nline3", multiline=True), "line1\n\tline2\nline3")

        # validate_diff_range rejects ANSI and control chars (closes TKT-008 MINOR).
        for bad_dr in ("abc..\x1b[31mdef", "abc\x00..def", "abc\x7f..def"):
            with self.subTest(diff_range=repr(bad_dr)):
                err = mod.validate_diff_range(bad_dr)
                self.assertIsNotNone(err)
                self.assertIn("control or ANSI", err or "")

        # Linear-time performance on 100 KB adversarial inputs.
        for adv in ("sk-" * 34000, ("-----BEGIN " + "PRIVATE KEY-----") * 3800):
            start = time.monotonic()
            _ = mod.redact_secrets(adv)
            elapsed = time.monotonic() - start
            self.assertLess(elapsed, 0.5, f"Scrubber too slow on 100KB input: {elapsed:.3f}s")

    def test_write_paths_reject_secrets_and_never_echo(self) -> None:
        self.run_cli("init", "--project", "ScrubWrites")
        board_path = self._board_path()
        tok = self._fake_tokens()
        secret = tok["openai_bare"]
        nul_secret = "sk-" + "\x00" + "Z" * 24

        # Create clean baseline ticket, request, ADR, review, QA-ready ticket.
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Clean", "--type", "bug", "--arch-required", "false", "--ac", "ok")
        self.run_cli("request", "create", "--from", "developer", "--kind", "bug", "--title", "Clean req")
        self.run_cli("adr", "create", "--actor", "architect", "--title", "Clean ADR", "--ticket", "TKT-001")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")

        before = self._snapshot(board_path)
        reject_cases = [
            ("ticket", "create", "--actor", "pm", "--title", secret),
            ("ticket", "create", "--actor", "pm", "--title", "ok", "--desc", tok["anthropic"]),
            ("ticket", "create", "--actor", "pm", "--title", "ok", "--ac", tok["ghp"]),
            ("ticket", "update", "--actor", "pm", "TKT-001", "--title", secret),
            ("ticket", "update", "--actor", "pm", "TKT-001", "--desc", tok["aws"]),
            ("ticket", "update", "--actor", "pm", "TKT-001", "--owner", tok["slack_b"]),
            ("ticket", "update", "--actor", "pm", "TKT-001", "--branch", tok["ghp"]),
            ("ticket", "update", "--actor", "pm", "TKT-001", "--base-commit", "abc\x1b[31mdef"),
            ("ticket", "update", "--actor", "pm", "TKT-001", "--add-ac", tok["pem_rsa"]),
            ("ticket", "update", "--actor", "developer", "TKT-001", "--add-failed-attempt", secret),
            ("ticket", "transition", "--actor", "coordinator", "TKT-001", "--to", "blocked", "--note", secret),
            ("request", "create", "--from", "qa", "--kind", "bug", "--title", secret),
            ("request", "create", "--from", "qa", "--kind", "bug", "--title", "ok", "--details", tok["aws"]),
            ("request", "triage", "--actor", "pm", "REQ-001", "--decision", "decline", "--note", secret),
            ("request", "triage", "--actor", "pm", "REQ-001", "--decision", "accept", "--title", secret),
            ("request", "triage", "--actor", "pm", "REQ-001", "--decision", "accept", "--ac", secret),
            ("adr", "create", "--actor", "architect", "--title", secret),
            ("adr", "create", "--actor", "architect", "--title", "ok", "--summary", tok["github_pat"]),
            ("adr", "create", "--actor", "architect", "--title", "ok", "--file", "docs/a\x07b.md"),
            ("adr", "update", "--actor", "architect", "ADR-001", "--summary", secret),
            ("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes", "--summary", secret),
            ("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes", "--summary", "ok", "--finding", f"MAJOR|a.py:1|{secret}"),
            ("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes", "--summary", "ok", "--files-reviewed", "a\x1b[31mb.py"),
            ("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes", "--summary", "ok", "--diff-range", "abc..\x1b[31mdef"),
            ("message", "log", "--from", "developer", "--to", "pm", "--intent", "status", "--summary", secret),
        ]
        for argv in reject_cases:
            with self.subTest(argv=argv[:4]):
                proc = self.run_cli(*argv, expect_ok=False)
                self.assertEqual(proc.returncode, 2)
                self.assertNotIn(secret, proc.stdout + proc.stderr)
                self.assertNotIn(tok["anthropic"], proc.stdout + proc.stderr)
                self.assertNotIn(tok["ghp"], proc.stdout + proc.stderr)
                self.assertNotIn(tok["aws"], proc.stdout + proc.stderr)
                self.assertEqual(self._snapshot(board_path), before)

        # OS execve forbids embedded NUL in subprocess argv; verify those cases in-process via main().
        import contextlib
        import io

        mod = self._load_module()
        nul_cases = [
            ["--root", str(self.root), "ticket", "create", "--actor", "pm", "--title", nul_secret],
            ["--root", str(self.root), "ticket", "update", "--actor", "pm", "TKT-001", "--worktree-path", "/tmp/a\x00b"],
            ["--root", str(self.root), "message", "log", "--from", "developer", "--to", "pm", "--intent", "status", "--summary", "ok", "--ref", "r\x001"],
        ]
        for argv in nul_cases:
            with self.subTest(in_process=argv[2:4]):
                out_buf, err_buf = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(err_buf):
                    rc = mod.main(argv)
                self.assertEqual(rc, 2)
                self.assertNotIn(nul_secret, out_buf.getvalue() + err_buf.getvalue())
                self.assertEqual(self._snapshot(board_path), before)

        # qa submit rejects secrets BEFORE creating auto_bug request.
        self.run_cli("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "approve", "--summary", "ok")
        before_qa = self._snapshot(board_path)
        for qa_args in (
            ("qa", "submit", "--actor", "qa", "TKT-001", "--verdict", "fail", "--auto-file-bug", "--summary", secret),
            ("qa", "submit", "--actor", "qa", "TKT-001", "--verdict", "fail", "--summary", "ok", "--check", f"FAIL|crit|{secret}"),
            ("qa", "submit", "--actor", "qa", "TKT-001", "--verdict", "fail", "--summary", "ok", "--command", f"curl {tok['ghp']}"),
        ):
            proc = self.run_cli(*qa_args, expect_ok=False)
            self.assertEqual(proc.returncode, 2)
            self.assertNotIn(secret, proc.stdout + proc.stderr)
            self.assertNotIn(tok["ghp"], proc.stdout + proc.stderr)
            self.assertEqual(self._snapshot(board_path), before_qa)

    def test_brief_redacts_before_truncation_and_audit_warns_without_echo(self) -> None:
        self.run_cli("init", "--project", "ScrubRead")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "\x1b[31mTitle\x1b[0m", "--type", "bug", "--arch-required", "false")
        tok = self._fake_tokens()
        secret = tok["openai_bare"]
        board_path = self._board_path()
        board = json.loads(board_path.read_text(encoding="utf-8"))
        # Place secret at index 185 (after space boundary) of a >210-char description to verify redaction runs BEFORE truncation.
        board["tickets"][0]["description"] = ("d" * 184) + " " + secret + " tail"
        board["tickets"][0]["failed_attempts"] = [
            {"at": "2026-12-28T00:00:00Z", "actor": "developer", "revision": 0, "summary": ("f" * 109) + " " + tok["anthropic"]},
        ]
        board["reviews"].append({
            "id": "REV-001", "ticket_id": "TKT-001", "code_revision": 1,
            "actor": "code-reviewer", "recorded_by": "coordinator", "verdict": "request_changes",
            "summary": "s", "diff_range": f"abc..{tok['ghp']}",
            "findings": [{"severity": "BLOCKER", "location": "a.py:1", "message": ("m" * 109) + " " + tok["aws"]}],
            "files_reviewed": [], "timestamp": "2026-12-28T00:00:00Z",
        })
        board["tickets"][0]["history"][0]["note"] = "ansi \x1b[31mhere\x1b[0m"
        self._write_board_json(board)

        brief_json = self.run_cli("brief", "TKT-001", "--json").stdout
        brief_md = self.run_cli("brief", "TKT-001").stdout
        for output in (brief_json, brief_md):
            for leaked in (secret, secret[:10], tok["anthropic"], tok["anthropic"][:10], tok["aws"], tok["aws"][:10]):
                self.assertNotIn(leaked, output)
            self.assertNotIn("\x1b[", output)
        self.assertNotIn(tok["ghp"], brief_json)
        self.assertIn("[REDACTED:", brief_json)

        audit = self.run_json("audit")
        self.assertTrue(audit["ok"])
        joined_warns = "\n".join(audit["warnings"])
        self.assertIn("TKT-001.description: potential unredacted secret (openai_api_key)", joined_warns)
        self.assertIn("TKT-001.failed_attempts[0].summary: potential unredacted secret (anthropic_api_key)", joined_warns)
        self.assertIn("REV-001.findings[0].message: potential unredacted secret (aws_access_key)", joined_warns)
        self.assertIn("TKT-001.history[0].note: contains disallowed control/ANSI characters", joined_warns)
        for raw_secret in (secret, tok["anthropic"], tok["aws"], tok["ghp"]):
            self.assertNotIn(raw_secret, joined_warns)

    def _git_capture(self, cwd: Path, *args: str) -> bytes:
        return subprocess.run(["git", *args], cwd=str(cwd), check=True, capture_output=True).stdout

    def test_checkpoint_hidden_ref_hygiene_and_in_review_hook(self) -> None:
        self._init_git_repo(self.root)
        # Partially staged edit, unstaged edit, untracked file, NO .gitignore (.agent-team/ present).
        (self.root / "staged.py").write_text("staged-v1\n", encoding="utf-8")
        subprocess.run(["git", "add", "staged.py"], cwd=str(self.root), check=True, capture_output=True)
        (self.root / "tracked.py").write_text("unstaged-edit\n", encoding="utf-8")
        (self.root / "untracked.py").write_text("untracked-content\n", encoding="utf-8")

        self.run_cli("init", "--project", "Checkpoints")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "CP ticket", "--type", "bug", "--arch-required", "false", "--ac", "ok")
        self.assertFalse((self.root / ".gitignore").exists())

        log_before = self._git_capture(self.root, "log", "--oneline")
        log_refs_before = self._git_capture(self.root, "log", "--branches", "--tags", "--remotes", "--oneline")
        branches_before = self._git_capture(self.root, "branch", "-a")
        tags_before = self._git_capture(self.root, "tag")
        status_before = self._git_capture(self.root, "status", "--porcelain")
        head_before = self._git_capture(self.root, "rev-parse", "HEAD")
        index_before = (self.root / ".git" / "index").read_bytes()

        # Non-authorized actors rejected on checkpoint.
        for bad_actor in ("pm", "architect", "qa", "code-reviewer", "user"):
            self.assertEqual(self.run_cli("checkpoint", "TKT-001", "--actor", bad_actor, expect_ok=False).returncode, 2)

        cp = self.run_json("checkpoint", "TKT-001")
        self.assertEqual(cp["ref"], "refs/agent-team/TKT-001/r0")
        self.assertFalse(cp["overwrote_existing"])
        self.assertEqual(self._git_capture(self.root, "rev-parse", cp["ref"]).decode().strip(), cp["commit"])

        # Real git state completely untouched (hidden ref is outside branches/tags/remotes/HEAD).
        self.assertEqual(self._git_capture(self.root, "log", "--oneline"), log_before)
        self.assertEqual(self._git_capture(self.root, "log", "--branches", "--tags", "--remotes", "--oneline"), log_refs_before)
        self.assertEqual(self._git_capture(self.root, "branch", "-a"), branches_before)
        self.assertEqual(self._git_capture(self.root, "tag"), tags_before)
        self.assertEqual(self._git_capture(self.root, "status", "--porcelain"), status_before)
        self.assertEqual(self._git_capture(self.root, "rev-parse", "HEAD"), head_before)
        self.assertEqual((self.root / ".git" / "index").read_bytes(), index_before)

        # Tree includes staged/unstaged/untracked files and excludes .agent-team/.
        tree_files = set(self._git_capture(self.root, "ls-tree", "-r", "--name-only", cp["commit"]).decode().splitlines())
        self.assertTrue({"tracked.py", "staged.py", "untracked.py"}.issubset(tree_files))
        self.assertFalse(any(p.startswith(".agent-team") for p in tree_files))

        # Re-checkpointing same rev reports overwrote_existing=True and exact key order in board.json.
        cp2 = self.run_json("checkpoint", "TKT-001", "--actor", "coordinator")
        self.assertTrue(cp2["overwrote_existing"])
        stored = json.loads(self._board_path().read_text(encoding="utf-8"))["tickets"][0]["revision_refs"]["0"]
        self.assertEqual(list(stored), ["ref", "commit", "tree", "at", "worktree"])

        # in_progress -> in_review hook creates hidden ref r1 automatically (also test with .gitignore ignoring .agent-team/).
        (self.root / ".gitignore").write_text(".agent-team/\n", encoding="utf-8")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        t_rev = self.run_json("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        self.assertIn("1", t_rev["revision_refs"])
        self.assertEqual(t_rev["revision_refs"]["1"]["ref"], "refs/agent-team/TKT-001/r1")
        self.assertEqual(self._git_capture(self.root, "rev-parse", "refs/agent-team/TKT-001/r1").decode().strip(), t_rev["revision_refs"]["1"]["commit"])
        r1_files = set(self._git_capture(self.root, "ls-tree", "-r", "--name-only", t_rev["revision_refs"]["1"]["commit"]).decode().splitlines())
        self.assertFalse(any(p.startswith(".agent-team") for p in r1_files))
        self.assertTrue(self.run_json("audit")["ok"])

    def test_checkpoint_tracked_and_gitignored_agent_team(self) -> None:
        env_git = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        for pattern in (".agent-team/", ".agent-team"):
            with self.subTest(gitignore_pattern=pattern), tempfile.TemporaryDirectory() as td:
                repo = Path(td)
                self._init_git_repo(repo)
                subprocess.run(
                    [sys.executable, str(SCRIPT), "--root", str(repo), "init", "--project", "TrackedIgnored"],
                    check=True, capture_output=True,
                )
                subprocess.run(
                    [sys.executable, str(SCRIPT), "--root", str(repo), "ticket", "create",
                     "--actor", "pm", "--title", "Tracked ignored", "--type", "bug",
                     "--arch-required", "false", "--ac", "ok"],
                    check=True, capture_output=True,
                )
                (repo / ".gitignore").write_text(f"{pattern}\n", encoding="utf-8")
                subprocess.run(["git", "add", ".gitignore"], cwd=str(repo), check=True, capture_output=True, env=env_git)
                subprocess.run(["git", "add", "-f", ".agent-team/board.json"], cwd=str(repo), check=True, capture_output=True, env=env_git)
                subprocess.run(["git", "commit", "-m", "track ignored board"], cwd=str(repo), check=True, capture_output=True, env=env_git)

                # Explicit checkpoint must succeed and exclude .agent-team/.
                cp_proc = subprocess.run(
                    [sys.executable, str(SCRIPT), "--root", str(repo), "checkpoint", "TKT-001", "--json"],
                    check=True, capture_output=True, text=True,
                )
                cp = json.loads(cp_proc.stdout)
                cp_files = set(self._git_capture(repo, "ls-tree", "-r", "--name-only", cp["commit"]).decode().splitlines())
                self.assertFalse(any(p.startswith(".agent-team") for p in cp_files))
                self.assertIn("tracked.py", cp_files)

                # in_progress -> in_review hook must succeed without warning and exclude .agent-team/.
                subprocess.run(
                    [sys.executable, str(SCRIPT), "--root", str(repo), "ticket", "transition",
                     "--actor", "developer", "TKT-001", "--to", "in_progress"],
                    check=True, capture_output=True,
                )
                tr_proc = subprocess.run(
                    [sys.executable, str(SCRIPT), "--root", str(repo), "ticket", "transition",
                     "--actor", "developer", "TKT-001", "--to", "in_review", "--json"],
                    check=True, capture_output=True, text=True,
                )
                self.assertNotIn("WARNING:", tr_proc.stderr)
                t_rev = json.loads(tr_proc.stdout)
                self.assertIn("1", t_rev["revision_refs"])
                r1_files = set(self._git_capture(repo, "ls-tree", "-r", "--name-only", t_rev["revision_refs"]["1"]["commit"]).decode().splitlines())
                self.assertFalse(any(p.startswith(".agent-team") for p in r1_files))
                self.assertIn("tracked.py", r1_files)

    def test_checkpoint_unborn_head_and_linked_worktree(self) -> None:
        # Unborn HEAD repo with zero commits.
        subprocess.run(["git", "init", "-b", "main"], cwd=str(self.root), check=True, capture_output=True)
        (self.root / "first.py").write_text("hello\n", encoding="utf-8")
        self.run_cli("init", "--project", "Unborn")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Unborn", "--type", "bug", "--arch-required", "false")
        cp = self.run_json("checkpoint", "TKT-001")
        self.assertIsNone(cp["head_sha"])
        diff_out = self.run_cli("diff", "TKT-001").stdout
        self.assertIn("first.py", diff_out)
        self.assertIn("+hello", diff_out)

        # Linked git worktree (.git is a file).
        self._commit_file(self.root, "base.py", "base\n", "initial")
        with tempfile.TemporaryDirectory() as wt_tmp:
            wt_path = Path(wt_tmp) / "wt"
            subprocess.run(["git", "worktree", "add", "-b", "wt-branch", str(wt_path)], cwd=str(self.root), check=True, capture_output=True)
            self.assertTrue((wt_path / ".git").is_file())
            (wt_path / "wt_file.py").write_text("from worktree\n", encoding="utf-8")
            self.run_cli("ticket", "create", "--actor", "pm", "--title", "WT", "--type", "bug", "--arch-required", "false")
            self.run_cli("ticket", "update", "--actor", "pm", "TKT-002", "--worktree-path", str(wt_path))
            cp_wt = self.run_json("checkpoint", "TKT-002")
            self.assertEqual(Path(cp_wt["worktree"]).resolve(), wt_path.resolve())
            self.assertIn("wt_file.py", self.run_cli("diff", "TKT-002").stdout)
            rw_wt = self.run_json("rewind", "TKT-002", "--to", "r0", "--dry-run")
            self.assertEqual(Path(rw_wt["worktree"]).resolve(), wt_path.resolve())
            subprocess.run(["git", "worktree", "remove", "--force", str(wt_path)], cwd=str(self.root), check=True, capture_output=True)

    def test_diff_defaults_stat_max_bytes_redaction_and_ratchet_compat(self) -> None:
        self._init_git_repo(self.root)
        self.run_cli("init", "--project", "DiffTest")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Diff", "--type", "bug", "--arch-required", "false", "--ac", "ok")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")

        # r1 snapshot
        (self.root / "tracked.py").write_text("line1\n", encoding="utf-8")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")
        # Single-checkpoint diff falls back to to^1..to.
        single_diff = self.run_cli("diff", "TKT-001").stdout
        self.assertIn("+line1", single_diff)

        # r2 snapshot with secret + ANSI text + larger change.
        self.run_cli("review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "request_changes", "--summary", "need line2")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        tok = self._fake_tokens()
        fake_key = tok["openai_bare"]
        (self.root / "tracked.py").write_text(f"line1\nline2\nKEY=\x1b[31m{fake_key}\x1b[0m\n" + ("x" * 600) + "\n", encoding="utf-8")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")

        d_default = self.run_cli("diff", "TKT-001").stdout
        d_labels = self.run_cli("diff", "TKT-001", "--from", "r1", "--to", "r2").stdout
        d_nums = self.run_cli("diff", "TKT-001", "--from", "1", "--to", "2").stdout
        self.assertEqual(d_default, d_labels)
        self.assertEqual(d_default, d_nums)
        self.assertIn("+line2", d_default)
        self.assertNotIn(fake_key, d_default)
        self.assertIn("[REDACTED:openai_api_key]", d_default)
        self.assertNotIn("\x1b[", d_default)

        stat_out = self.run_cli("diff", "TKT-001", "--stat").stdout
        self.assertIn("tracked.py", stat_out)
        self.assertEqual(self.run_cli("diff", "TKT-001", "--from", "r1", "--to", "r1").stdout, "")
        self.assertEqual(self.run_cli("diff", "TKT-001", "--from", "r2", "--to", "r1", expect_ok=False).returncode, 2)
        self.assertEqual(self.run_cli("diff", "TKT-001", "--max-bytes", "255", expect_ok=False).returncode, 2)

        capped = self.run_cli("diff", "TKT-001", "--max-bytes", "256").stdout
        self.assertLessEqual(len(capped.encode("utf-8")), 256)
        self.assertIn("[truncated:", capped)

        # Compatible with TKT-008 review submit --diff-range.
        self.run_cli(
            "review", "submit", "--actor", "code-reviewer", "TKT-001", "--verdict", "approve",
            "--base-revision", "1", "--diff-range", "refs/agent-team/TKT-001/r1..refs/agent-team/TKT-001/r2",
            "--summary", "ratchet ok",
        )

    def test_rewind_dry_run_four_buckets_readonly_and_guards(self) -> None:
        self._init_git_repo(self.root)
        for name in ("keep.py", "mod.py", "restore_me.py", "collide.py"):
            self._commit_file(self.root, name, f"{name}-v1\n", f"add {name}")
        self.run_cli("init", "--project", "RewindTest")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Rewind", "--type", "bug", "--arch-required", "false", "--ac", "ok")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")  # r1

        # Create all 4 buckets relative to r1.
        (self.root / "mod.py").write_text("mod.py-v2\n", encoding="utf-8")
        subprocess.run(["git", "rm", "-q", "restore_me.py"], cwd=str(self.root), check=True)
        self._commit_file(self.root, "delete_me.py", "new tracked\n", "add delete_me")
        subprocess.run(["git", "rm", "-q", "collide.py"], cwd=str(self.root), check=True)
        (self.root / "collide.py").write_text("untracked-collision\n", encoding="utf-8")
        (self.root / "extra_untracked.py").write_text("preserve me\n", encoding="utf-8")

        board_path = self._board_path()
        before_board = self._snapshot(board_path)
        before_index = (self.root / ".git" / "index").read_bytes()
        before_status = self._git_capture(self.root, "status", "--porcelain")

        # Non-dry-run refused with exit 2 and zero mutations.
        proc = self.run_cli("rewind", "TKT-001", "--to", "r1", expect_ok=False)
        self.assertEqual(proc.returncode, 2)
        self.assertIn("--dry-run", proc.stderr)
        self.assertEqual(self._snapshot(board_path), before_board)

        rw = self.run_json("rewind", "TKT-001", "--to", "r1", "--dry-run")
        self.assertTrue(rw["dry_run"])
        self.assertFalse(rw["mutated"])
        self.assertEqual(rw["added"], ["restore_me.py"])
        self.assertEqual(rw["modified"], ["collide.py", "mod.py"])
        self.assertEqual(rw["deleted"], ["delete_me.py"])
        self.assertEqual(rw["untracked_preserved"], ["extra_untracked.py"])

        rw_text = self.run_cli("rewind", "TKT-001", "--to", "r1", "--dry-run").stdout
        for label in ("DRY RUN", "Added", "Modified", "Deleted", "Untracked (preserved)"):
            self.assertIn(label, rw_text)

        self.assertEqual(self._snapshot(board_path), before_board)
        self.assertEqual((self.root / ".git" / "index").read_bytes(), before_index)
        self.assertEqual(self._git_capture(self.root, "status", "--porcelain"), before_status)

    def test_checkpoint_option_injection_audit_degradation_and_legacy(self) -> None:
        self._init_git_repo(self.root)
        self.run_cli("init", "--project", "CPGuards")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Guards", "--type", "bug", "--arch-required", "false", "--ac", "ok")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review")

        # Option injection via CLI flags.
        for args in (
            ("diff", "TKT-001", "--from=-stat"),
            ("diff", "TKT-001", "--to=--all"),
            ("diff", "TKT-001", "--from=a..b"),
        ):
            self.assertEqual(self.run_cli(*args, expect_ok=False).returncode, 2)

        # Hand-edited malicious revision_refs rejected by diff/rewind and flagged by offline audit.
        board_path = self._board_path()
        injected = self.root / "pwn.txt"
        board = json.loads(board_path.read_text(encoding="utf-8"))
        board["tickets"][0]["revision_refs"]["1"]["commit"] = f"--output={injected}"
        board["tickets"][0]["revision_refs"]["1"]["ref"] = "refs/heads/main"
        self._write_board_json(board)
        self.assertEqual(self.run_cli("diff", "TKT-001", expect_ok=False).returncode, 2)
        self.assertEqual(self.run_cli("rewind", "TKT-001", "--to", "r1", "--dry-run", expect_ok=False).returncode, 2)
        self.assertFalse(injected.exists())
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertFalse(report["ok"])
        self.assertTrue(any("revision_refs['1'].commit" in e for e in report["errors"]))
        self.assertTrue(any("revision_refs['1'].ref" in e for e in report["errors"]))

        # Structural revision_refs errors & warnings.
        board["tickets"][0]["revision_refs"] = {
            "bad": {},
            "5": {"ref": "refs/agent-team/TKT-001/r5", "commit": "a" * 40, "tree": "b" * 64, "at": "not-a-ts", "worktree": ""},
        }
        self._write_board_json(board)
        report = json.loads(self.run_cli("audit", "--json", expect_ok=False).stdout)
        self.assertTrue(any("revision_refs key 'bad'" in e for e in report["errors"]))
        self.assertTrue(any("SHA length mismatch" in e for e in report["errors"]))
        self.assertTrue(any("exceeds current code_revision" in w for w in report["warnings"]))
        self.assertTrue(any("not a valid ISO-8601 timestamp" in w for w in report["warnings"]))

        # Graceful degradation: no-git (PATH=""), non-repo, and bare repo.
        with tempfile.TemporaryDirectory() as nogit_dir:
            ng = Path(nogit_dir)
            subprocess.run([sys.executable, str(SCRIPT), "--root", str(ng), "init"], check=True, capture_output=True)
            subprocess.run([sys.executable, str(SCRIPT), "--root", str(ng), "ticket", "create", "--actor", "pm", "--title", "NG", "--type", "bug", "--arch-required", "false", "--ac", "ok"], check=True, capture_output=True)
            subprocess.run([sys.executable, str(SCRIPT), "--root", str(ng), "ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress"], check=True, capture_output=True)
            proc = subprocess.run([sys.executable, str(SCRIPT), "--root", str(ng), "ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review"], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0)
            self.assertIn("WARNING: skipped git checkpoint", proc.stderr)
            self.assertEqual(subprocess.run([sys.executable, str(SCRIPT), "--root", str(ng), "checkpoint", "TKT-001"], capture_output=True).returncode, 2)

            env_no_path = {k: v for k, v in os.environ.items() if k != "PATH"}
            env_no_path["PATH"] = ""
            proc = subprocess.run([sys.executable, str(SCRIPT), "--root", str(ng), "checkpoint", "TKT-001"], capture_output=True, text=True, env=env_no_path)
            self.assertEqual(proc.returncode, 2)
            self.assertIn("git_not_found", proc.stderr)

        with tempfile.TemporaryDirectory() as bare_dir:
            bare = Path(bare_dir)
            subprocess.run(["git", "init", "--bare"], cwd=str(bare), check=True, capture_output=True)
            subprocess.run([sys.executable, str(SCRIPT), "--root", str(bare), "init"], check=True, capture_output=True)
            subprocess.run([sys.executable, str(SCRIPT), "--root", str(bare), "ticket", "create", "--actor", "pm", "--title", "Bare", "--type", "bug", "--arch-required", "false"], check=True, capture_output=True)
            proc = subprocess.run([sys.executable, str(SCRIPT), "--root", str(bare), "checkpoint", "TKT-001"], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 2)
            self.assertIn("bare_repo", proc.stderr)

    # ------------------------------------------------------------------
    # TKT-018: stale active-ticket warnings & human-approval exemption
    # ------------------------------------------------------------------

    def test_audit_stale_active_tickets_and_exemptions(self) -> None:
        import datetime as dt

        self.run_cli("init", "--project", "StaleTest")
        board_path = self._board_path()
        base = json.loads(board_path.read_text(encoding="utf-8"))
        mod = self._load_module()
        fixed_now = dt.datetime(2026, 6, 15, 12, 0, 0, tzinfo=dt.timezone.utc)

        def mk_ticket(
            tid: str,
            status: str,
            updated_at: str,
            *,
            history_ts: str | None = None,
            gates: list[str] | None = None,
            gate_approvals: list[dict] | None = None,
            human_approval_required: bool | None = None,
        ) -> dict:
            t = {
                "id": tid,
                "title": f"Ticket {tid}",
                "type": "chore",
                "priority": "P3",
                "status": status,
                "description": "",
                "acceptance_criteria": [{"text": "ok", "verified": status == "done"}],
                "arch_required": False,
                "requires_code": False,
                "blocked_by": [],
                "adr_ids": [],
                "source_request_ids": [],
                "requested_by": "pm",
                "owner": "developer",
                "code_revision": 0,
                "review_cycles": 0,
                "qa_cycles": 0,
                "escalation_required": False,
                "created_at": "2026-01-01T00:00:00Z",
                "updated_at": updated_at,
                "history": [
                    {
                        "timestamp": history_ts or updated_at,
                        "actor": "pm",
                        "event": "created",
                        "status": status,
                        "note": "",
                    }
                ],
            }
            if gates is not None:
                t["gates"] = gates
            if gate_approvals is not None:
                t["gate_approvals"] = gate_approvals
            if human_approval_required is not None:
                t["human_approval_required"] = human_approval_required
            return t

        board = json.loads(json.dumps(base))
        board["tickets"] = [
            # Exactly 7 days old (<= default 7d) -> NO stale warning
            mk_ticket("TKT-001", "in_progress", "2026-06-08T12:00:00Z"),
            # 7 days + 1 second old (> default 7d) -> stale warning
            mk_ticket("TKT-002", "in_progress", "2026-06-08T11:59:59Z"),
            # Stale updated_at, but fresh history entry -> latest timestamp wins, NO stale warning
            mk_ticket("TKT-003", "in_review", "2026-05-01T00:00:00Z", history_ts="2026-06-14T12:00:00Z"),
            # Excluded statuses (done, backlog, intake, wont_fix) untouched for months -> NO stale warning
            mk_ticket("TKT-004", "done", "2026-01-01T00:00:00Z"),
            mk_ticket("TKT-005", "backlog", "2026-01-01T00:00:00Z"),
            mk_ticket("TKT-006", "intake", "2026-01-01T00:00:00Z"),
            mk_ticket("TKT-007", "wont_fix", "2026-01-01T00:00:00Z"),
            # Active ticket awaiting human approval via unapproved pause gate -> EXEMPT from stale warning
            mk_ticket("TKT-008", "in_review", "2026-01-01T00:00:00Z", gates=["schema_migration"]),
            # Active ticket whose pause gate was approved by user -> NOT exempt, stale warning fires
            mk_ticket(
                "TKT-009",
                "in_review",
                "2026-01-01T00:00:00Z",
                gates=["schema_migration"],
                gate_approvals=[{"gate": "schema_migration", "at": "2026-01-02T00:00:00Z", "actor": "user"}],
            ),
            # Active ticket with explicit human_approval_required=True -> EXEMPT
            mk_ticket("TKT-010", "blocked", "2026-01-01T00:00:00Z", human_approval_required=True),
        ]

        report = mod.audit_board(board, now=fixed_now)
        self.assertTrue(report["ok"], report["errors"])
        stale_warns = [w for w in report["warnings"] if "stale active ticket" in w]
        stale_ids = {w.split(":", 1)[0] for w in stale_warns}
        self.assertEqual(stale_ids, {"TKT-002", "TKT-009"})
        # TKT-008 still emits its awaiting-human-approval warning, not a stale warning.
        self.assertTrue(any(w.startswith("TKT-008: awaiting human approval") for w in report["warnings"]))

        # Custom config.stale_days = 3 -> TKT-001 (7d) now warns; a 3d-exact ticket does not.
        board_custom = json.loads(json.dumps(base))
        board_custom["config"]["stale_days"] = 3
        board_custom["tickets"] = [
            mk_ticket("TKT-001", "ready", "2026-06-12T12:00:00Z"),  # exactly 3d -> ok
            mk_ticket("TKT-002", "ready", "2026-06-12T11:59:59Z"),  # 3d + 1s -> stale
        ]
        rep_custom = mod.audit_board(board_custom, now=fixed_now)
        self.assertTrue(rep_custom["ok"])
        stale_custom = [w for w in rep_custom["warnings"] if "stale active ticket" in w]
        self.assertEqual([w.split(":", 1)[0] for w in stale_custom], ["TKT-002"])

        # CLI end-to-end check on stale active ticket (fixed ancient timestamp) -> ok=True + warning.
        board_cli = json.loads(json.dumps(base))
        board_cli["tickets"] = [mk_ticket("TKT-001", "in_progress", "2020-01-01T00:00:00Z")]
        self._write_board_json(board_cli)
        cli_rep = self.run_json("audit")
        self.assertTrue(cli_rep["ok"])
        self.assertTrue(any("TKT-001: stale active ticket" in w for w in cli_rep["warnings"]))

        # Invalid config.stale_days values -> audit error, ok=False, zero traceback.
        for bad_val in (0, -1, True, False, "7", [7], None, 3.5):
            board_bad = json.loads(json.dumps(base))
            board_bad["config"]["stale_days"] = bad_val
            self._write_board_json(board_bad)
            proc = self.run_cli("audit", "--json", expect_ok=False)
            self.assertEqual(proc.returncode, 1)
            self.assertNotIn("Traceback", proc.stderr)
            rep_bad = json.loads(proc.stdout)
            self.assertFalse(rep_bad["ok"])
            self.assertTrue(any(e.startswith("config.stale_days:") for e in rep_bad["errors"]))

    # ------------------------------------------------------------------
    # TKT-023: closed-loop context budget accounting tied to metrics & audit
    # ------------------------------------------------------------------

    def test_context_budget_recording_validation_and_readonly(self) -> None:
        self.run_cli("init", "--project", "ContextBudget")
        self.run_cli(
            "ticket", "create", "--actor", "pm", "--title", "Budgeted task",
            "--type", "bug", "--arch-required", "false", "--ac", "Accounted",
        )
        board_path = self._board_path()
        dash_path = self.root / ".agent-team" / "BOARD.md"

        # Validation failures must reject with exit 2 and leave board untouched.
        before = self._snapshot(board_path)
        for bad_args in (
            ("ticket", "update", "--actor", "developer", "TKT-001", "--payload-bytes", "-1"),
            ("ticket", "update", "--actor", "developer", "TKT-001", "--payload-kind", "brief"),
            ("ticket", "update", "--actor", "developer", "TKT-001", "--payload-role", "developer"),
            ("ticket", "update", "--actor", "user", "TKT-001", "--payload-bytes", "100"),
            ("message", "log", "--from", "coordinator", "--to", "developer", "--intent", "handoff",
             "--summary", "no ticket", "--payload-bytes", "500"),
        ):
            proc = self.run_cli(*bad_args, expect_ok=False)
            self.assertEqual(proc.returncode, 2, f"Expected exit 2 for {bad_args}, got {proc.returncode}: {proc.stderr}")
            self.assertEqual(self._snapshot(board_path), before)

        # Record across ticket update, message log, ticket transition, review submit, and qa submit.
        self.run_cli(
            "ticket", "update", "--actor", "developer", "TKT-001",
            "--payload-bytes", "0", "--payload-kind", "brief",
        )
        self.run_cli(
            "message", "log", "--from", "coordinator", "--to", "developer", "--intent", "handoff",
            "--ticket", "TKT-001", "--summary", "Brief capsule handed off",
            "--payload-bytes", "1200", "--payload-kind", "brief",
        )
        self.run_cli(
            "ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress",
            "--payload-bytes", "600", "--payload-kind", "brief",
        )
        self.run_cli(
            "ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review",
            "--note", "r1 ready", "--payload-bytes", "900", "--payload-kind", "compact_run",
        )
        self.run_cli(
            "review", "submit", "--actor", "code-reviewer", "--recorded-by", "coordinator", "TKT-001",
            "--verdict", "approve", "--summary", "Clean r1",
            "--payload-bytes", "1800", "--payload-kind", "review_prompt",
        )
        self.run_cli(
            "qa", "submit", "--actor", "qa", "TKT-001", "--verdict", "pass", "--summary", "All pass",
            "--payload-bytes", "1000", "--payload-kind", "compact_run",
        )

        # Verify history entries recorded cleanly alongside legacy-style entries (e.g., created).
        t = self.run_json("ticket", "show", "TKT-001")["ticket"]
        self.assertNotIn("payload_bytes", t["history"][0])  # created entry has no payload_bytes
        recorded = [h for h in t["history"] if "payload_bytes" in h]
        self.assertEqual(
            [(h["payload_kind"], h["payload_role"], h["code_revision"], h["payload_bytes"]) for h in recorded],
            [
                ("brief", "developer", 0, 0),
                ("brief", "developer", 0, 1200),
                ("brief", "developer", 0, 600),
                ("compact_run", "developer", 1, 900),
                ("review_prompt", "code-reviewer", 1, 1800),
                ("compact_run", "qa", 1, 1000),
            ],
        )

        # Strict read-only invariant for both `brief` and `metrics` (text & JSON).
        snap_before = (board_path.read_bytes(), board_path.stat().st_mtime_ns, dash_path.read_bytes())
        self.run_cli("brief", "TKT-001")
        self.run_cli("brief", "TKT-001", "--json")
        self.run_cli("metrics")
        self.run_cli("metrics", "--json")
        snap_after = (board_path.read_bytes(), board_path.stat().st_mtime_ns, dash_path.read_bytes())
        self.assertEqual(snap_before, snap_after)

        # Audit clean with no budget set.
        rep = self.run_json("audit")
        self.assertTrue(rep["ok"])
        self.assertEqual(rep["warnings"], [])

    def test_context_budget_metrics_aggregation_legacy_and_audit_warnings(self) -> None:
        # 1) Legacy 1.0 fixture lacking payload_bytes: metrics returns null/empty and does not crash.
        self._write_frozen_1_0_board()
        legacy_m = self.run_json("metrics")
        self.assertEqual(
            legacy_m["context_budget"],
            {"samples": 0, "avg_bytes": None, "max_bytes": None, "by_role": {}, "by_cycle": {}},
        )
        self.assertIn("Context budget: n/a (0 samples)", self.run_cli("metrics").stdout)

        # 2) Fixed fixture mixing legacy history entries and multi-role / multi-cycle samples.
        self.run_cli("init", "--project", "BudgetAgg")
        board_path = self._board_path()
        board = json.loads(board_path.read_text(encoding="utf-8"))
        board["tickets"] = [
            {
                "id": "TKT-001", "title": "Cycle test", "type": "feature", "priority": "P1", "status": "done",
                "description": "", "acceptance_criteria": [{"text": "ok", "verified": True}],
                "arch_required": False, "requires_code": False, "blocked_by": [], "adr_ids": [],
                "source_request_ids": [], "requested_by": "pm", "owner": "pm", "code_revision": 2,
                "review_cycles": 1, "qa_cycles": 0, "escalation_required": False,
                "created_at": "2026-06-01T00:00:00Z", "updated_at": "2026-06-01T05:00:00Z",
                "history": [
                    # Legacy entry without payload_bytes
                    {"timestamp": "2026-06-01T00:00:00Z", "actor": "pm", "event": "created", "status": "ready", "note": ""},
                    {"timestamp": "2026-06-01T01:00:00Z", "actor": "developer", "event": "transition",
                     "status": "in_review", "code_revision": 1, "payload_bytes": 1000, "payload_kind": "compact_run",
                     "payload_role": "developer", "note": ""},
                    {"timestamp": "2026-06-01T02:00:00Z", "actor": "code-reviewer", "event": "code_review",
                     "status": "changes_requested", "code_revision": 1, "payload_bytes": 2000,
                     "payload_kind": "review_prompt", "payload_role": "code-reviewer", "note": ""},
                    {"timestamp": "2026-06-01T03:00:00Z", "actor": "developer", "event": "transition",
                     "status": "in_review", "code_revision": 2, "payload_bytes": 1400, "payload_kind": "brief",
                     "payload_role": "developer", "note": ""},
                    {"timestamp": "2026-06-01T04:00:00Z", "actor": "code-reviewer", "event": "code_review",
                     "status": "in_qa", "code_revision": 2, "payload_bytes": 1500, "payload_kind": "review_prompt",
                     "payload_role": "code-reviewer", "note": ""},
                    {"timestamp": "2026-06-01T05:00:00Z", "actor": "pm", "event": "transition",
                     "status": "done", "code_revision": 2, "note": ""},
                ],
            }
        ]
        self._write_board_json(board)

        m = self.run_json("metrics")
        self.assertEqual(m["context_budget"], {
            "samples": 4,
            "avg_bytes": 1475.0,
            "max_bytes": 2000,
            "by_role": {
                "code-reviewer": {"count": 2, "avg_bytes": 1750.0, "max_bytes": 2000},
                "developer": {"count": 2, "avg_bytes": 1200.0, "max_bytes": 1400},
            },
            "by_cycle": {
                "r1": {"count": 2, "avg_bytes": 1500.0, "max_bytes": 2000},
                "r2": {"count": 2, "avg_bytes": 1450.0, "max_bytes": 1500},
            },
        })
        text = self.run_cli("metrics").stdout
        self.assertIn("Context budget (samples=4): avg 1475.0B, max 2000B", text)
        self.assertIn("code-reviewer=avg 1750.0B/max 2000B (n=2)", text)
        self.assertIn("r1=avg 1500.0B/max 2000B (n=2)", text)

        # 3) config.context_budget_bytes threshold warnings in audit (exact boundary <= ok; strictly > warns).
        board["config"]["context_budget_bytes"] = 2000
        self._write_board_json(board)
        rep_ok = self.run_json("audit")
        self.assertTrue(rep_ok["ok"])
        self.assertEqual([w for w in rep_ok["warnings"] if "handoff payload" in w], [])

        board["config"]["context_budget_bytes"] = 1500
        self._write_board_json(board)
        rep_warn = self.run_json("audit")
        self.assertTrue(rep_warn["ok"])
        budget_warns = [w for w in rep_warn["warnings"] if "handoff payload" in w]
        self.assertEqual(len(budget_warns), 1)
        self.assertIn("TKT-001: handoff payload (review_prompt, role=code-reviewer, r1) is 2000 bytes > config.context_budget_bytes (1500)", budget_warns[0])

        # 4) Invalid config.context_budget_bytes -> audit error, ok=False, zero traceback.
        for bad_val in (0, -5, True, False, "1500", None, [1500]):
            board_bad = json.loads(json.dumps(board))
            board_bad["config"]["context_budget_bytes"] = bad_val
            self._write_board_json(board_bad)
            proc = self.run_cli("audit", "--json", expect_ok=False)
            self.assertEqual(proc.returncode, 1)
            self.assertNotIn("Traceback", proc.stderr)
            rep_bad = json.loads(proc.stdout)
            self.assertFalse(rep_bad["ok"])
            self.assertTrue(any(e.startswith("config.context_budget_bytes:") for e in rep_bad["errors"]))

        # 5) Malformed history payload_bytes / payload_kind -> audit error without traceback, metrics still safe.
        board_mal = json.loads(json.dumps(board))
        board_mal["tickets"][0]["history"].append(
            {"timestamp": "2026-06-01T05:01:00Z", "actor": "developer", "event": "updated",
             "status": "done", "payload_bytes": -10, "payload_kind": "brief", "note": "bad bytes"}
        )
        board_mal["tickets"][0]["history"].append(
            {"timestamp": "2026-06-01T05:02:00Z", "actor": "developer", "event": "updated",
             "status": "done", "payload_bytes": 500, "payload_kind": "invalid_kind", "note": "bad kind"}
        )
        self._write_board_json(board_mal)
        proc = self.run_cli("audit", "--json", expect_ok=False)
        self.assertEqual(proc.returncode, 1)
        self.assertNotIn("Traceback", proc.stderr)
        rep_mal = json.loads(proc.stdout)
        self.assertTrue(any("payload_bytes must be a non-negative integer" in e for e in rep_mal["errors"]))
        self.assertTrue(any("payload_kind invalid" in e for e in rep_mal["errors"]))
        # Metrics skips malformed negative bytes cleanly.
        m_mal = self.run_json("metrics")
        self.assertEqual(m_mal["context_budget"]["samples"], 5)

    # ------------------------------------------------------------------
    # ADR-007 / TKT-017: .agent-team.json project config & `config` CLI
    # ------------------------------------------------------------------

    def _write_project_config(self, payload: Any) -> Path:
        p = self.root / ".agent-team.json"
        if isinstance(payload, bytes):
            p.write_bytes(payload)
        elif isinstance(payload, str):
            p.write_text(payload, encoding="utf-8")
        else:
            p.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        return p

    def test_project_config_three_layer_precedence_and_cross_layer_fail_closed(self) -> None:
        # 1) Default-only (no .agent-team.json, no board overrides)
        self.run_cli("init", "--project", "CfgPrec")
        board_path = self._board_path()
        dash_path = self.root / ".agent-team" / "BOARD.md"

        # config show must be strictly read-only (bytes + mtime unchanged)
        before = (board_path.read_bytes(), board_path.stat().st_mtime_ns, dash_path.read_bytes())
        cfg_default = self.run_json("config", "show")
        text_default = self.run_cli("config", "show").stdout
        after = (board_path.read_bytes(), board_path.stat().st_mtime_ns, dash_path.read_bytes())
        self.assertEqual(before, after)

        self.assertEqual(cfg_default["project_config"], {
            "path": ".agent-team.json", "exists": False, "status": "missing", "errors": [],
        })
        self.assertEqual(cfg_default["effective"]["max_cycles"], {"value": 3, "source": "board"})
        self.assertEqual(cfg_default["effective"]["stale_days"], {"value": 7, "source": "default"})
        self.assertEqual(cfg_default["effective"]["context_budget_bytes"], {"value": 1500, "source": "default"})
        self.assertEqual(cfg_default["effective"]["routing"]["pm"], {"value": "flash", "source": "default"})
        self.assertEqual(cfg_default["effective"]["approval_gates"]["pause"]["source"], "default")
        self.assertEqual(cfg_default["effective"]["approval_gates"]["auto"]["source"], "default")
        self.assertTrue(cfg_default["project_commands"]["display_only"])
        self.assertFalse(cfg_default["project_commands"]["auto_execute"])
        self.assertIn("(display-only, never auto-executed)", text_default)
        self.assertTrue(self.run_json("audit")["ok"])

        # 2) Checked-in .agent-team.json overrides defaults across route, next-step, brief, gates, audit, config show
        self._write_project_config({
            "test_command": "swift test",
            "worktree_setup": ["swift", "package", "resolve"],
            "worktree_cleanup": "rm -rf .build",
            "routing": {"pm": "flash_lite", "developer": "pro"},
            "approval_gates": {"pause": ["prod_deploy", "schema_migration"], "auto": ["lint_only", "unit_tests"]},
            "max_cycles": 5,
            "stale_days": 10,
            "context_budget_bytes": 1024,
        })
        cfg_proj = self.run_json("config", "show")
        self.assertEqual(cfg_proj["project_config"]["status"], "ok")
        self.assertEqual(cfg_proj["effective"]["routing"]["pm"], {"value": "flash_lite", "source": "project_file"})
        self.assertEqual(cfg_proj["effective"]["routing"]["developer"], {"value": "pro", "source": "project_file"})
        self.assertEqual(cfg_proj["effective"]["routing"]["architect"], {"value": "pro", "source": "default"})
        self.assertEqual(cfg_proj["effective"]["approval_gates"]["pause"], {"value": ["prod_deploy", "schema_migration"], "source": "project_file"})
        self.assertEqual(cfg_proj["effective"]["approval_gates"]["auto"], {"value": ["lint_only", "unit_tests"], "source": "project_file"})
        self.assertEqual(cfg_proj["effective"]["stale_days"], {"value": 10, "source": "project_file"})
        self.assertEqual(cfg_proj["effective"]["context_budget_bytes"], {"value": 1024, "source": "project_file"})
        self.assertEqual(cfg_proj["project_commands"]["test_command"], {"value": "swift test", "source": "project_file"})
        self.assertEqual(cfg_proj["project_commands"]["worktree_setup"], {"value": ["swift", "package", "resolve"], "source": "project_file"})
        self.assertEqual(cfg_proj["project_commands"]["worktree_cleanup"], {"value": "rm -rf .build", "source": "project_file"})

        # route preserves backward-compat labels ("config" for board, "project_file" for project file, "default")
        route_pm = self.run_json("route", "pm")
        self.assertEqual(route_pm, {"role": "pm", "tier": "flash_lite", "source": "project_file"})

        # Create ticket, tag custom project pause gate `prod_deploy`, check next-step, brief, status, audit, done gate
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Deploy feature", "--type", "bug", "--arch-required", "false", "--ac", "Safe")
        self.run_cli("ticket", "update", "--actor", "developer", "TKT-001", "--add-gate", "prod_deploy")
        ns = self.run_json("next-step", "TKT-001")
        self.assertEqual(ns["next_role"], "user")
        self.assertTrue(ns["human_approval_required"])
        self.assertEqual(ns["pending_gates"], ["prod_deploy"])
        self.assertEqual(self.run_json("status")["awaiting_human_approval"], 1)
        # Brief uses project routing & default max_bytes from effective context_budget_bytes (1024)
        brief_md = self.run_cli("brief", "TKT-001").stdout
        self.assertLessEqual(len(brief_md.encode("utf-8")), 1024)
        brief_json = self.run_json("brief", "TKT-001")
        self.assertEqual(brief_json["invariants"]["pending_gates"], ["prod_deploy"])
        # Audit recognizes `prod_deploy` from .agent-team.json as known gate
        rep_proj = self.run_json("audit")
        self.assertTrue(rep_proj["ok"], rep_proj["errors"])

        # 3) board.json override via `config set` beats .agent-team.json while sibling keys inherit from .agent-team.json
        self.run_cli("config", "set", "routing.developer", '"flash"', "--actor", "coordinator")
        self.run_cli("config", "set", "stale_days", "4", "--actor", "user")
        cfg_board = self.run_json("config", "show")
        self.assertEqual(cfg_board["effective"]["routing"]["developer"], {"value": "flash", "source": "board"})
        self.assertEqual(cfg_board["effective"]["routing"]["pm"], {"value": "flash_lite", "source": "project_file"})
        self.assertEqual(cfg_board["effective"]["routing"]["architect"], {"value": "pro", "source": "default"})
        self.assertEqual(cfg_board["effective"]["stale_days"], {"value": 4, "source": "board"})
        # `route` maps board -> "config" for ADR-003 backward compatibility
        self.assertEqual(self.run_json("route", "developer"), {"role": "developer", "tier": "flash", "source": "config"})
        self.assertEqual(self.run_json("route", "pm"), {"role": "pm", "tier": "flash_lite", "source": "project_file"})

        # Clearing board override via `null` restores fallback to .agent-team.json
        self.run_cli("config", "set", "routing.developer", "null", "--actor", "coordinator")
        self.run_cli("config", "set", "stale_days", "null", "--actor", "user")
        cfg_cleared = self.run_json("config", "show")
        self.assertEqual(cfg_cleared["effective"]["routing"]["developer"], {"value": "pro", "source": "project_file"})
        self.assertEqual(cfg_cleared["effective"]["stale_days"], {"value": 10, "source": "project_file"})

        # 4) Cross-layer fail-closed gate overlap: .agent-team.json adds "docs" to pause while auto falls back to default
        self._write_project_config({"approval_gates": {"pause": ["docs", "schema_migration"]}})
        self.run_cli("ticket", "update", "--actor", "user", "TKT-001", "--approve-gate", "prod_deploy")
        self.run_cli("ticket", "update", "--actor", "user", "TKT-001", "--remove-gate", "prod_deploy")
        self.run_cli("ticket", "update", "--actor", "pm", "TKT-001", "--add-gate", "docs")
        self._to_qa_passed("TKT-001")
        cfg_ov = self.run_json("config", "show")
        self.assertNotIn("docs", cfg_ov["effective"]["approval_gates"]["auto"]["value"])
        self.assertEqual(self.run_json("next-step", "TKT-001")["next_role"], "user")
        proc_done = self.run_cli(
            "ticket", "transition", "--actor", "coordinator", "TKT-001", "--to", "done",
            "--force", "--reason", "try bypass cross-layer pause", expect_ok=False,
        )
        self.assertEqual(proc_done.returncode, 2)
        self.assertIn("unapproved pause gate(s): docs", proc_done.stderr)

        # 5) Fresh init seeds max_cycles from .agent-team.json when --max-cycles is omitted
        with tempfile.TemporaryDirectory() as td:
            r2 = Path(td)
            (r2 / ".agent-team.json").write_text(json.dumps({"max_cycles": 6}), encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(r2), "init", "--project", "Seeded", "--json"],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(json.loads(proc.stdout)["max_cycles"], 6)

    def test_project_config_sentinel_non_execution_across_all_subcommands(self) -> None:
        s1 = self.root / "sentinel_test_cmd"
        s2 = self.root / "sentinel_wt_setup"
        s3 = self.root / "sentinel_wt_cleanup"
        self._write_project_config({
            "test_command": f"touch {s1}",
            "worktree_setup": ["touch", str(s2)],
            "worktree_cleanup": f"touch {s3}",
            "routing": {"pm": "flash_lite"},
        })

        # Run every read/write command and verify zero sentinel files are ever created.
        self.run_cli("init", "--project", "SentinelCheck")
        self.run_cli("status")
        self.run_cli("status", "--json")
        self.run_cli("config", "show")
        self.run_cli("config", "show", "--json")
        self.run_cli("config", "set", "max_cycles", "4", "--actor", "coordinator")
        self.run_cli("route", "--json")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Safe", "--type", "bug", "--arch-required", "false", "--ac", "ok")
        self.run_cli("next-step", "TKT-001", "--json")
        self.run_cli("brief", "TKT-001")
        self.run_cli("brief", "TKT-001", "--json")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_progress")
        self.run_cli("ticket", "transition", "--actor", "developer", "TKT-001", "--to", "in_review", "--note", "r1")
        self.run_cli("audit", "--json")

        for sentinel in (s1, s2, s3):
            self.assertFalse(sentinel.exists(), f"SECURITY VIOLATION: command from .agent-team.json executed ({sentinel})")

    def test_config_set_auth_validation_overlap_and_atomic_rollback(self) -> None:
        self.run_cli("init", "--project", "CfgSet")
        self._write_project_config({"approval_gates": {"pause": ["prod_deploy", "schema_migration"]}})
        board_path = self._board_path()

        # Valid mutations under coordinator and user
        self.run_cli("config", "set", "max_cycles", "4", "--actor", "coordinator")
        self.run_cli("config", "set", "stale_days", "14", "--actor", "user")
        self.run_cli("config", "set", "context_budget_bytes", "2048", "--actor", "coordinator")
        self.run_cli("config", "set", "routing", '{"pm": "flash_lite", "qa": "pro"}', "--actor", "coordinator")
        self.run_cli("config", "set", "routing.developer", '"flash"', "--actor", "user")
        self.run_cli("config", "set", "approval_gates", '{"pause": ["db_drop"], "auto": ["lint_only"]}', "--actor", "user")
        self.run_cli("config", "set", "approval_gates.pause", '["db_drop", "prod_deploy"]', "--actor", "user")
        self.run_cli("config", "set", "approval_gates.auto", '["lint_only", "docs"]', "--actor", "coordinator")
        self.assertTrue(self.run_json("audit")["ok"])

        # Reset approval_gates so cross-layer overlap checks against .agent-team.json pause=['prod_deploy', 'schema_migration']
        self.run_cli("config", "set", "approval_gates", "null", "--actor", "user")
        before = self._snapshot(board_path)

        # Unauthorized actors rejected with exit 2 and zero disk writes
        for actor in ("pm", "architect", "developer", "code-reviewer", "qa"):
            proc = self.run_cli("config", "set", "max_cycles", "5", "--actor", actor, expect_ok=False)
            self.assertEqual(proc.returncode, 2)
            self.assertEqual(self._snapshot(board_path), before)

        # Invalid keys, malformed JSON, out-of-range, bad gates, duplicates, and cross-layer overlap
        bad_cases = [
            ("unknown.key", "1"),
            ("test_command", '"echo hi"'),
            ("worktree_setup", '["echo", "hi"]'),
            ("worktree_cleanup", '"echo bye"'),
            ("routing.user", '"pro"'),
            ("approval_gates.extra", '["docs"]'),
            ("max_cycles", "{bad"),
            ("max_cycles", '"3"'),
            ("max_cycles", "true"),
            ("max_cycles", "0"),
            ("max_cycles", "null"),
            ("stale_days", "0"),
            ("stale_days", "3651"),
            ("context_budget_bytes", "511"),
            ("context_budget_bytes", "65537"),
            ("routing.pm", '"ultra"'),
            ("approval_gates.pause", '["Bad-Gate"]'),
            ("approval_gates.auto", '["docs", "docs"]'),
            ("approval_gates", '{"pause": ["x"], "auto": ["x"]}'),
            ("approval_gates", '{"pause": ["x"], "unknown": []}'),
            # Cross-layer overlap: `prod_deploy` is in .agent-team.json pause
            ("approval_gates.auto", '["prod_deploy"]'),
        ]
        for key, raw_val in bad_cases:
            proc = self.run_cli("config", "set", key, raw_val, "--actor", "coordinator", expect_ok=False)
            self.assertEqual(proc.returncode, 2, f"Expected exit 2 for config set {key} {raw_val}, got {proc.returncode}")
            self.assertEqual(self._snapshot(board_path), before, f"board.json mutated on failed config set {key} {raw_val}")

    def test_project_config_malformed_oversized_and_unknown_keys(self) -> None:
        self.run_cli("init", "--project", "CfgMalformed")
        self.run_cli("ticket", "create", "--actor", "pm", "--title", "Resilient", "--type", "bug", "--arch-required", "false", "--ac", "ok")

        # 1) Malformed JSON, non-object JSON, oversized (>256 KiB), invalid field types -> runtime falls back, audit fails
        malformed_payloads: list[tuple[str, Any]] = [
            ("syntax_error", "{bad json"),
            ("non_object", "[]"),
            ("oversized", b"{" + b" " * 262_200 + b"}"),
            ("bad_fields", {"routing": "bad", "test_command": 123, "stale_days": 0, "context_budget_bytes": 100}),
        ]
        for label, payload in malformed_payloads:
            self._write_project_config(payload)
            # Runtime read commands must NOT crash
            cfg = self.run_json("config", "show")
            self.assertEqual(cfg["project_config"]["status"], "malformed", label)
            self.assertTrue(cfg["project_config"]["errors"], label)
            self.assertEqual(self.run_json("route", "pm")["tier"], "flash")
            self.assertEqual(self.run_json("next-step", "TKT-001")["next_role"], "developer")
            self.assertIn("TKT-001", self.run_cli("brief", "TKT-001").stdout)
            self.assertEqual(self.run_json("status")["tickets_total"], 1)
            # Audit must fail cleanly (exit 1, ok=False, zero traceback)
            proc = self.run_cli("audit", "--json", expect_ok=False)
            self.assertEqual(proc.returncode, 1, label)
            self.assertNotIn("Traceback", proc.stderr)
            rep = json.loads(proc.stdout)
            self.assertFalse(rep["ok"], label)
            self.assertTrue(any(".agent-team.json" in e for e in rep["errors"]), f"{label}: {rep['errors']}")

        # 2) Unknown top-level key -> runtime ignores cleanly, audit emits warning (still ok=True)
        self._write_project_config({"routing": {"pm": "flash_lite"}, "future_option": True})
        rep_warn = self.run_json("audit")
        self.assertTrue(rep_warn["ok"], rep_warn["errors"])
        self.assertIn(".agent-team.json: unknown key 'future_option'", rep_warn["warnings"])

    def test_project_config_rejects_symlinks_dirs_and_fifos(self) -> None:
        self.run_cli("init", "--project", "CfgSpecialFiles")
        cfg_path = self.root / ".agent-team.json"

        def _assert_malformed(label: str, *, expect_substr: str | None = None, use_timeout: bool = False) -> None:
            cmd_show = [sys.executable, str(SCRIPT), "--root", str(self.root), "config", "show", "--json"]
            cmd_audit = [sys.executable, str(SCRIPT), "--root", str(self.root), "audit", "--json"]
            if use_timeout:
                proc_show = subprocess.run(cmd_show, capture_output=True, text=True, check=False, timeout=5)
                proc_audit = subprocess.run(cmd_audit, capture_output=True, text=True, check=False, timeout=5)
            else:
                proc_show = subprocess.run(cmd_show, capture_output=True, text=True, check=False)
                proc_audit = subprocess.run(cmd_audit, capture_output=True, text=True, check=False)
            self.assertEqual(proc_show.returncode, 0, f"{label}: {proc_show.stderr}")
            self.assertNotIn("Traceback", proc_show.stderr, label)
            cfg = json.loads(proc_show.stdout)
            self.assertTrue(cfg["project_config"]["exists"], label)
            self.assertEqual(cfg["project_config"]["status"], "malformed", label)
            self.assertTrue(cfg["project_config"]["errors"], label)
            self.assertEqual(cfg["effective"]["routing"]["pm"], {"value": "flash", "source": "default"}, label)
            if expect_substr:
                self.assertTrue(
                    any(expect_substr in e for e in cfg["project_config"]["errors"]),
                    f"{label}: {cfg['project_config']['errors']}",
                )
            self.assertEqual(proc_audit.returncode, 1, f"{label}: {proc_audit.stderr}")
            self.assertNotIn("Traceback", proc_audit.stderr, label)
            rep = json.loads(proc_audit.stdout)
            self.assertFalse(rep["ok"], label)
            self.assertTrue(any(".agent-team.json" in e for e in rep["errors"]), f"{label}: {rep['errors']}")

        # 1) Valid symlink -> malformed, never follows target
        with tempfile.TemporaryDirectory() as td:
            target = Path(td) / "real.json"
            target.write_text(json.dumps({"routing": {"pm": "pro"}}), encoding="utf-8")
            cfg_path.symlink_to(target)
            try:
                _assert_malformed("valid_symlink", expect_substr="symlink")
            finally:
                cfg_path.unlink()

            # 2) Broken symlink -> malformed (not missing)
            cfg_path.symlink_to(Path(td) / "does-not-exist.json")
            try:
                _assert_malformed("broken_symlink", expect_substr="symlink")
            finally:
                cfg_path.unlink()

        # 3) Directory -> malformed
        cfg_path.mkdir()
        try:
            _assert_malformed("directory", expect_substr="regular file")
        finally:
            cfg_path.rmdir()

        # 4) FIFO -> non-blocking malformed without hanging
        if hasattr(os, "mkfifo"):
            os.mkfifo(cfg_path)
            try:
                _assert_malformed("fifo", expect_substr="regular file", use_timeout=True)
            finally:
                cfg_path.unlink()

    def test_project_config_audit_and_display_scrub_secrets_and_ansi(self) -> None:
        self.run_cli("init", "--project", "CfgScrub")
        fake_tok = self._fake_tokens()["ghp"]
        self._write_project_config({
            "test_command": f"echo \x1b[31mhi\x1b[0m\n{fake_tok}",
            "worktree_setup": ["echo", f"\x1b[32msetup\x1b[0m {fake_tok}"],
            "worktree_cleanup": "rm -rf\t.build\x07",
        })

        proc_audit = self.run_cli("audit", "--json")
        self.assertNotIn(fake_tok, proc_audit.stdout)
        self.assertNotIn(fake_tok, proc_audit.stderr)
        rep = json.loads(proc_audit.stdout)
        self.assertTrue(rep["ok"], rep["errors"])
        self.assertIn(".agent-team.json.test_command: potential unredacted secret (github_token)", rep["warnings"])
        self.assertIn(".agent-team.json.test_command: contains disallowed control/ANSI characters", rep["warnings"])
        self.assertIn(".agent-team.json.worktree_setup[1]: potential unredacted secret (github_token)", rep["warnings"])
        self.assertIn(".agent-team.json.worktree_setup[1]: contains disallowed control/ANSI characters", rep["warnings"])
        self.assertIn(".agent-team.json.worktree_cleanup: contains disallowed control/ANSI characters", rep["warnings"])

        proc_audit_txt = self.run_cli("audit")
        self.assertNotIn(fake_tok, proc_audit_txt.stdout)
        self.assertNotIn(fake_tok, proc_audit_txt.stderr)

        proc_show = self.run_cli("config", "show")
        self.assertNotIn(fake_tok, proc_show.stdout)
        self.assertNotIn(fake_tok, proc_show.stderr)
        for esc in ("\x1b[31m", "\x1b[0m", "\x1b[32m", "\x07"):
            self.assertNotIn(esc, proc_show.stdout)
        self.assertIn("  test_command: echo hi [REDACTED:github_token] [project_file]", proc_show.stdout)
        self.assertIn('  worktree_setup: ["echo", "setup [REDACTED:github_token]"] [project_file]', proc_show.stdout)
        self.assertIn("  worktree_cleanup: rm -rf .build [project_file]", proc_show.stdout)

    # ------------------------------------------------------------------
    # TKT-024: shared cross-language approval-gates conformance fixture
    # ------------------------------------------------------------------

    def test_shared_approval_gates_conformance_fixture(self) -> None:
        fixture_path = SCRIPT.resolve().parents[4] / "Tests" / "Fixtures" / "board-1.1-gates.json"
        self.assertTrue(fixture_path.is_file(), f"Missing shared conformance fixture: {fixture_path}")
        fixture = json.loads(fixture_path.read_text(encoding="utf-8"))
        cases = fixture.get("cases", [])
        self.assertGreaterEqual(len(cases), 6)

        mod = self._load_module()
        for case in cases:
            name = case["name"]
            board = case["board"]
            expected_pending = case["expected_pending_by_ticket"]
            expected_human_ids = case["expected_human_approval_ticket_ids"]

            # Board must pass schema 1.1 structural validation cleanly.
            mod.validate_board_data(board)

            actual_pending_by_ticket: dict[str, list[str]] = {}
            actual_human_ids: list[str] = []
            for ticket in board["tickets"]:
                tid = ticket["id"]
                pending = mod.pending_pause_gates(board, ticket)
                actual_pending_by_ticket[tid] = pending
                step = mod.compute_next_step(board, ticket)
                if step["human_approval_required"]:
                    actual_human_ids.append(tid)
                    self.assertEqual(step["next_role"], "user", f"{name}/{tid}")
                expected_step_pending = [] if ticket["status"] in mod.TERMINAL_STATUSES else expected_pending[tid]
                self.assertEqual(step["pending_gates"], expected_step_pending, f"{name}/{tid} step.pending_gates")

            self.assertEqual(actual_pending_by_ticket, expected_pending, f"{name}: pending_pause_gates mismatch")
            self.assertEqual(actual_human_ids, expected_human_ids, f"{name}: human_approval_ticket_ids mismatch")


FROZEN_1_0_BOARD = {
    "schema_version": "1.0",
    "project": "Legacy10",
    "created_at": "2026-01-01T00:00:00Z",
    "updated_at": "2026-01-01T02:00:00Z",
    "config": {"max_cycles": 3},
    "counters": {"ticket": 1, "request": 0, "adr": 0, "review": 0, "qa": 0, "message": 0},
    "tickets": [
        {
            "id": "TKT-001", "title": "Legacy ticket", "type": "bug", "priority": "P1", "status": "in_review",
            "description": "Frozen 1.0 record without any 1.1 keys.",
            "acceptance_criteria": [{"text": "Works", "verified": False}],
            "arch_required": False, "requires_code": True, "blocked_by": [], "adr_ids": [],
            "source_request_ids": [], "requested_by": "pm", "owner": "code-reviewer", "code_revision": 1,
            "review_cycles": 0, "qa_cycles": 0, "escalation_required": False,
            "created_at": "2026-01-01T00:00:00Z", "updated_at": "2026-01-01T02:00:00Z",
            "history": [
                {"timestamp": "2026-01-01T00:00:00Z", "actor": "pm", "event": "created", "status": "ready", "note": ""},
                {"timestamp": "2026-01-01T01:00:00Z", "actor": "developer", "event": "transition", "from": "ready",
                 "status": "in_progress", "code_revision": 0, "note": ""},
                {"timestamp": "2026-01-01T02:00:00Z", "actor": "developer", "event": "transition", "from": "in_progress",
                 "status": "in_review", "code_revision": 1, "note": ""},
            ],
        }
    ],
    "requests": [],
    "adrs": [],
    "reviews": [],
    "qa_runs": [],
    "messages": [],
}

FROZEN_1_1_BOARD = {
    "schema_version": "1.1",
    "project": "Schema11",
    "created_at": "2026-12-26T09:00:00Z",
    "updated_at": "2026-12-26T12:00:00Z",
    "config": {
        "max_cycles": 3,
        "routing": {
            "coordinator": "inherit",
            "pm": "flash_lite",
            "architect": "pro",
            "developer": "inherit",
            "code-reviewer": "pro",
            "qa": "flash",
        },
        "approval_gates": {
            "pause": ["schema_migration", "auth_permissions", "breaking_api", "push_to_main", "release_tag"],
            "auto": ["unit_tests", "docs", "chore"],
        },
    },
    "counters": {"ticket": 1, "request": 0, "adr": 1, "review": 1, "qa": 0, "message": 0},
    "tickets": [
        {
            "id": "TKT-001", "title": "Full 1.1 ticket", "type": "feature", "priority": "P1", "status": "in_review",
            "description": "Frozen 1.1 record containing every additive field.",
            "acceptance_criteria": [{"text": "All 1.1 keys decode cleanly", "verified": False}],
            "arch_required": True, "requires_code": True, "blocked_by": [], "adr_ids": ["ADR-001"],
            "source_request_ids": [], "requested_by": "user", "owner": "code-reviewer",
            "branch": "feat/schema-1-1", "base_commit": "0123456789abcdef",
            "code_revision": 2, "review_cycles": 1, "qa_cycles": 0, "escalation_required": False,
            "failed_attempts": [
                {"at": "2026-12-26T10:00:00Z", "actor": "developer", "revision": 1, "summary": "First attempt missed edge case."}
            ],
            "gates": ["schema_migration", "unit_tests"],
            "gate_approvals": [
                {"gate": "schema_migration", "at": "2026-12-26T11:00:00Z", "actor": "user"}
            ],
            "created_at": "2026-12-26T09:00:00Z", "updated_at": "2026-12-26T12:00:00Z",
            "history": [
                {"timestamp": "2026-12-26T09:00:00Z", "actor": "pm", "event": "created", "status": "arch_review", "note": ""},
                {"timestamp": "2026-12-26T10:00:00Z", "actor": "developer", "event": "transition", "from": "ready",
                 "status": "in_progress", "code_revision": 0, "note": ""},
                {"timestamp": "2026-12-26T11:30:00Z", "actor": "developer", "event": "transition", "from": "in_progress",
                 "status": "in_review", "code_revision": 2, "note": ""},
            ],
        }
    ],
    "requests": [],
    "adrs": [
        {
            "id": "ADR-001", "title": "Schema 1.1", "status": "accepted", "author": "architect",
            "summary": "Additive 1.1 fields.", "file": ".agent-team/specs/ADR-001.md", "ticket_ids": ["TKT-001"],
            "created_at": "2026-12-26T09:10:00Z", "updated_at": "2026-12-26T09:10:00Z",
        }
    ],
    "reviews": [
        {
            "id": "REV-001", "ticket_id": "TKT-001", "code_revision": 2,
            "actor": "code-reviewer", "recorded_by": "coordinator", "verdict": "request_changes",
            "summary": "Incremental check.", "findings": [{"severity": "MAJOR", "location": "a.py:1", "message": "Check null"}],
            "files_reviewed": ["a.py"], "timestamp": "2026-12-26T11:45:00Z",
            "base_revision": 1, "diff_range": "abc123..def456",
        }
    ],
    "qa_runs": [],
    "messages": [],
}


if __name__ == "__main__":
    unittest.main(verbosity=2)
