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

        # ADR with pipes, newlines, and backticks in both title and file path
        self.run_cli(
            "adr", "create",
            "--actor", "architect",
            "--title", "ADR | Title\nWith `Code`",
            "--file", "specs/ADR|001`weird`\nname.md",
            "--ticket", tkt["id"],
        )

        # Handoff message with pipes, newlines, and backticks
        self.run_cli(
            "message", "log",
            "--from", "developer",
            "--to", "coordinator",
            "--intent", "handoff",
            "--ticket", tkt["id"],
            "--summary", "Done | part1\r\npart2\rpart3 `ok`",
        )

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


if __name__ == "__main__":
    unittest.main(verbosity=2)
