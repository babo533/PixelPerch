#!/usr/bin/env python3
"""Run a test/build command and print a compact, token-cheap summary.

Usage:
    compact_run.py [--max-lines N] [--json] -- <cmd> [args...]

Behavior:
  - Runs <cmd> (stdin=/dev/null), capturing combined stdout+stderr into a temp log file.
  - Exits with the command's exit code (127 if the command is not found,
    126 if it is not executable, 128+SIG if killed by a signal).
  - Prints exit code, duration, the log path, and pass/fail counts detected
    from unittest, pytest, XCTest, and swift-testing (`swift test`) output.
  - On failure prints only failure blocks/tracebacks (truncated to N lines,
    default 60); falls back to the log tail when no block is recognized.
    On success no log body is printed.
  - Option scanning stops at the first non-option token or at `--`.
  - Lines longer than MAX_SCAN_LINE_CHARS are cut before pattern matching and
    in the printed excerpt (bounded regex cost; the full text stays in the log).

Temp-log retention: the combined log is written with tempfile.mkstemp
(prefix `compact_run_`, suffix `.log`) in the system temp dir and is NEVER
deleted by this script, so agents can open it after the run. Clean up with
`rm "${TMPDIR:-/tmp}"/compact_run_*.log` when no longer needed.

Zero third-party dependencies (Python 3.10+ standard library only).
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import time
from typing import Any

DEFAULT_MAX_LINES = 60
MAX_SCAN_LINE_CHARS = 1000

# --- count patterns ---------------------------------------------------------
UNITTEST_RAN_RE = re.compile(r"^Ran (\d+) tests? in [\d.]+s")
UNITTEST_RESULT_RE = re.compile(r"^(OK|FAILED)\b(?: \((.*)\))?")
# Separator between "<n> <word>" tokens is mandatory -> no nested ambiguous quantifier (ReDoS-safe).
PYTEST_SUMMARY_RE = re.compile(r"^=*\s*(\d+ \w+(?:, \d+ \w+)*) in [\d.]+s\b.*$")
PYTEST_TOKEN_RE = re.compile(r"(\d+) (passed|failed|errors?|skipped|xfailed|xpassed|deselected|warnings?)")
XCTEST_EXECUTED_RE = re.compile(
    r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures? \((\d+) unexpected\)"
)
XCTEST_CASE_FAILED_RE = re.compile(r"Test Case '([^']+)' failed")
SWIFT_TESTING_RUN_RE = re.compile(r"Test run with (\d+) tests?\b.*?\b(passed|failed)\b")
SWIFT_TESTING_TEST_FAILED_RE = re.compile(r"^\S*\s*Test (?!run\b)(\S.*?) failed after")
SWIFT_TESTING_TEST_SKIPPED_RE = re.compile(r"^\S*\s*Test (?!run\b)(?!Case ')(\S.*?) skipped\b")

# --- failure block patterns ---------------------------------------------------
UNITTEST_SEP_RE = re.compile(r"^={20,}$")
UNITTEST_HEADER_RE = re.compile(r"^(FAIL|ERROR): ")
PYTEST_SECTION_RE = re.compile(r"^=+ (FAILURES|ERRORS) =+$")
TRACEBACK_RE = re.compile(r"^Traceback \(most recent call last\):")
SINGLE_LINE_FAILURE_RE = re.compile(
    r"(\berror: |^FAILED |^ERROR |Test Case '[^']+' failed|^\s*\u2718 |\bfatal error\b)"
)


def parse_counts(lines: list[str]) -> dict[str, Any] | None:
    """Detect pass/fail counts per framework and return aggregated totals (or None)."""
    detections: list[dict[str, Any]] = []

    # unittest: "Ran N tests in Xs" + "OK"/"FAILED (failures=a, errors=b, skipped=c)"
    ran = None
    for idx, line in enumerate(lines):
        m = UNITTEST_RAN_RE.match(line)
        if m:
            ran = (idx, int(m.group(1)))
    if ran is not None:
        idx, total = ran
        detail: dict[str, int] = {}
        for line in lines[idx + 1:]:
            rm = UNITTEST_RESULT_RE.match(line.strip())
            if rm:
                for part in (rm.group(2) or "").split(","):
                    if "=" in part:
                        key, _, val = part.strip().partition("=")
                        if val.isdigit():
                            detail[key] = int(val)
                break
        failed = detail.get("failures", 0) + detail.get("unexpected successes", 0)
        errors = detail.get("errors", 0)
        skipped = detail.get("skipped", 0)
        detections.append({
            "framework": "unittest",
            "total": total,
            "failed": failed,
            "errors": errors,
            "skipped": skipped,
            "passed": max(total - failed - errors - skipped, 0),
        })

    # pytest: "==== 2 failed, 10 passed, 1 skipped in 0.12s ====" (last summary wins)
    py_summary = None
    for line in lines:
        m = PYTEST_SUMMARY_RE.match(line.strip())
        if m and PYTEST_TOKEN_RE.search(m.group(1)):
            py_summary = m.group(1)
    if py_summary is not None:
        tokens: dict[str, int] = {}
        for num, word in PYTEST_TOKEN_RE.findall(py_summary):
            key = "errors" if word.startswith("error") else word
            tokens[key] = tokens.get(key, 0) + int(num)
        passed = tokens.get("passed", 0) + tokens.get("xpassed", 0)
        failed = tokens.get("failed", 0)
        errors = tokens.get("errors", 0)
        skipped = tokens.get("skipped", 0) + tokens.get("xfailed", 0)
        detections.append({
            "framework": "pytest",
            "total": passed + failed + errors + skipped,
            "failed": failed,
            "errors": errors,
            "skipped": skipped,
            "passed": passed,
        })

    # XCTest: last "Executed N tests, with [K tests skipped and ]F failures (U unexpected)" is the aggregate.
    xc = None
    for line in lines:
        m = XCTEST_EXECUTED_RE.search(line)
        if m:
            xc = m
    if xc is not None:
        total = int(xc.group(1))
        skipped = int(xc.group(2) or 0)
        failed_cases = {m.group(1) for line in lines for m in [XCTEST_CASE_FAILED_RE.search(line)] if m}
        failed = len(failed_cases) if failed_cases else min(int(xc.group(3)), total)
        detections.append({
            "framework": "xctest",
            "total": total,
            "failed": failed,
            "errors": 0,
            "skipped": skipped,
            "passed": max(total - failed - skipped, 0),
        })

    # swift-testing: "✔ Test run with N tests [in M suites] passed|failed after ..."
    st = None
    for line in lines:
        m = SWIFT_TESTING_RUN_RE.search(line)
        if m:
            st = m
    if st is not None:
        total = int(st.group(1))
        failed_tests = {m.group(1) for line in lines for m in [SWIFT_TESTING_TEST_FAILED_RE.match(line)] if m}
        skipped_tests = {m.group(1) for line in lines for m in [SWIFT_TESTING_TEST_SKIPPED_RE.match(line)] if m}
        failed = len(failed_tests)
        if st.group(2) == "failed" and failed == 0:
            failed = 1
        failed = min(failed, total)
        skipped = min(len(skipped_tests), total - failed)
        detections.append({
            "framework": "swift-testing",
            "total": total,
            "failed": failed,
            "errors": 0,
            "skipped": skipped,
            "passed": total - failed - skipped,
        })

    if not detections:
        return None
    agg: dict[str, Any] = {"frameworks": [d["framework"] for d in detections]}
    for key in ("passed", "failed", "errors", "skipped", "total"):
        agg[key] = sum(d[key] for d in detections)
    agg["by_framework"] = detections
    return agg


def extract_failures(lines: list[str]) -> list[str]:
    """Return only failure blocks / tracebacks / error lines from a log."""
    out: list[str] = []
    mode: str | None = None
    n = len(lines)
    for i, line in enumerate(lines):
        if mode == "unittest":
            if UNITTEST_RAN_RE.match(line):
                mode = None
                continue
            out.append(line)
            continue
        if mode == "pytest":
            stripped = line.strip()
            if PYTEST_SUMMARY_RE.match(stripped) and PYTEST_TOKEN_RE.search(stripped):
                mode = None
                continue
            out.append(line)
            continue
        if mode == "traceback":
            out.append(line)
            if line and not line[0].isspace():
                mode = None
            continue
        if UNITTEST_SEP_RE.match(line) and i + 1 < n and UNITTEST_HEADER_RE.match(lines[i + 1]):
            mode = "unittest"
            out.append(line)
        elif PYTEST_SECTION_RE.match(line.strip()):
            mode = "pytest"
            out.append(line)
        elif TRACEBACK_RE.match(line):
            mode = "traceback"
            out.append(line)
        elif SINGLE_LINE_FAILURE_RE.search(line):
            out.append(line)
    # Trim trailing blank lines.
    while out and not out[-1].strip():
        out.pop()
    return out


def truncate(lines: list[str], max_lines: int) -> tuple[list[str], int]:
    """Keep the first max_lines lines; return (kept, omitted_count)."""
    if max_lines < 0:
        max_lines = 0
    if len(lines) <= max_lines:
        return list(lines), 0
    return list(lines[:max_lines]), len(lines) - max_lines


def summarize(lines: list[str], exit_code: int, max_lines: int) -> dict[str, Any]:
    # Cap per-line length before any regex runs (bounded matching cost on pathological logs).
    lines = [ln if len(ln) <= MAX_SCAN_LINE_CHARS else ln[:MAX_SCAN_LINE_CHARS] for ln in lines]
    counts = parse_counts(lines)
    excerpt: list[str] = []
    omitted = 0
    excerpt_kind = "none"
    if exit_code != 0:
        blocks = extract_failures(lines)
        if blocks:
            excerpt, omitted = truncate(blocks, max_lines)
            excerpt_kind = "failures"
        else:
            tail = list(lines)
            while tail and not tail[-1].strip():
                tail.pop()
            keep = tail[-max_lines:] if max_lines > 0 else []
            omitted = len(tail) - len(keep)
            excerpt = keep
            excerpt_kind = "tail"
    return {
        "tests": counts,
        "failure_excerpt": excerpt,
        "excerpt_kind": excerpt_kind,
        "truncated": omitted > 0,
        "omitted_lines": omitted,
    }


def _split_argv(argv: list[str]) -> tuple[list[str], list[str]]:
    """Split into (options, command). Scanning stops at '--' (consumed) or the first non-option token."""
    opts: list[str] = []
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok == "--":
            return opts, argv[i + 1:]
        if not tok.startswith("-"):
            break
        opts.append(tok)
        if tok == "--max-lines" and i + 1 < len(argv):
            opts.append(argv[i + 1])
            i += 1
        i += 1
    return opts, argv[i:]


def _usage_error(msg: str) -> int:
    print(f"compact_run: {msg}", file=sys.stderr)
    print("usage: compact_run.py [--max-lines N] [--json] -- <cmd> [args...]", file=sys.stderr)
    return 2


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    opts, cmd = _split_argv(argv)
    max_lines = DEFAULT_MAX_LINES
    as_json = False
    i = 0
    while i < len(opts):
        opt = opts[i]
        if opt == "--json":
            as_json = True
        elif opt in ("-h", "--help"):
            print(__doc__.strip())
            return 0
        elif opt == "--max-lines" or opt.startswith("--max-lines="):
            if "=" in opt:
                raw = opt.split("=", 1)[1]
            else:
                i += 1
                if i >= len(opts):
                    return _usage_error("--max-lines requires a value")
                raw = opts[i]
            try:
                max_lines = int(raw)
            except ValueError:
                return _usage_error(f"--max-lines expects a non-negative integer, got {raw!r}")
            if max_lines < 0:
                return _usage_error(f"--max-lines expects a non-negative integer, got {raw!r}")
        else:
            return _usage_error(f"unknown option {opt!r}")
        i += 1
    if not cmd:
        return _usage_error("missing command")

    fd, log_path = tempfile.mkstemp(prefix="compact_run_", suffix=".log")
    start = time.monotonic()
    error: str | None = None
    with os.fdopen(fd, "wb") as log_fh:
        try:
            proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=log_fh, stderr=subprocess.STDOUT, check=False)
            rc = proc.returncode
            if rc < 0:
                rc = 128 + (-rc)
        except FileNotFoundError:
            rc, error = 127, f"command not found: {cmd[0]}"
        except PermissionError:
            rc, error = 126, f"permission denied: {cmd[0]}"
        except OSError as exc:
            rc, error = 126, f"cannot execute {cmd[0]}: {exc.strerror or exc}"
    duration = round(time.monotonic() - start, 3)

    if error is not None:
        with open(log_path, "w", encoding="utf-8") as fh:
            fh.write(error + "\n")
        print(f"compact_run: {error} (exit {rc})", file=sys.stderr)
        if as_json:
            print(json.dumps({
                "command": cmd,
                "exit_code": rc,
                "duration_seconds": duration,
                "log_path": log_path,
                "error": error,
                "tests": None,
                "failure_excerpt": [],
                "excerpt_kind": "none",
                "truncated": False,
                "omitted_lines": 0,
            }))
        return rc

    with open(log_path, "r", encoding="utf-8", errors="replace") as fh:
        lines = fh.read().splitlines()
    summary = summarize(lines, rc, max_lines)
    result = {
        "command": cmd,
        "exit_code": rc,
        "duration_seconds": duration,
        "log_path": log_path,
        "error": None,
        **summary,
    }

    if as_json:
        print(json.dumps(result, indent=2))
        return rc

    status = "OK" if rc == 0 else "FAILED"
    print(f"compact_run: {status} exit={rc} duration={duration:.2f}s")
    tests = summary["tests"]
    if tests:
        print(
            f"tests: passed={tests['passed']} failed={tests['failed']} errors={tests['errors']} "
            f"skipped={tests['skipped']} total={tests['total']} ({', '.join(tests['frameworks'])})"
        )
    else:
        print("tests: no recognized test summary")
    print(f"log: {log_path}")
    if summary["failure_excerpt"] or summary["truncated"]:
        label = "failures" if summary["excerpt_kind"] == "failures" else "log tail"
        print(f"--- {label} ---")
        for line in summary["failure_excerpt"]:
            print(line)
        if summary["truncated"]:
            print(f"... [{summary['omitted_lines']} more line(s) omitted; full log: {log_path}]")
    return rc


if __name__ == "__main__":
    sys.exit(main())
