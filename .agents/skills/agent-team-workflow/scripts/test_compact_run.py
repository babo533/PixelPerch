#!/usr/bin/env python3
"""Unit and CLI tests for compact_run.py (stdlib only)."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "compact_run.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("compact_run_under_test", SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


CR = _load_module()

UNITTEST_FAIL_FIXTURE = """\
..F.E.s
======================================================================
ERROR: test_boom (pkg.test_mod.T.test_boom)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "pkg/test_mod.py", line 10, in test_boom
    raise RuntimeError("boom")
RuntimeError: boom

======================================================================
FAIL: test_eq (pkg.test_mod.T.test_eq)
----------------------------------------------------------------------
Traceback (most recent call last):
  File "pkg/test_mod.py", line 5, in test_eq
    self.assertEqual(1, 2)
AssertionError: 1 != 2

----------------------------------------------------------------------
Ran 7 tests in 0.012s

FAILED (failures=1, errors=1, skipped=1)
"""

UNITTEST_OK_FIXTURE = """\
.....
----------------------------------------------------------------------
Ran 5 tests in 0.004s

OK
"""

PYTEST_FIXTURE = """\
============================= test session starts ==============================
collected 14 items

tests/test_a.py ..F.......s.xE                                           [100%]

=================================== FAILURES ===================================
_________________________________ test_thing __________________________________

    def test_thing():
>       assert add(1, 1) == 3
E       assert 2 == 3

