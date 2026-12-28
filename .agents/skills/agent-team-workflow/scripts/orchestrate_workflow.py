"""Dynamic `run_workflow` script automating the Dev -> Review -> QA ticket loop.

Usage with Antigravity `run_workflow` tool:
  ScriptPath: "<skill_dir>/scripts/orchestrate_workflow.py"
  Args: {"repo_root": "/abs/path/to/repo", "ticket_id": "TKT-001", "tier": "trio" | "full"}

Runtime contract:
  Expects Antigravity `run_workflow` globals:
    - `args`: dict with `repo_root`, `ticket_id`, optional `tier` ("full"|"trio") and `max_cycles`.
    - `phase(title)`: marks workflow phase boundaries.
    - `log(message)`: emits structured progress/pause/escalation logs.
    - `agent(prompt, *, role=..., type_name=..., model=..., schema=...)`: spawns a specialist
      using the routed `model` tier (`inherit` | `flash_lite` | `flash` | `pro`).

Uses top-level `await` as required by `run_workflow` (do NOT call `asyncio.run(...)` here).
All board calls use `subprocess.run(..., shell=False)` with list arguments.
"""

import json
import shlex
import subprocess
import sys

repo_root = args["repo_root"]
ticket_id = args["ticket_id"]
tier = args.get("tier", "full")
max_cycles = int(args.get("max_cycles", 3))
board_cli = [
    sys.executable,
    f"{repo_root}/.agents/skills/agent-team-workflow/scripts/team_board.py",
    "--root",
    repo_root,
]
board_cli_str = shlex.join(board_cli)
_VALID_MODEL_TIERS = ("inherit", "flash_lite", "flash", "pro")
_BOARD_TIMEOUT_SECONDS = 15

VERIFY_SCHEMA = {
    "type": "object",
    "properties": {
        "verdict": {"type": "string", "enum": ["APPROVE", "REQUEST_CHANGES", "PASS", "FAIL"]},
        "summary": {"type": "string"},
        "findings": {"type": "array", "items": {"type": "string"}},
    },
    "required": ["verdict", "summary"],
}


