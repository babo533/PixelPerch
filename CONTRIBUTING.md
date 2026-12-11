# Developing Pixel Perch

Work in small, focused pull requests against `main`. Each PR should deliver one clear behavior or answer one technical question. Open a draft when there is something to review, and squash merge after CI passes and the change has been reviewed.

## Local Setup & Verification

Requires Swift 6.0+ (macOS 14+ for the menu bar app; Linux or macOS for the core libraries, CLI, and full unit test suite).

```sh
swift build
swift test
swift run perch demo
swift run perch doctor
```

Record architectural decisions that affect future work in [ARCHITECTURE.md](ARCHITECTURE.md). Keep PR descriptions focused on user-visible behavior, verification evidence, and edge cases.

## Module Boundaries

| Module | Responsibility |
| --- | --- |
| `SessionDiscovery` | Read-only local process discovery (macOS `Darwin` & Linux `/proc`), interactive filtering, `GitContext` branch/worktree detection, and terminal/IDE host detection |
| `SessionCore` | Single-writer `SessionStore` actor, deduplication, late-event & PID-reuse guards, loop/collision alerts, `WorkflowInsights`, `HandoffBuilder`, focus-cursor tracking, and `0600`/`0700` `LocalEventJournal` |
| `AgentAdapters` | Allowlist-only payload translators (`ClaudeCodeAdapter`, `CodexAdapter`, `AntigravityAdapter`) and safe atomic `HookConfigManager` (including opt-in `--verify-before-stop`) |
| `FocusAdapters` | Verified tab/pane/window focus routing (`AppleTerminalFocusAdapter`, `ITerm2FocusAdapter`, `TmuxFocusAdapter`, `KittyFocusAdapter`, `WezTermFocusAdapter`, `EditorFocusAdapter`) that never guesses |
| `ArtPacks` | Manifest validation, path-traversal & sprite-bounds safety, and built-in 8-bit character fallback |
| `PerchCLI` / `Perch` / `PerchDiscover` | Human-friendly & `--json` CLI commands (`discover`, `status`, `next`, `insights`, `handoff`, `focus`, `connect`, `disconnect`, `doctor`, `packs`, `demo`, `privacy`, `hook`) |
| `PixelPerchApp` | macOS 14+ quiet menu bar + non-activating floating perch panel (`#if os(macOS)`) |

## Verification Checkpoints

| Checkpoint | Evidence to include in the PR |
| --- | --- |
| Discover local sessions | Start two agent processes in the same checkout and see two distinct live candidates. Verify process exit, npm/nvm/Bun wrappers, `-p`/`exec` exclusion, and PID reuse. |
| Focus the exact tab or IDE window | Move a Terminal tab between windows and verify that it still opens. Close the tab and confirm that selecting its old session leaves the current window alone. |
| Build the quiet menu bar | Replay a burst of session events while typing in another app. Confirm that the shelf never takes focus or opens by itself. |
| Connect an agent safely | Verify first-time setup, idempotent reconnect, surgical disconnect with unrelated hooks present, conflicting TOML key refusal, and malformed config safety. |
| Cross-provider parity | Compare equivalent Claude Code, Codex CLI, and Antigravity events and verify identical session states with zero leaked prompts or secrets. |

Include a short manual Mac test when a change touches Apple Terminal, iTerm2, IDE focus, onboarding, or the menu bar UI. Attach a screenshot or short recording for visible changes, and keep a regression test for every reproduced bug.