tests/test_a.py:7: AssertionError
=========================== short test summary info ============================
FAILED tests/test_a.py::test_thing - assert 2 == 3
ERROR tests/test_a.py::test_setup - RuntimeError
========= 1 failed, 10 passed, 1 skipped, 1 xfailed, 1 error in 0.42s ==========
"""

XCTEST_FIXTURE = """\
Test Suite 'All tests' started at 2026-12-26 09:00:00.000
Test Suite 'MathTests' started at 2026-12-26 09:00:00.001
Test Case 'MathTests.testAdd' started at 2026-12-26 09:00:00.002
Test Case 'MathTests.testAdd' passed (0.001 seconds)
Test Case 'MathTests.testSub' started at 2026-12-26 09:00:00.003
/src/Tests/MathTests.swift:12: error: MathTests.testSub : XCTAssertEqual failed: ("1") is not equal to ("2")
Test Case 'MathTests.testSub' failed (0.002 seconds)
Test Case 'MathTests.testSkip' started at 2026-12-26 09:00:00.004
Test Case 'MathTests.testSkip' skipped (0.000 seconds)
Test Suite 'MathTests' failed at 2026-12-26 09:00:00.005
\t Executed 3 tests, with 1 test skipped and 1 failure (0 unexpected) in 0.003 (0.003) seconds
Test Suite 'All tests' failed at 2026-12-26 09:00:00.006
\t Executed 3 tests, with 1 test skipped and 1 failure (0 unexpected) in 0.003 (0.004) seconds
"""

SWIFT_TESTING_FIXTURE = """\
\u25c7 Test run started.
\u25c7 Test addition() started.
\u25c7 Test division() started.
\u2714 Test addition() passed after 0.001 seconds.
\u2718 Test division() recorded an issue at MathTests.swift:9:5: Expectation failed: 1 == 2
\u2718 Test division() failed after 0.002 seconds with 1 issue.
\u2718 Test run with 4 tests in 2 suites failed after 0.003 seconds with 1 issue.
"""


class ParseCountsTest(unittest.TestCase):
    def _lines(self, text: str) -> list[str]:
        return text.splitlines()

    def test_unittest_failure_counts(self) -> None:
        c = CR.parse_counts(self._lines(UNITTEST_FAIL_FIXTURE))
        self.assertEqual(c["frameworks"], ["unittest"])
        self.assertEqual((c["total"], c["passed"], c["failed"], c["errors"], c["skipped"]), (7, 4, 1, 1, 1))

    def test_unittest_ok_counts(self) -> None:
        c = CR.parse_counts(self._lines(UNITTEST_OK_FIXTURE))
        self.assertEqual((c["total"], c["passed"], c["failed"], c["errors"], c["skipped"]), (5, 5, 0, 0, 0))

    def test_pytest_counts(self) -> None:
        c = CR.parse_counts(self._lines(PYTEST_FIXTURE))
        self.assertEqual(c["frameworks"], ["pytest"])
        # skipped includes xfailed
        self.assertEqual((c["total"], c["passed"], c["failed"], c["errors"], c["skipped"]), (14, 10, 1, 1, 2))

    def test_pytest_short_form_counts(self) -> None:
        c = CR.parse_counts(["3 passed in 0.01s"])
        self.assertEqual((c["frameworks"], c["passed"], c["total"]), (["pytest"], 3, 3))

    def test_xctest_counts(self) -> None:
        c = CR.parse_counts(self._lines(XCTEST_FIXTURE))
        self.assertEqual(c["frameworks"], ["xctest"])
        self.assertEqual((c["total"], c["passed"], c["failed"], c["errors"], c["skipped"]), (3, 1, 1, 0, 1))

    def test_swift_testing_counts(self) -> None:
        c = CR.parse_counts(self._lines(SWIFT_TESTING_FIXTURE))
        self.assertEqual(c["frameworks"], ["swift-testing"])
        self.assertEqual((c["total"], c["passed"], c["failed"]), (4, 3, 1))

    def test_swift_test_combined_xctest_and_swift_testing_are_summed(self) -> None:
        c = CR.parse_counts(self._lines(XCTEST_FIXTURE + SWIFT_TESTING_FIXTURE))
        self.assertEqual(c["frameworks"], ["xctest", "swift-testing"])
        self.assertEqual((c["total"], c["passed"], c["failed"], c["skipped"]), (7, 4, 2, 1))

    def test_no_recognized_output(self) -> None:
        self.assertIsNone(CR.parse_counts(["hello", "world"]))


class ExtractFailuresTest(unittest.TestCase):
    def test_unittest_blocks_only(self) -> None:
        out = CR.extract_failures(UNITTEST_FAIL_FIXTURE.splitlines())
        text = "\n".join(out)
        self.assertIn("ERROR: test_boom", text)
        self.assertIn("RuntimeError: boom", text)
        self.assertIn("FAIL: test_eq", text)
        self.assertIn("AssertionError: 1 != 2", text)
        self.assertNotIn("Ran 7 tests", text)
        self.assertNotIn("..F.E.s", text)

    def test_pytest_failure_section_and_summary(self) -> None:
        text = "\n".join(CR.extract_failures(PYTEST_FIXTURE.splitlines()))
        self.assertIn("assert 2 == 3", text)
        self.assertIn("FAILED tests/test_a.py::test_thing", text)
        self.assertNotIn("collected 14 items", text)
        self.assertNotIn("1 failed, 10 passed", text)

    def test_xctest_and_swift_testing_failure_lines(self) -> None:
        text = "\n".join(CR.extract_failures(XCTEST_FIXTURE.splitlines()))
        self.assertIn("error: MathTests.testSub", text)
        self.assertIn("Test Case 'MathTests.testSub' failed", text)
        self.assertNotIn("testAdd' passed", text)
        st = "\n".join(CR.extract_failures(SWIFT_TESTING_FIXTURE.splitlines()))
        self.assertIn("Test division() failed", st)
        self.assertNotIn("addition() passed", st)

    def test_bare_traceback(self) -> None:
        lines = ["starting", "Traceback (most recent call last):", '  File "x.py", line 1', "ValueError: bad", "after"]
        self.assertEqual(CR.extract_failures(lines), lines[1:4])

    def test_truncate(self) -> None:
        kept, omitted = CR.truncate([str(i) for i in range(100)], 10)
        self.assertEqual(kept, [str(i) for i in range(10)])
        self.assertEqual(omitted, 90)
        self.assertEqual(CR.truncate(["a"], 10), (["a"], 0))


class CompactRunCliTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self._logs: list[str] = []

    def tearDown(self) -> None:
        for p in self._logs:
            try:
                os.unlink(p)
            except OSError:
                pass
        self._tmp.cleanup()

    def run_cr(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args], capture_output=True, text=True, check=False
        )

    def _fixture_cmd(self, text: str, code: int) -> list[str]:
        fx = self.tmp / "fx.txt"
        fx.write_text(text, encoding="utf-8")
        return [sys.executable, "-c", f"import sys; sys.stdout.write(open({str(fx)!r}, encoding='utf-8').read()); sys.exit({code})"]

    def _track_log(self, stdout: str) -> str:
        for line in stdout.splitlines():
            if line.startswith("log: "):
                path = line[len("log: "):]
                self._logs.append(path)
                return path
        self.fail(f"no log path printed:\n{stdout}")

    def test_exit_code_passthrough_and_failure_excerpt(self) -> None:
        proc = self.run_cr("--", *self._fixture_cmd(UNITTEST_FAIL_FIXTURE, 3))
        self.assertEqual(proc.returncode, 3)
        self.assertIn("exit=3", proc.stdout)
        self.assertIn("passed=4 failed=1 errors=1 skipped=1 total=7 (unittest)", proc.stdout)
        self.assertIn("--- failures ---", proc.stdout)
        self.assertIn("AssertionError: 1 != 2", proc.stdout)
        self.assertNotIn("..F.E.s", proc.stdout)
        log_path = self._track_log(proc.stdout)
        self.assertEqual(Path(log_path).read_text(encoding="utf-8"), UNITTEST_FAIL_FIXTURE)

    def test_success_prints_no_log_body(self) -> None:
        proc = self.run_cr("--", *self._fixture_cmd(UNITTEST_OK_FIXTURE, 0))
        self.assertEqual(proc.returncode, 0)
        self._track_log(proc.stdout)
        self.assertIn("passed=5", proc.stdout)
        self.assertNotIn("---", proc.stdout)
        self.assertNotIn("Ran 5 tests", proc.stdout)
        self.assertEqual(len(proc.stdout.strip().splitlines()), 3)

    def test_stderr_is_captured_in_combined_log(self) -> None:
        proc = self.run_cr("--", sys.executable, "-c", "import sys; print('out'); print('err', file=sys.stderr)")
        self.assertEqual(proc.returncode, 0)
        log_path = self._track_log(proc.stdout)
        self.assertEqual(sorted(Path(log_path).read_text().split()), ["err", "out"])

    def test_truncation_to_max_lines(self) -> None:
        body = "Traceback (most recent call last):\n" + "".join(f"  frame {i}\n" for i in range(200)) + "ValueError: x\n"
        proc = self.run_cr("--max-lines", "5", "--", *self._fixture_cmd(body, 1))
        self.assertEqual(proc.returncode, 1)
        self._track_log(proc.stdout)
        excerpt = proc.stdout.split("--- failures ---\n", 1)[1].splitlines()
        self.assertEqual(excerpt[:5], ["Traceback (most recent call last):"] + [f"  frame {i}" for i in range(4)])
        self.assertIn("197 more line(s) omitted", excerpt[5])
        self.assertEqual(len(excerpt), 6)

    def test_default_max_lines_is_60(self) -> None:
        body = "".join(f"FAILED t::test_{i}\n" for i in range(100))
        res = json.loads(self.run_cr("--json", "--", *self._fixture_cmd(body, 1)).stdout)
        self._logs.append(res["log_path"])
        self.assertEqual(len(res["failure_excerpt"]), 60)
        self.assertEqual(res["omitted_lines"], 40)
        self.assertTrue(res["truncated"])

    def test_unrecognized_failure_falls_back_to_tail(self) -> None:
        body = "".join(f"line {i}\n" for i in range(10))
        res = json.loads(self.run_cr("--json", "--max-lines", "3", "--", *self._fixture_cmd(body, 2)).stdout)
        self._logs.append(res["log_path"])
        self.assertEqual(res["exit_code"], 2)
        self.assertEqual(res["excerpt_kind"], "tail")
        self.assertEqual(res["failure_excerpt"], ["line 7", "line 8", "line 9"])

    def test_json_schema(self) -> None:
        proc = self.run_cr("--json", "--", *self._fixture_cmd(PYTEST_FIXTURE, 1))
        self.assertEqual(proc.returncode, 1)
        res = json.loads(proc.stdout)
        self._logs.append(res["log_path"])
        self.assertEqual(
            set(res),
            {"command", "exit_code", "duration_seconds", "log_path", "error", "tests",
             "failure_excerpt", "excerpt_kind", "truncated", "omitted_lines"},
        )
        self.assertEqual(res["exit_code"], 1)
        self.assertIsInstance(res["duration_seconds"], float)
        self.assertTrue(Path(res["log_path"]).is_file())
        self.assertIsNone(res["error"])
        self.assertEqual(res["tests"]["frameworks"], ["pytest"])
        self.assertEqual(res["tests"]["failed"], 1)
        self.assertEqual(res["excerpt_kind"], "failures")
        self.assertIsInstance(res["failure_excerpt"], list)

    def test_missing_command_exit_127_without_traceback(self) -> None:
        proc = self.run_cr("--", "definitely-not-a-real-command-xyz", "arg")
        self.assertEqual(proc.returncode, 127)
        self.assertNotIn("Traceback", proc.stderr + proc.stdout)
        err_lines = proc.stderr.strip().splitlines()
        self.assertEqual(len(err_lines), 1)
        self.assertIn("command not found: definitely-not-a-real-command-xyz", err_lines[0])
        proc_j = self.run_cr("--json", "--", "definitely-not-a-real-command-xyz")
        self.assertEqual(proc_j.returncode, 127)
        res = json.loads(proc_j.stdout)
        self._logs.append(res["log_path"])
        self.assertEqual(res["exit_code"], 127)
        self.assertIn("command not found", res["error"])

    def test_usage_errors(self) -> None:
        self.assertEqual(self.run_cr("--json").returncode, 2)
        self.assertEqual(self.run_cr("--max-lines", "abc", "--", "true").returncode, 2)
        self.assertEqual(self.run_cr("--bogus", "--", "true").returncode, 2)

    # --- REV-009 regressions (r2) ---------------------------------------------

    def test_option_scan_stops_at_first_non_option(self) -> None:
        # A later '--' belongs to the command, not to compact_run.
        opts, cmd = CR._split_argv(["--json", "echo", "--", "x"])
        self.assertEqual((opts, cmd), (["--json"], ["echo", "--", "x"]))
        opts, cmd = CR._split_argv(["--max-lines", "5", "--", "a", "--json"])
        self.assertEqual((opts, cmd), (["--max-lines", "5"], ["a", "--json"]))
        proc = self.run_cr(sys.executable, "-c", "import sys; print(sys.argv[1:])", "--", "--json")
        self.assertEqual(proc.returncode, 0)
        log_path = self._track_log(proc.stdout)
        self.assertIn("['--', '--json']", Path(log_path).read_text())

    def test_max_lines_zero_still_prints_omitted_note(self) -> None:
        proc = self.run_cr("--max-lines", "0", "--", *self._fixture_cmd(UNITTEST_FAIL_FIXTURE, 1))
        self.assertEqual(proc.returncode, 1)
        log_path = self._track_log(proc.stdout)
        self.assertIn("--- failures ---", proc.stdout)
        self.assertIn(f"more line(s) omitted; full log: {log_path}", proc.stdout)
        self.assertNotIn("AssertionError", proc.stdout)

    def test_non_executable_file_exits_126(self) -> None:
        script = self.tmp / "not_exec.sh"
        script.write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
        os.chmod(script, 0o644)
        proc = self.run_cr("--", str(script))
        self.assertEqual(proc.returncode, 126)
        self.assertNotIn("Traceback", proc.stderr)
        self.assertEqual(len(proc.stderr.strip().splitlines()), 1)
        self.assertIn("permission denied", proc.stderr)

    def test_signal_kill_maps_to_128_plus_signal(self) -> None:
        proc = self.run_cr("--", sys.executable, "-c", "import os, signal; os.kill(os.getpid(), signal.SIGTERM)")
        self.assertEqual(proc.returncode, 143)
        self._track_log(proc.stdout)
        self.assertIn("exit=143", proc.stdout)

    def test_pytest_summary_regex_is_redos_safe(self) -> None:
        evil = " ".join(["1234"] * 40)
        script = (
            "import importlib.util, sys\n"
            f"spec = importlib.util.spec_from_file_location('cr', {str(SCRIPT)!r})\n"
            "m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)\n"
            f"line = {evil!r}\n"
            "assert m.PYTEST_SUMMARY_RE.match(line) is None\n"
            "m.summarize([line, line + ' x' * 5000, '=' * 30 + ' ' + line], 1, 60)\n"
            "print('done')\n"
        )
        proc = subprocess.run([sys.executable, "-c", script], capture_output=True, text=True, timeout=5, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("done", proc.stdout)
        # Valid summaries still parse after the fix.
        self.assertIsNotNone(CR.PYTEST_SUMMARY_RE.match("==== 1 failed, 2 passed in 0.10s ===="))

    def test_swift_testing_skipped_counted(self) -> None:
        text = (
            "\u2714 Test a() passed after 0.001 seconds.\n"
            "\u2794 Test b() skipped.\n"
            "\u2714 Test run with 3 tests in 1 suite passed after 0.002 seconds.\n"
        )
        c = CR.parse_counts(text.splitlines())
        self.assertEqual((c["total"], c["passed"], c["failed"], c["skipped"]), (3, 2, 0, 1))


if __name__ == "__main__":
    unittest.main(verbosity=2)
