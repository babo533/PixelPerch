# Pixel Perch

**Your MacBook notch, now a quiet home for every live AI coding agent.**

Each 8-bit character on your perch (Pip, Moss, Fig, and Sunny) represents a live interactive session across **Claude Code**, **Codex CLI**, and **Antigravity IDE / CLI**. Move your mouse close to the notch to smoothly expand your grassy island tray, spot approvals or stuck loops at a glance, jump straight to the exact terminal tab or IDE window with `⌃⌥Space`, and jump right back to what you were doing with `⌃⌥B`.

- **Dynamic Notch Mode ("Notch Perch"):** Lives flush with your MacBook camera notch (or floats as a **Corner Island** on non-notch displays, or **Menu Bar Only**—switch anytime in 1 click). Quietly tucks mini crew sprites beside the notch while you work, expands automatically as your cursor approaches the notch without swallowing clicks on browser tabs below, drops a dismissible peek banner only when an agent needs you, and stays hidden in full-screen apps and screen shares by default.
- **Jump There (`⌃⌥Space`) & Jump Back (`⌃⌥B`):** Cycle through blocked, looping, or unread agents from any app without Accessibility permissions, then hit `⌃⌥B` (or click **Back ↩**) to return straight to your browser, docs, or editor.
- **Zero per-session setup:** Open your usual terminal or IDE and run `claude`, `codex`, or `agy` as usual. Live sessions appear automatically while one-shot scripts and background tasks stay off the perch.
- **Real workflow guardrails:** Warns when two agents edit the same git checkout (with a 1-click safe `git worktree add` command), flags repeated test/build failure loops (`3x+`), offers an optional **Verify before stop** gate, and builds 1-click cross-agent **Handoff** briefs.
- **100% local & privacy-first:** No accounts, no cloud sync, no telemetry, and no network calls. Prompts, raw shell commands, tool outputs, and transcripts are **never stored**—only compact activity summaries kept locally in private user storage.

---

## Install & Quick Start

### Option A: macOS App Release (Recommended, Zero Toolchain)
1. Download `PixelPerch-<version>-macos-arm64.dmg` from GitHub Releases (or use the bundled Homebrew Cask in [`packaging/homebrew/Casks/pixel-perch.rb`](packaging/homebrew/Casks/pixel-perch.rb)).
2. Drag **PixelPerch.app** into `/Applications` and open it.
   - **macOS Gatekeeper note (ad-hoc signed builds):** If macOS says the app cannot be verified on first launch, either **Right-Click → Open** on `PixelPerch.app` in `/Applications`, or run:
     ```sh
     xattr -cr /Applications/PixelPerch.app
     open /Applications/PixelPerch.app
     ```
3. On first launch, the Notch Perch welcomes you with 1-click **Connect Detected Agents** (zero terminal setup needed) and an optional **Preview Demo Crew** mode so you can try Pip, Moss, Fig & Sunny immediately.

### Option B: Build from Source (Swift 6.0+)

Requires **Swift 6.0+** (macOS 14+ for the menu bar & notch app; macOS or Linux for the `perch` CLI and test suite).

Try an offline preview right away with zero side effects:

```sh
swift run perch demo
swift run perch doctor
```

Install the `perch` CLI into `~/.local/bin` and build `~/Applications/PixelPerch.app` on macOS:

```sh
./scripts/install.sh --app
export PATH="$HOME/.local/bin:$PATH"
open ~/Applications/PixelPerch.app
```

Connect detected local agents (add `--chain` to preserve an existing Codex `notify` hook) and watch live status:

```sh
perch connect
perch status --watch
```

To build a distributable macOS `.dmg` + `.zip` + SHA-256 locally: `./scripts/package-release.sh 0.2.0 dist` (automated on `v*` tag pushes via `.github/workflows/release.yml`).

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
| `perch connect [agent \| all]` | Safely installs user-scope hooks (`--verify-before-stop` / `--no-verify-before-stop` toggles the Stop gate; `--chain` preserves & chains an existing Codex `notify` hook) |
| `perch disconnect [agent \| all]` | Surgically removes **only** Pixel Perch entries (and automatically restores any chained Codex `notify` hook) |
| `perch discover [--json] [--explain] [--watch]` | Read-only live process discovery with git branch/worktree context (`--explain` shows why processes matched or were skipped) |
| `perch status [--json] [--watch]` | Live shelf snapshot with elapsed state timers, pinned labels, pending approvals, loop alerts, and collision warnings |
| `perch next [--dry-run] [--json]` | Jumps to the highest-priority session needing you (approval -> thrash loop -> collision -> unread review) and tracks focus cursors |
| `perch label <session> <note \| --clear>` | Pins or clears a local-only task note (`0600` storage) on a live session without storing prompts |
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
- **Codex CLI:** `~/.codex/config.toml` (respects `CODEX_HOME`; refuses safely by default if an unmanaged root `notify` key exists, or pass `--chain` / click **Chain Notify** in-app to wrap & preserve it with automatic restoration on `perch disconnect codex`)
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
