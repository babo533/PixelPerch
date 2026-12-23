# ADR-XXX: <Short Imperative Title>

- **Status:** `draft` | `proposed` | `accepted` | `superseded`
- **Author:** `architect`
- **Created:** `YYYY-MM-DD`
- **Linked Tickets:** `TKT-XXX`

## 1. Context & Problem

What technical, product, or scalability problem are we solving? Cite concrete files, symbols, and constraints.

## 2. Proposed API & Module Boundaries

Define exact public interfaces, types, CLI flags, schemas, error contracts, and ownership boundaries.

```text
// Example interface / schema / endpoint contract
```

## 3. Scalability, Concurrency & Failure Modes

- **Throughput & Growth:** How does this behave at 10x–100x load/sessions/records?
- **Concurrency & State Safety:** Locking, actor isolation, idempotency, atomic writes.
- **Backward Compatibility & Versioning:** How old payloads/callers behave; migration path.
- **Failure Modes:** Partial failures, timeouts, malformed input, stale state.

## 4. Implementation Guidance for Developer

Concise, concrete file-level plan and invariants the Developer and Code Reviewer must uphold.

## 5. Verification Strategy for QA

Critical edge cases, boundary inputs, failure simulations, and interaction flows QA must test.

## 6. Non-Goals & Rejected Alternatives

What we are explicitly NOT doing now, and why rejected approaches were ruled out.
