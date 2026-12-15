import Foundation

/// A discovered candidate interactive coding agent process owned by the current user.
public struct SessionCandidate: Codable, Equatable, Hashable, Sendable {
    public enum Agent: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
        case claudeCode = "claude-code"
        case codex
        case antigravity

        public var displayName: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .codex: return "Codex CLI"
            case .antigravity: return "Antigravity"
            }
        }
    }

    public enum TerminalApp: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
        case appleTerminal = "apple-terminal"
        case iTerm2 = "iterm2"
        case antigravityIDE = "antigravity-ide"
        case vscode
        case cursor
        case windsurf
        case zed
        case ghostty
        case warp
        case kitty
        case alacritty
        case wezterm
        case tmux
        case screen
        case unknown

        public var displayName: String {
            switch self {
            case .appleTerminal: return "Apple Terminal"
            case .iTerm2: return "iTerm2"
            case .antigravityIDE: return "Antigravity IDE"
            case .vscode: return "VS Code"
            case .cursor: return "Cursor"
            case .windsurf: return "Windsurf"
            case .zed: return "Zed"
            case .ghostty: return "Ghostty"
            case .warp: return "Warp"
            case .kitty: return "kitty"
            case .alacritty: return "Alacritty"
            case .wezterm: return "WezTerm"
            case .tmux: return "tmux"
            case .screen: return "screen"
            case .unknown: return "Terminal"
            }
        }

        /// Whether Pixel Perch has a verified tab/window/pane focus adapter for this terminal or IDE.
        public var supportsVerifiedTabFocus: Bool {
            switch self {
            case .appleTerminal, .iTerm2, .tmux, .kitty, .wezterm,
                 .antigravityIDE, .vscode, .cursor, .windsurf:
                return true
            default:
                return false
            }
        }

        /// Whether this host is a graphical IDE/editor rather than a standalone terminal emulator.
        public var isIDE: Bool {
            switch self {
            case .antigravityIDE, .vscode, .cursor, .windsurf, .zed:
                return true
            default:
                return false
            }
        }
    }

    public struct ProcessIdentity: Codable, Equatable, Hashable, Comparable, Sendable {
        public let pid: Int32
        public let startSeconds: UInt64
        public let startMicroseconds: UInt64

        public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
            self.pid = pid
            self.startSeconds = startSeconds
            self.startMicroseconds = startMicroseconds
        }

        public static func < (lhs: ProcessIdentity, rhs: ProcessIdentity) -> Bool {
            if lhs.pid != rhs.pid { return lhs.pid < rhs.pid }
            if lhs.startSeconds != rhs.startSeconds { return lhs.startSeconds < rhs.startSeconds }
            return lhs.startMicroseconds < rhs.startMicroseconds
        }
    }

    public let agent: Agent
    public let process: ProcessIdentity
    public let terminal: String
    public let workingDirectory: String?
    public let projectName: String?
    public let terminalApp: TerminalApp?
    public let executablePath: String?
    public let detectionSource: String?
    public let gitBranch: String?
    public let gitCheckoutRoot: String?
    public let isGitWorktree: Bool?

    public init(
        agent: Agent,
        process: ProcessIdentity,
        terminal: String,
        workingDirectory: String? = nil,
        projectName: String? = nil,
        terminalApp: TerminalApp? = nil,
        executablePath: String? = nil,
        detectionSource: String? = nil,
        gitBranch: String? = nil,
        gitCheckoutRoot: String? = nil,
        isGitWorktree: Bool? = nil
    ) {
        self.agent = agent
        self.process = process
        self.terminal = terminal
        self.workingDirectory = workingDirectory
        self.projectName = projectName ?? Self.deriveProjectName(from: workingDirectory)
        self.terminalApp = terminalApp
        self.executablePath = executablePath
        self.detectionSource = detectionSource
        self.gitBranch = gitBranch
        self.gitCheckoutRoot = gitCheckoutRoot
        self.isGitWorktree = isGitWorktree
    }

    public static func deriveProjectName(from workingDirectory: String?) -> String? {
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        let standardized = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        if standardized == "/" || standardized.isEmpty { return nil }
        let envHome = ProcessInfo.processInfo.environment["HOME"]
        let homeURL = (envHome?.isEmpty == false)
            ? URL(fileURLWithPath: envHome!, isDirectory: true)
            : FileManager.default.homeDirectoryForCurrentUser
        let home = homeURL.standardizedFileURL.path
        if standardized == home { return "~" }
        let name = URL(fileURLWithPath: standardized).lastPathComponent
        return name.isEmpty ? nil : name
    }
}

