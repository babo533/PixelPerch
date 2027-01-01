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

### 3. Choose the Right Execution Tier (Auto-Tier by Complexity)

Avoid heavy multi-agent ceremony on small fixes. Pick the lightest tier that protects quality:

| Tier | When to Use | Agents Invoked | Automation / Hook |
| :--- | :--- | :--- | :--- |
| **Solo** | Typos, doc tweaks, `<30`-line single-file edits, zero API impact | Primary agent directly (run tests & finish) | No subagent fan-out |
| **Trio** | `30–150`-line isolated bugs/chores, no public API or schema change | `developer` → combined `Reviewer + QA` | [`scripts/orchestrate_workflow.py`](./scripts/orchestrate_workflow.py) (`tier="trio"`) |
| **Full 6-Agent** | New features, public API changes, cross-module refactors, schema/concurrency/security work | `pm` → `architect` (ADR) → `developer` → `code-reviewer` → `qa` → `pm` | [`scripts/orchestrate_workflow.py`](./scripts/orchestrate_workflow.py) (`tier="full"`) |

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

2. **Fast Track / Trio** _(small isolated bug fix or chore with no API impact)_:
   - PM creates ticket with `--arch-required false` (`status: ready`) -> `developer` -> combined Reviewer/QA (or `code-reviewer` + `qa`) -> closeout.

3. **Architecture & Scalability Audit Sweep** _(proactive codebase health pass)_:
   - `architect` audits modules for API ergonomics, coupling, and scalability bottlenecks -> writes ADRs & submits prioritized `REQ-*` items -> `pm` triages into a ranked backlog -> Coordinator presents the roadmap to the user (or immediately executes top P0/P1 items if running under `/goal`).

### 4. Parallel `git worktree` Isolation & Hard Role Guards (Optional)

- **Parallel tickets:** `team_board.py` resolves the common git repo root via `git rev-parse --git-common-dir`, so linked `git worktree` checkouts share a single `.agent-team/board.json` and `.lock`. Assign `--branch`, `--worktree-path`, and `--base-commit` via `ticket update` — `team_board.py` blocks two `in_progress` tickets from claiming the same `worktree_path`.
- **Platform-enforced write boundaries:** Copy [templates/hooks.json](./templates/hooks.json) into `.agents/hooks.json` to enable [`scripts/role_guard_hook.py`](./scripts/role_guard_hook.py). When `AGENT_TEAM_ROLE` (or `.agent-team/active_role`) is set, writes outside each role's allowed paths are blocked at `PreToolUse`.
- **Deterministic routing:** Run `team_board.py next-step <TKT-ID> --json` to get the exact next role, recommended tier, and command without manual status checks.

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

### Handoff Brief Capsule (`brief` & `--add-failed-attempt`)

- Use `team_board.py brief <TKT-ID> [--json] [--max-bytes N]` (default `1500` bytes, min `512`) as the default read-only handoff payload instead of pasting full ticket history.
- It includes objective, unchecked ACs, linked ADRs, pending gates, freshness (`board.updated_at` + `HEAD` SHA), git repo state (graceful degradation when git is unavailable), last 3 failed attempts, latest review's `BLOCKER`/`MAJOR` findings, and `next_action`.
- When a fix attempt or verification hits a dead end, `developer`, `qa`, or `coordinator` logs it with `team_board.py ticket update --actor <role> <TKT-ID> --add-failed-attempt "<single-line summary <=280 chars>"`.

### Ratchet Reviews (r2+)

- On revision r2 and later, `code-reviewer` verifies prior `BLOCKER`/`MAJOR` findings first and reviews **only** the incremental diff since the previous reviewed revision (untouched lines are frozen unless a security or data-loss issue is found).
- Record scope with `review submit --base-revision N --diff-range <ref>..<ref>` and inspect via `review list [--ticket ID] [--json]`.

### Model Routing (`config.routing` & `route`)

- Roles default to `inherit` / `flash` / `pro` tiers (`inherit`, `flash_lite`, `flash`, `pro`) via `DEFAULT_ROUTING` or optional `config.routing` overrides.
- Inspect with `team_board.py route [ROLE] [--json]`; update with `route --set ROLE=TIER --actor coordinator|user`.
- `next-step --json` reports `model_tier` alongside unchanged workflow `tier` (`full|trio|solo`).

### Approval Gates (`config.approval_gates` & Human Sign-Off)

- Default `pause` gates (`schema_migration`, `auth_permissions`, `breaking_api`, `push_to_main`, `release_tag`) require explicit human sign-off; `auto` gates (`unit_tests`, `docs`, `chore`) never block.
- Any writing agent may tag `--add-gate NAME`; **only `user`** may run `--approve-gate NAME` or `--remove-gate NAME`.
- When `next-step` reports `human_approval_required: true` (`next_role: "user"`), **STOP immediately and ask the human**. Transitioning to `done` is hard-blocked while any pause gate is unapproved — `--force` does **not** bypass pause gates.

### Supporting CLI Tools (`compact_run.py` & `metrics`)

- **`compact_run.py`:** Run noisy build/test commands through `python3 <skill_dir>/scripts/compact_run.py [--max-lines N] [--json] -- <cmd> [args...]` to emit exit code, duration, temp log path, pass/fail counts, and bounded failure excerpts only.
- **`metrics`:** Run `team_board.py metrics [--json]` for read-only lead time, stage dwell, review first-pass approval rate, QA bounce rate, escalations, and WIP counts.

### `/side` Scratchpad Separation

- Keep ad-hoc questions, quick spikes, and throwaway experiments (`/side`) strictly outside ticket `history` and `.agent-team/board.json` so the shared board stays signal-dense and audit-clean.
- Only promote a scratchpad finding into tracked state when it becomes actionable work—by filing a request via `team_board.py request create` or creating a scoped ticket via `team_board.py ticket create`.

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
  - [templates/hooks.json](./templates/hooks.json)
- Scripts & tests:
  - [scripts/team_board.py](./scripts/team_board.py)
  - [scripts/test_team_board.py](./scripts/test_team_board.py)
  - [scripts/compact_run.py](./scripts/compact_run.py)
  - [scripts/test_compact_run.py](./scripts/test_compact_run.py)
  - [scripts/role_guard_hook.py](./scripts/role_guard_hook.py)
  - [scripts/test_role_guard_hook.py](./scripts/test_role_guard_hook.py)
  - [scripts/orchestrate_workflow.py](./scripts/orchestrate_workflow.py)
  - [scripts/test_orchestrate_workflow.py](./scripts/test_orchestrate_workflow.py)
