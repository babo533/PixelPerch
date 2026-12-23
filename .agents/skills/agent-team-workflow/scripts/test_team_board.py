#!/usr/bin/env python3
"""Unit, integration, RBAC, state-machine, and concurrency tests for team_board.py."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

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
        self.assertEqual(audit["schema_version"], "1.0")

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
                self.assertEqual(reloaded["schema_version"], version)

                # Audit passes; minor > 0 produces forward-compatibility warning
                audit = self.run_json("audit")
                self.assertTrue(audit["ok"])
                self.assertEqual(audit["schema_version"], version)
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
                self._assert_board_error_cli(("status",), str(board_path), bad_ver, "1.0", "incompatible")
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
                self.assertEqual(report["schema_version"], "1.0")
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
        self.assertEqual(report["schema_version"], "1.0")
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


if __name__ == "__main__":
    unittest.main(verbosity=2)