/// Diagnostic trace explaining why a process was included or skipped during discovery.
public struct DiscoveryDiagnostic: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        case matched
        case skippedNoTerminal = "skipped-no-terminal"
        case skippedInvalidTerminal = "skipped-invalid-terminal"
        case skippedNonInteractive = "skipped-non-interactive"
        case skippedUntrustedPath = "skipped-untrusted-path"
        case skippedWrapperParent = "skipped-wrapper-parent"
        case skippedDuplicate = "skipped-duplicate"
    }

    public let pid: Int32
    public let executablePath: String
    public let terminal: String?
    public let outcome: Outcome
    public let detail: String

    public init(pid: Int32, executablePath: String, terminal: String?, outcome: Outcome, detail: String) {
        self.pid = pid
        self.executablePath = executablePath
        self.terminal = terminal
        self.outcome = outcome
        self.detail = detail
    }
}

/// Full result of a discovery scan, including optional diagnostics for `--explain` and `doctor`.
public struct DiscoveryReport: Codable, Equatable, Sendable {
    public let candidates: [SessionCandidate]
    public let diagnostics: [DiscoveryDiagnostic]

    public init(candidates: [SessionCandidate], diagnostics: [DiscoveryDiagnostic]) {
        self.candidates = candidates
        self.diagnostics = diagnostics
    }
}

/// Live OS scan metadata used by `SessionStore.reconcile(...)` to reliably retire closed sessions
/// even when an agent exits abruptly without firing a `SessionEnd` hook.
public struct LiveScanResult: Equatable, Sendable {
    public let candidates: [SessionCandidate]
    public let isAuthoritativeOSScan: Bool
    public let isAntigravityHostRunning: Bool

    public init(
        candidates: [SessionCandidate],
        isAuthoritativeOSScan: Bool,
        isAntigravityHostRunning: Bool
    ) {
        self.candidates = candidates
        self.isAuthoritativeOSScan = isAuthoritativeOSScan
        self.isAntigravityHostRunning = isAntigravityHostRunning
    }
}

/// Read-only local process scanner that identifies live interactive Claude Code, Codex CLI, and Antigravity sessions.
public struct SessionDiscovery: Sendable {
    private let provider: any ProcessProvider

    public init(provider: any ProcessProvider = SystemProcessProvider()) {
        self.provider = provider
    }

    public func scan() throws -> [SessionCandidate] {
        try scanWithDiagnostics().candidates
    }

    public func scanWithDiagnostics() throws -> DiscoveryReport {
        let processes = try provider.snapshot()
        return Self.analyze(processes: processes)
    }

    public func scanLive() throws -> LiveScanResult {
        let processes = try provider.snapshot()
        let report = Self.analyze(processes: processes)
        let agyRunning = processes.contains { proc in
            let lower = proc.executablePath.lowercased()
            let base = URL(fileURLWithPath: proc.executablePath).lastPathComponent.lowercased()
            return lower.contains("antigravity") || base == "agy"
        }
        return LiveScanResult(
            candidates: report.candidates,
            isAuthoritativeOSScan: !processes.isEmpty,
            isAntigravityHostRunning: agyRunning
        )
    }

    public static func candidates(in processes: [LocalProcess]) -> [SessionCandidate] {
        analyze(processes: processes).candidates
    }

