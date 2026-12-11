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
    private let isStdoutTTY: Bool
    private let environment: [String: String]

    public init(
        processProvider: any ProcessProvider = SystemProcessProvider(),
        discovery: SessionDiscovery? = nil,
        configManager: HookConfigManager? = nil,
        journal: LocalEventJournal? = nil,
        focusCoordinator: FocusCoordinator? = nil,
        artPackLoader: ArtPackLoader = ArtPackLoader(),
        isStdoutTTY: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let resolvedDiscovery = discovery ?? SessionDiscovery(provider: processProvider)
        self.processProvider = processProvider
        self.discovery = resolvedDiscovery
        self.configManager = configManager ?? HookConfigManager(environment: environment)
        self.journal = journal ?? LocalEventJournal(environment: environment)
        self.focusCoordinator = focusCoordinator ?? FocusCoordinator(discovery: resolvedDiscovery)
        self.artPackLoader = artPackLoader
        self.isStdoutTTY = isStdoutTTY
        self.environment = environment
    }

    public func run(
        arguments: [String],
        stdinData: Data? = nil,
        streamWriter: (@Sendable (String) -> Void)? = nil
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
        case "hook":
            return runHook(args: Array(args.dropFirst()), stdinData: stdinData)
        case "focus":
            return await runFocus(args: Array(args.dropFirst()))
        case "packs":
            return runPacks(args: Array(args.dropFirst()))
        case "privacy":
            return CLIResult(exitCode: 0, stdout: privacyText())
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
                    let host = c.terminalApp?.displayName ?? "Terminal"
                    let focusBadge = (c.terminalApp?.supportsVerifiedTabFocus == true) ? "focus: verified" : "focus: unavailable"
                    let source = c.detectionSource.map { " [\($0)]" } ?? ""
                    lines.append("  • \(c.agent.displayName) — \(project)\(source)")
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
        var targets: [SessionCandidate.Agent] = []
        var explicitSelection = false

        for arg in args {
            switch arg {
            case "--json": jsonOutput = true
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch connect [claude-code | codex | antigravity | all] [--json]

                Install user-scope Pixel Perch hooks safely without overwriting your existing
                hooks, preferences, comments, or file permissions.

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
                let report = try configManager.connect(agent)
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
            lines.append("  \(icon) \(r.agent.displayName) [\(detectedBadge)]: \(r.detail)")
            lines.append("    \(r.configPath)")
        }
        lines.append("")
        lines.append("Hook Helper:      \(configManager.helperExecutablePath)")
        lines.append("Live Discovery:   \(liveCount) active session\(liveCount == 1 ? "" : "s") detected")
        lines.append("Focus Support:    Apple Terminal, iTerm2, Antigravity IDE, Cursor, VS Code, Windsurf")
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
            let anyConnected = agentReports.contains { $0.status == .connected }
            let anyDetected = agentReports.contains { $0.detectedOnSystem }
            if !anyConnected && anyDetected {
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

    private func runHook(args: [String], stdinData: Data?) -> CLIResult {
        var providerName: String?
        var tty: String?
        var cwd: String?
        var payloadInline: String?
        var i = 0

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "-h", "--help":
                return CLIResult(exitCode: 0, stdout: """
                Usage: perch hook --provider <claude-code|codex|antigravity> [--tty <path>] [--cwd <dir>] [--payload <json>]

                Reads a single hook JSON event from stdin (or --payload), strips prompts and raw
                commands via an allowlist, resolves parent CLI process ancestry automatically,
                and records a privacy-safe event locally. Always exits 0 so an offline shelf
                never blocks your coding CLI.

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
            case "--marker":
                i += (i + 1 < args.count ? 2 : 1)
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
        if let event = try? adapter.translate(payload: rawData, context: context) {
            try? journal.append(event)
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
                Usage: perch status [--json] [--watch [seconds]] [--iterations N]

                Show the current Pixel Perch shelf snapshot by combining live process discovery
                with recent privacy-safe hook events.

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch status: unknown option '\(arg)'.\n")
            }
        }

        if watch {
            let limit = maxIterations ?? Int.max
            var collected = ""
            for tick in 0..<limit {
                let single = await renderStatusOnce(jsonOutput: jsonOutput, useColor: useColor)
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

        return await renderStatusOnce(jsonOutput: jsonOutput, useColor: useColor)
    }

    private func renderStatusOnce(jsonOutput: Bool, useColor: Bool) async -> CLIResult {
        let store = SessionStore()
        _ = await journal.replay(into: store)
        if let discovered = try? discovery.scan() {
            await store.reconcile(discovered: discovered)
        }
        let snapshot = await store.snapshot()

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
        let alertBadge = snapshot.pendingApprovalCount > 0
            ? " · \(snapshot.pendingApprovalCount) awaiting input"
            : ""
        lines.append(style("Pixel Perch — \(snapshot.sessions.count) live session\(snapshot.sessions.count == 1 ? "" : "s")\(alertBadge)", bold: true, color: useColor))
        lines.append("")

        for s in snapshot.listOrder {
            let marker = s.needsAttention ? "[!]" : (s.hasUnreadUpdates ? "[•]" : "[ ]")
            let host = s.terminalApp?.displayName ?? "Terminal"
            let tty = s.terminal.map { " · \($0)" } ?? ""
            lines.append("  \(marker) [\(s.characterId)] \(s.projectName) (\(s.provider.displayName)) — \(s.digestSummary)")
            lines.append("      \(host)\(tty) · state=\(s.state.rawValue) · focus=\(s.focusAvailable ? "ready" : "unavailable")")
        }

        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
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
                Usage: perch focus <session-id | tty | project-name> [--json]

                Focus the verified terminal tab or IDE window for a live session.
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
            return CLIResult(exitCode: 2, stderr: "perch focus: provide a session ID, TTY path, or project name.\n")
        }

        let store = SessionStore()
        _ = await journal.replay(into: store)
        if let discovered = try? discovery.scan() {
            await store.reconcile(discovered: discovered)
        }
        let snapshot = await store.snapshot()

        let matches = snapshot.sessions.filter {
            $0.id == query || $0.launchId == query || $0.terminal == query || $0.projectName == query
        }

        let outcome: FocusOutcome
        if matches.isEmpty {
            outcome = .unavailable(reason: "No live session matched '\(query)'; left the current window untouched.")
        } else if matches.count > 1 {
            outcome = .ambiguous(reason: "\(matches.count) live sessions matched '\(query)'. Pass a specific session ID or TTY path; left the current window untouched.")
        } else {
            let session = matches[0]
            let target = FocusTarget(
                agent: session.provider,
                process: session.process,
                terminal: session.terminal,
                terminalApp: session.terminalApp ?? .unknown,
                workingDirectory: session.workingDirectory
            )
            outcome = focusCoordinator.focus(target: target)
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

                Run an offline, zero-side-effect preview of 3 concurrent sessions (Claude Code,
                Codex CLI, and Antigravity IDE) through edits, tests, and an approval request.

                """)
            default:
                return CLIResult(exitCode: 2, stderr: "perch demo: unknown option '\(arg)'.\n")
            }
        }

        let store = SessionStore()
        let base = Date(timeIntervalSince1970: 1_760_000_000)

        let demoEvents: [SessionEvent] = [
            SessionEvent(eventId: "d1", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .sessionStart, timestamp: base, terminal: "/dev/ttys001", terminalApp: .appleTerminal, workingDirectory: "/Users/dev/work/billing-api"),
            SessionEvent(eventId: "d2", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .toolStarted, timestamp: base.addingTimeInterval(2), toolId: "t1", activityHint: .editingFiles(count: 2)),
            SessionEvent(eventId: "d3", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .toolFinished, timestamp: base.addingTimeInterval(5), toolId: "t2", verifiedOutcome: .testsFailed),
            SessionEvent(eventId: "d4", provider: .claudeCode, sessionId: "s-api", launchId: "demo-claude", kind: .approvalRequested, timestamp: base.addingTimeInterval(6), requestId: "req-1", requestLabel: "Awaiting command approval"),

            SessionEvent(eventId: "d5", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .sessionStart, timestamp: base.addingTimeInterval(1), terminal: "/dev/ttys002", terminalApp: .iTerm2, workingDirectory: "/Users/dev/work/web-app"),
            SessionEvent(eventId: "d6", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .toolStarted, timestamp: base.addingTimeInterval(3), toolId: "c1", activityHint: .runningTests),
            SessionEvent(eventId: "d7", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .toolFinished, timestamp: base.addingTimeInterval(7), toolId: "c1", verifiedOutcome: .testsPassed),
            SessionEvent(eventId: "d8", provider: .codex, sessionId: "s-web", launchId: "demo-codex", kind: .turnCompleted, timestamp: base.addingTimeInterval(8)),

            SessionEvent(eventId: "d9", provider: .antigravity, sessionId: "s-mac", launchId: "demo-agy", kind: .sessionStart, timestamp: base.addingTimeInterval(2), terminalApp: .antigravityIDE, workingDirectory: "/Users/dev/work/PixelPerch"),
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
            lines.append("  \(marker) [\(s.characterId)] \(s.projectName) (\(s.provider.displayName) · \(host))")
            lines.append("      \(s.digestSummary)")
        }
        lines.append("")
        lines.append("No files were modified. Run `perch connect` when you're ready to connect your local agents.")
        return CLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    // MARK: - Formatting & Copy

    private func helpText() -> String {
        """
        Pixel Perch v\(Self.version) — Quiet, local-first companion for AI coding sessions

        Usage: perch <command> [options]

        Commands:
          discover    Scan live Claude Code, Codex CLI, and Antigravity sessions
          status      Show active sessions, pending approvals, and unread milestones
          connect     Safely install user-scope hooks for detected agents
          disconnect  Surgically remove only Pixel Perch hooks
          doctor      Check hook health, discovery, focus support, and privacy setup
          focus       Jump to a verified terminal tab or IDE window (never guesses)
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
