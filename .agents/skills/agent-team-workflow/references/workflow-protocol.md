# Workflow Protocol, State Machine & CLI Reference

## 1. Ticket State Machine

```text
               ┌──────────────────────────────────────────────────┐
               │                  (reopen by PM)                  │
               ▼                                                  │
[intake] ─► [backlog] ─► [arch_review] ─► [ready] ─► [in_progress] ─► [in_review] (rN)
               │              ▲              │             ▲            │        │
               │              │              │             │     APPROVE│        │REQUEST_CHANGES
               │              └──────────────┼─────────────┤            ▼        ▼
               │                             │             └─── [changes_requested]
               │                             │                         ▲
               │                             │                         │ FAIL
               │                             │                   [in_qa] (rN)
               │                             │                         │ PASS
               │                             │                         ▼
               │                             │                   [qa_passed]
               │                             │                         │ PM closeout
               │                             ▼                         ▼
               └──────────────────────► [wont_fix]                  [done]
```

*(Any active state may transition to `blocked` and resume once unblocked.)*

### Enforced Gates (`team_board.py`)

1. **Dependency Gate:** A ticket with unfinished `blocked_by` tickets cannot enter `in_progress` and is filtered out of `ticket next --role developer`. Cyclic dependencies are rejected on update and flagged by `audit`.
2. **Architecture Gate:** Tickets in `arch_review` require `architect` (or `coordinator`) to link an `ADR-*` or provide an explicit design `--note` before transitioning to `ready`.
3. **Revision Invalidation:** Every transition into `in_review` increments `code_revision` (`r1`, `r2`, ...). Prior `APPROVE` or `PASS` verdicts on older revisions do **not** satisfy the closeout gate.
4. **Dual Quality Gate:** Tickets with `requires_code=true` cannot transition to `done` unless the **current** `code_revision` has BOTH:
   - `code-reviewer` verdict = `approve`
   - `qa` verdict = `pass`
   Only `coordinator` may override review/QA with `--force --reason "..."` when the user explicitly grants a waiver. **`--force` does NOT bypass unapproved pause gates.**
5. **Cycle-Limit Escalation:** When `review_cycles >= max_cycles` or `qa_cycles >= max_cycles` (default `3`), `escalation_required` flips to `true`. Coordinator pauses retries and runs Architect + PM arbitration or escalates to the user.

### Handoff Brief Capsule & Failed Attempts

- `team_board.py brief <TKT-ID> [--json] [--max-bytes N]` (default `1500` UTF-8 bytes, min `512`) emits a compact, read-only handoff capsule containing: objective, unchecked ACs + linked ADRs + pending gates, freshness (`board.updated_at` + `HEAD` SHA), git repo state (degrades cleanly when git is unavailable), last 3 `failed_attempts`, latest review's `BLOCKER`/`MAJOR` findings, and `next_action`.
- Markdown uses a deterministic 3-stage UTF-8 byte-cap algorithm (Stage 1 per-field caps -> Stage 2 shortening ladder -> Stage 3 UTF-8-safe hard cut ending with `…\n`). JSON emits full SHAs and exact key order without byte-capping.
- `ticket update --actor <role> <TKT-ID> --add-failed-attempt "<text>"` is allowed only for `developer`, `qa`, and `coordinator`, normalizes text to a single line, rejects empty or `> 280`-character summaries (exit 2, board unchanged), and appends `{at, actor, revision, summary}` lazily.

### Ratchet Reviews (r2+ incremental reviews)

- For revision r2 and later, the Code Reviewer MUST verify that every prior `BLOCKER`/`MAJOR` finding is resolved and then review ONLY the incremental diff since the previously reviewed revision.
- Untouched lines are frozen: no new findings on code unchanged since the prior review, UNLESS a security or data-loss issue is found.
- The verdict records the scope via optional `review submit --base-revision N --diff-range <ref>..<ref>`. Both fields are stored on the `REV-*` record (absent when omitted) and shown by `review list [--ticket ID] [--json]`.
- `review submit` rejects a `--diff-range` not matching `<ref>..<ref>` or a `--base-revision` not `< code_revision`; `audit` reports an error for any stored review whose `base_revision >= code_revision` or whose `diff_range` is malformed.

### Model Routing

- `config.routing` maps any subset of the 6 agent roles (`coordinator`, `pm`, `architect`, `developer`, `code-reviewer`, `qa`) to `inherit | flash_lite | flash | pro`. Missing or invalid entries fall back to `DEFAULT_ROUTING` (`coordinator/developer/qa=inherit`, `pm=flash`, `architect/code-reviewer=pro`); `audit` flags invalid keys/values.
- `team_board.py route [ROLE] [--json]` is read-only; `route --set ROLE=TIER --actor coordinator|user` updates `config.routing`.
- `next-step --json` emits `model_tier` (null for `user`/`none`) without changing workflow `tier` (`full|trio|solo`).

