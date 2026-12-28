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
   Only `coordinator` may override with `--force --reason "..."` when the user explicitly grants a waiver.
5. **Cycle-Limit Escalation:** When `review_cycles >= max_cycles` or `qa_cycles >= max_cycles` (default `3`), `escalation_required` flips to `true`. Coordinator pauses retries and runs Architect + PM arbitration or escalates to the user.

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
$TB ticket transition --actor developer TKT-001 --to in_review --note "Implemented + unit tests passing"

# Code Reviewer verdict (recorded by Coordinator since reviewer is read-only)
$TB review submit --actor code-reviewer --recorded-by coordinator TKT-001 \
  --verdict approve --summary "Clean diff, matches ADR-001, zero blockers." \
  --files-reviewed Sources/Store.swift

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
