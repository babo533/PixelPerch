---
name: agent-team-workflow
description: >-
  Orchestrates a 6-agent software engineering team workflow with a central
  Coordinator communicating across a PM (tickets, features, and inter-agent
  requests), Software Architect (API design and scalability), Developer (sole
  code implementer), Code Reviewer (read-only diff auditor), and QA Engineer
  (code and interaction testing). Use when the user asks to run the full
  engineering team workflow, coordinate multiple specialist agents, track
  tickets/ADRs/reviews/QA across agents, or run an architecture-to-release
  delivery cycle.
---

# Agent Team Workflow (6-Agent Engineering System)

This skill turns you into the **Coordinator**—the central communicator and
orchestrator of a 6-agent engineering team backed by a concurrency-safe ticket
board, inter-agent request inbox, ADR registry, and enforced review/QA gates.

## Team Roster & Tool Isolation

| Role | Subagent Name | `enable_write_tools` | Core Ownership | Prompt Spec |
| :--- | :--- | :---: | :--- | :--- |
| **Coordinator** | _(you — primary agent)_ | `true` | Talks to user & every specialist, routes handoffs, resolves escalations, keeps everyone aligned | [coordinator.md](./references/roles/coordinator.md) |
| **Product Manager** | `pm` | `true` (board only) | Creates & prioritizes tickets, tracks features, triages requests from all agents, owns acceptance criteria & closeout | [pm.md](./references/roles/pm.md) |
| **Software Architect** | `architect` | `true` (specs/board only) | Audits codebase, designs scalable APIs & module boundaries, authors ADRs, files scalability requests to PM | [architect.md](./references/roles/architect.md) |
| **Developer** | `developer` | `true` (code + tests) | Sole writer of production code changes & unit tests; implements `ready` tickets and addresses review/QA feedback | [developer.md](./references/roles/developer.md) |
| **Code Reviewer** | `code-reviewer` | **`false`** (read-only) | Adversarially audits every Developer diff for correctness, security, scalability, and API contract adherence | [code-reviewer.md](./references/roles/code-reviewer.md) |
| **QA Engineer** | `qa` | `true` (tests/verification) | Tests all code and end-to-end interactions against acceptance criteria & edge cases; files bugs on failure | [qa.md](./references/roles/qa.md) |

> [!IMPORTANT]
> **Single-Writer Rule:** Only `developer` edits production source code.
> `code-reviewer` is strictly read-only (`enable_write_tools: false`). `pm` and
> `architect` only touch `.agent-team/` board/spec artifacts (and approved
> `ARCHITECTURE.md` docs). `qa` runs tests and verification harnesses without
> silently patching production code.

---

## Quick-Start Orchestration Steps

### 1. Initialize the Shared Board

Locate `team_board.py` (bundled at `scripts/team_board.py` inside this skill
directory) and initialize `.agent-team/` at the target repository root:

```sh
python3 <skill_dir>/scripts/team_board.py --root <repo_root> init --project "<ProjectName>"
```

All state lives in `<repo_root>/.agent-team/board.json` (protected by
`fcntl.flock` + atomic `os.replace`) and auto-renders `<repo_root>/.agent-team/BOARD.md`.

### 2. Define the 5 Specialist Subagents

Read the role prompt files under [references/roles/](./references/roles/) and
register each specialist **once** via `define_subagent`:

- `pm` (`enable_write_tools: true`)
- `architect` (`enable_write_tools: true`)
- `developer` (`enable_write_tools: true`)
- `code-reviewer` (`enable_write_tools: false`)
- `qa` (`enable_write_tools: true`)

Include the absolute paths to `<repo_root>` and `<skill_dir>/scripts/team_board.py`
in each subagent's task prompt. Keep a roster map of `{role -> conversationId}`
and **reuse existing idle subagents via `send_message`** rather than spawning
duplicates so each specialist retains context across turns.

### 3. Choose the Operating Mode

Select the lightest mode that satisfies the user's goal:

1. **Full Delivery Cycle** _(features, API changes, multi-module work)_:
   1. **Intake (`pm`)**: PM converts user goals and any pending agent `REQ-*` items into prioritized `TKT-*` tickets with measurable acceptance criteria (`status: arch_review`).
   2. **Architecture (`architect`)**: Architect inspects the codebase, writes an `ADR-*` API & scalability spec in `.agent-team/specs/`, links it to the ticket, files any spin-off tech-debt `REQ-*` items to PM, and moves the ticket `arch_review -> ready`.
   3. **Implementation (`developer`)**: Developer moves `ready -> in_progress`, implements code + unit tests, runs local verification, and moves `in_progress -> in_review` (bumping `code_revision`).
   4. **Code Review (`code-reviewer`)**: Read-only reviewer audits the git diff against the ticket, ADR, and repo conventions, returning `APPROVE` or `REQUEST_CHANGES`. Coordinator records the verdict via `team_board.py review submit --actor code-reviewer --recorded-by coordinator`.
      - On `REQUEST_CHANGES` -> route findings back to `developer` (loops until `APPROVE` or cycle limit triggers escalation).
      - On `APPROVE` -> ticket automatically advances to `in_qa`.
   5. **QA Verification (`qa`)**: QA tests the code, CLI/API/UI interactions, acceptance criteria, and edge cases, then runs `team_board.py qa submit --actor qa`.
      - On `FAIL` -> ticket returns to `changes_requested` (optionally with `--auto-file-bug` into PM's inbox) and routes back to `developer`.
      - On `PASS` -> ticket advances to `qa_passed`.
   6. **Closeout & Triage (`pm`)**: PM verifies acceptance criteria, moves `qa_passed -> done`, triages any new `REQ-*` requests filed by Architect/Developer/Reviewer/QA during the cycle, and reports sprint status to Coordinator.
   7. **Report (`coordinator`)**: Run `team_board.py audit` and deliver a crisp executive summary + link to `.agent-team/BOARD.md` to the user.

2. **Fast Track** _(small isolated bug fix, typo, or chore with no API impact)_:
   - PM creates ticket with `--arch-required false` (`status: ready`) -> `developer` -> `code-reviewer` -> `qa` -> `pm` closeout.

3. **Architecture & Scalability Audit Sweep** _(proactive codebase health pass)_:
   - `architect` audits modules for API ergonomics, coupling, and scalability bottlenecks -> writes ADRs & submits prioritized `REQ-*` items -> `pm` triages into a ranked backlog -> Coordinator presents the roadmap to the user (or immediately executes top P0/P1 items if running under `/goal`).

---

## Communication & Escalation Rules

- **Hub-and-Spoke Routing:** Specialists report back to the Coordinator using
  the structured handoff envelope in [templates/handoff-envelope.md](./templates/handoff-envelope.md).
  Coordinator logs major handoffs with `team_board.py message log` and routes
  any cross-agent requests (e.g., Architect or QA proposing a feature/bug/refactor)
  into PM's inbox via `team_board.py request create`.
- **No Skipped Gates:** `team_board.py` enforces RBAC and refuses to mark any
  code ticket `done` without both `code-reviewer` `APPROVE` and `qa` `PASS` on
  the **current** `code_revision`. Pushing new code invalidates stale approvals.
- **Deadlock Breaker:** After `max_cycles` (default `3`) review or QA rejections
  on one ticket, `team_board.py` flags `escalation_required: true`. Coordinator
  must pause the loop, convene `architect` + `pm` for arbitration (or escalate
  to the user with concrete options), rather than letting agents argue forever.

## Reference Files

- Full state machine, RBAC matrix, and CLI reference: [references/workflow-protocol.md](./references/workflow-protocol.md)
- Role playbooks & subagent prompts:
  - [references/roles/coordinator.md](./references/roles/coordinator.md)
  - [references/roles/pm.md](./references/roles/pm.md)
  - [references/roles/architect.md](./references/roles/architect.md)
  - [references/roles/developer.md](./references/roles/developer.md)
  - [references/roles/code-reviewer.md](./references/roles/code-reviewer.md)
  - [references/roles/qa.md](./references/roles/qa.md)
- Templates:
  - [templates/adr-template.md](./templates/adr-template.md)
  - [templates/handoff-envelope.md](./templates/handoff-envelope.md)
- CLI engine & self-test:
  - [scripts/team_board.py](./scripts/team_board.py)
  - [scripts/test_team_board.py](./scripts/test_team_board.py)