### Approval Gates

- `config.approval_gates` defines `pause` (default: `schema_migration`, `auth_permissions`, `breaking_api`, `push_to_main`, `release_tag`) and `auto` (default: `unit_tests`, `docs`, `chore`). At runtime, `pause ∩ auto = ∅` is enforced fail-closed (`pause` wins; `audit` still flags raw config overlap).
- Writing agents (`pm`, `architect`, `coordinator`, `developer`, `qa`) may tag `--add-gate NAME`. **Only `user`** may run `--approve-gate NAME` or `--remove-gate NAME` (and `user` cannot pass any non-gate flag to `ticket update`).
- In `next-step`, decision precedence is `terminal` > `escalation` > `pending_pause_gates` (`human_approval_required: true`, `next_role: "user"`) > existing branches. When `human_approval_required` is true, **STOP and ask the human**.
- Transitioning to `done` is hard-blocked while any pause gate is unapproved (or if `gates` is malformed/non-list); **`--force` does NOT bypass pause gates**.

### Stale Active-Ticket Warnings & `/side` Scratchpad Separation

- **Stale Active-Ticket Warnings (`config.stale_days`):** `audit` warns on any active ticket (excluding `intake`, `backlog`, `done`, and `wont_fix`) whose latest `history`/update timestamp is strictly older than `config.stale_days` days (default `7`; must be an integer `>= 1`). Tickets awaiting human approval (an unapproved pause gate or `human_approval_required: true`) are explicitly exempt.
- **`/side` Scratchpad Separation:** Ad-hoc questions, exploratory spikes, and scratchpad experiments stay outside ticket `history` and `.agent-team/board.json`. Do not log side-channel explorations onto active tickets; promote an outcome into board state only when it is ready to track via `team_board.py request create` or `team_board.py ticket create`.

### Project Config (`.agent-team.json`) & `config` CLI (ADR-007)

- Optional checked-in `<repo_root>/.agent-team.json` (256 KiB cap) supplies repo-level defaults (`routing`, `approval_gates`, `max_cycles`, `stale_days`, `context_budget_bytes`) plus display-only command hints (`test_command`, `worktree_setup`, `worktree_cleanup`). **Strict non-execution contract:** `team_board.py` NEVER executes any command from `.agent-team.json`.
- Effective config precedence across all subcommands is strictly `board.json > .agent-team.json > built-in defaults` (per-role for `routing`, per-key with fail-closed `pause` precedence for `approval_gates`).
- `team_board.py config show [--json]` is strictly read-only and reports effective values, sources (`board | project_file | default`), and `display_only: true, auto_execute: false` command metadata.
- `team_board.py config set <dotted.key> <json> --actor coordinator|user [--json]` validates copy-on-write under `LOCK_EX` using the same validators as `audit` (rejecting non-`coordinator|user`, project-only command keys, and pause/auto overlap with `board.json` unchanged).

---

## 2. Role-Based Access Control (RBAC) Matrix

| Action | `coordinator` | `pm` | `architect` | `developer` | `code-reviewer` | `qa` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| Create / prioritize tickets | Yes | **Yes** | No (file `REQ`) | No (file `REQ`) | No (file `REQ`) | No (file `REQ`) |
| Submit `REQ-*` to PM inbox | Yes | Yes | Yes | Yes | Yes | Yes |
| Triage `REQ-*` (`accept`/`merge`/`decline`) | Yes | **Yes** | No | No | No | No |
| Author / update `ADR-*` specs | Yes | No | **Yes** | No | No | No |
| Approve `arch_review -> ready` | Yes | No | **Yes** | No | No | No |
| Implement code (`ready -> in_progress -> in_review`) | Yes | No | No | **Yes** | No | No |
| Submit Code Review (`REV-*`) | Records for reviewer | No | No | No | **Yes** | No |
| Submit QA Run (`QA-*`) | Records for QA | No | No | No | No | **Yes** |
| Close ticket (`qa_passed -> done`) | Yes (or `--force`) | **Yes** | No | No | No | No |
| Edit production source code | Emergency only | **Never** | **Never** | **Sole Writer** | **Never (RO)** | **Never** |

---

## 3. CLI Quick Reference (`team_board.py`)

Set `TB="python3 <skill_dir>/scripts/team_board.py --root <repo_root>"`.

