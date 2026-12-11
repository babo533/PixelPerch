# Pixel Perch

**A quiet, local-first companion for AI coding sessions.**

Each 8-bit character on your perch represents a live interactive session across **Claude Code**, **Codex CLI**, and **Antigravity IDE / CLI**. Glance at what changed since your last visit, spot pending approvals without getting interrupted, and jump straight back to the exact terminal tab or IDE window that owns it.

- **Zero per-session setup:** Open your usual terminal or IDE and run `claude`, `codex`, or `agy` as usual. Live interactive sessions appear automatically—including npm/nvm/Volta/Bun installs and prerelease builds—while one-shot scripts (`claude -p`, `codex exec`) and background daemons stay off the perch.
- **Quiet by design:** Never steals keyboard focus, never pops open over your editor, respects Reduce Motion, and keeps a bounded footprint.
- **Verified jump-to-tab / IDE focus:** Matches Apple Terminal, iTerm2, tmux panes (`switch-client` + socket discovery), kitty windows, and WezTerm panes by verified live TTY/PID, and matches Antigravity IDE, Cursor, VS Code, and Windsurf windows by verified workspace—never guessing when a tab closed or a PID was reused.
- **Workflow guardrails (not just cosmetics):** Detects shared git checkout collisions across agents (with copyable `git worktree add` commands), escalates repeated test/build thrash loops (`3x+`), tracks unverified edits with an opt-in `--verify-before-stop` gate, prioritizes your attention queue (`perch next`), and summarizes local friction (`perch insights`) and cross-agent handoffs (`perch handoff`).
- **100% local & privacy-first:** No accounts, no cloud sync, no telemetry, no network calls. Prompts, raw shell commands, tool outputs, and transcripts are **never stored**—only allowlisted activity summaries kept in user-private `0700`/`0600` storage.

---

## Quick Start (60 Seconds)

Requires **Swift 6.0+** (macOS 14+ for the menu bar app; macOS or Linux for the `perch` CLI and test suite).

```sh
# 1. Try an offline preview right away (zero side effects)
swift run perch demo

# 2. Check detected local agents, focus support, and privacy setup
swift run perch doctor

# 3. Install CLI binaries into ~/.local/bin (add --app on macOS for PixelPerch.app)
./scripts/install.sh
# macOS menu bar app:
./scripts/install.sh --app

# 4. Safely connect detected local agents (add --verify-before-stop to nudge verification before stopping)
perch connect

# 5. Watch live sessions in your terminal (or launch ~/Applications/PixelPerch.app on macOS)
perch status --watch
```

---

## Supported Agents & Hosts

| Category | Supported Today | Notes |
| --- | --- | --- |
| **Coding Agents** | **Claude Code**, **Codex CLI**, **Antigravity (IDE & CLI)** | Native binaries, `~/.local/share/claude/versions/*` (including prerelease semver), Homebrew, Cargo, npm/pnpm/nvm/Volta/Bun wrappers |
| **Verified Focus Hosts** | **Apple Terminal**, **iTerm2**, **tmux**, **kitty**, **WezTerm**, **Antigravity IDE**, **Cursor**, **VS Code**, **Windsurf** | Refuses to switch if closed, ambiguous, or PID/TTY reused. `tmux` auto-discovers user sockets (or set `PIXEL_PERCH_TMUX_SOCKET`) and runs cross-session `switch-client`. |
| **Discovery-Only Terminals** | Ghostty, Warp, Alacritty, Zed, screen | Tracked accurately; clearly labeled `focus: unavailable` |

---

## CLI Reference

| Command | What It Does |
| --- | --- |
| `perch demo` | Offline preview showing 3 concurrent sessions (Claude Code, Codex CLI, Antigravity IDE) |
| `perch doctor [--json]` | Inspects detected agents, hook status, quality gates, storage permissions, and art packs |
| `perch connect [agent \| all]` | Safely installs user-scope hooks (`--verify-before-stop` enables the opt-in Stop verification gate; `--no-verify-before-stop` disables it) |
| `perch disconnect [agent \| all]` | Surgically removes **only** Pixel Perch entries, preserving unrelated hooks & settings |
| `perch discover [--json] [--explain] [--watch]` | Read-only live process discovery with git branch/worktree context (`--explain` shows why processes matched or were skipped) |
| `perch status [--json] [--watch]` | Live shelf snapshot combining discovery, pending approvals, loop alerts, and collision warnings |
| `perch next [--dry-run] [--json]` | Jumps to the highest-priority session needing you (approval -> thrash loop -> collision -> unread review) and tracks focus cursors |
| `perch insights [--days N] [--json]` | Analyzes local approval wait times, thrash loops, and unverified edit rates without leaving your machine |
| `perch handoff <id \| tty \| project> [--to agent]` | Builds a privacy-safe handoff brief with branch, milestones, diff stat, and resume command |
| `perch focus <id \| tty \| project>` | Switches to a verified tab, tmux pane, or IDE window without guessing |
| `perch packs list \| validate <dir>` | Lists bundled art packs or validates a community 8-bit sprite pack |
| `perch privacy [--json]` | Prints Pixel Perch's auditable local-first privacy contract |

The standalone read-only probe `perch-discover` remains available for scripting (`perch-discover --json`, `perch-discover --human`, `perch-discover --explain`, `perch-discover --watch`).

---

## Safe Config Editing & Uninstall

`perch connect` edits user-scope config files atomically via POSIX `rename()`:

- **Claude Code:** `~/.claude/settings.json` (respects `CLAUDE_CONFIG_DIR`)
- **Codex CLI:** `~/.codex/config.toml` (respects `CODEX_HOME`; refuses safely if an unmanaged root `notify` key already exists so your config is never corrupted)
- **Antigravity:** `~/.gemini/config/hooks.json` (respects `ANTIGRAVITY_CONFIG_DIR`; strictly read-only hooks that emit `{}` and never auto-approve tool calls)

Every write checks for concurrent modifications, preserves unrelated hooks, TOML comments, and original POSIX permissions, and leaves malformed files byte-for-byte untouched.

To disconnect and uninstall completely:

```sh
perch disconnect
./scripts/install.sh --uninstall
```

---

## Community 8-Bit Art Packs

Art packs are declarative local directories containing `manifest.json` and a PNG/GIF sprite sheet—no scripts, no session data access, strict path-traversal and frame-bounds validation, and automatic fallback to the built-in pack (`pixel-perch-classic`) if anything is invalid.

```json
{
  "packId": "winter-penguin",
  "formatVersion": "1.0",
  "name": "Winter Penguin",
  "author": "Your Name",
  "spriteSheet": "sprites.png",
  "frameWidth": 32,
  "frameHeight": 32,
  "animations": {
    "idle": { "row": 0, "frameCount": 2, "frameDurationMs": 550 },
    "typing": { "row": 1, "frameCount": 4, "frameDurationMs": 160 },
    "alert": { "row": 2, "frameCount": 2, "frameDurationMs": 450 }
  }
}
```

Validate your pack before sharing:

```sh
perch packs validate ./path/to/my-pack
```

---

## Architecture & Development

See [ARCHITECTURE.md](ARCHITECTURE.md) for design principles and [CONTRIBUTING.md](CONTRIBUTING.md) for the development workflow.

```sh
swift test
```

Licensed under the [MIT License](LICENSE).
