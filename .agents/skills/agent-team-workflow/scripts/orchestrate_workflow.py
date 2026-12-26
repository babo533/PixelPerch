"""Dynamic `run_workflow` script automating the Dev -> Review -> QA ticket loop.

Usage with Antigravity `run_workflow` tool:
  ScriptPath: "<skill_dir>/scripts/orchestrate_workflow.py"
  Args: {"repo_root": "/abs/path/to/repo", "ticket_id": "TKT-001", "tier": "trio" | "full"}

Eliminates manual Coordinator prose relaying across standard implementation,
code review, and QA cycles while preserving `max_cycles` escalation safety.
"""

import json

repo_root = args["repo_root"]
ticket_id = args["ticket_id"]
tier = args.get("tier", "full")
max_cycles = int(args.get("max_cycles", 3))
board_cli = f"python3 {repo_root}/.agents/skills/agent-team-workflow/scripts/team_board.py --root {repo_root}"

VERIFY_SCHEMA = {
    "type": "object",
    "properties": {
        "verdict": {"type": "string", "enum": ["APPROVE", "REQUEST_CHANGES", "PASS", "FAIL"]},
        "summary": {"type": "string"},
        "findings": {"type": "array", "items": {"type": "string"}},
    },
    "required": ["verdict", "summary"],
}

phase(f"Implement {ticket_id} ({tier})")
dev = agent(
    f"You are the Developer for {repo_root}. Use `{board_cli}` with `--actor developer`.",
    role="Developer",
    type_name="developer",
)

feedback = ""
for cycle in range(1, max_cycles + 1):
    dev_prompt = (
        f"Implement {ticket_id} strictly per its acceptance criteria and linked ADRs. "
        f"Run tests, then transition to `in_review`."
        + (f"\nAddress this feedback from cycle {cycle - 1}:\n{feedback}" if feedback else "")
    )
    dev_result = await dev(dev_prompt, {"type": "string"})
    log(f"Cycle {cycle} developer finished: {dev_result[:200]}")

    phase(f"Verify {ticket_id} (cycle {cycle})")
    if tier == "trio":
        verifier = await agent(
            f"Combined Reviewer & QA for {ticket_id} in {repo_root}. "
            f"Audit the diff for correctness/edge cases AND run all relevant tests. "
            f"Return APPROVE only if both code review and tests pass.",
            schema=VERIFY_SCHEMA,
            role="Reviewer + QA",
        )
        if verifier["verdict"] in ("APPROVE", "PASS"):
            log(f"{ticket_id} passed Trio verification on cycle {cycle}: {verifier['summary']}")
            break
        feedback = json.dumps(verifier)
    else:
        review = await agent(
            f"Strictly read-only Code Reviewer for {ticket_id} in {repo_root}. "
            f"Audit the diff against ticket ACs and linked ADRs. Return APPROVE or REQUEST_CHANGES.",
            schema=VERIFY_SCHEMA,
            role="Code Reviewer",
            type_name="code-reviewer",
        )
        if review["verdict"] != "APPROVE":
            feedback = json.dumps(review)
            log(f"Cycle {cycle} review requested changes: {review['summary']}")
            continue

        qa_res = await agent(
            f"QA Engineer for {ticket_id} in {repo_root}. "
            f"Verify all acceptance criteria, edge cases, and test suites using `{board_cli}`. Return PASS or FAIL.",
            schema=VERIFY_SCHEMA,
            role="QA Engineer",
            type_name="qa",
        )
        if qa_res["verdict"] == "PASS":
            log(f"{ticket_id} passed Review + QA on cycle {cycle}: {qa_res['summary']}")
            break
        feedback = json.dumps(qa_res)
else:
    log(f"ESCALATION: {ticket_id} reached max_cycles={max_cycles}; Coordinator arbitration required.")
