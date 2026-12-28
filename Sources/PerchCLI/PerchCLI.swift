import AgentAdapters
import ArtPacks
import FocusAdapters
import Foundation
import SessionCore
import SessionDiscovery

#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

public struct CLIResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Unified, testable command runner for the `perch` CLI.
public struct PerchCLI: Sendable {
    public static let version = "0.2.0"

    private let processProvider: any ProcessProvider
    private let discovery: SessionDiscovery
    private let configManager: HookConfigManager
    private let journal: LocalEventJournal
    private let focusCoordinator: FocusCoordinator
    private let artPackLoader: ArtPackLoader
    private let gitInspector: any GitDiffInspecting
    private let worktreeManager: any GitWorktreeManaging
    private let isStdoutTTY: Bool
    private let environment: [String: String]

    public init(
        processProvider: any ProcessProvider = SystemProcessProvider(),
        discovery: SessionDiscovery? = nil,
        configManager: HookConfigManager? = nil,
        journal: LocalEventJournal? = nil,
        focusCoordinator: FocusCoordinator? = nil,
        artPackLoader: ArtPackLoader = ArtPackLoader(),
        gitInspector: any GitDiffInspecting = SystemGitInspector(),
        worktreeManager: any GitWorktreeManaging = SystemWorktreeManager(),
        isStdoutTTY: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let resolvedDiscovery = discovery ?? SessionDiscovery(provider: processProvider)
        self.processProvider = processProvider
        self.discovery = resolvedDiscovery
        self.configManager = configManager ?? HookConfigManager(environment: environment)
        self.journal = journal ?? LocalEventJournal(environment: environment)
        self.focusCoordinator = focusCoordinator ?? FocusCoordinator(
            discovery: resolvedDiscovery,
            adapters: [
                AppleTerminalFocusAdapter(),
                ITerm2FocusAdapter(),
                TmuxFocusAdapter(tmuxSocket: environment["PIXEL_PERCH_TMUX_SOCKET"]),
                KittyFocusAdapter(),
                WezTermFocusAdapter(),
                EditorFocusAdapter()
            ]
        )
        self.artPackLoader = artPackLoader
        self.gitInspector = gitInspector
        self.worktreeManager = worktreeManager
        self.isStdoutTTY = isStdoutTTY
        self.environment = environment
    }

    public func run(
        arguments: [String],
        stdinData: Data? = nil,
        streamWriter: (@Sendable (String) -> Void)? = nil,
        stdinProvider: (@Sendable () -> Data?)? = nil
    ) async -> CLIResult {
        var args = arguments
        var useColor = isStdoutTTY && (environment["NO_COLOR"] == nil) && (environment["TERM"] != "dumb")

        if let idx = args.firstIndex(of: "--no-color") {
            useColor = false
            args.remove(at: idx)
        }

        guard let first = args.first else {
            return CLIResult(exitCode: 0, stdout: helpText())
        }

        switch first {
        case "-h", "--help", "help":
            return CLIResult(exitCode: 0, stdout: helpText())
        case "-V", "--version", "version":
            return CLIResult(exitCode: 0, stdout: "perch \(Self.version)\n")
        case "discover":
            return await runDiscover(args: Array(args.dropFirst()), useColor: useColor, streamWriter: streamWriter)
        case "connect":
            return runConnect(args: Array(args.dropFirst()), useColor: useColor)
        case "disconnect":
            return runDisconnect(args: Array(args.dropFirst()), useColor: useColor)
        case "doctor":
            return runDoctor(args: Array(args.dropFirst()), useColor: useColor)
        case "status":
            return await runStatus(args: Array(args.dropFirst()), useColor: useColor, streamWriter: streamWriter)
        case "next":
            return await runNext(args: Array(args.dropFirst()), useColor: useColor)
        case "insights":
            return runInsights(args: Array(args.dropFirst()), useColor: useColor)
        case "worktree":
            return runWorktree(args: Array(args.dropFirst()), useColor: useColor)
        case "handoff":
            return await runHandoff(args: Array(args.dropFirst()))
        case "label":
            return await runLabel(args: Array(args.dropFirst()))
        case "pin":
            return await runPin(args: Array(args.dropFirst()), pinned: true)
        case "unpin":
            return await runPin(args: Array(args.dropFirst()), pinned: false)
        case "snooze":
            return await runSnooze(args: Array(args.dropFirst()))
        case "settle":
            return await runSettle(args: Array(args.dropFirst()), settled: true)
        case "unsettle":
            return await runSettle(args: Array(args.dropFirst()), settled: false)
        case "exempt":
            return await runExempt(args: Array(args.dropFirst()))
        case "hook":
            return await runHook(args: Array(args.dropFirst()), stdinData: stdinData, stdinProvider: stdinProvider)
        case "focus":
            return await runFocus(args: Array(args.dropFirst()))
        case "packs":
            return runPacks(args: Array(args.dropFirst()))
        case "privacy":
            return runPrivacy(args: Array(args.dropFirst()))
        case "demo":
            return await runDemo(args: Array(args.dropFirst()), useColor: useColor)
        default:
            let hint = first.hasPrefix("-")
                ? "Unknown flag '\(first)'."
                : "Unknown command '\(first)'."
            return CLIResult(
                exitCode: 2,
                stderr: "perch: \(hint)\nRun `perch --help` to see available commands and options.\n"
            )
        }
    }

    // MARK: - discover