def _run_board(*cmd_args):
    try:
        return subprocess.run(
            [*board_cli, *cmd_args],
            shell=False,
            capture_output=True,
            text=True,
            check=False,
            timeout=_BOARD_TIMEOUT_SECONDS,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None


def _board_json(*cmd_args):
    res = _run_board(*cmd_args)
    if res is None or res.returncode != 0 or not res.stdout.strip():
        return None
    try:
        data = json.loads(res.stdout)
    except json.JSONDecodeError:
        return None
    return data if isinstance(data, dict) else None


def _route_tier(role):
    data = _board_json("route", role, "--json")
    model_tier = data.get("tier") if data else None
    if isinstance(model_tier, str) and model_tier in _VALID_MODEL_TIERS:
        return model_tier
    return "inherit"


def _fetch_brief():
    res = _run_board("brief", ticket_id)
    if res is not None and res.returncode == 0 and res.stdout.strip():
        return res.stdout.strip()
    return f"Ticket {ticket_id} (brief unavailable; inspect with `{board_cli_str} ticket show {ticket_id}`)"


def _check_approval_pause(stage):
    step = _board_json("next-step", ticket_id, "--json")
    if not step:
        return False
    if step.get("human_approval_required") is True or step.get("next_role") == "user":
        pending = step.get("pending_gates") or []
        gates_str = ", ".join(str(g) for g in pending) if pending else "unspecified"
        suggested = step.get("suggested_command") or (
            f"{board_cli_str} ticket update --actor user {ticket_id} --approve-gate <gate>"
        )
        log(
            f"PAUSED ({stage}): {ticket_id} requires human approval for pending gate(s): {gates_str}. "
            f"Approve via: {suggested}"
        )
        return True
    return False


def _review_instructions(cycle):
    if cycle >= 2:
        base_rev = cycle - 1
        return (
            f"Ratchet review (r{cycle}, base r{base_rev}): first verify that every prior "
            f"BLOCKER/MAJOR finding is resolved, then audit ONLY the incremental diff since r{base_rev} "
            f"(do not raise new findings on untouched code except security/data-loss issues). "
            f"Record `--base-revision {base_rev}` (and `--diff-range <ref>..<ref>` when known)."
        )
    return "Audit the diff against ticket ACs and linked ADRs. Return APPROVE or REQUEST_CHANGES."


async def _run():
    if _check_approval_pause("pre-flight"):
        return

    phase(f"Implement {ticket_id} ({tier})")
    dev_model = _route_tier("developer")
    dev = agent(
        f"You are the Developer for {repo_root}. Use `{board_cli_str}` with `--actor developer`.",
        role="Developer",
        type_name="developer",
        model=dev_model,
    )

    feedback = ""
    for cycle in range(1, max_cycles + 1):
        if cycle > 1 and _check_approval_pause(f"cycle {cycle}"):
            return

        dev_brief = _fetch_brief()
        dev_prompt = (
            f"Handoff capsule:\n{dev_brief}\n\n"
            f"Implement {ticket_id} strictly per its acceptance criteria and linked ADRs. "
            f"Run tests, log any dead end with `--add-failed-attempt`, then transition to `in_review`."
            + (f"\nAddress this feedback from cycle {cycle - 1}:\n{feedback}" if feedback else "")
        )
        dev_result = await dev(dev_prompt, {"type": "string"})
        log(f"Cycle {cycle} developer finished: {dev_result[:200]}")

        if _check_approval_pause(f"cycle {cycle} verify"):
            return

        phase(f"Verify {ticket_id} (cycle {cycle})")
        verify_brief = _fetch_brief()
        review_note = _review_instructions(cycle)

        if tier == "trio":
            verifier_model = _route_tier("code-reviewer")
            verifier = await agent(
                f"Handoff capsule:\n{verify_brief}\n\n"
                f"Combined Reviewer & QA for {ticket_id} in {repo_root}. {review_note} "
                f"Also run all relevant tests. Return APPROVE only if both code review and tests pass.",
                schema=VERIFY_SCHEMA,
                role="Reviewer + QA",
                model=verifier_model,
            )
            if verifier["verdict"] in ("APPROVE", "PASS"):
                log(f"{ticket_id} passed Trio verification on cycle {cycle}: {verifier['summary']}")
                return
            feedback = json.dumps(verifier)
        else:
            reviewer_model = _route_tier("code-reviewer")
            review = await agent(
                f"Handoff capsule:\n{verify_brief}\n\n"
                f"Strictly read-only Code Reviewer for {ticket_id} in {repo_root}. {review_note}",
                schema=VERIFY_SCHEMA,
                role="Code Reviewer",
                type_name="code-reviewer",
                model=reviewer_model,
            )
            if review["verdict"] != "APPROVE":
                feedback = json.dumps(review)
                log(f"Cycle {cycle} review requested changes: {review['summary']}")
                continue

            if _check_approval_pause(f"cycle {cycle} qa"):
                return

            qa_brief = _fetch_brief()
            qa_model = _route_tier("qa")
            qa_res = await agent(
                f"Handoff capsule:\n{qa_brief}\n\n"
                f"QA Engineer for {ticket_id} in {repo_root}. "
                f"Verify all acceptance criteria, edge cases, and test suites using `{board_cli_str}`. "
                f"Return PASS or FAIL.",
                schema=VERIFY_SCHEMA,
                role="QA Engineer",
                type_name="qa",
                model=qa_model,
            )
            if qa_res["verdict"] == "PASS":
                log(f"{ticket_id} passed Review + QA on cycle {cycle}: {qa_res['summary']}")
                return
            feedback = json.dumps(qa_res)
    else:
        log(f"ESCALATION: {ticket_id} reached max_cycles={max_cycles}; Coordinator arbitration required.")


await _run()