    public static func analyze(processes: [LocalProcess]) -> DiscoveryReport {
        var diagnostics: [DiscoveryDiagnostic] = []
        var seenIdentities = Set<SessionCandidate.ProcessIdentity>()

        struct MatchRecord {
            let process: LocalProcess
            let match: AgentMatch
            let terminal: String
        }

        var prelimMatches: [MatchRecord] = []

        for process in processes {
            guard let rawTerminal = process.terminal else {
                if looksLikeAgentName(process.executablePath, arguments: process.arguments) {
                    diagnostics.append(.init(
                        pid: process.identity.pid,
                        executablePath: process.executablePath,
                        terminal: nil,
                        outcome: .skippedNoTerminal,
                        detail: "Process has no controlling terminal (background/daemon process)."
                    ))
                }
                continue
            }

            guard isValidTerminalPath(rawTerminal) else {
                if looksLikeAgentName(process.executablePath, arguments: process.arguments) {
                    diagnostics.append(.init(
                        pid: process.identity.pid,
                        executablePath: process.executablePath,
                        terminal: rawTerminal,
                        outcome: .skippedInvalidTerminal,
                        detail: "Rejected invalid or revoked terminal device '\(rawTerminal)'."
                    ))
                }
                continue
            }

            let classification = classify(executablePath: process.executablePath, arguments: process.arguments)
            switch classification {
            case .notAnAgent:
                continue
            case let .untrustedPath(reason):
                diagnostics.append(.init(
                    pid: process.identity.pid,
                    executablePath: process.executablePath,
                    terminal: rawTerminal,
                    outcome: .skippedUntrustedPath,
                    detail: reason
                ))
                continue
            case let .matched(match):
                if !isInteractiveInvocation(agent: match.agent, cliArgs: match.cliArgs) {
                    diagnostics.append(.init(
                        pid: process.identity.pid,
                        executablePath: process.executablePath,
                        terminal: rawTerminal,
                        outcome: .skippedNonInteractive,
                        detail: "Skipped non-interactive \(match.agent.displayName) invocation."
                    ))
                    continue
                }

                guard seenIdentities.insert(process.identity).inserted else {
                    diagnostics.append(.init(
                        pid: process.identity.pid,
                        executablePath: process.executablePath,
                        terminal: rawTerminal,
                        outcome: .skippedDuplicate,
                        detail: "Deduplicated identical process observation."
                    ))
                    continue
                }

                prelimMatches.append(MatchRecord(process: process, match: match, terminal: rawTerminal))
            }
        }

        // Deduplicate wrapper parent processes when a child matched the same agent on the same terminal
        // (e.g., `node /opt/homebrew/bin/codex` spawning native `codex-aarch64-apple-darwin`).
        var wrapperParentPids = Set<Int32>()
        for child in prelimMatches {
            guard let ppid = child.process.parentPid else { continue }
            if prelimMatches.contains(where: { parent in
                parent.process.identity.pid == ppid &&
                parent.match.agent == child.match.agent &&
                parent.terminal == child.terminal &&
                parent.process.identity != child.process.identity
            }) {
                wrapperParentPids.insert(ppid)
            }
        }

        var candidates: [SessionCandidate] = []
        for record in prelimMatches {
            if wrapperParentPids.contains(record.process.identity.pid) {
                diagnostics.append(.init(
                    pid: record.process.identity.pid,
                    executablePath: record.process.executablePath,
                    terminal: record.terminal,
                    outcome: .skippedWrapperParent,
                    detail: "Deduplicated wrapper parent process in favor of its live child agent process."
                ))
                continue
            }

            let git = GitContext.resolve(workingDirectory: record.process.workingDirectory)
            let candidate = SessionCandidate(
                agent: record.match.agent,
                process: record.process.identity,
                terminal: record.terminal,
                workingDirectory: record.process.workingDirectory,
                terminalApp: record.process.terminalApp,
                executablePath: record.process.executablePath,
                detectionSource: record.match.source,
                gitBranch: git?.branch,
                gitCheckoutRoot: git?.checkoutRoot,
                isGitWorktree: git?.isWorktree
            )
            candidates.append(candidate)
            diagnostics.append(.init(
                pid: record.process.identity.pid,
                executablePath: record.process.executablePath,
                terminal: record.terminal,
                outcome: .matched,
                detail: "Detected \(record.match.agent.displayName) via \(record.match.source)."
            ))
        }

        candidates.sort { $0.process < $1.process }
        return DiscoveryReport(candidates: candidates, diagnostics: diagnostics)
    }

    // MARK: - Terminal Validation