    private func runDiscover(
        args: [String],
        useColor: Bool,
        streamWriter: (@Sendable (String) -> Void)?
    ) async -> CLIResult {
        var jsonOutput = false
        var explain = false
        var watch = false
        var intervalSeconds: Double = 2.0
        var maxIterations: Int?

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                jsonOutput = true
                i += 1
            case "--explain", "--verbose", "-v":
                explain = true
                i += 1
            case "--watch", "-w":
                watch = true
                if i + 1 < args.count, let val = Double(args[i + 1]), val > 0 {
                    intervalSeconds = max(0.2, val)
                    i += 2
                } else {
                    i += 1
                }
            case "--interval":
                guard i + 1 < args.count, let val = Double(args[i + 1]), val > 0 else {
                    return CLIResult(exitCode: 2, stderr: "perch discover: --interval requires a positive number of seconds.\n")
                }
                intervalSeconds = max(0.2, val)
                i += 2
            case "--iterations":
                guard i + 1 < args.count, let val = Int(args[i + 1]), val > 0 else {
                    return CLIResult(exitCode: 2, stderr: "perch discover: --iterations requires a positive integer.\n")
                }
                maxIterations = val
                i += 2
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch discover [--json] [--explain] [--watch [seconds]] [--iterations N] [--no-color]

                Scan for live interactive Claude Code, Codex CLI, and Antigravity sessions
                owned by the current user.

                Options:
                  --json              Emit machine-readable JSON (clean `[]` when empty)
                  --explain           Show why candidate processes were matched or skipped
                  --watch [seconds]   Continuously refresh discovery (default: 2s)
                  --iterations N      Stop after N watch ticks (useful for scripts/CI)
                  --no-color          Disable ANSI colors
                  -h, --help          Show this help message

                """)
            default:
                return CLIResult(
                    exitCode: 2,
                    stderr: "perch discover: unknown option '\(arg)'. Run `perch discover --help`.\n"
                )
            }
        }

        if watch {
            let limit = maxIterations ?? Int.max
            var collected = ""
            for tick in 0..<limit {
                let single = renderDiscoverOnce(jsonOutput: jsonOutput, explain: explain, useColor: useColor)
                if single.exitCode != 0 { return single }
                let frame = (isStdoutTTY && !jsonOutput && tick > 0) ? "\u{001B}[2J\u{001B}[H" + single.stdout : single.stdout
                if let streamWriter {
                    streamWriter(frame)
                } else {
                    collected += frame
                }
                if tick + 1 < limit {
                    try? await Task.sleep(for: .seconds(intervalSeconds))
                }
            }
            return CLIResult(exitCode: 0, stdout: collected)
        }

        return renderDiscoverOnce(jsonOutput: jsonOutput, explain: explain, useColor: useColor)
    }

    private func renderDiscoverOnce(jsonOutput: Bool, explain: Bool, useColor: Bool) -> CLIResult {
        do {
            let report = try discovery.scanWithDiagnostics()
            if jsonOutput {
                if explain {
                    return CLIResult(exitCode: 0, stdout: encodeJSON(report) + "\n")
                } else {
                    return CLIResult(exitCode: 0, stdout: encodeJSONArray(report.candidates) + "\n")
                }
            }

            var lines: [String] = []
            if report.candidates.isEmpty {
                lines.append("No live interactive coding sessions found right now.")
                lines.append("")
                lines.append("Next steps:")
                lines.append("  1. Start `claude`, `codex`, or `agy` in any terminal or IDE (Apple Terminal, iTerm2, Antigravity IDE, Cursor, VS Code).")
                lines.append("  2. Run `perch discover --explain` if a session is open and wasn't detected.")
                lines.append("  3. Run `perch demo` to preview Pixel Perch with simulated sessions.")
            } else {
                let header = style("Discovered \(report.candidates.count) live session\(report.candidates.count == 1 ? "" : "s")", bold: true, color: useColor)
                lines.append(header)
                lines.append("")
                for c in report.candidates {
                    let project = c.projectName ?? "(unknown folder)"
                    let branchTag = c.gitBranch.map { " @\($0)\(c.isGitWorktree == true ? " (worktree)" : "")" } ?? ""
                    let host = c.terminalApp?.displayName ?? "Terminal"
                    let focusBadge = (c.terminalApp?.supportsVerifiedTabFocus == true) ? "focus: verified" : "focus: unavailable"
                    let source = c.detectionSource.map { " [\($0)]" } ?? ""
                    lines.append("  • \(c.agent.displayName) — \(project)\(branchTag)\(source)")
                    lines.append("    PID \(c.process.pid) · \(c.terminal) · \(host) (\(focusBadge))")
                }
            }

            if explain {
                lines.append("")
                lines.append(style("Diagnostics:", bold: true, color: useColor))
                if report.diagnostics.isEmpty {
                    lines.append("  No agent-like processes observed.")
                } else {
                    for d in report.diagnostics {
                        let tty = d.terminal ?? "no-tty"
                        lines.append("  [\(d.outcome.rawValue)] pid=\(d.pid) tty=\(tty) — \(d.detail)")
                    }
                }
            }

            return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
        } catch {
            return CLIResult(exitCode: 1, stderr: "perch discover: \(error.localizedDescription)\n")
        }
    }

    // MARK: - connect / disconnect

    private func runConnect(args: [String], useColor: Bool) -> CLIResult {
        var jsonOutput = false
        var verifyBeforeStop: Bool?
        var chainExistingNotify = false
        var targets: [SessionCandidate.Agent] = []
        var explicitSelection = false

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "--verify-before-stop": verifyBeforeStop = true
            case "--no-verify-before-stop": verifyBeforeStop = false
            case "--chain": chainExistingNotify = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch connect [claude-code | codex | antigravity | all] [--verify-before-stop | --no-verify-before-stop] [--chain] [--json]

                Install user-scope Pixel Perch hooks safely without overwriting your existing
                hooks, preferences, comments, or file permissions.

                Options:
                  --verify-before-stop     Enable opt-in Stop gate on Claude Code & Antigravity to nudge
                                           verification when files were edited since last passing check
                  --no-verify-before-stop  Disable the Stop quality gate when updating hooks
                  --chain                  Preserve and wrap an existing Codex `notify` hook automatically
                                           (restored cleanly on `perch disconnect codex`)
                  --json                   Machine-readable JSON output

                When called without arguments, connects only agents detected on your system.
                Pass `all` or an explicit agent name to configure an agent before first launch.

                """)
            case "all":
                targets = SessionCandidate.Agent.allCases
                explicitSelection = true
            case "claude", "claude-code":
                targets.append(.claudeCode)
                explicitSelection = true
            case "codex":
                targets.append(.codex)
                explicitSelection = true
            case "antigravity", "agy":
                targets.append(.antigravity)
                explicitSelection = true
            default:
                return CLIResult(
                    exitCode: 2,
                    stderr: "perch connect: unknown target or option '\(arg)'. Expected claude-code, codex, antigravity, or all.\n"
                )
            }
        }

        if !explicitSelection {
            targets = configManager.detectedAgents()
            if targets.isEmpty {
                if jsonOutput {
                    return CLIResult(exitCode: 0, stdout: "[]\n")
                }
                let msg = """
                No supported coding agents were detected on this system yet (checked Claude Code, Codex CLI, and Antigravity).

                No config files were created. To pre-configure anyway, pass an explicit target:
                  perch connect claude-code
                  perch connect codex
                  perch connect antigravity
                  perch connect all
                """
                return CLIResult(exitCode: 0, stdout: msg + "\n")
            }
        }

        var seen = Set<SessionCandidate.Agent>()
        targets = targets.filter { seen.insert($0).inserted }

        var reports: [AgentConnectionReport] = []
        var errors: [String] = []

        for agent in targets {
            do {
                let report = try configManager.connect(
                    agent,
                    verifyBeforeStop: verifyBeforeStop,
                    chainExistingNotify: chainExistingNotify
                )
                reports.append(report)
            } catch {
                errors.append("\(agent.displayName): \(error.localizedDescription)")
            }
        }

        if jsonOutput {
            if errors.isEmpty {
                return CLIResult(exitCode: 0, stdout: encodeJSONArray(reports) + "\n")
            }
            let payload: [String: Any] = [
                "connected": reports.count,
                "errors": errors
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
            return CLIResult(exitCode: 1, stdout: String(decoding: data, as: UTF8.self) + "\n", stderr: errors.joined(separator: "\n") + "\n")
        }

        var out: [String] = []
        for report in reports {
            let badge = style("✓", bold: true, color: useColor)
            out.append("\(badge) \(report.agent.displayName): \(report.detail)")
            out.append("  Config: \(report.configPath)")
            if report.verifyBeforeStopEnabled {
                out.append("  Gate:   verify-before-stop quality gate enabled")
            }
            if report.chainedExistingNotify {
                out.append("  Chain:  existing Codex notify preserved (auto-restored on disconnect)")
            }
            out.append("  Note:   \(report.approvalGuidance)")
        }
        if !errors.isEmpty {
            return CLIResult(
                exitCode: 1,
                stdout: out.isEmpty ? "" : out.joined(separator: "\n") + "\n",
                stderr: errors.map { "✗ \($0)" }.joined(separator: "\n") + "\n"
            )
        }
        out.append("")
        out.append("Waiting for first session — run `perch status` once an agent emits activity, or `perch doctor` to verify.")
        return CLIResult(exitCode: 0, stdout: out.joined(separator: "\n") + "\n")
    }

    private func runDisconnect(args: [String], useColor: Bool) -> CLIResult {
        var jsonOutput = false
        var targets: [SessionCandidate.Agent] = []

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch disconnect [claude-code | codex | antigravity | all] [--json]

                Remove ONLY Pixel Perch's hook entries while leaving all unrelated hooks,
                comments, and settings untouched. Defaults to `all`.

                """)
            case "all":
                targets = SessionCandidate.Agent.allCases
            case "claude", "claude-code":
                targets.append(.claudeCode)
            case "codex":
                targets.append(.codex)
            case "antigravity", "agy":
                targets.append(.antigravity)
            default:
                return CLIResult(
                    exitCode: 2,
                    stderr: "perch disconnect: unknown target or option '\(arg)'. Expected claude-code, codex, antigravity, or all.\n"
                )
            }
        }

        if targets.isEmpty {
            targets = SessionCandidate.Agent.allCases
        }

        var seen = Set<SessionCandidate.Agent>()
        targets = targets.filter { seen.insert($0).inserted }

        var reports: [AgentConnectionReport] = []
        var errors: [String] = []

        for agent in targets {
            do {
                let report = try configManager.disconnect(agent)
                reports.append(report)
            } catch {
                errors.append("\(agent.displayName): \(error.localizedDescription)")
            }
        }

        if jsonOutput {
            if errors.isEmpty {
                return CLIResult(exitCode: 0, stdout: encodeJSONArray(reports) + "\n")
            }
            return CLIResult(exitCode: 1, stderr: errors.joined(separator: "\n") + "\n")
        }

        var out: [String] = []
        for report in reports {
            let badge = style("✓", bold: true, color: useColor)
            out.append("\(badge) \(report.agent.displayName): disconnected (unrelated hooks and settings preserved)")
            out.append("  Config: \(report.configPath)")
        }
        if !errors.isEmpty {
            return CLIResult(
                exitCode: 1,
                stdout: out.isEmpty ? "" : out.joined(separator: "\n") + "\n",
                stderr: errors.map { "✗ \($0)" }.joined(separator: "\n") + "\n"
            )
        }
        return CLIResult(exitCode: 0, stdout: out.joined(separator: "\n") + "\n")
    }

    // MARK: - doctor

    private struct DoctorReport: Codable, Sendable {
        let version: String
        let healthy: Bool
        let helperExecutablePath: String
        let agents: [AgentConnectionReport]
        let discoveredSessions: Int
        let dataDirectory: String
        let artPackId: String
        let artPackBuiltIn: Bool
        let privacyPromise: String
    }

    private func runDoctor(args: [String], useColor: Bool) -> CLIResult {
        var jsonOutput = false
        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch doctor [--json]

                Inspect hook connections, detected agents, live session discovery,
                local storage privacy, and art packs. Exits 1 if any config file is malformed.

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch doctor: unknown option '\(arg)'.\n")
            }
        }

        let agentReports = SessionCandidate.Agent.allCases.map { configManager.inspect($0) }
        let malformed = agentReports.filter { $0.status == .malformedConfig }
        let liveCount = (try? discovery.scan().count) ?? 0
        let pack = artPackLoader.loadWithFallback(from: nil)
        let summary = DoctorReport(
            version: Self.version,
            healthy: malformed.isEmpty,
            helperExecutablePath: configManager.helperExecutablePath,
            agents: agentReports,
            discoveredSessions: liveCount,
            dataDirectory: journal.directoryURL.path,
            artPackId: pack.manifest.packId,
            artPackBuiltIn: pack.isBuiltIn,
            privacyPromise: "Local-only. No accounts, no telemetry, no stored prompts, commands, or transcripts."
        )

        let exitCode: Int32 = malformed.isEmpty ? 0 : 1

        if jsonOutput {
            return CLIResult(exitCode: exitCode, stdout: encodeJSON(summary) + "\n")
        }

        var lines: [String] = []
        lines.append(style("Pixel Perch Doctor (v\(Self.version))", bold: true, color: useColor))
        lines.append("")
        lines.append("Agent Integrations:")
        for r in agentReports {
            let icon: String
            switch r.status {
            case .connected: icon = "✓"
            case .partiallyConnected: icon = "!"
            case .notConnected: icon = "○"
            case .malformedConfig: icon = "✗"
            }
            let detectedBadge = r.detectedOnSystem ? "detected" : "not installed"
            let gateBadge = r.verifyBeforeStopEnabled ? ", verify-before-stop" : ""
            lines.append("  \(icon) \(r.agent.displayName) [\(detectedBadge)\(gateBadge)]: \(r.detail)")
            lines.append("    \(r.configPath)")
        }
        lines.append("")
        lines.append("Hook Helper:      \(configManager.helperExecutablePath)")
        lines.append("Live Discovery:   \(liveCount) active session\(liveCount == 1 ? "" : "s") detected")
        #if os(macOS)
        let focusSupport = "Apple Terminal, iTerm2, tmux (PIXEL_PERCH_TMUX_SOCKET optional), kitty, WezTerm, Antigravity IDE, Cursor, VS Code, Windsurf"
        #else
        let focusSupport = "tmux (PIXEL_PERCH_TMUX_SOCKET optional), kitty, WezTerm (macOS adds Apple Terminal, iTerm2, Antigravity IDE, Cursor, VS Code, Windsurf)"
        #endif
        lines.append("Focus Support:    \(focusSupport)")
        lines.append("Private Storage:  \(journal.directoryURL.path) (mode 0700 / 0600)")
        lines.append("Art Pack:         \(pack.manifest.name) (\(pack.manifest.packId))")
        lines.append("Privacy:          \(summary.privacyPromise)")

        if !malformed.isEmpty {
            lines.append("")
            lines.append("Action needed: Fix malformed config syntax before connecting:")
            for r in malformed {
                lines.append("  • \(r.agent.displayName): \(r.configPath) (\(r.detail))")
            }
        } else {
            let codexConflict = agentReports.contains { $0.agent == .codex && $0.hasExistingNotifyConflict }
            let anyConnected = agentReports.contains { $0.status == .connected }
            let anyDetected = agentReports.contains { $0.detectedOnSystem }
            let nonCodexUnconnectedDetected = agentReports.contains {
                $0.agent != .codex && $0.detectedOnSystem && $0.status != .connected
            }
            if codexConflict {
                lines.append("")
                if nonCodexUnconnectedDetected {
                    lines.append("Tip: Run `perch connect codex --chain` to preserve your existing Codex `notify` hook, and `perch connect` for other detected agents.")
                } else {
                    lines.append("Tip: Run `perch connect codex --chain` to safely preserve and chain your existing Codex `notify` hook.")
                }
            } else if !anyConnected && anyDetected {
                lines.append("")
                lines.append("Tip: Run `perch connect` to connect your detected local agents safely.")
            } else if !anyConnected {
                lines.append("")
                lines.append("Tip: Install Claude Code, Codex CLI, or Antigravity, or run `perch demo` to preview Pixel Perch.")
            }
        }
        return CLIResult(exitCode: exitCode, stdout: lines.joined(separator: "\n") + "\n")
    }

    // MARK: - hook

    private func runHook(
        args: [String],
        stdinData: Data?,
        stdinProvider: (@Sendable () -> Data?)? = nil
    ) async -> CLIResult {
        var providerName: String?
        var tty: String?
        var cwd: String?
        var payloadInline: String?
        var verifyBeforeStop = (environment["PIXEL_PERCH_VERIFY_BEFORE_STOP"] == "1")
        var i = 0

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch hook --provider <claude-code|codex|antigravity> [--tty <path>] [--cwd <dir>] [--verify-before-stop] [--marker <id>] [--payload <json>]

                Reads a single hook JSON event from stdin (or --payload / Codex positional arg),
                strips prompts and raw commands via an allowlist, resolves parent CLI process
                ancestry automatically, and records a privacy-safe event locally. Always exits 0
                so an offline shelf never blocks your coding CLI.

                Options:
                  --verify-before-stop  Opt-in quality gate: nudges Antigravity / Claude Code to
                                        run tests if files were edited since the last verified pass
                                        (auto-allows stopping if continuation/retry is already active).
                  --marker <id>         Internal hook identifier tag added by `perch connect`.

                """)
            case "--provider":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch hook: missing value for --provider\n")
                }
                providerName = args[i + 1]
                i += 2
            case "--tty":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch hook: missing value for --tty\n")
                }
                tty = args[i + 1]
                i += 2
            case "--cwd":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch hook: missing value for --cwd\n")
                }
                cwd = args[i + 1]
                i += 2
            case "--payload":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch hook: missing value for --payload\n")
                }
                payloadInline = args[i + 1]
                i += 2
            case "--verify-before-stop":
                verifyBeforeStop = true
                i += 1
            case "--marker":
                i += (i + 1 < args.count ? 2 : 1)
            case "--":
                if i + 1 < args.count && payloadInline == nil {
                    payloadInline = args[i + 1]
                }
                i = args.count
            default:
                if !arg.hasPrefix("-") && payloadInline == nil {
                    payloadInline = arg
                    i += 1
                } else {
                    return CLIResult(exitCode: 2, stderr: "perch hook: unknown option '\(arg)'\n")
                }
            }
        }

        let adapter: any AgentAdapter
        let provider: SessionCandidate.Agent
        let isAntigravity: Bool
        switch providerName?.lowercased() {
        case "claude", "claude-code":
            adapter = ClaudeCodeAdapter()
            provider = .claudeCode
            isAntigravity = false
        case "codex":
            adapter = CodexAdapter()
            provider = .codex
            isAntigravity = false
        case "antigravity", "agy":
            adapter = AntigravityAdapter()
            provider = .antigravity
            isAntigravity = true
        default:
            return CLIResult(
                exitCode: 2,
                stderr: "perch hook: specify --provider claude-code, codex, or antigravity.\n"
            )
        }

        let rawData: Data
        if let inline = payloadInline {
            rawData = Data(inline.utf8)
        } else if let stdinData, !stdinData.isEmpty {
            rawData = stdinData
        } else if let stdinProvider, let provided = stdinProvider(), !provided.isEmpty {
            rawData = provided
        } else {
            return CLIResult(exitCode: 0, stdout: isAntigravity ? "{}\n" : "")
        }

        // Automatically resolve parent CLI process identity, controlling TTY, and terminal/IDE host
        // from process ancestry whenever `--tty` wasn't explicitly supplied.
        let ancestor = resolveAncestorContext(for: provider)
        let context = HookLaunchContext(
            process: ancestor?.process,
            terminal: tty ?? ancestor?.terminal,
            terminalApp: ancestor?.terminalApp,
            workingDirectory: cwd ?? ancestor?.workingDirectory
        )

        // Always fail open (exit 0) and emit `{}` for Antigravity hooks so Pixel Perch
        // never blocks tool calls or overrides user approval decisions.
        if let translated = try? adapter.translate(payload: rawData, context: context) {
            let event = translated.eventId == nil ? translated.withEventId(UUID().uuidString) : translated
            try? journal.append(event)

            if verifyBeforeStop && event.kind == .turnCompleted {
                let rawObj = (try? JSONSerialization.jsonObject(with: rawData, options: [])) as? [String: Any]
                let continuationActive = (rawObj?["continuationActive"] as? Bool) ?? false
                let claudeStopHookActive = (rawObj?["stop_hook_active"] as? Bool) ?? false
                let camelStopHookActive = (rawObj?["stopHookActive"] as? Bool) ?? false

                if !continuationActive && !claudeStopHookActive && !camelStopHookActive {
                    let store = SessionStore()
                    _ = await journal.replay(into: store)
                    let snap = await store.snapshot()
                    if let session = snap.sessions.first(where: { $0.launchId == event.launchId || $0.id == event.launchId }),
                       session.hasUnverifiedEdits {
                        let gateReason = "Pixel Perch quality gate: files were edited since the last verified test or build pass. Run verification before finishing."
                        if isAntigravity {
                            let body: [String: String] = ["decision": "continue", "reason": gateReason]
                            return CLIResult(exitCode: 0, stdout: encodeJSON(body) + "\n")
                        } else if provider == .claudeCode {
                            let body: [String: String] = ["decision": "block", "reason": gateReason]
                            return CLIResult(exitCode: 0, stdout: encodeJSON(body) + "\n")
                        }
                    }
                }
            }
        }

        return CLIResult(exitCode: 0, stdout: isAntigravity ? "{}\n" : "")
    }

    private func resolveAncestorContext(for provider: SessionCandidate.Agent) -> SessionCandidate? {
        guard let processes = try? processProvider.snapshot(), !processes.isEmpty else {
            return nil
        }
        let byPid = Dictionary(uniqueKeysWithValues: processes.map { ($0.identity.pid, $0) })
        let candidates = SessionDiscovery.candidates(in: processes)
        let candidateByPid = Dictionary(uniqueKeysWithValues: candidates.map { ($0.process.pid, $0) })

        var currentPid = Int32(getppid())
        var visited = Set<Int32>()
        for _ in 0..<8 {
            guard currentPid > 1, visited.insert(currentPid).inserted else { break }
            if let match = candidateByPid[currentPid], match.agent == provider {
                return match
            }
            guard let parent = byPid[currentPid]?.parentPid else { break }
            currentPid = parent
        }
        return nil
    }

    // MARK: - status

    private func runStatus(
        args: [String],
        useColor: Bool,
        streamWriter: (@Sendable (String) -> Void)?
    ) async -> CLIResult {
        var jsonOutput = false
        var showAll = false
        var watch = false
        var intervalSeconds: Double = 2.0
        var maxIterations: Int?

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                jsonOutput = true
                i += 1
            case "--all":
                showAll = true
                i += 1
            case "--watch", "-w":
                watch = true
                if i + 1 < args.count, let val = Double(args[i + 1]), val > 0 {
                    intervalSeconds = max(0.2, val)
                    i += 2
                } else {
                    i += 1
                }
            case "--interval":
                guard i + 1 < args.count, let val = Double(args[i + 1]), val > 0 else {
                    return CLIResult(exitCode: 2, stderr: "perch status: --interval requires a positive number of seconds.\n")
                }
                intervalSeconds = max(0.2, val)
                i += 2
            case "--iterations":
                guard i + 1 < args.count, let val = Int(args[i + 1]), val > 0 else {
                    return CLIResult(exitCode: 2, stderr: "perch status: --iterations requires a positive integer.\n")
                }
                maxIterations = val
                i += 2
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch status [--all] [--json] [--watch [seconds]] [--iterations N]

                Show the current Pixel Perch shelf snapshot by combining live process discovery
                with recent privacy-safe hook events, stuck-loop alerts, and checkout collisions.

                Options:
                  --all   Include collapsed (snoozed and settled) sessions

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch status: unknown option '\(arg)'.\n")
            }
        }

        if watch {
            let limit = maxIterations ?? Int.max
            var collected = ""
            for tick in 0..<limit {
                let single = await renderStatusOnce(jsonOutput: jsonOutput, showAll: showAll, useColor: useColor)
                let frame = (isStdoutTTY && !jsonOutput && tick > 0) ? "\u{001B}[2J\u{001B}[H" + single.stdout : single.stdout
                if let streamWriter {
                    streamWriter(frame)
                } else {
                    collected += frame
                }
                if tick + 1 < limit {
                    try? await Task.sleep(for: .seconds(intervalSeconds))
                }
            }
            return CLIResult(exitCode: 0, stdout: collected)
        }

        return await renderStatusOnce(jsonOutput: jsonOutput, showAll: showAll, useColor: useColor)
    }

    static func resolveAutoSettleAfterSeconds(environment: [String: String]) -> TimeInterval {
        if let raw = environment["PIXEL_PERCH_AUTO_SETTLE_SECONDS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let parsed = Double(raw),
           parsed.isFinite,
           parsed >= 0 {
            return parsed
        }
        return SessionLifecycleState.defaultAutoSettleAfterSeconds
    }

    static func parseDurationSeconds(_ raw: String) -> TimeInterval? {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 2, let unit = bytes.last else { return nil }
        let digits = bytes.dropLast()
        guard digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
              let amountStr = String(bytes: digits, encoding: .utf8),
              let amount = Int64(amountStr),
              amount > 0 else {
            return nil
        }
        let multiplier: Int64
        switch unit {
        case UInt8(ascii: "s"): multiplier = 1
        case UInt8(ascii: "m"): multiplier = 60
        case UInt8(ascii: "h"): multiplier = 3600
        case UInt8(ascii: "d"): multiplier = 86_400
        default: return nil
        }
        let maxSeconds: Int64 = 30 * 86_400
        guard amount <= maxSeconds / multiplier else { return nil }
        return TimeInterval(amount * multiplier)
    }

    private func buildCurrentSnapshot() async -> ShelfSnapshot {
        let store = SessionStore(autoSettleAfterSeconds: Self.resolveAutoSettleAfterSeconds(environment: environment))
        _ = await journal.replay(into: store)
        if let discovered = try? discovery.scan() {
            await store.reconcile(discovered: discovered)
        }
        for (sessionId, revision) in journal.loadFocusCursors() {
            await store.markFocused(sessionId: sessionId, displayedRevision: revision)
        }
        for (sessionId, label) in journal.loadSessionLabels() {
            await store.setCustomLabel(sessionId: sessionId, label: label)
        }
        let diskLifecycles = journal.loadSessionLifecycles()
        for (sessionId, state) in diskLifecycles {
            await store.setLifecycle(sessionId: sessionId, state: state)
        }
        let snapshot = await store.snapshot()
        // Persist woke-up lifecycle transitions idempotently (never writes auto-settle).
        for session in snapshot.sessions {
            if let diskState = diskLifecycles[session.id], session.lifecycle != diskState {
                journal.recordSessionLifecycle(sessionId: session.id, state: session.lifecycle)
            } else if let diskState = diskLifecycles[session.launchId], session.lifecycle != diskState {
                journal.recordSessionLifecycle(sessionId: session.launchId, state: session.lifecycle)
            }
        }
        return snapshot
    }

    private func renderStatusOnce(jsonOutput: Bool, showAll: Bool = false, useColor: Bool) async -> CLIResult {
        let snapshot = await buildCurrentSnapshot()

        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(snapshot) + "\n")
        }

        if snapshot.listOrder.isEmpty {
            let msg = """
            Pixel Perch — Quiet (0 active sessions)

            Waiting for your first session. Open Claude Code, Codex CLI, or Antigravity,
            or run `perch demo` to see how live sessions appear on the perch.
            """
            return CLIResult(exitCode: 0, stdout: msg + "\n")
        }

        var lines: [String] = []
        var badges: [String] = []
        if snapshot.pendingApprovalCount > 0 {
            badges.append("\(snapshot.pendingApprovalCount) awaiting input")
        }
        if snapshot.loopAlertCount > 0 {
            badges.append("\(snapshot.loopAlertCount) thrash loop\(snapshot.loopAlertCount == 1 ? "" : "s")")
        }
        if snapshot.collisionCount > 0 {
            badges.append("\(snapshot.collisionCount) collision risk")
        }
        let alertBadge = badges.isEmpty ? "" : " · " + badges.joined(separator: " · ")
        lines.append(style("Pixel Perch — \(snapshot.sessions.count) live session\(snapshot.sessions.count == 1 ? "" : "s")\(alertBadge)", bold: true, color: useColor))
        lines.append("")

        let displayed = showAll ? snapshot.listOrder : snapshot.listOrder.filter { !$0.isCollapsed }
        let now = Date()
        let shortIds = Self.uniqueShortSessionIds(for: snapshot.listOrder)
        for (idx, s) in displayed.enumerated() {
            let marker = s.needsAttention ? "[!]" : (s.hasUnreadUpdates ? "[•]" : "[ ]")
            var lifecycleTags = ""
            if s.lifecycle.pinned {
                lifecycleTags += " [PIN]"
            }
            if showAll {
                if s.lifecycleBucket == .snoozed {
                    lifecycleTags += " [SNOOZED]"
                } else if s.lifecycleBucket == .settled {
                    lifecycleTags += " [SETTLED]"
                }
            }
            let host = s.terminalApp?.displayName ?? "Terminal"
            let tty = s.terminal.map { " · \($0)" } ?? ""
            let branch = s.gitBranch.map { " @\($0)" } ?? ""
            let pinned = s.customLabel.map { " · \"\($0)\"" } ?? ""
            let elapsed = s.elapsedDurationString(at: now)
            let shortId = shortIds[s.id] ?? s.id
            let stateText = Self.humanStateLabel(s.state)
            lines.append("  #\(idx + 1) \(marker)\(lifecycleTags) [\(s.characterId)] \(s.projectName)\(branch)\(pinned) (\(s.provider.displayName)) — \(s.digestSummary)")
            lines.append("      id=\(shortId) · \(host)\(tty) · \(stateText) (\(elapsed)) · focus=\(s.focusAvailable ? "ready" : "unavailable")")
            if let collision = s.collisionWarning {
                lines.append("      ⚠ Collision guard: isolate with `\(collision.recommendation)`")
            }
        }

        if !showAll && snapshot.collapsedCount > 0 {
            if !displayed.isEmpty {
                lines.append("")
            }
            lines.append("Collapsed: \(snapshot.settledCount) settled, \(snapshot.snoozedCount) snoozed (run `perch status --all` to show)")
        }

        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private static func humanStateLabel(_ state: SessionState) -> String {
        switch state {
        case .working: return "working"
        case .awaitingApproval: return "awaiting approval"
        case .readyForReview: return "ready for review"
        case .idle: return "idle"
        case .stale: return "stale"
        }
    }

    private static func uniqueShortSessionIds(for sessions: [SessionSnapshot]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(sessions.count)
        let loweredIds = sessions.map { ($0.id, $0.id.lowercased()) }
        for (rawId, _) in loweredIds {
            let minLen = min(10, rawId.count)
            var chosen = rawId
            if minLen < rawId.count {
                var len = minLen
                while len <= rawId.count {
                    let prefix = String(rawId.prefix(len))
                    let lowerPrefix = prefix.lowercased()
                    let conflicts = loweredIds.contains { otherId, otherLower in
                        otherId != rawId && otherLower.hasPrefix(lowerPrefix)
                    }
                    if !conflicts {
                        chosen = prefix
                        break
                    }
                    len += 1
                }
            }
            result[rawId] = chosen
        }
        return result
    }

    // MARK: - next (Attention Queue Triage)

    private struct NextTargetJSON: Codable, Sendable {
        let hasTarget: Bool
        let reason: String?
        let sessionId: String?
        let character: String?
        let projectName: String?
        let provider: SessionCandidate.Agent?
        let terminalApp: SessionCandidate.TerminalApp?
        let terminal: String?
        let focusAvailable: Bool?
        let outcome: FocusOutcome?
    }

    private func runNext(args: [String], useColor: Bool) async -> CLIResult {
        var jsonOutput = false
        var dryRun = false

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "--dry-run": dryRun = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch next [--dry-run] [--json]

                Jump directly to the highest-priority session needing you right now:
                pending approval -> stuck test/build loop -> checkout collision -> unread review.
                Automatically skips unfocusable sessions when another attention session can be focused.

                Options:
                  --dry-run   Inspect the top priority session without switching windows/tabs
                  --json      Machine-readable JSON output
                  -h, --help  Show help

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch next: unknown option '\(arg)'.\n")
            }
        }

        let snapshot = await buildCurrentSnapshot()
        let activeOrder = snapshot.listOrder.filter { !$0.isCollapsed }
        let attentionCandidates = activeOrder.filter(\.needsAttention)
        let unreadReviewCandidates = activeOrder.filter {
            !$0.needsAttention && $0.state == .readyForReview && $0.hasUnreadUpdates
        }
        let candidates = !attentionCandidates.isEmpty ? attentionCandidates : unreadReviewCandidates
        guard !candidates.isEmpty else {
            if jsonOutput {
                let empty = NextTargetJSON(
                    hasTarget: false, reason: nil, sessionId: nil, character: nil,
                    projectName: nil, provider: nil, terminalApp: nil, terminal: nil,
                    focusAvailable: nil, outcome: nil
                )
                return CLIResult(exitCode: 0, stdout: encodeJSON(empty) + "\n")
            }
            return CLIResult(exitCode: 0, stdout: "All sessions are quiet and healthy — nothing needs you right now.\n")
        }

        let focusableCandidates = candidates.filter(\.focusAvailable)

        if dryRun {
            let targetSession = focusableCandidates.first ?? candidates[0]
            let reason = triageReason(for: targetSession)
            if jsonOutput {
                let payload = NextTargetJSON(
                    hasTarget: true,
                    reason: reason,
                    sessionId: targetSession.id,
                    character: targetSession.characterId,
                    projectName: targetSession.projectName,
                    provider: targetSession.provider,
                    terminalApp: targetSession.terminalApp,
                    terminal: targetSession.terminal,
                    focusAvailable: targetSession.focusAvailable,
                    outcome: nil
                )
                return CLIResult(exitCode: 0, stdout: encodeJSON(payload) + "\n")
            }
            let host = targetSession.terminalApp?.displayName ?? "Terminal"
            let branch = targetSession.gitBranch.map { " @\($0)" } ?? ""
            let skippedUnfocusable = candidates.firstIndex(of: targetSession) ?? 0
            let skipNote = skippedUnfocusable > 0
                ? "\n  Note:   skipped \(skippedUnfocusable) higher-priority unfocusable session\(skippedUnfocusable == 1 ? "" : "s")"
                : ""
            return CLIResult(exitCode: 0, stdout: """
            Next priority: [\(targetSession.characterId)] \(targetSession.projectName)\(branch) (\(targetSession.provider.displayName))
              Reason: \(reason)
              Host:   \(host)\(targetSession.terminal.map { " · \($0)" } ?? "") (focus=\(targetSession.focusAvailable ? "ready" : "unavailable"))\(skipNote)

            """)
        }

        var chosenSession: SessionSnapshot?
        var chosenOutcome: FocusOutcome?
        var skippedCount = candidates.count - focusableCandidates.count
        var firstFailure: (session: SessionSnapshot, outcome: FocusOutcome)?

        for candidate in focusableCandidates {
            let focusTarget = FocusTarget(
                agent: candidate.provider,
                process: candidate.process,
                terminal: candidate.terminal,
                terminalApp: candidate.terminalApp ?? .unknown,
                workingDirectory: candidate.workingDirectory,
                conversationId: candidate.sessionId
            )
            let outcome = focusCoordinator.focus(target: focusTarget)
            if outcome.isFocused {
                journal.recordFocusCursor(sessionId: candidate.id, revision: candidate.revision)
                chosenSession = candidate
                chosenOutcome = outcome
                break
            }
            if firstFailure == nil {
                firstFailure = (candidate, outcome)
            }
            skippedCount += 1
        }

        let targetSession: SessionSnapshot
        let outcome: FocusOutcome
        if let chosenSession, let chosenOutcome {
            targetSession = chosenSession
            outcome = chosenOutcome
        } else if let failure = firstFailure {
            targetSession = failure.session
            outcome = failure.outcome
        } else {
            // None of the attention sessions have verified focus available; report clearly.
            targetSession = candidates[0]
            let count = candidates.count
            let summaryNote = count == 1
                ? "Verified focus is unavailable for the attention session (\(targetSession.terminalApp?.displayName ?? "no terminal host"))."
                : "Verified focus is unavailable for all \(count) sessions needing attention (top priority: \(targetSession.projectName))."
            outcome = .unavailable(reason: summaryNote)
        }

        let reason = triageReason(for: targetSession)
        if jsonOutput {
            let payload = NextTargetJSON(
                hasTarget: true,
                reason: reason,
                sessionId: targetSession.id,
                character: targetSession.characterId,
                projectName: targetSession.projectName,
                provider: targetSession.provider,
                terminalApp: targetSession.terminalApp,
                terminal: targetSession.terminal,
                focusAvailable: targetSession.focusAvailable,
                outcome: outcome
            )
            return CLIResult(exitCode: outcome.isFocused ? 0 : 1, stdout: encodeJSON(payload) + "\n")
        }

        let header = style("[\(targetSession.characterId)] \(targetSession.projectName) (\(reason))", bold: true, color: useColor)
        switch outcome {
        case let .focused(destination):
            let skipSuffix = skippedCount > 0
                ? " (skipped \(skippedCount) unfocusable session\(skippedCount == 1 ? "" : "s"))"
                : ""
            return CLIResult(exitCode: 0, stdout: "\(header) -> Focused \(destination)\(skipSuffix).\n")
        case let .unavailable(msg):
            return CLIResult(exitCode: 1, stderr: "\(header) -> Focus unavailable: \(msg)\n")
        case let .ambiguous(msg):
            return CLIResult(exitCode: 1, stderr: "\(header) -> Focus ambiguous: \(msg)\n")
        case let .permissionDenied(guidance):
            return CLIResult(exitCode: 1, stderr: "\(header) -> Permission required: \(guidance)\n")
        }
    }

    private func triageReason(for session: SessionSnapshot) -> String {
        if !session.pendingRequests.isEmpty {
            return session.pendingRequests.first?.label ?? "Awaiting approval"
        }
        if let loop = session.loopAlert {
            return loop.summary
        }
        if let collision = session.collisionWarning {
            return "checkout collision with \(collision.conflictingCharacters.joined(separator: ", "))"
        }
        return session.digestSummary
    }

    // MARK: - insights

    private func runInsights(args: [String], useColor: Bool) -> CLIResult {
        var jsonOutput = false
        var days: Int?
        var includeUsage = false
        var selectedWindow: UsageWindow?
        var i = 0

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                jsonOutput = true
                i += 1
            case "--days":
                guard i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 else {
                    return CLIResult(exitCode: 2, stderr: "perch insights: --days requires a positive integer.\n")
                }
                days = parsed
                i += 2
            case "--usage":
                includeUsage = true
                i += 1
            case "--window":
                guard i + 1 < args.count, let parsed = UsageWindow(rawValue: args[i + 1]) else {
                    return CLIResult(exitCode: 2, stderr: "perch insights: --window requires '24h' or '7d'.\n")
                }
                selectedWindow = parsed
                i += 2
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch insights [--days N] [--usage] [--window 24h|7d] [--json]

                Analyze local, privacy-safe hook telemetry to highlight approval wait times,
                test/build thrash loops, unverified edits, and concurrent utilization.

                Options:
                  --days N           Limit workflow insights to the last N days
                  --usage            Opt in to local-only usage & quota headroom readout (zero-network)
                  --window 24h|7d    Select usage readout window (requires --usage; default: 24h)
                  --json             Emit machine-readable JSON
                  -h, --help         Show this help message

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch insights: unknown option '\(arg)'.\n")
            }
        }

        if selectedWindow != nil && !includeUsage {
            return CLIResult(exitCode: 2, stderr: "perch insights: --window requires --usage (opt-in).\n")
        }

        let now = Date()
        let since = days.map { now.addingTimeInterval(-Double($0) * 86400.0) }
        let events = journal.loadEvents()
        let baseReport = WorkflowInsightsAnalyzer.analyze(events: events, since: since, windowDays: days)

        let usageReport: UsageQuotaReport? = includeUsage
            ? UsageQuotaAnalyzer.analyze(events: events, now: now, config: UsageQuotaConfig(enabled: true))
            : nil
        let report = includeUsage ? baseReport.withUsage(usageReport) : baseReport

        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(report) + "\n")
        }

        if report.totalEvents == 0 {
            let emptyHeader = """
            Pixel Perch Insights — No events recorded yet

            Connect an agent (`perch connect`) and start a session to measure approval wait times,
            test-loop hot spots, and verification rates locally without storing any prompts.
            """
            if let usageReport {
                let usageLines = formatUsageQuotaLines(
                    report: usageReport,
                    window: selectedWindow ?? .hours24,
                    useColor: useColor
                )
                return CLIResult(exitCode: 0, stdout: emptyHeader + "\n\n" + usageLines.joined(separator: "\n") + "\n")
            }
            return CLIResult(exitCode: 0, stdout: emptyHeader + "\n\n")
        }

        var lines: [String] = []
        let windowLabel = days.map { " (last \($0)d)" } ?? ""
        lines.append(style("Pixel Perch Workflow Insights\(windowLabel)", bold: true, color: useColor))
        lines.append("")
        lines.append("Overview:")
        lines.append("  Sessions:          \(report.totalSessions) (peak \(report.peakConcurrentSessions) concurrent)")
        lines.append("  Completed turns:   \(report.totalTurnsCompleted) (\(report.unverifiedTurnsCompleted) with unverified edits)")
        lines.append("  Verified checks:   \(report.verifiedTestPasses) test pass / \(report.verifiedTestFailures) fail · \(report.verifiedBuildPasses) build pass / \(report.verifiedBuildFailures) fail")
        lines.append("  Approval wait:     \(report.approvalRequestsCount) prompt\(report.approvalRequestsCount == 1 ? "" : "s") (avg \(formatSeconds(report.averageApprovalWaitSeconds)), total \(formatSeconds(report.totalApprovalWaitSeconds)))")
        lines.append("  Thrash loops:      \(report.detectedThrashLoops)")

        if !report.byProvider.isEmpty {
            lines.append("")
            lines.append("By Agent:")
            for p in report.byProvider {
                lines.append("  • \(p.provider.displayName): \(plural(p.sessionCount, "session")), \(plural(p.turnsCompleted, "turn")), \(plural(p.verifiedTestPasses, "test pass", "test passes")), \(plural(p.approvalRequests, "approval"))")
            }
        }

        if !report.byProject.isEmpty {
            lines.append("")
            lines.append("By Project:")
            for proj in report.byProject.prefix(8) {
                lines.append("  • \(proj.projectName): \(plural(proj.turnsCompleted, "turn")), \(plural(proj.approvalRequests, "approval")), \(plural(proj.thrashLoops, "loop")), \(proj.unverifiedTurns) unverified")
            }
        }

        lines.append("")
        lines.append("Recommendations:")
        for rec in report.recommendations {
            lines.append("  • \(rec)")
        }

        if let usageReport {
            lines.append("")
            lines.append(contentsOf: formatUsageQuotaLines(
                report: usageReport,
                window: selectedWindow ?? .hours24,
                useColor: useColor
            ))
        }

        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private func formatUsageQuotaLines(
        report: UsageQuotaReport,
        window: UsageWindow,
        useColor: Bool
    ) -> [String] {
        let active = report.rollup(for: window)
        var lines: [String] = []
        lines.append(style("Local Usage & Quota Headroom (\(window.rawValue) · Zero-Network):", bold: true, color: useColor))
        lines.append("  Status:            \(active.warningLevel.rawValue.uppercased()) — \(report.statusMessage)")
        lines.append("  Active burn:       \(formatSeconds(active.activeBurnSeconds)) · Wait: \(formatSeconds(active.totalWaitSeconds)) (approval \(formatSeconds(active.approvalWaitSeconds)), rate-limit \(formatSeconds(active.rateLimitWaitSeconds)))")
        lines.append("  24h / 7d summary:  24h burn \(formatSeconds(report.last24h.activeBurnSeconds)) / wait \(formatSeconds(report.last24h.totalWaitSeconds)) · 7d burn \(formatSeconds(report.last7d.activeBurnSeconds)) / wait \(formatSeconds(report.last7d.totalWaitSeconds))")

        if active.hasReportedTokenData {
            let inStr = active.totalInputTokens.map { "\($0)" } ?? "—"
            let outStr = active.totalOutputTokens.map { "\($0)" } ?? "—"
            let cacheStr = active.totalCacheReadTokens.map { "\($0)" } ?? "—"
            lines.append("  Reported tokens:   in \(inStr) / out \(outStr) / cache \(cacheStr)")
        } else {
            lines.append("  Reported tokens:   unavailable — not reported by local hooks")
        }

        let quotaStr: String
        if let latest = active.latestQuotaPercentRemaining {
            let lowNote = active.lowestQuotaPercentRemaining.map { " (lowest \(String(format: "%.1f", $0))%)" } ?? ""
            quotaStr = "\(String(format: "%.1f", latest))% remaining\(lowNote)"
        } else {
            quotaStr = "unavailable"
        }
        lines.append("  Rate limits/quota: \(plural(active.totalRateLimitHits, "rate-limit hit")) · quota \(quotaStr)")

        if !active.byProvider.isEmpty {
            lines.append("  By Provider:")
            for p in active.byProvider {
                let tokenNote = p.totalReportedTokens.map { ", \($0) tok" } ?? ""
                let quotaNote = p.latestQuotaPercentRemaining.map { ", \(String(format: "%.0f", $0))% left" } ?? ""
                lines.append("    • \(p.provider.displayName) [\(p.warningLevel.rawValue.uppercased())]: burn \(formatSeconds(p.activeBurnSeconds)), wait \(formatSeconds(p.totalWaitSeconds)), \(plural(p.rateLimitHits, "rate limit"))\(tokenNote)\(quotaNote)")
            }
        }

        if !active.bySession.isEmpty {
            lines.append("  Top Sessions:")
            for s in active.bySession.prefix(5) {
                lines.append("    • \(s.projectName) (\(s.provider.displayName)): burn \(formatSeconds(s.activeBurnSeconds)), wait \(formatSeconds(s.totalWaitSeconds)), \(plural(s.eventCount, "event"))")
            }
        }

        return lines
    }

    // MARK: - worktree

    private func runWorktree(args: [String], useColor: Bool) -> CLIResult {
        guard let subcommand = args.first else {
            return CLIResult(
                exitCode: 2,
                stderr: "perch worktree: missing subcommand (expected inspect, promote, or prune-merged).\nRun `perch worktree --help`.\n"
            )
        }

        switch subcommand {
        case "-h", "--help":
            return CLIResult(exitCode: 0, stdout: """
            Usage:
              perch worktree inspect [path] [--branch <name>] [--dest <path>] [--json]
              perch worktree promote [path] [--branch <name>] [--dest <path>] [--json]
              perch worktree prune-merged [path] [--base <branch>] [--dry-run | --apply] [--json]

            Safely inspect a Git checkout, promote a clean repo to an isolated sibling worktree,
            or prune merged clean worktrees (dry-run by default; never force-deletes or deletes branches).

            """)
        case "inspect":
            return runWorktreeInspect(args: Array(args.dropFirst()), useColor: useColor)
        case "promote":
            return runWorktreePromote(args: Array(args.dropFirst()), useColor: useColor)
        case "prune-merged":
            return runWorktreePruneMerged(args: Array(args.dropFirst()), useColor: useColor)
        default:
            return CLIResult(
                exitCode: 2,
                stderr: "perch worktree: unknown subcommand '\(subcommand)'. Expected inspect, promote, or prune-merged.\n"
            )
        }
    }

    private func runWorktreeInspect(args: [String], useColor: Bool) -> CLIResult {
        var jsonOutput = false
        var explicitBranch: String?
        var explicitDest: String?
        var targetPath: String?
        var i = 0

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                jsonOutput = true
                i += 1
            case "--branch":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree inspect: missing value for --branch.\n")
                }
                explicitBranch = args[i + 1]
                i += 2
            case "--dest":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree inspect: missing value for --dest.\n")
                }
                explicitDest = args[i + 1]
                i += 2
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch worktree inspect [path] [--branch <name>] [--dest <path>] [--json]

                Inspect Git checkout cleanliness, HEAD state, and deterministic sibling worktree proposal.

                """)
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch worktree inspect: unknown option '\(arg)'.\n")
                }
                guard targetPath == nil else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree inspect: unexpected extra argument '\(arg)'.\n")
                }
                targetPath = arg
                i += 1
            }
        }

        let resolvedPath = targetPath ?? FileManager.default.currentDirectoryPath
        let inspection = worktreeManager.inspect(
            path: resolvedPath,
            explicitBranch: explicitBranch,
            explicitDestinationPath: explicitDest
        )

        let exitCode: Int32 = (inspection.refusalReason == .notAGitRepository) ? 2 : 0
        if jsonOutput {
            return CLIResult(exitCode: exitCode, stdout: encodeJSON(inspection) + "\n")
        }

        if inspection.refusalReason == .notAGitRepository {
            return CLIResult(
                exitCode: 2,
                stderr: "perch worktree inspect: \(inspection.refusalDetail ?? "not a Git repository.")\n"
            )
        }

        var lines: [String] = []
        lines.append(style("Git Worktree Inspection", bold: true, color: useColor))
        lines.append("  Repo root:       \(inspection.repoRoot)")
        lines.append("  Current branch:  \(inspection.currentBranch ?? (inspection.isUnbornHead ? "(unborn HEAD)" : "(detached HEAD)"))")
        lines.append("  Working tree:    \(inspection.isDirty ? "dirty" : "clean")")
        lines.append("  Can promote:     \(inspection.canPromote ? "yes" : "no")")
        if !inspection.proposedBranch.isEmpty {
            lines.append("  Proposed branch: \(inspection.proposedBranch)\(inspection.branchCollision ? " (collision)" : "")")
        }
        if !inspection.proposedPath.isEmpty {
            lines.append("  Proposed path:   \(inspection.proposedPath)\(inspection.pathCollision ? " (collision)" : "")")
        }
        if let reason = inspection.refusalReason {
            lines.append("  Refusal:         \(reason.rawValue) — \(inspection.refusalDetail ?? "")")
        }
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private func runWorktreePromote(args: [String], useColor: Bool) -> CLIResult {
        var jsonOutput = false
        var explicitBranch: String?
        var explicitDest: String?
        var targetPath: String?
        var i = 0

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                jsonOutput = true
                i += 1
            case "--branch":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree promote: missing value for --branch.\n")
                }
                explicitBranch = args[i + 1]
                i += 2
            case "--dest":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree promote: missing value for --dest.\n")
                }
                explicitDest = args[i + 1]
                i += 2
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch worktree promote [path] [--branch <name>] [--dest <path>] [--json]

                Create an isolated sibling worktree from a clean Git checkout.
                Refuses dirty working trees, detached/unborn HEAD, invalid names/paths, and collisions.

                """)
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch worktree promote: unknown option '\(arg)'.\n")
                }
                guard targetPath == nil else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree promote: unexpected extra argument '\(arg)'.\n")
                }
                targetPath = arg
                i += 1
            }
        }

        let resolvedPath = targetPath ?? FileManager.default.currentDirectoryPath
        let result = worktreeManager.promote(
            path: resolvedPath,
            explicitBranch: explicitBranch,
            explicitDestinationPath: explicitDest
        )

        let exitCode: Int32
        if result.succeeded {
            exitCode = 0
        } else if result.refusalReason == .gitCommandFailed {
            exitCode = 1
        } else {
            exitCode = 2
        }

        if jsonOutput {
            return CLIResult(exitCode: exitCode, stdout: encodeJSON(result) + "\n")
        }

        if !result.succeeded {
            let codeTag = result.refusalReason.map { "[\($0.rawValue)] " } ?? ""
            return CLIResult(exitCode: exitCode, stderr: "perch worktree promote: \(codeTag)\(result.message)\n")
        }

        var lines: [String] = []
        lines.append(style("Worktree Promoted", bold: true, color: useColor))
        if let branch = result.createdBranch {
            lines.append("  Branch: \(branch)")
        }
        if let createdPath = result.createdPath {
            lines.append("  Path:   \(createdPath)")
        }
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private func runWorktreePruneMerged(args: [String], useColor: Bool) -> CLIResult {
        var jsonOutput = false
        var baseBranch: String?
        var sawDryRun = false
        var sawApply = false
        var targetPath: String?
        var i = 0

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                jsonOutput = true
                i += 1
            case "--base":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree prune-merged: missing value for --base.\n")
                }
                baseBranch = args[i + 1]
                i += 2
            case "--dry-run":
                sawDryRun = true
                i += 1
            case "--apply":
                sawApply = true
                i += 1
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch worktree prune-merged [path] [--base <branch>] [--dry-run | --apply] [--json]

                List or remove clean non-main worktrees whose branch is merged into the base branch.
                Runs in safe --dry-run mode by default. Pass --apply to remove eligible worktrees.
                Never force-deletes dirty worktrees and never deletes Git branches.

                """)
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch worktree prune-merged: unknown option '\(arg)'.\n")
                }
                guard targetPath == nil else {
                    return CLIResult(exitCode: 2, stderr: "perch worktree prune-merged: unexpected extra argument '\(arg)'.\n")
                }
                targetPath = arg
                i += 1
            }
        }

        if sawDryRun && sawApply {
            return CLIResult(exitCode: 2, stderr: "perch worktree prune-merged: cannot combine --dry-run and --apply.\n")
        }

        let dryRun = !sawApply
        let resolvedPath = targetPath ?? FileManager.default.currentDirectoryPath
        let result = worktreeManager.pruneMerged(
            path: resolvedPath,
            baseBranch: baseBranch,
            dryRun: dryRun
        )

        let exitCode: Int32
        if result.succeeded {
            exitCode = 0
        } else if result.refusalReason == .gitCommandFailed {
            exitCode = 1
        } else {
            exitCode = 2
        }

        if jsonOutput {
            return CLIResult(exitCode: exitCode, stdout: encodeJSON(result) + "\n")
        }

        if !result.succeeded {
            let codeTag = result.refusalReason.map { "[\($0.rawValue)] " } ?? ""
            return CLIResult(exitCode: exitCode, stderr: "perch worktree prune-merged: \(codeTag)\(result.message)\n")
        }

        var lines: [String] = []
        let header = dryRun ? "Merged Worktree Cleanup (Dry Run)" : "Merged Worktree Cleanup (Applied)"
        lines.append(style(header, bold: true, color: useColor))

        let removedSet = Set(result.removedPaths)
        for c in result.candidates {
            let branchLabel = c.branch ?? "(detached)"
            if removedSet.contains(c.path) {
                lines.append("  [REMOVED]  \(c.path) (\(branchLabel))")
            } else if c.eligibleForPrune {
                lines.append("  [ELIGIBLE] \(c.path) (\(branchLabel)) — merged into \(c.baseBranch), clean")
            } else {
                let reasonTag = c.refusalReason?.rawValue ?? "skipped"
                lines.append("  [SKIP]     \(c.path) (\(branchLabel)) — \(reasonTag): \(c.refusalDetail ?? "")")
            }
        }

        let eligibleCount = result.candidates.filter(\.eligibleForPrune).count
        lines.append("")
        if dryRun && eligibleCount > 0 {
            lines.append("Run with --apply to remove \(eligibleCount) merged clean worktree(s).")
        } else {
            lines.append(result.message)
        }
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private func plural(_ count: Int, _ singular: String, _ pluralForm: String? = nil) -> String {
        count == 1 ? "\(count) \(singular)" : "\(count) \(pluralForm ?? "\(singular)s")"
    }

    private func formatSeconds(_ seconds: Double) -> String {
        if seconds < 60.0 {
            return "\(Int(seconds.rounded()))s"
        }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return "\(mins)m \(secs)s"
    }

    // MARK: - handoff

    private func runHandoff(args: [String]) async -> CLIResult {
        var jsonOutput = false
        var targetAgent: SessionCandidate.Agent?
        var query: String?
        var i = 0

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--json":
                jsonOutput = true
                i += 1
            case "--to":
                guard i + 1 < args.count else {
                    return CLIResult(exitCode: 2, stderr: "perch handoff: missing value for --to\n")
                }
                switch args[i + 1].lowercased() {
                case "claude", "claude-code": targetAgent = .claudeCode
                case "codex": targetAgent = .codex
                case "antigravity", "agy": targetAgent = .antigravity
                default:
                    return CLIResult(exitCode: 2, stderr: "perch handoff: unknown target agent '\(args[i + 1])'. Expected claude-code, codex, or antigravity.\n")
                }
                i += 2
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch handoff [#index | session-id | tty | project | branch | label | character] [--to claude-code|codex|antigravity] [--json]

                Generate a privacy-safe handoff brief (branch, milestones, git status/diff stat,
                loop/collision warnings, and launch command) to continue work or ask another agent for review.
                When exactly 1 live session is active, the session selector may be omitted.

                """)
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch handoff: unknown option '\(arg)'.\n")
                }
                query = arg
                i += 1
            }
        }

        let snapshot = await buildCurrentSnapshot()
        let targetSession: SessionSnapshot
        if let query, !query.isEmpty {
            let matches = matchingSessions(for: query, in: snapshot.listOrder)
            guard !matches.isEmpty else {
                return CLIResult(exitCode: 1, stderr: "perch handoff: no live session matched '\(query)'.\n")
            }
            guard matches.count == 1 else {
                return CLIResult(exitCode: 1, stderr: "perch handoff: \(matches.count) live sessions matched '\(query)'. Pass a specific #index, session ID, or TTY path.\n")
            }
            targetSession = matches[0]
        } else if snapshot.listOrder.count == 1 {
            targetSession = snapshot.listOrder[0]
        } else if snapshot.listOrder.isEmpty {
            return CLIResult(exitCode: 1, stderr: "perch handoff: no live sessions active.\n")
        } else {
            return CLIResult(exitCode: 2, stderr: "perch handoff: \(snapshot.listOrder.count) live sessions active. Provide a #index, session ID, TTY, project, branch, label, or character name.\n")
        }

        let builder = HandoffBuilder(gitInspector: gitInspector)
        let brief = builder.build(
            from: targetSession,
            targetProvider: targetAgent,
            availableAgents: configManager.detectedAgents()
        )
        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(brief) + "\n")
        }
        return CLIResult(exitCode: 0, stdout: brief.markdownBrief)
    }

    // MARK: - focus

    private func runFocus(args: [String]) async -> CLIResult {
        var jsonOutput = false
        var query: String?

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch focus <#index | session-id | tty | project | branch | label | character> [--json]

                Focus the verified terminal tab, tmux pane, or IDE window for a live session.
                Never guesses if the session exited, changed TTY, or matched multiple windows.

                """)
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch focus: unknown option '\(arg)'.\n")
                }
                query = arg
            }
        }

        guard let query, !query.isEmpty else {
            return CLIResult(exitCode: 2, stderr: "perch focus: provide a #index, session ID, TTY path, project, branch, label, or character name.\n")
        }

        let snapshot = await buildCurrentSnapshot()
        let matches = matchingSessions(for: query, in: snapshot.listOrder)

        let outcome: FocusOutcome
        if matches.isEmpty {
            outcome = .unavailable(reason: "No live session matched '\(query)'; left the current window untouched.")
        } else if matches.count > 1 {
            outcome = .ambiguous(reason: "\(matches.count) live sessions matched '\(query)'. Pass a specific #index, session ID, or TTY path; left the current window untouched.")
        } else {
            let session = matches[0]
            let target = FocusTarget(
                agent: session.provider,
                process: session.process,
                terminal: session.terminal,
                terminalApp: session.terminalApp ?? .unknown,
                workingDirectory: session.workingDirectory,
                conversationId: session.sessionId
            )
            outcome = focusCoordinator.focus(target: target)
            if outcome.isFocused {
                journal.recordFocusCursor(sessionId: session.id, revision: session.revision)
            }
        }

        if jsonOutput {
            return CLIResult(exitCode: outcome.isFocused ? 0 : 1, stdout: encodeJSON(outcome) + "\n")
        }

        switch outcome {
        case let .focused(destination):
            return CLIResult(exitCode: 0, stdout: "Focused \(destination).\n")
        case let .unavailable(reason):
            return CLIResult(exitCode: 1, stderr: "Focus unavailable: \(reason)\n")
        case let .ambiguous(reason):
            return CLIResult(exitCode: 1, stderr: "Focus ambiguous: \(reason)\n")
        case let .permissionDenied(guidance):
            return CLIResult(exitCode: 1, stderr: "Permission required: \(guidance)\n")
        }
    }

    private func matchingSessions(for query: String, in sessions: [SessionSnapshot]) -> [SessionSnapshot] {
        // 1. 1-based `#index` selector matching `perch status` numbering.
        if query.hasPrefix("#"), let index = Int(query.dropFirst()), index >= 1, index <= sessions.count {
            return [sessions[index - 1]]
        }

        // 2. Exact session/launch/provider-session ID match (avoids prefix ambiguity like `s1` vs `s10`).
        let exactIdMatches = sessions.filter {
            $0.id == query || $0.launchId == query || $0.sessionId == query
        }
        if !exactIdMatches.isEmpty {
            return exactIdMatches
        }

        // 3. Exact match on TTY, project name, character name, pinned custom label, or git branch.
        let lowerQuery = query.lowercased()
        let branchQuery = query.hasPrefix("@") ? String(query.dropFirst()).lowercased() : lowerQuery
        let exactAttrMatches = sessions.filter { session in
            session.terminal == query ||
            session.projectName == query ||
            session.characterId.lowercased() == lowerQuery ||
            (session.customLabel?.lowercased() == lowerQuery) ||
            (session.gitBranch?.lowercased() == branchQuery)
        }
        if !exactAttrMatches.isEmpty {
            return exactAttrMatches
        }

        // 4. Case-insensitive prefix match on session/launch/provider-session ID (supports short IDs shown in `perch status`).
        return sessions.filter { session in
            session.id.lowercased().hasPrefix(lowerQuery) ||
            session.launchId.lowercased().hasPrefix(lowerQuery) ||
            session.sessionId.lowercased().hasPrefix(lowerQuery)
        }
    }

    // MARK: - packs

    private func runPacks(args: [String]) -> CLIResult {
        var jsonOutput = false
        var positional: [String] = []
        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage:
                  perch packs list [--json]
                  perch packs validate <pack-directory> [--json]

                Inspect bundled character packs or validate a community art pack manifest and sprite sheet.

                """)
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch packs: unknown option '\(arg)'.\n")
                }
                positional.append(arg)
            }
        }

        let sub = positional.first ?? "list"
        switch sub {
        case "list":
            let builtIn = ArtPackLoader.builtInPack
            if jsonOutput {
                return CLIResult(exitCode: 0, stdout: encodeJSONArray([builtIn.manifest]) + "\n")
            }
            return CLIResult(exitCode: 0, stdout: """
            Available Art Packs:
              • \(builtIn.manifest.name) [built-in]
                id=\(builtIn.manifest.packId) format=\(builtIn.manifest.formatVersion) frame=\(builtIn.manifest.frameWidth)x\(builtIn.manifest.frameHeight)
                animations: \(builtIn.manifest.animations.keys.sorted().joined(separator: ", "))

            """)

        case "validate":
            guard positional.count >= 2 else {
                return CLIResult(exitCode: 2, stderr: "perch packs validate: specify a pack directory path.\n")
            }
            let dirURL = URL(fileURLWithPath: positional[1], isDirectory: true)
            do {
                let pack = try artPackLoader.loadStrict(from: dirURL)
                if jsonOutput {
                    return CLIResult(exitCode: 0, stdout: encodeJSON(pack.manifest) + "\n")
                }
                return CLIResult(exitCode: 0, stdout: "✓ Valid art pack '\(pack.manifest.name)' (\(pack.manifest.packId), \(pack.imageWidth)x\(pack.imageHeight)px, \(pack.manifest.animations.count) animations).\n")
            } catch {
                if jsonOutput {
                    let obj = ["valid": false, "error": error.localizedDescription] as [String: Any]
                    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
                    return CLIResult(exitCode: 1, stdout: String(decoding: data, as: UTF8.self) + "\n")
                }
                return CLIResult(exitCode: 1, stderr: "✗ Invalid art pack: \(error.localizedDescription)\n")
            }

        default:
            return CLIResult(exitCode: 2, stderr: "perch packs: unknown subcommand '\(sub)'. Expected `list` or `validate`.\n")
        }
    }

    // MARK: - demo

    private func runDemo(args: [String], useColor: Bool) async -> CLIResult {
        var jsonOutput = false
        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch demo [--json]

                Run an offline, zero-side-effect preview of concurrent sessions (Claude Code,
                Codex CLI, and Antigravity IDE) through edits, tests, approvals, and verified routing.

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch demo: unknown option '\(arg)'.\n")
            }
        }

        let store = SessionStore()
        let base = Date(timeIntervalSince1970: 1_760_000_000)

        let demoEvents: [SessionEvent] = [
            SessionEvent(eventId: "d1", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .sessionStart, timestamp: base, terminal: "/dev/ttys001", terminalApp: .appleTerminal, workingDirectory: "/Users/dev/work/billing-api", gitBranch: "feat/refunds"),
            SessionEvent(eventId: "d2", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .toolStarted, timestamp: base.addingTimeInterval(2), toolId: "t1", activityHint: .editingFiles(count: 2)),
            SessionEvent(eventId: "d3", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .toolFinished, timestamp: base.addingTimeInterval(5), toolId: "t2", verifiedOutcome: .testsFailed),
            SessionEvent(eventId: "d4", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .approvalRequested, timestamp: base.addingTimeInterval(6), requestId: "req-1", requestLabel: "Awaiting command approval"),

            SessionEvent(eventId: "d5", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .sessionStart, timestamp: base.addingTimeInterval(1), terminal: "/dev/ttys002", terminalApp: .tmux, workingDirectory: "/Users/dev/work/web-app", gitBranch: "main"),
            SessionEvent(eventId: "d6", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .toolStarted, timestamp: base.addingTimeInterval(3), toolId: "c1", activityHint: .runningTests),
            SessionEvent(eventId: "d7", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .toolFinished, timestamp: base.addingTimeInterval(7), toolId: "c1", verifiedOutcome: .testsPassed),
            SessionEvent(eventId: "d8", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .turnCompleted, timestamp: base.addingTimeInterval(8)),

            SessionEvent(eventId: "d9", provider: .antigravity, sessionId: "s-mac", launchId: "demo-agy", kind: .sessionStart, timestamp: base.addingTimeInterval(2), terminalApp: .antigravityIDE, workingDirectory: "/Users/dev/work/PixelPerch", gitBranch: "launch/pixel-perch-v1"),
            SessionEvent(eventId: "d10", provider: .antigravity, sessionId: "s-mac", launchId: "demo-agy", kind: .toolStarted, timestamp: base.addingTimeInterval(4), toolId: "a1", activityHint: .editingFiles(count: 1)),
            SessionEvent(eventId: "d11", provider: .antigravity, sessionId: "s-mac", launchId: "demo-agy", kind: .subagentStarted, timestamp: base.addingTimeInterval(5), subagentId: "ux-audit")
        ]

        for ev in demoEvents {
            await store.apply(ev)
        }

        let snap = await store.snapshot(at: base.addingTimeInterval(10))
        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(snap) + "\n")
        }

        var lines: [String] = []
        lines.append(style("Pixel Perch Demo — Quiet Shelf Preview (3 simulated sessions · 1 awaiting input)", bold: true, color: useColor))
        lines.append("")
        for s in snap.listOrder {
            let marker = s.needsAttention ? "[!]" : (s.hasUnreadUpdates ? "[•]" : "[ ]")
            let host = s.terminalApp?.displayName ?? "Terminal"
            let branch = s.gitBranch.map { " @\($0)" } ?? ""
            lines.append("  \(marker) [\(s.characterId)] \(s.projectName)\(branch) (\(s.provider.displayName) · \(host))")
            lines.append("      \(s.digestSummary) · focus=\(s.focusAvailable ? "ready" : "unavailable")")
        }
        lines.append("")
        lines.append("No files were modified. Run `perch connect` when you're ready to connect your local agents.")
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    // MARK: - label

    private struct LabelResultJSON: Codable, Sendable {
        let sessionId: String
        let character: String
        let projectName: String
        let customLabel: String?
    }

    private func runLabel(args: [String]) async -> CLIResult {
        var jsonOutput = false
        var clearLabel = false
        var positional: [String] = []

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "--clear": clearLabel = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage:
                  perch label [#index | session-id | tty | project | branch | label | character] <short task label> [--json]
                  perch label [#index | session-id | tty | project | branch | label | character] --clear [--json]

                Pin or clear a local-only task note (max 60 chars, stored mode 0600) so you can
                tell parallel sessions in the same repo apart at a glance without storing prompts.
                When exactly 1 live session is active, the session selector may be omitted.

                """)
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch label: unknown option '\(arg)'.\n")
                }
                positional.append(arg)
            }
        }

        let snapshot = await buildCurrentSnapshot()
        let target: SessionSnapshot
        let labelText: String?

        if clearLabel {
            labelText = nil
            if let query = positional.first, !query.isEmpty {
                let matches = matchingSessions(for: query, in: snapshot.listOrder)
                guard !matches.isEmpty else {
                    return CLIResult(exitCode: 1, stderr: "perch label: no live session matched '\(query)'.\n")
                }
                guard matches.count == 1 else {
                    return CLIResult(exitCode: 1, stderr: "perch label: \(matches.count) live sessions matched '\(query)'. Pass a specific #index, session ID, or TTY path.\n")
                }
                target = matches[0]
            } else if snapshot.listOrder.count == 1 {
                target = snapshot.listOrder[0]
            } else if snapshot.listOrder.isEmpty {
                return CLIResult(exitCode: 1, stderr: "perch label: no live sessions active to clear.\n")
            } else {
                return CLIResult(exitCode: 2, stderr: "perch label: \(snapshot.listOrder.count) live sessions active. Specify a #index, session ID, TTY, project, branch, label, or character before --clear.\n")
            }
        } else if positional.isEmpty {
            return CLIResult(exitCode: 2, stderr: "perch label: provide a session selector and task label (or just \"<note>\" when 1 session is live), or pass --clear.\n")
        } else if positional.count == 1 {
            let trimmed = positional[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return CLIResult(exitCode: 2, stderr: "perch label: provide a non-empty task label or pass --clear.\n")
            }
            if snapshot.listOrder.count == 1 {
                target = snapshot.listOrder[0]
                labelText = String(trimmed.prefix(60))
            } else if snapshot.listOrder.isEmpty {
                return CLIResult(exitCode: 1, stderr: "perch label: no live sessions active to label.\n")
            } else {
                return CLIResult(exitCode: 2, stderr: "perch label: \(snapshot.listOrder.count) live sessions active. Specify a session first (e.g. `perch label #1 \"\(trimmed)\"`), or pass --clear.\n")
            }
        } else {
            let query = positional[0]
            let joined = positional.dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else {
                return CLIResult(exitCode: 2, stderr: "perch label: provide a task label or pass --clear.\n")
            }
            let matches = matchingSessions(for: query, in: snapshot.listOrder)
            guard !matches.isEmpty else {
                return CLIResult(exitCode: 1, stderr: "perch label: no live session matched '\(query)'.\n")
            }
            guard matches.count == 1 else {
                return CLIResult(exitCode: 1, stderr: "perch label: \(matches.count) live sessions matched '\(query)'. Pass a specific #index, session ID, or TTY path.\n")
            }
            target = matches[0]
            labelText = String(joined.prefix(60))
        }

        journal.recordSessionLabel(sessionId: target.id, label: labelText)

        if jsonOutput {
            let payload = LabelResultJSON(
                sessionId: target.id,
                character: target.characterId,
                projectName: target.projectName,
                customLabel: labelText
            )
            return CLIResult(exitCode: 0, stdout: encodeJSON(payload) + "\n")
        }
        if let labelText {
            return CLIResult(exitCode: 0, stdout: "Pinned label \"\(labelText)\" on [\(target.characterId)] \(target.projectName).\n")
        }
        return CLIResult(exitCode: 0, stdout: "Cleared label on [\(target.characterId)] \(target.projectName).\n")
    }

    // MARK: - Session lifecycle (pin / unpin / snooze / settle / unsettle / exempt)

    private struct LifecycleResultJSON: Codable, Sendable {
        let sessionId: String
        let character: String
        let projectName: String
        let lifecycle: SessionLifecycleState
    }

    private enum LifecycleTargetResolution {
        case target(SessionSnapshot)
        case error(CLIResult)
    }

    private func resolveLifecycleTarget(
        command: String,
        selector: String?,
        in snapshot: ShelfSnapshot
    ) -> LifecycleTargetResolution {
        let allSessions = snapshot.listOrder
        if let selector, !selector.isEmpty {
            let matches = matchingSessions(for: selector, in: allSessions)
            guard !matches.isEmpty else {
                return .error(CLIResult(exitCode: 1, stderr: "perch \(command): no live session matched '\(selector)'.\n"))
            }
            guard matches.count == 1 else {
                return .error(CLIResult(exitCode: 1, stderr: "perch \(command): \(matches.count) live sessions matched '\(selector)'. Pass a specific #index, session ID, or TTY path.\n"))
            }
            return .target(matches[0])
        }
        if allSessions.count == 1 {
            return .target(allSessions[0])
        }
        if allSessions.isEmpty {
            return .error(CLIResult(exitCode: 1, stderr: "perch \(command): no live sessions active.\n"))
        }
        return .error(CLIResult(exitCode: 2, stderr: "perch \(command): \(allSessions.count) live sessions active. Specify a #index, session ID, TTY, project, branch, label, or character.\n"))
    }

    private func runPin(args: [String], pinned: Bool) async -> CLIResult {
        let cmd = pinned ? "pin" : "unpin"
        var jsonOutput = false
        var positional: [String] = []

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: "Usage: perch \(cmd) [<selector>] [--json]\n")
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch \(cmd): unknown option '\(arg)'.\n")
                }
                positional.append(arg)
            }
        }
        guard positional.count <= 1 else {
            return CLIResult(exitCode: 2, stderr: "perch \(cmd): expected at most one session selector.\n")
        }

        let snapshot = await buildCurrentSnapshot()
        let target: SessionSnapshot
        switch resolveLifecycleTarget(command: cmd, selector: positional.first, in: snapshot) {
        case let .target(found): target = found
        case let .error(err): return err
        }

        var next = target.lifecycle
        let now = Date()
        if pinned {
            next.pinned = true
            next.snoozedUntil = nil
            next.settledAt = nil
        } else {
            next.pinned = false
        }
        next.updatedAt = now
        journal.recordSessionLifecycle(sessionId: target.id, state: next)

        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(LifecycleResultJSON(
                sessionId: target.id, character: target.characterId, projectName: target.projectName, lifecycle: next
            )) + "\n")
        }
        let verb = pinned ? "Pinned" : "Unpinned"
        return CLIResult(exitCode: 0, stdout: "\(verb) [\(target.characterId)] \(target.projectName).\n")
    }

    private func runSnooze(args: [String]) async -> CLIResult {
        var jsonOutput = false
        var positional: [String] = []

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: "Usage: perch snooze [<selector>] <duration> [--json]\n\nDuration format: positive integer followed by s, m, h, or d (max 30d).\n")
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch snooze: invalid duration or unknown option '\(arg)'.\n")
                }
                positional.append(arg)
            }
        }

        let selector: String?
        let rawDuration: String
        if positional.count == 1 {
            selector = nil
            rawDuration = positional[0]
        } else if positional.count == 2 {
            selector = positional[0]
            rawDuration = positional[1]
        } else {
            return CLIResult(exitCode: 2, stderr: "perch snooze: usage `perch snooze [<selector>] <duration> [--json]`.\n")
        }

        guard let durationSeconds = Self.parseDurationSeconds(rawDuration) else {
            return CLIResult(exitCode: 2, stderr: "perch snooze: invalid duration '\(rawDuration)'. Use ^\\d+[smhd]$ (> 0, max 30d).\n")
        }

        let snapshot = await buildCurrentSnapshot()
        let target: SessionSnapshot
        switch resolveLifecycleTarget(command: "snooze", selector: selector, in: snapshot) {
        case let .target(found): target = found
        case let .error(err): return err
        }

        let now = Date()
        var next = target.lifecycle
        next.pinned = false
        next.settledAt = nil
        next.snoozedUntil = now.addingTimeInterval(durationSeconds)
        next.updatedAt = now
        journal.recordSessionLifecycle(sessionId: target.id, state: next)

        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(LifecycleResultJSON(
                sessionId: target.id, character: target.characterId, projectName: target.projectName, lifecycle: next
            )) + "\n")
        }
        return CLIResult(exitCode: 0, stdout: "Snoozed [\(target.characterId)] \(target.projectName) for \(rawDuration).\n")
    }

    private func runSettle(args: [String], settled: Bool) async -> CLIResult {
        let cmd = settled ? "settle" : "unsettle"
        var jsonOutput = false
        var positional: [String] = []

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: "Usage: perch \(cmd) [<selector>] [--json]\n")
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch \(cmd): unknown option '\(arg)'.\n")
                }
                positional.append(arg)
            }
        }
        guard positional.count <= 1 else {
            return CLIResult(exitCode: 2, stderr: "perch \(cmd): expected at most one session selector.\n")
        }

        let snapshot = await buildCurrentSnapshot()
        let target: SessionSnapshot
        switch resolveLifecycleTarget(command: cmd, selector: positional.first, in: snapshot) {
        case let .target(found): target = found
        case let .error(err): return err
        }

        let now = Date()
        var next = target.lifecycle
        if settled {
            next.pinned = false
            next.snoozedUntil = nil
            next.settledAt = now
        } else {
            next.settledAt = nil
            next.snoozedUntil = nil
        }
        next.updatedAt = now
        journal.recordSessionLifecycle(sessionId: target.id, state: next)

        let warningStderr = (settled && target.needsAttention)
            ? "perch settle: note — [\(target.characterId)] \(target.projectName) needs attention and stays visible until alerts clear.\n"
            : ""
        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(LifecycleResultJSON(
                sessionId: target.id, character: target.characterId, projectName: target.projectName, lifecycle: next
            )) + "\n", stderr: warningStderr)
        }
        let verb = settled ? "Settled" : "Unsettled"
        return CLIResult(exitCode: 0, stdout: "\(verb) [\(target.characterId)] \(target.projectName).\n", stderr: warningStderr)
    }

    private func runExempt(args: [String]) async -> CLIResult {
        var jsonOutput = false
        var turnOff = false
        var positional: [String] = []

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "--off": turnOff = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: "Usage: perch exempt [<selector>] [--off] [--json]\n")
            default:
                if arg.hasPrefix("-") {
                    return CLIResult(exitCode: 2, stderr: "perch exempt: unknown option '\(arg)'.\n")
                }
                positional.append(arg)
            }
        }
        guard positional.count <= 1 else {
            return CLIResult(exitCode: 2, stderr: "perch exempt: expected at most one session selector.\n")
        }

        let snapshot = await buildCurrentSnapshot()
        let target: SessionSnapshot
        switch resolveLifecycleTarget(command: "exempt", selector: positional.first, in: snapshot) {
        case let .target(found): target = found
        case let .error(err): return err
        }

        let now = Date()
        var next = target.lifecycle
        next.autoSettleExempt = !turnOff
        next.updatedAt = now
        journal.recordSessionLifecycle(sessionId: target.id, state: next)

        if jsonOutput {
            return CLIResult(exitCode: 0, stdout: encodeJSON(LifecycleResultJSON(
                sessionId: target.id, character: target.characterId, projectName: target.projectName, lifecycle: next
            )) + "\n")
        }
        let detail = turnOff ? "no longer exempt from auto-settle" : "exempt from auto-settle"
        return CLIResult(exitCode: 0, stdout: "[\(target.characterId)] \(target.projectName) is \(detail).\n")
    }

    // MARK: - Formatting & Copy

    private func helpText() -> String {
        """
        Pixel Perch v\(Self.version) — Quiet, local-first companion for AI coding sessions

        Usage: perch <command> [options]

        Commands:
          discover    Scan live Claude Code, Codex CLI, and Antigravity sessions
          status      Show active sessions, timers, pending approvals, loop alerts, and collisions (--all)
          next        Jump directly to the highest-priority non-collapsed session needing you
          label       Pin or clear a local task note (max 60 chars) on a live session
          pin         Pin a session above normal active work
          unpin       Remove pin from a session
          snooze      Temporarily collapse a session (e.g. `perch snooze 30m`, max 30d)
          settle      Collapse a finished session without closing it
          unsettle    Resurface a settled or snoozed session immediately
          exempt      Exempt a session from auto-settle (--off to re-enable)
          insights    Analyze local approval wait times, thrash loops, verification, and opt-in --usage
          worktree    Safely inspect, promote, or prune merged Git worktrees (--dry-run default)
          handoff     Build a privacy-safe brief to continue work in another agent/worktree
          focus       Jump to a verified terminal tab, tmux pane, or IDE window (never guesses)
          connect     Safely install user-scope hooks (--verify-before-stop, --chain for Codex)
          disconnect  Surgically remove only Pixel Perch hooks (restores chained Codex notify)
          doctor      Check hook health, discovery, focus support, and privacy setup
          packs       List bundled packs or validate a custom 8-bit art pack
          demo        Preview Pixel Perch offline with simulated sessions
          privacy     Show Pixel Perch's local-first privacy contract
          hook        Internal fast hook receiver invoked by agent configs

        Global Options:
          --json      Machine-readable JSON output (available on most commands)
          --no-color  Disable ANSI colors (also respects NO_COLOR)
          -V, --version  Show version
          -h, --help     Show help

        Quick start:
          perch demo
          perch doctor
          perch connect
          perch status --watch

        """
    }

    private struct PrivacyContractJSON: Codable, Sendable {
        let localOnly: Bool
        let accountsRequired: Bool
        let networkCalls: Int
        let telemetryEnabled: Bool
        let storesPromptsOrCommands: Bool
        let directoryMode: String
        let fileMode: String
        let neverInterceptsApprovals: Bool
        let statements: [String]
    }

    private func runPrivacy(args: [String]) -> CLIResult {
        var jsonOutput = false
        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch privacy [--json]

                Display Pixel Perch's local-first privacy contract.

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch privacy: unknown option '\(arg)'.\n")
            }
        }

        if jsonOutput {
            let payload = PrivacyContractJSON(
                localOnly: true,
                accountsRequired: false,
                networkCalls: 0,
                telemetryEnabled: false,
                storesPromptsOrCommands: false,
                directoryMode: "0700",
                fileMode: "0600",
                neverInterceptsApprovals: true,
                statements: [
                    "100% local-first: zero accounts, zero cloud services, zero network calls, zero telemetry.",
                    "Allowlist-only events: prompts, raw shell commands, tool outputs, and transcripts are NEVER stored.",
                    "Private storage: local session data is saved with user-only permissions (0700 dir / 0600 files).",
                    "Safe config editing: checks for concurrent edits, preserves unrelated hooks/comments/permissions, refuses malformed/conflicting configs.",
                    "Never intercepts approvals: Pixel Perch observes activity and leaves all approval decisions to your CLI/IDE."
                ]
            )
            return CLIResult(exitCode: 0, stdout: encodeJSON(payload) + "\n")
        }

        return CLIResult(exitCode: 0, stdout: privacyText())
    }

    private func privacyText() -> String {
        """
        Pixel Perch Privacy Contract
        ────────────────────────────
        • 100% local-first: zero accounts, zero cloud services, zero network calls, zero telemetry.
        • Allowlist-only events: prompts, raw shell commands, tool outputs, and transcripts are NEVER stored.
        • Private storage: local session data is saved with user-only permissions (0700 dir / 0600 files).
        • Safe config editing: `perch connect` detects installed tools, checks for concurrent edits,
          preserves unrelated hooks, comments, and file permissions, refuses to touch malformed or
          conflicting files, and `perch disconnect` removes only Pixel Perch entries.
        • Never intercepts approvals: Pixel Perch observes activity and leaves all approval decisions to your CLI/IDE.

        """
    }

    private func style(_ text: String, bold: Bool, color: Bool) -> String {
        guard color, bold else { return text }
        return "\u{001B}[1m\(text)\u{001B}[0m"
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func encodeJSONArray<T: Encodable>(_ array: [T]) -> String {
        if array.isEmpty { return "[]" }
        return encodeJSON(array)
    }
}