```sh
# Initialize & inspect
$TB init --project "MyProject" --max-cycles 3
$TB status
$TB status --json
$TB audit
$TB metrics            # read-only lead time, stage dwell, review/QA quality, WIP
$TB metrics --json
$TB brief TKT-001      # compact read-only handoff capsule (<=1500 UTF-8 bytes by default)
$TB brief TKT-001 --json --max-bytes 1500
$TB next-step TKT-001 --json
$TB route --json       # effective model tier per role (board > .agent-team.json > defaults)
$TB route --set pm=flash_lite --actor coordinator   # coordinator/user only; tiers: inherit|flash_lite|flash|pro
$TB config show --json # read-only effective config & sources (board | project_file | default)
$TB config set max_cycles 4 --actor coordinator     # locked validated board.json mutation (coordinator/user only)
$TB ticket update --actor architect TKT-001 --add-gate schema_migration   # pause gates need a human
$TB ticket update --actor user TKT-001 --approve-gate schema_migration    # user only; next_role=user means STOP and ask
$TB ticket update --actor user TKT-001 --remove-gate schema_migration     # user only; keeps approval audit trail

# Inter-agent request intake (any role -> PM inbox)
$TB request create --from architect --kind architecture --priority P1 \
  --title "Extract storage protocol" --details "Decouple persistence for horizontal scaling."
$TB request list --status open

# PM triage & ticket management
$TB request triage --actor pm REQ-001 --decision accept --type feature \
  --arch-required true --ac "Protocol defined" --ac "Existing tests pass"
$TB ticket create --actor pm --title "Fix null deref" --type bug --priority P0 \
  --arch-required false --ac "Handles empty input gracefully"
$TB ticket list
$TB ticket show TKT-001
$TB ticket next --role developer

# Software Architect ADR & design sign-off
$TB adr create --actor architect --title "Storage Protocol v1" --status accepted \
  --summary "Defines async Store interface" --ticket TKT-001
$TB ticket transition --actor architect TKT-001 --to ready --note "Approved per ADR-001"

# Developer implementation cycle
$TB ticket transition --actor developer TKT-001 --to in_progress
$TB ticket update --actor developer TKT-001 --add-failed-attempt "Tried X; failed due to Y"   # <=280 chars; dev/qa/coord
$TB ticket transition --actor developer TKT-001 --to in_review --note "Implemented + unit tests passing"

# Code Reviewer verdict (recorded by Coordinator since reviewer is read-only)
$TB review submit --actor code-reviewer --recorded-by coordinator TKT-001 \
  --verdict approve --summary "Clean diff, matches ADR-001, zero blockers." \
  --files-reviewed Sources/Store.swift
# r2+ ratchet review: only the incremental diff since r1
$TB review submit --actor code-reviewer --recorded-by coordinator TKT-001 \
  --verdict approve --summary "Prior MAJOR resolved; incremental diff clean." \
  --base-revision 1 --diff-range abc1234..def5678
$TB review list --ticket TKT-001 --json

# QA Engineer verification
$TB qa submit --actor qa TKT-001 --verdict pass \
  --summary "All acceptance criteria and edge cases verified." \
  --check "PASS|Protocol defined|Verified public signatures" \
  --command "python3 -m unittest"

# PM closeout
$TB ticket transition --actor pm TKT-001 --to done --note "All gates green"

# Handoff ledger
$TB message log --from coordinator --to developer --intent handoff \
  --ticket TKT-001 --summary "TKT-001 ready with ADR-001; begin implementation"
$TB message list --last 10
```

### Compact Command Runner (`compact_run.py`)

```sh
python3 <skill_dir>/scripts/compact_run.py [--max-lines N] [--json] -- <cmd> [args...]
```

Captures combined stdout+stderr to a temp log file (`compact_run_*.log` under `${TMPDIR:-/tmp}`), passes through the child's exit code (127 not found, 126 not executable, `128+SIG` killed by signal), and prints duration, log path, and parsed `unittest`/`pytest`/`XCTest`/`swift test` pass/fail counts. On failure prints bounded failure blocks/tracebacks (default 60 lines); on success prints no log body. Clean up old logs with `rm "${TMPDIR:-/tmp}"/compact_run_*.log`.

---

## 4. Parallelism & Concurrency Rules

- **Safe to run in parallel:**
  - `architect` auditing module A while `pm` triages backlog requests.
  - `code-reviewer` reviewing `TKT-001` while `architect` designs `TKT-002`.
  - `qa` testing an already-approved artifact while `pm` prepares next sprint tickets.
- **Must run sequentially:**
  - Never run two write-enabled agents editing the same source files at once.
  - Only `developer` edits production code; `qa` waits until `developer` finishes revision `rN` and `code-reviewer` approves `rN`.
- **Board concurrency:** `team_board.py` uses `fcntl.flock` + atomic `os.replace`, so concurrent board CLI invocations are safe.
