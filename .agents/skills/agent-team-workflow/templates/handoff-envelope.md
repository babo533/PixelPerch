# Structured Inter-Agent Handoff Envelope

Every specialist returns responses to the Coordinator in this compact,
machine-scannable structure so no action items, verdicts, or cross-agent
requests are ever dropped.

```markdown
## Handoff: <ROLE> -> coordinator
- **Ticket:** TKT-XXX (or N/A)
- **Status / Verdict:** <new status | APPROVE | REQUEST_CHANGES | PASS | FAIL | BLOCKED | INFO>
- **Summary:** <1-3 sentences covering exact outcome>

### Artifacts & Evidence
- Files / ADRs / Commands run / Diff summary

### Findings or Action Items (if any)
- [BLOCKER|MAJOR|MINOR|NIT] <location>: <specific issue & fix>

### Requests for Other Agents (route via Coordinator)
- **To `pm`:** <new feature, bug, tech-debt, or scope question to log as REQ-*>
- **To `architect`:** <API ambiguity, scaling concern, or ADR clarification>
- **To `developer`:** <required changes>
- **To `qa`:** <specific edge cases to probe>
```