    public static func isValidTerminalPath(_ path: String) -> Bool {
        guard path.hasPrefix("/dev/"),
              !path.contains("??"),
              !path.contains(".."),
              !path.contains(" "),
              !path.contains("\t")
        else { return false }

        let suffix = String(path.dropFirst("/dev/".count))
        guard !suffix.isEmpty else { return false }

        if suffix.hasPrefix("ttys") {
            let digits = suffix.dropFirst(4)
            return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
        }
        if suffix.hasPrefix("tty") {
            let rest = suffix.dropFirst(3)
            return !rest.isEmpty && rest.allSatisfy { $0.isLetter || $0.isNumber }
        }
        if suffix.hasPrefix("pts/") {
            let digits = suffix.dropFirst(4)
            return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
        }
        return false
    }

    // MARK: - SemVer Validation

    /// Strict non-negative SemVer validator (supports prerelease `-beta.1` and build `+42`, rejects `-1.0.0` and `+2.0.0`).
    public static func isValidSemVer(_ version: String) -> Bool {
        guard !version.isEmpty else { return false }
        let buildSplit = version.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        if buildSplit.count == 2 {
            let build = buildSplit[1]
            guard !build.isEmpty,
                  build.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
            else { return false }
        }

        let coreAndPre = buildSplit[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        if coreAndPre.count == 2 {
            let preParts = coreAndPre[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !preParts.isEmpty,
                  preParts.allSatisfy({ part in
                      !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  })
            else { return false }
        }

        let coreParts = coreAndPre[0].split(separator: ".", omittingEmptySubsequences: false)
        guard coreParts.count == 3 else { return false }
        return coreParts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    // MARK: - Process Classification

    private struct AgentMatch {
        let agent: SessionCandidate.Agent
        let source: String
        let cliArgs: [String]
    }

    private enum Classification {
        case matched(AgentMatch)
        case untrustedPath(String)
        case notAnAgent
    }

    private static let runtimeExecutables: Set<String> = ["node", "nodejs", "bun", "deno"]

    /// Fast pre-filter before running expensive per-process OS inspection (`KERN_PROCARGS2`,
    /// `PROC_PIDVNODEPATHINFO`, and 10-hop ancestor walks). Matches every executable that
    /// `classify(executablePath:arguments:)` can recognize without breaking TTY or IDE agents.
    public static func isPotentialAgentExecutable(_ executablePath: String) -> Bool {
        let url = URL(fileURLWithPath: executablePath).standardizedFileURL
        let components = url.pathComponents
        guard let basename = components.last, !basename.isEmpty else { return false }

        if components.count >= 5 && components.dropLast().suffix(4) == [".local", "share", "claude", "versions"] {
            return true
        }
        if basename == "claude" || basename.hasPrefix("claude-darwin-") || basename.hasPrefix("claude-linux-") {
            return true
        }
        if basename == "codex" || basename.hasPrefix("codex-aarch64-") || basename.hasPrefix("codex-x86_64-") || basename.hasPrefix("codex-darwin-") || basename.hasPrefix("codex-linux-") {
            return true
        }
        if basename == "agy" || basename == "antigravity" {
            return true
        }
        if runtimeExecutables.contains(basename) {
            return true
        }
        return false
    }

    /// Returns true only when a process has a valid controlling TTY and an executable path
    /// that could match an interactive coding agent or runtime wrapper.
    public static func shouldInspectProcessDetails(executablePath: String, terminal: String?) -> Bool {
        guard let terminal, isValidTerminalPath(terminal) else { return false }
        return isPotentialAgentExecutable(executablePath)
    }

    private static func classify(executablePath: String, arguments: [String]) -> Classification {
        let url = URL(fileURLWithPath: executablePath).standardizedFileURL
        let components = url.pathComponents
        guard let basename = components.last, !basename.isEmpty else {
            return .notAnAgent
        }

        let cliArgs = arguments.count > 1 ? Array(arguments.dropFirst()) : []

        // 1. Native versioned Claude Code installation: ~/.local/share/claude/versions/<semver>
        if components.count >= 5 && components.dropLast().suffix(4) == [".local", "share", "claude", "versions"] {
            if isValidSemVer(basename) {
                return .matched(AgentMatch(agent: .claudeCode, source: "claude-version", cliArgs: cliArgs))
            }
            return .notAnAgent
        }

        // 2. Direct native / symlinked / platform-suffixed executables
        if basename == "claude" || basename.hasPrefix("claude-darwin-") || basename.hasPrefix("claude-linux-") {
            if isKnownInstallPath(url.path, components: components) {
                let source = basename == "claude" ? "native" : "platform-binary"
                return .matched(AgentMatch(agent: .claudeCode, source: source, cliArgs: cliArgs))
            }
            return .untrustedPath("Executable '\(executablePath)' is named like Claude Code but is not in a known install path.")
        }

        if basename == "codex" || basename.hasPrefix("codex-aarch64-") || basename.hasPrefix("codex-x86_64-") || basename.hasPrefix("codex-darwin-") || basename.hasPrefix("codex-linux-") {
            if isKnownInstallPath(url.path, components: components) {
                let source = basename == "codex" ? "native" : "platform-binary"
                return .matched(AgentMatch(agent: .codex, source: source, cliArgs: cliArgs))
            }
            return .untrustedPath("Executable '\(executablePath)' is named like Codex CLI but is not in a known install path.")
        }

        if basename == "agy" || basename == "antigravity" {
            if isKnownInstallPath(url.path, components: components) {
                return .matched(AgentMatch(agent: .antigravity, source: "native", cliArgs: cliArgs))
            }
            return .untrustedPath("Executable '\(executablePath)' is named like Antigravity CLI but is not in a known install path.")
        }

        // 3. Node / Bun / Deno wrapper scripts (npm, pnpm, nvm, Volta, fnm, Homebrew Node, Bun)
        if runtimeExecutables.contains(basename) {
            if let wrapperMatch = classifyRuntimeWrapper(runtime: basename, arguments: arguments) {
                return wrapperMatch
            }
        }

        return .notAnAgent
    }

    private static func classifyRuntimeWrapper(runtime: String, arguments: [String]) -> Classification? {
        guard arguments.count >= 2 else { return nil }

        // Find the first non-flag script path argument (ignore `-e` / `--eval` / `-p` / `--print` inline JS).
        var index = 1
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "-e" || arg == "--eval" || arg == "-p" || arg == "--print" {
                return nil
            }
            if arg == "--" {
                index += 1
                break
            }
            if arg.hasPrefix("-") {
                // Skip flags that take a separate value argument
                if arg == "-r" || arg == "--require" || arg == "--import" || arg == "--loader" || arg == "--conditions" || arg == "-C" {
                    index += 2
                } else {
                    index += 1
                }
                continue
            }
            break
        }

        guard index < arguments.count else { return nil }
        let scriptPath = arguments[index]
        let remainingArgs = (index + 1 < arguments.count) ? Array(arguments[(index + 1)...]) : []
        let scriptURL = URL(fileURLWithPath: scriptPath).standardizedFileURL
        let scriptComponents = scriptURL.pathComponents
        let scriptName = scriptURL.lastPathComponent
        let normalizedPath = scriptURL.path

        // Check scoped package paths first (authoritative even in custom node_modules)
        if normalizedPath.contains("@anthropic-ai/claude-code") {
            return .matched(AgentMatch(agent: .claudeCode, source: "\(runtime)-wrapper", cliArgs: remainingArgs))
        }
        if normalizedPath.contains("@openai/codex") {
            return .matched(AgentMatch(agent: .codex, source: "\(runtime)-wrapper", cliArgs: remainingArgs))
        }

        // Check wrapper bin shims in known install directories (e.g. /opt/homebrew/bin/claude, ~/.nvm/.../bin/codex)
        if scriptName == "claude" || scriptName == "claude.js" || scriptName == "claude.mjs" {
            if isKnownInstallPath(normalizedPath, components: scriptComponents) {
                return .matched(AgentMatch(agent: .claudeCode, source: "\(runtime)-wrapper", cliArgs: remainingArgs))
            }
            return .untrustedPath("Wrapper script '\(scriptPath)' is not in a known Claude Code install path.")
        }

        if scriptName == "codex" || scriptName == "codex.js" || scriptName == "codex.mjs" {
            if isKnownInstallPath(normalizedPath, components: scriptComponents) {
                return .matched(AgentMatch(agent: .codex, source: "\(runtime)-wrapper", cliArgs: remainingArgs))
            }
            return .untrustedPath("Wrapper script '\(scriptPath)' is not in a known Codex CLI install path.")
        }

        return nil
    }

    /// Validates that an executable or wrapper script lives in a recognized system,
    /// package manager, or user tool installation location (blocking `/tmp/claude` or random binaries).
    public static func isKnownInstallPath(_ path: String, components: [String]? = nil) -> Bool {
        let comps = components ?? URL(fileURLWithPath: path).standardizedFileURL.pathComponents

        let trustedPrefixes = [
            "/usr/local/",
            "/usr/bin/",
            "/opt/homebrew/",
            "/opt/local/",
            "/opt/antigravity/",
            "/Applications/Antigravity.app/",
            "/nix/store/",
            "/snap/"
        ]
        if trustedPrefixes.contains(where: { path.hasPrefix($0) }) {
            return true
        }

        // Recognized user-level toolchain / package manager path segments
        let trustedDirectorySegments: Set<String> = [
            ".nvm", ".volta", ".fnm", ".asdf", ".mise", ".bun", ".pnpm",
            ".npm-global", ".npm", ".yarn", ".cargo", ".claude", ".codex",
            ".gemini", ".antigravity", "node_modules", "Homebrew", "pnpm"
        ]
        if comps.dropLast().contains(where: { trustedDirectorySegments.contains($0) }) {
            return true
        }

        // ~/.local/bin/... or ~/.local/share/claude/... or ~/.local/share/codex/...
        for i in 0..<(max(0, comps.count - 2)) {
            if comps[i] == ".local" && (comps[i + 1] == "bin" || comps[i + 1] == "share") {
                return true
            }
        }

        return false
    }

    // MARK: - Interactive vs Non-Interactive Filtering

    private static let claudeNonInteractiveFlags: Set<String> = [
        "-p", "--print", "-v", "-V", "--version", "-h", "--help"
    ]

    private static let claudeNonInteractiveSubcommands: Set<String> = [
        "update", "doctor", "mcp", "config", "login", "logout",
        "migrate-installer", "setup-token", "install", "uninstall"
    ]

    private static let codexNonInteractiveFlags: Set<String> = [
        "-V", "--version", "-h", "--help", "-q", "--quiet"
    ]

    private static let codexNonInteractiveSubcommands: Set<String> = [
        "exec", "e", "completion", "login", "logout", "mcp",
        "apply", "sandbox", "debug", "cloud", "features"
    ]

    private static let antigravityNonInteractiveFlags: Set<String> = [
        "-p", "--print", "-V", "--version", "-h", "--help"
    ]

    private static let antigravityNonInteractiveSubcommands: Set<String> = [
        "login", "logout", "version", "help", "config", "auth", "doctor"
    ]

    public static func isInteractiveInvocation(agent: SessionCandidate.Agent, cliArgs: [String]) -> Bool {
        guard !cliArgs.isEmpty else { return true }

        let nonInteractiveFlags: Set<String>
        let nonInteractiveSubcommands: Set<String>
        switch agent {
        case .claudeCode:
            nonInteractiveFlags = claudeNonInteractiveFlags
            nonInteractiveSubcommands = claudeNonInteractiveSubcommands
        case .codex:
            nonInteractiveFlags = codexNonInteractiveFlags
            nonInteractiveSubcommands = codexNonInteractiveSubcommands
        case .antigravity:
            nonInteractiveFlags = antigravityNonInteractiveFlags
            nonInteractiveSubcommands = antigravityNonInteractiveSubcommands
        }

        var firstPositional: String?
        var skipNext = false
        for arg in cliArgs {
            if skipNext {
                skipNext = false
                continue
            }
            if arg == "--" { break }
            if nonInteractiveFlags.contains(arg) {
                return false
            }
            if arg.hasPrefix("--print=") || arg.hasPrefix("-p=") {
                return false
            }
            if arg.hasPrefix("-") {
                // Flags commonly taking a value argument so we don't mistake their value for a subcommand
                let valueFlags: Set<String> = [
                    "-m", "--model", "-c", "--config", "-C", "--cd",
                    "--resume", "-r", "--session-id", "--add-dir", "--permission-mode",
                    "--profile", "--sandbox", "--ask-for-approval"
                ]
                if valueFlags.contains(arg) {
                    skipNext = true
                }
                continue
            }
            if firstPositional == nil {
                firstPositional = arg
            }
        }

        if let subcommand = firstPositional, nonInteractiveSubcommands.contains(subcommand) {
            return false
        }
        return true
    }

    private static func looksLikeAgentName(_ path: String, arguments: [String]) -> Bool {
        let last = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        if last.contains("claude") || last.contains("codex") || last == "agy" || last.contains("antigravity") { return true }
        if runtimeExecutables.contains(last) {
            return arguments.dropFirst().contains { arg in
                let lower = arg.lowercased()
                return lower.contains("claude") || lower.contains("codex") || lower.contains("antigravity")
            }
        }
        return false
    }

    /// Classifies a macOS/Linux ancestor process name into a known terminal or IDE host application.
    public static func terminalApp(fromProcessName name: String) -> SessionCandidate.TerminalApp? {
        let lower = name.lowercased()
        if lower == "terminal" || lower.contains("terminal.app") || lower == "apple_terminal" { return .appleTerminal }
        if lower == "iterm2" || lower.contains("iterm.app") || lower == "itermserver" { return .iTerm2 }
        if lower == "antigravity" || lower.contains("antigravity.app") || lower == "antigravity helper" { return .antigravityIDE }
        if lower == "cursor" || lower.contains("cursor.app") { return .cursor }
        if lower == "windsurf" || lower.contains("windsurf.app") { return .windsurf }
        if lower == "zed" || lower.contains("zed.app") { return .zed }
        if lower == "code" || lower.contains("visual studio code") || lower == "vscode" { return .vscode }
        if lower == "ghostty" { return .ghostty }
        if lower == "warp" || lower.contains("warp.app") || lower == "warpterminal" { return .warp }
        if lower == "kitty" { return .kitty }
        if lower == "alacritty" { return .alacritty }
        if lower.hasPrefix("wezterm") { return .wezterm }
        if lower == "tmux" || lower.hasPrefix("tmux:") { return .tmux }
        if lower == "screen" { return .screen }
        return nil
    }

    /// Classifies allowlisted terminal/IDE host environment variables (e.g. `TMUX`, `TERM_PROGRAM`,
    /// `__CFBundleIdentifier`) without ever retaining arbitrary user environment values.
    public static func terminalApp(fromEnvironment env: [String: String]) -> SessionCandidate.TerminalApp? {
        if let tmux = env["TMUX"], !tmux.isEmpty { return .tmux }
        if let kitty = env["KITTY_WINDOW_ID"], !kitty.isEmpty { return .kitty }
        if let wez = env["WEZTERM_PANE"], !wez.isEmpty { return .wezterm }

        // Check bundle identifier before TERM_PROGRAM because Electron IDEs (Antigravity, Cursor, Windsurf)
        // often inherit TERM_PROGRAM=vscode while exposing their own __CFBundleIdentifier.
        if let bundle = env["__CFBundleIdentifier"]?.lowercased(), !bundle.isEmpty {
            if bundle == "com.apple.terminal" { return .appleTerminal }
            if bundle == "com.googlecode.iterm2" { return .iTerm2 }
            if bundle.contains("antigravity") { return .antigravityIDE }
            if bundle.contains("cursor") || bundle == "com.todesktop.230313mzl4w4u92" { return .cursor }
            if bundle.contains("windsurf") { return .windsurf }
            if bundle.contains("vscode") { return .vscode }
            if bundle.contains("warp") { return .warp }
            if bundle.contains("ghostty") { return .ghostty }
            if bundle.contains("wezterm") { return .wezterm }
            if bundle.contains("kitty") { return .kitty }
            if bundle.contains("alacritty") { return .alacritty }
            if bundle.contains("zed") { return .zed }
        }

        if let termProgram = env["TERM_PROGRAM"], !termProgram.isEmpty {
            if let mapped = terminalApp(fromProcessName: termProgram) {
                return mapped
            }
        }
        return nil
    }
}
