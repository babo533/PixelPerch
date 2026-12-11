# Pixel Perch architecture and first milestone

Pixel Perch is a local-first Mac app. Each 8-bit character represents a live coding session. Hovering shows its latest activity and what changed since the last visit. Clicking returns to the exact tab that owns it.

Each installation handles its own events, summaries, settings and animations. Pixel Perch works without an account, a hosted service or a network connection. The coding tools manage their own connections. Keep session data in the current macOS user’s private storage. Any future sharing feature must be opt-in and independent of local tracking and focus.

**Automatic discovery is a release requirement.** After setup, people open their usual terminal and run `claude` or `codex` as usual. Each supported interactive session appears on the perch automatically, including sessions in new tabs and windows. An empty shell stays off the perch. The user never has to launch through Pixel Perch, register a tab, edit a project file or assign a character.

## First launch

1. **Detect installed tools.** Show the supported agents and terminals found on this Mac. Preselect compatible options and offer one **Connect** action. Explain that Pixel Perch reads local activity events and can switch tabs. Offer launch at login so the shelf is ready after a restart.
2. **Connect at user scope.** Install only the selected event hooks for the current user. Use the active configuration directory and existing configuration format for each tool. Preserve other hooks, preferences and file permissions. Check for concurrent edits, write atomically and verify each change. If a file cannot be safely updated, leave it intact and offer a targeted retry. Reconnecting must be safe to repeat. Disconnect removes only entries Pixel Perch owns.
3. **Guide required approvals.** Show the specific step for each tool that needs it. Codex requires review of new or changed hooks in `/hooks`. Claude Code respects the normal workspace trust prompt. Ask for macOS Automation access when the user first requests tab focus. Tracking should still work if tab control is declined. [Codex hook review](https://learn.chatgpt.com/docs/hooks) · [Claude Code workspace trust](https://code.claude.com/docs/en/hooks#workspace-trust) · [Mac Automation settings](https://support.apple.com/guide/mac-help/mchl07817563/mac)
4. **Confirm the connection.** Show “Waiting for first session” after configuration and “Connected” when a real event arrives. Give one specific fix for a missing approval or incompatible version. Users can start work immediately with any connected tool.

## Automatic discovery and recovery

| Event | Expected behavior |
| --- | --- |
| A supported CLI starts or resumes | Use its user-level `SessionStart` hook to create or update a character. Later activity can fill in a missed start. |
| Two tabs use the same project | Give each live run a distinct identity and destination. Project names can repeat. |
| A hook retries, context compacts or a subagent starts | Reuse the parent character for the same live run. Group subagent activity under its parent. |
| Pixel Perch opens late or restarts | Reconcile local launch records against live processes. Discover already-running supported CLIs for the current user and show limited status until a hook confirms details. |
| A session exits or a window closes abruptly | Remove its live character on confirmed exit, including when the end hook is lost. A quiet session stays visible while its process is live. |

Use a lightweight per-user lookup at startup, after wake and as a fallback for missed events. Inspect only the process metadata needed to identify supported CLIs and their controlling terminals. Keep a short-lived local record of the launch identity when the app is unavailable. Honor explicit disconnects. Existing sessions that started before setup may need a restart to load new hooks. Mark their last known state honestly and merge later events into the same character.

Keep **discovery** and **focus** independently testable. The hook identifies the agent session. The terminal adapter must separately verify the destination before switching. Try resolving the CLI through the hook helper’s process ancestry, then matching the CLI’s controlling TTY to a live Apple Terminal tab. Verify process start time as well as PID to guard against reuse. Treat this mapping as a prototype assumption until tested. If the match is ambiguous, show the session with focus unavailable. Never guess from the active window, tab title or working directory.

## Screen space and attention

Automatic discovery must never open a panel, move another window or take keyboard focus. Keep the resting footprint bounded as the session count grows. A person writing code should be able to ignore the utility until they choose to interact with it.

Compare two layouts with the same sessions. The proposed default uses one menu bar character and a count of sessions needing input. An optional compact perch keeps familiar characters visible in a chosen corner. Both open the same session list on demand. Preserve character assignments even when a session changes state.

- Signal pending input with a static marker and an accessible label. Keep routine activity, completions and detailed summaries inside the list. Default to silent updates and respect Reduce Motion.
- Support a configurable shortcut, arrow keys and Return. Escape or a click outside dismisses the list. Switch tabs only when the user chooses a session. Keep the selected row stable as new events arrive.
- Let people hide the floating perch immediately. Keep it out of full-screen apps by default and confine its click targets to visible controls.

## Where changes belong

Use one repository and one release. Put the session rules in a Swift package that can run its tests without launching a Mac app. Define the shared event and snapshot types there. Keep SwiftUI, AppKit, provider payloads, terminal automation and storage details in their respective modules.

| Component | Responsibility | Example change |
| --- | --- | --- |
| Agent adapters | Translate version-specific hook payloads into a few shared events | Add Codex alongside Claude Code |
| Session core | Turn events into current activity, pending requests and unread milestones | Group related work or change the attention rules |
| Focus adapters | Resolve a live destination and report whether focus succeeded | Add iTerm2 panes or an editor integration |
| Character and habitat packs | Map named animation states to local artwork | Add a penguin or a winter landscape |
| Mac app | Present snapshots in a SwiftUI shelf with an AppKit floating window | Add a compact list, shortcuts or character themes |

Keep agent identity independent of window location. Adding a third terminal takes one focus adapter that every supported agent can use.

## Plugin boundaries

Start with built-in integrations registered by the app at launch. Give each a stable identifier and a small interface. The app selects the appropriate implementation and passes only the data it needs. The session core owns state transitions. Adding an integration that uses existing events should require only its implementation, registration and tests.

| Extension | Receives | Can return |
| --- | --- | --- |
| Agent source | Its own hook payload and launch context | Validated activity events for that launch |
| Focus adapter | A user-initiated request with a verified target for its terminal | Focused, unavailable, ambiguous or permission denied |
| Character or habitat pack | The renderer selects an animation by name | Local images, frame timing and layout data |
| Future status reader | A user-approved subset of a read-only snapshot | A notification or display update |

**Make art packs the first community extension.** Use the same manifest for bundled and imported packs. Include a pack ID, format version, sprite sheet, frame dimensions and named animation sequences. The app validates local paths, image sizes and frame bounds before loading. Packs contain no scripts and receive no session data. Fall back to the built-in art when a pack is missing or invalid.

**Add executable plugins when a real integration needs them.** Keep the first release’s Swift interfaces internal. Before accepting third-party code, define a versioned message format and run helpers in separate, sandboxed processes with explicit permissions. The host enforces access to files, network and automation. The app retains control of session storage and terminal actions. A plugin timeout or crash should disable only that integration.

For each external format, allow unknown optional fields and reject unsupported major versions with an actionable message. Preserve the user’s settings when disabling an incompatible plugin. Keep sample inputs from previous versions as compatibility tests.

## How activity reaches the shelf

1. A short-lived helper receives an agent hook. It extracts an allowlist of fields, sends a small versioned message over a user-private local socket, and exits promptly even when the shelf is offline. It leaves approval decisions to the CLI.
2. A single writer in the app applies each event to the affected session. It tracks the provider, session ID, launch ID, event kind, time, and available turn or tool identifiers. A fresh launch ID distinguishes concurrent or resumed runs. Project names are display labels.
3. The shelf reads the resulting snapshot. A character keeps its position when its state changes. A separate list puts pending requests first when there are too many characters to show.
4. On click, the app verifies the launch is still associated with the session. The focus adapter checks the live destination and selects the matching tab. Advance the last-seen marker through the displayed revision only after successful focus. Updates arriving during the click stay unread.

Use documented hooks and test the events each installed version actually emits. Both CLIs expose permission and activity events, with differences in coverage and correlation fields. Keep prompts, raw commands, tool output and transcripts out of the stored event format. [Claude Code hooks](https://code.claude.com/docs/en/hooks) and [Codex hooks](https://learn.chatgpt.com/docs/hooks)

## Rules for trustworthy summaries

- Track activity, outstanding requests and connection status independently. A test finishing in the background must leave an unrelated approval visible. If a request cannot be matched reliably, show that it needs checking.
- Use concrete labels such as “Running tests” when the event supports them. When the agent finishes a turn, show “Ready for review.” Reserve “Tests passed” for a verified result.
- Keep a bounded list of meaningful changes per session. For example, “Edited two files · tests failed · awaiting approval” tells the user what happened while they were away. Optional generated summaries can add context later. They have no authority over routing or approval state.
- Deduplicate identifiable retries and ignore late events from closed launches. After a disconnect, mark the last update as stale until fresh evidence arrives.

## Implementation order

1. **Prove automatic discovery and exact focus.** Start three Claude Code sessions normally in Apple Terminal, two in the same checkout. Move one tab to another window while it awaits approval. Verify its character follows it and selects the right tab. Close it and reuse its TTY. Clicking a stale character must leave the current tab alone.
2. **Build one complete workflow.** Connect real Claude Code events to the shelf. Start with in-memory state and a bundled art pack. Replay sanitized fixtures for simultaneous tools, duplicate events, cancellation and missing end events. Check that an unavailable shelf never traps the CLI.
3. **Test extensibility.** Add a supported Codex CLI version using the same fixtures and expected outcomes for equivalent events. Add iTerm2 independently if needed. A new provider should require a translator, registration and tests. A new destination should require a focus adapter and routing tests. [iTerm2 session API](https://iterm2.com/python-api/session.html)
4. **Add history when it must survive restart.** Store bounded milestones and read markers in SQLite with versioned migrations. Revalidate live destinations on launch. Replay a burst across 50 simulated sessions and measure update delay, memory growth and idle CPU before adding more infrastructure.

## Release checks

- While someone types in another app, simulate 1, 5 and 20 sessions, including simultaneous approval requests. Verify zero stolen keystrokes, zero automatic expansions and a bounded resting footprint. Test finding a blocked session and returning to the editor with both mouse and keyboard.
- Start with clean settings, then repeat with unrelated hooks already installed. Test connect, reconnect, partial failure, retry and disconnect. Verify that unrelated settings survive and hooks fire once.
- Target one character per live interactive session within two seconds of receiving its start event. Test new tabs, new windows, resumed sessions, concurrent launches, late app startup, wake and abrupt exit with each supported agent. Verify that routine use requires zero per-session setup.
- Run core and adapter tests in CI. Replay the same activity through two providers and verify equivalent session states. Repeat the three-session routing test on a Mac.
- With networking disabled, replay local events and verify summaries, animations and exact tab focus. A missing optional integration must leave the other sessions usable.
- Swap a character pack while a session needs approval. The new character should preserve the pending request, unread history and click target. Repeat with a malformed pack and verify the built-in fallback.
