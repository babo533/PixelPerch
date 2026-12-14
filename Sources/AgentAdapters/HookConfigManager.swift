import Foundation
import SessionDiscovery
#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

public enum HookConfigError: Error, LocalizedError, Sendable, Equatable {
    case malformedConfig(path: String, reason: String)
    case conflictingSetting(path: String, key: String, guidance: String)
    case concurrentModification(path: String)
    case verificationFailed(path: String, reason: String)
    case ioFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .malformedConfig(path, reason):
            return "Left \(path) untouched because it could not be safely parsed (\(reason)). Fix the file syntax and retry."
        case let .conflictingSetting(path, key, guidance):
            return "Left \(path) untouched because an existing '\(key)' setting is already configured. \(guidance)"
        case let .concurrentModification(path):
            return "Left \(path) untouched because another process modified it while Pixel Perch was preparing an update. Retry the command."
        case let .verificationFailed(path, reason):
            return "Post-write verification failed for \(path): \(reason)."
        case let .ioFailed(path, reason):
            return "Could not update \(path): \(reason)."
        }
    }
}

public enum HookConnectionStatus: String, Codable, Equatable, Sendable {
    case connected
    case partiallyConnected = "partially-connected"
    case notConnected = "not-connected"
    case malformedConfig = "malformed-config"
}

public struct AgentConnectionReport: Codable, Equatable, Sendable {
    public let agent: SessionCandidate.Agent
    public let configPath: String
    public let detectedOnSystem: Bool
    public let status: HookConnectionStatus
    public let installedHookCount: Int
    public let expectedHookCount: Int
    public let approvalGuidance: String
    public let detail: String
    public let verifyBeforeStopEnabled: Bool
    public let hasExistingNotifyConflict: Bool
    public let chainedExistingNotify: Bool

    public init(
        agent: SessionCandidate.Agent,
        configPath: String,
        detectedOnSystem: Bool = true,
        status: HookConnectionStatus,
        installedHookCount: Int,
        expectedHookCount: Int,
        approvalGuidance: String,
        detail: String,
        verifyBeforeStopEnabled: Bool = false,
        hasExistingNotifyConflict: Bool = false,
        chainedExistingNotify: Bool = false
    ) {
        self.agent = agent
        self.configPath = configPath
        self.detectedOnSystem = detectedOnSystem
        self.status = status
        self.installedHookCount = installedHookCount
        self.expectedHookCount = expectedHookCount
        self.approvalGuidance = approvalGuidance
        self.detail = detail
        self.verifyBeforeStopEnabled = verifyBeforeStopEnabled
        self.hasExistingNotifyConflict = hasExistingNotifyConflict
        self.chainedExistingNotify = chainedExistingNotify
    }
}

/// Manages user-scope hook installation, verification, and surgical disconnect for Claude Code, Codex CLI,
/// and Antigravity IDE/CLI. Respects `$HOME`, resolves absolute binary paths, preserves unrelated hooks,
/// user preferences, comments, and POSIX file permissions, prevents duplicate TOML keys, checks for
/// concurrent edits, writes atomically via POSIX `rename()`, and refuses to touch malformed configs.
public struct HookConfigManager: Sendable {
    public static let managedMarker = "pixel-perch-hook"
    public static let claudeHookEvents = [
        "SessionStart",
        "PreToolUse",
        "PostToolUse",
        "PostToolUseFailure",
        "Notification",
        "PermissionRequest",
        "Stop",
        "SubagentStart",
        "SubagentStop",
        "PreCompact",
        "SessionEnd"
    ]
    public static let codexBeginMarker = "# BEGIN PIXEL PERCH HOOKS (managed by pixel-perch)"
    public static let codexEndMarker = "# END PIXEL PERCH HOOKS"

    public let homeDirectory: URL
    public let environment: [String: String]
    public let helperExecutablePath: String

    public init(
        homeDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        helperExecutablePath: String? = nil
    ) {
        self.environment = environment
        if let homeDirectory {
            self.homeDirectory = homeDirectory
        } else if let envHome = environment["HOME"], !envHome.isEmpty {
            self.homeDirectory = URL(fileURLWithPath: envHome, isDirectory: true)
        } else {
            self.homeDirectory = FileManager.default.homeDirectoryForCurrentUser
        }
        self.helperExecutablePath = helperExecutablePath ?? Self.resolveHelperExecutablePath(environment: environment)
    }

    /// Resolves an absolute path to the `perch` binary so hooks still work inside minimal non-login subshells.
    public static func resolveHelperExecutablePath(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let fm = FileManager.default
        if let arg0 = arguments.first, !arg0.isEmpty {
            let resolvedArg0 = arg0.hasPrefix("/")
                ? URL(fileURLWithPath: arg0).standardizedFileURL
                : URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(arg0).standardizedFileURL
            let basename = resolvedArg0.lastPathComponent
            if basename == "perch", fm.isExecutableFile(atPath: resolvedArg0.path) {
                return resolvedArg0.path
            }
            // When launched from PixelPerch.app/Contents/MacOS/PixelPerchApp, prefer the bundled `perch` helper!
            let siblingPerch = resolvedArg0.deletingLastPathComponent().appendingPathComponent("perch").path
            if fm.isExecutableFile(atPath: siblingPerch) {
                return siblingPerch
            }
        }
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("perch").path
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        let homePath = (environment["HOME"]?.isEmpty == false)
            ? environment["HOME"]!
            : fm.homeDirectoryForCurrentUser.path
        let commonPaths = [
            URL(fileURLWithPath: homePath).appendingPathComponent(".local/bin/perch").path,
            "/opt/homebrew/bin/perch",
            "/usr/local/bin/perch",
            "/Applications/PixelPerch.app/Contents/MacOS/perch",
            URL(fileURLWithPath: homePath).appendingPathComponent("Applications/PixelPerch.app/Contents/MacOS/perch").path
        ]
        for candidate in commonPaths where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return "perch"
    }

    /// Detects whether an agent appears installed on this machine (via existing config dir, known install paths, or `$PATH`).
    public func isAgentDetected(_ agent: SessionCandidate.Agent) -> Bool {
        let fm = FileManager.default
        let configDir = configPath(for: agent).deletingLastPathComponent()
        if fm.fileExists(atPath: configDir.path) {
            return true
        }

        let binaryNames: [String]
        let extraPaths: [String]
        switch agent {
        case .claudeCode:
            binaryNames = ["claude"]
            extraPaths = [
                homeDirectory.appendingPathComponent(".local/bin/claude").path,
                homeDirectory.appendingPathComponent(".local/share/claude/versions").path,
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude"
            ]
        case .codex:
            binaryNames = ["codex"]
            extraPaths = [
                homeDirectory.appendingPathComponent(".cargo/bin/codex").path,
                homeDirectory.appendingPathComponent(".local/bin/codex").path,
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex"
            ]
        case .antigravity:
            binaryNames = ["agy", "antigravity"]
            extraPaths = [
                "/Applications/Antigravity.app",
                "/opt/antigravity/bin/agy",
                homeDirectory.appendingPathComponent(".gemini").path,
                homeDirectory.appendingPathComponent(".local/bin/agy").path
            ]
        }

        if extraPaths.contains(where: { fm.fileExists(atPath: $0) }) {
            return true
        }

        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                for bin in binaryNames {
                    let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(bin).path
                    if fm.isExecutableFile(atPath: candidate) {
                        return true
                    }
                }
            }
        }
        return false
    }

    public func detectedAgents() -> [SessionCandidate.Agent] {
        SessionCandidate.Agent.allCases.filter { isAgentDetected($0) }
    }

    public func configPath(for agent: SessionCandidate.Agent) -> URL {
        switch agent {
        case .claudeCode:
            if let override = environment["CLAUDE_CONFIG_DIR"], !override.isEmpty {
                return URL(fileURLWithPath: override, isDirectory: true).appendingPathComponent("settings.json")
            }
            return homeDirectory
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("settings.json")

        case .codex:
            if let override = environment["CODEX_HOME"], !override.isEmpty {
                return URL(fileURLWithPath: override, isDirectory: true).appendingPathComponent("config.toml")
            }
            return homeDirectory
                .appendingPathComponent(".codex", isDirectory: true)
                .appendingPathComponent("config.toml")

        case .antigravity:
            if let override = environment["ANTIGRAVITY_CONFIG_DIR"], !override.isEmpty {
                return URL(fileURLWithPath: override, isDirectory: true).appendingPathComponent("hooks.json")
            }
            return homeDirectory
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("config", isDirectory: true)
                .appendingPathComponent("hooks.json")
        }
    }

    public func inspect(_ agent: SessionCandidate.Agent) -> AgentConnectionReport {
        switch agent {
        case .claudeCode:
            return inspectClaude()
        case .codex:
            return inspectCodex()
        case .antigravity:
            return inspectAntigravity()
        }
    }

    public func connect(
        _ agent: SessionCandidate.Agent,
        verifyBeforeStop: Bool? = nil,
        chainExistingNotify: Bool = false
    ) throws -> AgentConnectionReport {
        switch agent {
        case .claudeCode:
            try connectClaude(verifyBeforeStop: verifyBeforeStop)
            let report = inspectClaude()
            guard report.status == .connected else {
                throw HookConfigError.verificationFailed(path: report.configPath, reason: report.detail)
            }
            return report

        case .codex:
            try connectCodex(chainExistingNotify: chainExistingNotify)
            let report = inspectCodex()
            guard report.status == .connected else {
                throw HookConfigError.verificationFailed(path: report.configPath, reason: report.detail)
            }
            return report

        case .antigravity:
            try connectAntigravity(verifyBeforeStop: verifyBeforeStop)
            let report = inspectAntigravity()
            guard report.status == .connected else {
                throw HookConfigError.verificationFailed(path: report.configPath, reason: report.detail)
            }
            return report
        }
    }

    public func disconnect(_ agent: SessionCandidate.Agent) throws -> AgentConnectionReport {
        switch agent {
        case .claudeCode:
            try disconnectClaude()
            return inspectClaude()
        case .codex:
            try disconnectCodex()
            return inspectCodex()
        case .antigravity:
            try disconnectAntigravity()
            return inspectAntigravity()
        }
    }

    // MARK: - Claude Code (~/.claude/settings.json)

    private func claudeHookCommand(verifyBeforeStop: Bool = false) -> String {
        let escaped = shellQuote(helperExecutablePath)
        let gateFlag = verifyBeforeStop ? " --verify-before-stop" : ""
        return "\(escaped) hook --provider claude-code --marker \(Self.managedMarker)\(gateFlag)"
    }

    private func inspectClaude() -> AgentConnectionReport {
        let url = configPath(for: .claudeCode)
        let detected = isAgentDetected(.claudeCode)
        let guidance = "Claude Code respects the normal workspace trust prompt; existing sessions may need a restart to load new hooks."
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AgentConnectionReport(
                agent: .claudeCode,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .notConnected,
                installedHookCount: 0,
                expectedHookCount: Self.claudeHookEvents.count,
                approvalGuidance: guidance,
                detail: detected ? "Not connected yet (settings.json does not exist)." : "Not detected on this system."
            )
        }

        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = parsed as? [String: Any]
        else {
            return AgentConnectionReport(
                agent: .claudeCode,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .malformedConfig,
                installedHookCount: 0,
                expectedHookCount: Self.claudeHookEvents.count,
                approvalGuidance: guidance,
                detail: "settings.json is not a valid JSON object; Pixel Perch will leave it untouched until fixed."
            )
        }

        let hooks = root["hooks"] as? [String: Any] ?? [:]
        var count = 0
        for eventName in Self.claudeHookEvents {
            if let entries = hooks[eventName] as? [[String: Any]],
               entries.contains(where: isManagedClaudeMatcherGroup) {
                count += 1
            }
        }
        let stopGateEnabled = (hooks["Stop"] as? [[String: Any]] ?? []).contains(where: hasVerifyBeforeStopFlagInGroup)

        let status: HookConnectionStatus
        let detail: String
        if count == Self.claudeHookEvents.count {
            status = .connected
            let gateSuffix = stopGateEnabled ? ", --verify-before-stop active" : ""
            detail = "Connected (\(count)/\(Self.claudeHookEvents.count) Claude Code hooks installed\(gateSuffix))."
        } else if count > 0 {
            status = .partiallyConnected
            detail = "Partially connected (\(count)/\(Self.claudeHookEvents.count) hooks present). Run `perch connect claude-code` to repair."
        } else {
            status = .notConnected
            detail = "Not connected."
        }

        return AgentConnectionReport(
            agent: .claudeCode,
            configPath: url.path,
            detectedOnSystem: detected,
            status: status,
            installedHookCount: count,
            expectedHookCount: Self.claudeHookEvents.count,
            approvalGuidance: guidance,
            detail: detail,
            verifyBeforeStopEnabled: stopGateEnabled
        )
    }

    private func connectClaude(verifyBeforeStop: Bool?) throws {
        let url = configPath(for: .claudeCode)
        let snapshot = try readSnapshotIfExists(url: url)

        var root: [String: Any]
        if let existingData = snapshot.data {
            if existingData.trimmingWhitespace().isEmpty {
                root = [:]
            } else {
                guard let parsed = try? JSONSerialization.jsonObject(with: existingData, options: []),
                      let dict = parsed as? [String: Any]
                else {
                    throw HookConfigError.malformedConfig(path: url.path, reason: "expected a valid JSON object")
                }
                root = dict
            }
        } else {
            root = [:]
        }

        var hooks: [String: Any]
        if let existingHooks = root["hooks"] {
            guard let dict = existingHooks as? [String: Any] else {
                throw HookConfigError.malformedConfig(path: url.path, reason: "'hooks' key is not a JSON object")
            }
            hooks = dict
        } else {
            hooks = [:]
        }

        let existingStopGate = (hooks["Stop"] as? [[String: Any]] ?? []).contains(where: hasVerifyBeforeStopFlagInGroup)
        let effectiveStopGate = verifyBeforeStop ?? existingStopGate

        for eventName in Self.claudeHookEvents {
            var groups: [[String: Any]]
            if let existing = hooks[eventName] {
                guard let arr = existing as? [[String: Any]] else {
                    throw HookConfigError.malformedConfig(path: url.path, reason: "'hooks.\(eventName)' is not an array of hook groups")
                }
                groups = arr
            } else {
                groups = []
            }

            let command = claudeHookCommand(verifyBeforeStop: eventName == "Stop" && effectiveStopGate)
            let managedEntry: [String: Any] = [
                "matcher": "",
                "hooks": [
                    [
                        "type": "command",
                        "command": command
                    ]
                ]
            ]

            groups.removeAll(where: isManagedClaudeMatcherGroup)
            groups.append(managedEntry)
            hooks[eventName] = groups
        }

        root["hooks"] = hooks

        var finalData = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        finalData.append(0x0A)

        try atomicWriteCheckingConcurrentEdit(url: url, data: finalData, original: snapshot)
    }

    private func hasVerifyBeforeStopFlagInGroup(_ group: [String: Any]) -> Bool {
        guard let hooks = group["hooks"] as? [[String: Any]] else { return false }
        return hooks.contains { isManagedClaudeHookCommand($0) && hasVerifyBeforeStopFlag($0) }
    }

    private func hasVerifyBeforeStopFlag(_ hook: [String: Any]) -> Bool {
        guard let command = hook["command"] as? String else { return false }
        return command.contains("--verify-before-stop")
    }

    private func disconnectClaude() throws {
        let url = configPath(for: .claudeCode)
        let snapshot = try readSnapshotIfExists(url: url)
        guard let existingData = snapshot.data else { return }

        guard let parsed = try? JSONSerialization.jsonObject(with: existingData, options: []),
              var root = parsed as? [String: Any]
        else {
            throw HookConfigError.malformedConfig(path: url.path, reason: "expected a valid JSON object")
        }

        guard var hooks = root["hooks"] as? [String: Any] else { return }
        var changed = false

        for eventName in Array(hooks.keys) {
            guard let groups = hooks[eventName] as? [[String: Any]] else { continue }
            let before = groups.count
            var cleaned: [[String: Any]] = []
            for var group in groups {
                if let subHooks = group["hooks"] as? [[String: Any]] {
                    let remaining = subHooks.filter { !isManagedClaudeHookCommand($0) }
                    if remaining.count != subHooks.count {
                        changed = true
                    }
                    if !remaining.isEmpty {
                        group["hooks"] = remaining
                        cleaned.append(group)
                    }
                } else {
                    cleaned.append(group)
                }
            }
            if cleaned.count != before { changed = true }
            if cleaned.isEmpty {
                hooks.removeValue(forKey: eventName)
            } else {
                hooks[eventName] = cleaned
            }
        }

        guard changed else { return }
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }

        var finalData = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        finalData.append(0x0A)
        try atomicWriteCheckingConcurrentEdit(url: url, data: finalData, original: snapshot)
    }

    private func isManagedClaudeMatcherGroup(_ group: [String: Any]) -> Bool {
        guard let hooks = group["hooks"] as? [[String: Any]] else { return false }
        return hooks.contains(where: isManagedClaudeHookCommand)
    }

    private func isManagedClaudeHookCommand(_ hook: [String: Any]) -> Bool {
        guard let command = hook["command"] as? String else { return false }
        return command.contains(Self.managedMarker)
    }

    // MARK: - Codex CLI (~/.codex/config.toml)

    private func codexManagedBlock() -> String {
        let escapedPath = helperExecutablePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        \(Self.codexBeginMarker)
        notify = ["\(escapedPath)", "hook", "--provider", "codex", "--marker", "\(Self.managedMarker)"]
        \(Self.codexEndMarker)
        """
    }

    private func inspectCodex() -> AgentConnectionReport {
        let url = configPath(for: .codex)
        let detected = isAgentDetected(.codex)
        let guidance = "Codex requires reviewing new or changed hooks in `/hooks` inside Codex CLI."
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AgentConnectionReport(
                agent: .codex,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .notConnected,
                installedHookCount: 0,
                expectedHookCount: 1,
                approvalGuidance: guidance,
                detail: detected ? "Not connected yet (config.toml does not exist)." : "Not detected on this system."
            )
        }

        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return AgentConnectionReport(
                agent: .codex,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .malformedConfig,
                installedHookCount: 0,
                expectedHookCount: 1,
                approvalGuidance: guidance,
                detail: "config.toml could not be read as UTF-8 text."
            )
        }

        if let validationError = validateTOML(text) {
            return AgentConnectionReport(
                agent: .codex,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .malformedConfig,
                installedHookCount: 0,
                expectedHookCount: 1,
                approvalGuidance: guidance,
                detail: "config.toml appears malformed (\(validationError)); Pixel Perch will leave it untouched."
            )
        }

        let hasBegin = text.contains(Self.codexBeginMarker)
        let hasEnd = text.contains(Self.codexEndMarker)
        let hasMarker = text.contains(Self.managedMarker)

        if hasBegin != hasEnd {
            return AgentConnectionReport(
                agent: .codex,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .malformedConfig,
                installedHookCount: 0,
                expectedHookCount: 1,
                approvalGuidance: guidance,
                detail: "Incomplete Pixel Perch marker block found in config.toml; left untouched."
            )
        }

        if hasBegin && hasEnd && hasMarker {
            let isChained = text.contains("chained-notify")
            return AgentConnectionReport(
                agent: .codex,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .connected,
                installedHookCount: 1,
                expectedHookCount: 1,
                approvalGuidance: guidance,
                detail: isChained
                    ? "Connected (chained with your existing Codex notify hook; review in `/hooks`)."
                    : "Connected (Codex notify hook installed; review in `/hooks`).",
                chainedExistingNotify: isChained
            )
        }

        if hasUnmanagedRootKey("notify", in: text) {
            return AgentConnectionReport(
                agent: .codex,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .notConnected,
                installedHookCount: 0,
                expectedHookCount: 1,
                approvalGuidance: guidance,
                detail: "Not connected (existing custom `notify` hook detected; run `perch connect codex --chain` to preserve and chain it safely).",
                hasExistingNotifyConflict: true
            )
        }

        return AgentConnectionReport(
            agent: .codex,
            configPath: url.path,
            detectedOnSystem: detected,
            status: .notConnected,
            installedHookCount: 0,
            expectedHookCount: 1,
            approvalGuidance: guidance,
            detail: "Not connected."
        )
    }

    private struct CodexNotifyBackup: Codable {
        let originalRawAssignment: String
        let originalCommand: [String]
    }

    private var dataDirectoryURL: URL {
        if let override = environment["PIXEL_PERCH_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #if os(macOS)
        return homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("PixelPerch", isDirectory: true)
        #else
        return homeDirectory
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("pixel-perch", isDirectory: true)
        #endif
    }

    private var codexChainScriptURL: URL {
        dataDirectoryURL.appendingPathComponent("codex-notify-chain.sh")
    }

    private var codexNotifyBackupURL: URL {
        dataDirectoryURL.appendingPathComponent("codex-notify-original.json")
    }

    private func codexChainedBlock(wrapperPath: String) -> String {
        let escapedPath = wrapperPath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        \(Self.codexBeginMarker)
        # \(Self.managedMarker) chained-notify (original notify restored automatically on `perch disconnect codex`)
        notify = ["\(escapedPath)"]
        \(Self.codexEndMarker)
        """
    }

    private func connectCodex(chainExistingNotify: Bool) throws {
        let url = configPath(for: .codex)
        let snapshot = try readSnapshotIfExists(url: url)

        let existingText: String
        if let data = snapshot.data {
            guard let decoded = String(data: data, encoding: .utf8) else {
                throw HookConfigError.malformedConfig(path: url.path, reason: "file is not valid UTF-8")
            }
            if let err = validateTOML(decoded) {
                throw HookConfigError.malformedConfig(path: url.path, reason: err)
            }
            existingText = decoded
        } else {
            existingText = ""
        }

        // Preserve existing chained wrapper across idempotent reconnects!
        if existingText.contains("chained-notify"),
           let backupData = try? Data(contentsOf: codexNotifyBackupURL),
           let backup = try? JSONDecoder().decode(CodexNotifyBackup.self, from: backupData),
           !backup.originalCommand.isEmpty {
            try writeCodexChainScript(originalCommand: backup.originalCommand)
            let updatedText = try upsertCodexBlock(in: existingText, block: codexChainedBlock(wrapperPath: codexChainScriptURL.path), path: url.path)
            if let postErr = validateTOML(updatedText) {
                throw HookConfigError.verificationFailed(path: url.path, reason: "generated TOML failed validation (\(postErr))")
            }
            try atomicWriteCheckingConcurrentEdit(url: url, data: Data(updatedText.utf8), original: snapshot)
            return
        }

        // Prevent duplicate root `notify` key corruption — or safely chain when opted in!
        if let existingNotify = extractUnmanagedRootNotify(in: existingText) {
            guard chainExistingNotify else {
                throw HookConfigError.conflictingSetting(
                    path: url.path,
                    key: "notify",
                    guidance: "TOML only allows one root `notify` key. Run `perch connect codex --chain` to preserve your existing hook automatically (reversible via `perch disconnect codex`), or forward its payload to `\(helperExecutablePath) hook --provider codex`."
                )
            }
            guard !existingNotify.commandArgs.isEmpty else {
                throw HookConfigError.conflictingSetting(
                    path: url.path,
                    key: "notify",
                    guidance: "Existing `notify` setting in config.toml is not a standard TOML string array and could not be chained automatically."
                )
            }

            try ensurePrivateDataDirectory()
            let backup = CodexNotifyBackup(
                originalRawAssignment: existingNotify.rawText,
                originalCommand: existingNotify.commandArgs
            )
            let backupBytes = try JSONEncoder().encode(backup)
            try atomicWritePrivateFile(to: codexNotifyBackupURL, data: backupBytes, mode: mode_t(0o600))

            try writeCodexChainScript(originalCommand: existingNotify.commandArgs)

            var lines = existingText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let block = codexChainedBlock(wrapperPath: codexChainScriptURL.path)
            lines.replaceSubrange(existingNotify.lineRange, with: [block])
            let updatedText = lines.joined(separator: "\n")
            let normalized = updatedText.hasSuffix("\n") ? updatedText : updatedText + "\n"
            if let postErr = validateTOML(normalized) {
                throw HookConfigError.verificationFailed(path: url.path, reason: "generated chained TOML failed validation (\(postErr))")
            }
            try atomicWriteCheckingConcurrentEdit(url: url, data: Data(normalized.utf8), original: snapshot)
            return
        }

        let updatedText = try upsertCodexBlock(in: existingText, block: codexManagedBlock(), path: url.path)
        if let postErr = validateTOML(updatedText) {
            throw HookConfigError.verificationFailed(path: url.path, reason: "generated TOML failed validation (\(postErr))")
        }
        try atomicWriteCheckingConcurrentEdit(url: url, data: Data(updatedText.utf8), original: snapshot)
    }

    private func disconnectCodex() throws {
        let url = configPath(for: .codex)
        let snapshot = try readSnapshotIfExists(url: url)
        guard let data = snapshot.data else { return }

        guard let existingText = String(data: data, encoding: .utf8) else {
            throw HookConfigError.malformedConfig(path: url.path, reason: "file is not valid UTF-8")
        }
        if let err = validateTOML(existingText) {
            throw HookConfigError.malformedConfig(path: url.path, reason: err)
        }

        let wasChained = existingText.contains("chained-notify")
        let restoredOriginal: String?
        if wasChained,
           let backupData = try? Data(contentsOf: codexNotifyBackupURL),
           let backup = try? JSONDecoder().decode(CodexNotifyBackup.self, from: backupData) {
            restoredOriginal = backup.originalRawAssignment
        } else {
            restoredOriginal = nil
        }

        let updatedText: String
        if let restoredOriginal,
           let beginRange = existingText.range(of: Self.codexBeginMarker),
           let endRange = existingText.range(of: Self.codexEndMarker),
           beginRange.lowerBound <= endRange.lowerBound {
            var replaced = existingText
            replaced.replaceSubrange(beginRange.lowerBound..<endRange.upperBound, with: restoredOriginal)
            updatedText = replaced.hasSuffix("\n") ? replaced : replaced + "\n"
        } else {
            updatedText = try removeCodexBlock(from: existingText, path: url.path)
        }

        guard updatedText != existingText else { return }
        if let postErr = validateTOML(updatedText) {
            throw HookConfigError.verificationFailed(path: url.path, reason: "restored TOML failed validation (\(postErr))")
        }
        try atomicWriteCheckingConcurrentEdit(url: url, data: Data(updatedText.utf8), original: snapshot)

        if wasChained {
            try? FileManager.default.removeItem(at: codexChainScriptURL)
            try? FileManager.default.removeItem(at: codexNotifyBackupURL)
        }
    }

    private func ensurePrivateDataDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dataDirectoryURL.path) {
            try fm.createDirectory(
                at: dataDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        } else {
            try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o700))], ofItemAtPath: dataDirectoryURL.path)
        }
    }

    private func writeCodexChainScript(originalCommand: [String]) throws {
        try ensurePrivateDataDirectory()
        let quotedOriginal = originalCommand.map(Self.shellQuote).joined(separator: " ")
        let quotedHelper = Self.shellQuote(helperExecutablePath)
        let script = """
        #!/usr/bin/env bash
        # pixel-perch-codex-chain-v1
        # Preserves your existing Codex notify hook while forwarding allowlisted metadata to Pixel Perch.
        status=0
        \(quotedOriginal) "$@" || status=$?
        if [ "$#" -gt 0 ]; then
          printf '%s' "$1" | \(quotedHelper) hook --provider codex --marker \(Self.managedMarker) >/dev/null 2>&1 || true
        else
          \(quotedHelper) hook --provider codex --marker \(Self.managedMarker) >/dev/null 2>&1 || true
        fi
        exit "$status"
        """ + "\n"
        try atomicWritePrivateFile(to: codexChainScriptURL, data: Data(script.utf8), mode: mode_t(0o700))
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func extractUnmanagedRootNotify(in text: String) -> (lineRange: Range<Int>, rawText: String, commandArgs: [String])? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var insideManagedBlock = false
        var insideRootTable = true
        var bracketDepth = 0

        var idx = 0
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == Self.codexBeginMarker {
                insideManagedBlock = true
                idx += 1
                continue
            }
            if trimmed == Self.codexEndMarker {
                insideManagedBlock = false
                idx += 1
                continue
            }
            if insideManagedBlock || trimmed.isEmpty || trimmed.hasPrefix("#") {
                idx += 1
                continue
            }
            if bracketDepth == 0 && trimmed.hasPrefix("[") {
                insideRootTable = false
                idx += 1
                continue
            }

            if insideRootTable && bracketDepth == 0, let eqIdx = trimmed.firstIndex(of: "=") {
                let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
                if key == "notify" || key == "\"notify\"" || key == "'notify'" {
                    let startIdx = idx
                    var endIdx = idx
                    var depth = netBracketDelta(in: trimmed)
                    while depth > 0 && endIdx + 1 < lines.count {
                        endIdx += 1
                        depth = max(0, depth + netBracketDelta(in: lines[endIdx]))
                    }
                    let slice = lines[startIdx...endIdx]
                    let rawText = slice.joined(separator: "\n")
                    let rhs: String
                    if let fullEq = rawText.firstIndex(of: "=") {
                        rhs = String(rawText[rawText.index(after: fullEq)...])
                    } else {
                        rhs = ""
                    }
                    let parsedArgs = Self.parseTOMLStringArray(rhs) ?? []
                    return (lineRange: startIdx..<(endIdx + 1), rawText: rawText, commandArgs: parsedArgs)
                }
            }
            bracketDepth = max(0, bracketDepth + netBracketDelta(in: trimmed))
            idx += 1
        }
        return nil
    }

    /// Parses a TOML array of single- or double-quoted strings (`["cmd", '--flag', "arg"]`),
    /// stripping inline `# ...` comments outside quoted strings so comments containing `[brackets]`
    /// never break parsing.
    private static func parseTOMLStringArray(_ raw: String) -> [String]? {
        let stripped = stripTOMLComments(raw)
        var i = stripped.startIndex
        while i < stripped.endIndex && stripped[i].isWhitespace {
            i = stripped.index(after: i)
        }
        guard i < stripped.endIndex, stripped[i] == "[" else { return nil }
        i = stripped.index(after: i)

        var items: [String] = []
        var closedArray = false
        var expectingItemOrClose = true

        while i < stripped.endIndex {
            let ch = stripped[i]
            if ch.isWhitespace {
                i = stripped.index(after: i)
                continue
            }
            if ch == "]" {
                closedArray = true
                i = stripped.index(after: i)
                break
            }
            if !expectingItemOrClose {
                if ch == "," {
                    expectingItemOrClose = true
                    i = stripped.index(after: i)
                    continue
                }
                return nil
            }
            if ch == "\"" {
                i = stripped.index(after: i)
                var value = ""
                var closed = false
                while i < stripped.endIndex {
                    let c = stripped[i]
                    if c == "\\" {
                        let next = stripped.index(after: i)
                        guard next < stripped.endIndex else { return nil }
                        let esc = stripped[next]
                        switch esc {
                        case "n": value.append("\n")
                        case "t": value.append("\t")
                        case "r": value.append("\r")
                        case "\"": value.append("\"")
                        case "\\": value.append("\\")
                        default: value.append(esc)
                        }
                        i = stripped.index(after: next)
                        continue
                    }
                    if c == "\"" {
                        closed = true
                        i = stripped.index(after: i)
                        break
                    }
                    value.append(c)
                    i = stripped.index(after: i)
                }
                guard closed else { return nil }
                items.append(value)
                expectingItemOrClose = false
                continue
            }
            if ch == "'" {
                i = stripped.index(after: i)
                var value = ""
                var closed = false
                while i < stripped.endIndex {
                    let c = stripped[i]
                    if c == "'" {
                        closed = true
                        i = stripped.index(after: i)
                        break
                    }
                    value.append(c)
                    i = stripped.index(after: i)
                }
                guard closed else { return nil }
                items.append(value)
                expectingItemOrClose = false
                continue
            }
            return nil
        }

        guard closedArray else { return nil }
        while i < stripped.endIndex {
            guard stripped[i].isWhitespace else { return nil }
            i = stripped.index(after: i)
        }
        return items
    }

    /// Strips `# ...` TOML comments outside single- and double-quoted strings while preserving newlines.
    private static func stripTOMLComments(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var inDouble = false
        var inSingle = false
        var escaped = false

        while i < chars.count {
            let ch = chars[i]
            if inDouble {
                result.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
                i += 1
                continue
            }
            if inSingle {
                result.append(ch)
                if ch == "'" {
                    inSingle = false
                }
                i += 1
                continue
            }
            if ch == "#" {
                while i < chars.count && chars[i] != "\n" {
                    i += 1
                }
                continue
            }
            if ch == "\"" {
                inDouble = true
            } else if ch == "'" {
                inSingle = true
            }
            result.append(ch)
            i += 1
        }
        return result
    }

    private func hasUnmanagedRootKey(_ targetKey: String, in text: String) -> Bool {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var insideManagedBlock = false
        var insideRootTable = true
        var bracketDepth = 0

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == Self.codexBeginMarker {
                insideManagedBlock = true
                continue
            }
            if trimmed == Self.codexEndMarker {
                insideManagedBlock = false
                continue
            }
            if insideManagedBlock { continue }
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            if bracketDepth == 0 && trimmed.hasPrefix("[") {
                insideRootTable = false
                continue
            }

            if insideRootTable && bracketDepth == 0 {
                if let eqIdx = trimmed.firstIndex(of: "=") {
                    let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
                    if key == targetKey || key == "\"\(targetKey)\"" || key == "'\(targetKey)'" {
                        return true
                    }
                }
            }
            bracketDepth = max(0, bracketDepth + netBracketDelta(in: trimmed))
        }
        return false
    }

    private func upsertCodexBlock(in text: String, block: String, path: String) throws -> String {
        let hasBegin = text.contains(Self.codexBeginMarker)
        let hasEnd = text.contains(Self.codexEndMarker)
        if hasBegin != hasEnd {
            throw HookConfigError.malformedConfig(path: path, reason: "unmatched Pixel Perch marker comment")
        }

        if let beginRange = text.range(of: Self.codexBeginMarker),
           let endRange = text.range(of: Self.codexEndMarker),
           beginRange.lowerBound <= endRange.lowerBound {
            var replaced = text
            replaced.replaceSubrange(beginRange.lowerBound..<endRange.upperBound, with: block)
            return replaced.hasSuffix("\n") ? replaced : replaced + "\n"
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var bracketDepth = 0
        var firstTableIdx: Int?
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if bracketDepth == 0 && trimmed.hasPrefix("[") {
                firstTableIdx = idx
                break
            }
            bracketDepth = max(0, bracketDepth + netBracketDelta(in: trimmed))
        }

        if let firstTableIdx {
            var out = Array(lines[..<firstTableIdx])
            while out.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                out.removeLast()
            }
            if !out.isEmpty { out.append("") }
            out.append(block)
            out.append("")
            out.append(contentsOf: lines[firstTableIdx...])
            let joined = out.joined(separator: "\n")
            return joined.hasSuffix("\n") ? joined : joined + "\n"
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return block + "\n"
        }
        return trimmed + "\n\n" + block + "\n"
    }

    private func removeCodexBlock(from text: String, path: String) throws -> String {
        let hasBegin = text.contains(Self.codexBeginMarker)
        let hasEnd = text.contains(Self.codexEndMarker)
        if hasBegin != hasEnd {
            throw HookConfigError.malformedConfig(path: path, reason: "unmatched Pixel Perch marker comment")
        }
        guard let beginRange = text.range(of: Self.codexBeginMarker),
              let endRange = text.range(of: Self.codexEndMarker),
              beginRange.lowerBound <= endRange.lowerBound
        else { return text }

        let lower = beginRange.lowerBound
        var upper = endRange.upperBound
        if upper < text.endIndex && text[upper] == "\n" {
            upper = text.index(after: upper)
        }
        if lower > text.startIndex {
            let prev = text.index(before: lower)
            if text[prev] == "\n" && upper < text.endIndex && text[upper] == "\n" {
                upper = text.index(after: upper)
            }
        }
        var result = text
        result.removeSubrange(lower..<upper)
        let cleaned = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "" : cleaned + "\n"
    }

    /// Structural TOML validator supporting double/single-quoted strings, triple-quoted multiline strings,
    /// multiline arrays/inline tables, comments, and duplicate root-key detection.
    private func validateTOML(_ text: String) -> String? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inTripleDouble = false
        var inTripleSingle = false
        var bracketDepth = 0
        var braceDepth = 0
        var currentTable = ""
        var seenKeysByTable: [String: Set<String>] = [:]

        for (idx, rawLine) in lines.enumerated() {
            let lineNum = idx + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            // Handle multiline triple-quoted string continuation
            if inTripleDouble || inTripleSingle {
                let delim = inTripleDouble ? "\"\"\"" : "'''"
                if let range = rawLine.range(of: delim) {
                    if inTripleDouble { inTripleDouble = false } else { inTripleSingle = false }
                    let remainder = String(rawLine[range.upperBound...])
                    let delta = scanLineSyntax(remainder, lineNum: lineNum, inTripleDouble: &inTripleDouble, inTripleSingle: &inTripleSingle)
                    if let err = delta.error { return err }
                    bracketDepth += delta.bracketDelta
                    braceDepth += delta.braceDelta
                }
                continue
            }

            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // Table header `[table]` or `[[array_table]]` when not inside an array/inline table
            if bracketDepth == 0 && braceDepth == 0 && trimmed.hasPrefix("[") {
                let isArrayTable = trimmed.hasPrefix("[[")
                let closingToken = isArrayTable ? "]]" : "]"
                // Strip trailing comment outside quotes
                guard let closeRange = trimmed.range(of: closingToken) else {
                    return "unclosed table header on line \(lineNum)"
                }
                let headerBody = String(trimmed[trimmed.startIndex..<closeRange.upperBound])
                currentTable = isArrayTable ? "\(headerBody)#\(lineNum)" : headerBody
                continue
            }

            let wasTopLevelStatement = (bracketDepth == 0 && braceDepth == 0)
            if wasTopLevelStatement {
                guard let eqIdx = trimmed.firstIndex(of: "=") else {
                    return "expected 'key = value' on line \(lineNum)"
                }
                let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else {
                    return "empty key on line \(lineNum)"
                }
                var keys = seenKeysByTable[currentTable] ?? []
                if !keys.insert(key).inserted {
                    return "duplicate key '\(key)' on line \(lineNum)"
                }
                seenKeysByTable[currentTable] = keys
            }

            let scan = scanLineSyntax(trimmed, lineNum: lineNum, inTripleDouble: &inTripleDouble, inTripleSingle: &inTripleSingle)
            if let err = scan.error { return err }
            bracketDepth += scan.bracketDelta
            braceDepth += scan.braceDelta
            if bracketDepth < 0 { return "unexpected ']' on line \(lineNum)" }
            if braceDepth < 0 { return "unexpected '}' on line \(lineNum)" }
        }

        if inTripleDouble || inTripleSingle { return "unterminated multiline string" }
        if bracketDepth != 0 { return "unclosed '[' array" }
        if braceDepth != 0 { return "unclosed '{' inline table" }
        return nil
    }

    private struct LineSyntaxResult {
        var bracketDelta: Int = 0
        var braceDelta: Int = 0
        var error: String?
    }

    private func scanLineSyntax(
        _ line: String,
        lineNum: Int,
        inTripleDouble: inout Bool,
        inTripleSingle: inout Bool
    ) -> LineSyntaxResult {
        var res = LineSyntaxResult()
        let chars = Array(line)
        var i = 0
        var inDouble = false
        var inSingle = false
        var escaped = false

        while i < chars.count {
            let ch = chars[i]
            if inDouble {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
                i += 1
                continue
            }
            if inSingle {
                if ch == "'" {
                    inSingle = false
                }
                i += 1
                continue
            }

            // Outside quotes: check comment first
            if ch == "#" { break }

            // Check triple quotes
            if i + 2 < chars.count && ch == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                inTripleDouble.toggle()
                i += 3
                continue
            }
            if i + 2 < chars.count && ch == "'" && chars[i + 1] == "'" && chars[i + 2] == "'" {
                inTripleSingle.toggle()
                i += 3
                continue
            }

            if ch == "\"" {
                inDouble = true
            } else if ch == "'" {
                inSingle = true
            } else if ch == "[" {
                res.bracketDelta += 1
            } else if ch == "]" {
                res.bracketDelta -= 1
            } else if ch == "{" {
                res.braceDelta += 1
            } else if ch == "}" {
                res.braceDelta -= 1
            }
            i += 1
        }

        if inDouble || inSingle {
            res.error = "unterminated string on line \(lineNum)"
        }
        return res
    }

    private func netBracketDelta(in line: String) -> Int {
        var td = false
        var ts = false
        return scanLineSyntax(line, lineNum: 0, inTripleDouble: &td, inTripleSingle: &ts).bracketDelta
    }

    // MARK: - Antigravity IDE / CLI (~/.gemini/config/hooks.json)

    private func antigravityHookCommand(verifyBeforeStop: Bool = false) -> String {
        let escaped = shellQuote(helperExecutablePath)
        let gateFlag = verifyBeforeStop ? " --verify-before-stop" : ""
        return "\(escaped) hook --provider antigravity --marker \(Self.managedMarker)\(gateFlag)"
    }

    private func inspectAntigravity() -> AgentConnectionReport {
        let url = configPath(for: .antigravity)
        let detected = isAgentDetected(.antigravity)
        let guidance = "Antigravity loads user hooks from ~/.gemini/config/hooks.json automatically on the next session or turn; Pixel Perch hooks are strictly read-only unless --verify-before-stop is enabled."
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AgentConnectionReport(
                agent: .antigravity,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .notConnected,
                installedHookCount: 0,
                expectedHookCount: 4,
                approvalGuidance: guidance,
                detail: detected ? "Not connected yet (hooks.json does not exist)." : "Not detected on this system."
            )
        }

        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = parsed as? [String: Any]
        else {
            return AgentConnectionReport(
                agent: .antigravity,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .malformedConfig,
                installedHookCount: 0,
                expectedHookCount: 4,
                approvalGuidance: guidance,
                detail: "hooks.json is not a valid JSON object; Pixel Perch will leave it untouched until fixed."
            )
        }

        guard let perchHook = root["pixel-perch"] as? [String: Any] else {
            return AgentConnectionReport(
                agent: .antigravity,
                configPath: url.path,
                detectedOnSystem: detected,
                status: .notConnected,
                installedHookCount: 0,
                expectedHookCount: 4,
                approvalGuidance: guidance,
                detail: "Not connected."
            )
        }

        var count = 0
        for flatEvent in ["SessionStart", "Stop"] {
            if let list = perchHook[flatEvent] as? [[String: Any]],
               list.contains(where: isManagedClaudeHookCommand) {
                count += 1
            }
        }
        for groupedEvent in ["PreToolUse", "PostToolUse"] {
            if let groups = perchHook[groupedEvent] as? [[String: Any]],
               groups.contains(where: isManagedClaudeMatcherGroup) {
                count += 1
            }
        }
        let stopGateEnabled = (perchHook["Stop"] as? [[String: Any]] ?? [])
            .contains { isManagedClaudeHookCommand($0) && hasVerifyBeforeStopFlag($0) }

        let status: HookConnectionStatus
        let detail: String
        if count == 4 {
            status = .connected
            let gateSuffix = stopGateEnabled ? ", --verify-before-stop active" : ""
            detail = "Connected (4/4 Antigravity lifecycle hooks installed in hooks.json\(gateSuffix))."
        } else if count > 0 {
            status = .partiallyConnected
            detail = "Partially connected (\(count)/4 Antigravity hooks present). Run `perch connect antigravity` to repair."
        } else {
            status = .notConnected
            detail = "Not connected."
        }

        return AgentConnectionReport(
            agent: .antigravity,
            configPath: url.path,
            detectedOnSystem: detected,
            status: status,
            installedHookCount: count,
            expectedHookCount: 4,
            approvalGuidance: guidance,
            detail: detail,
            verifyBeforeStopEnabled: stopGateEnabled
        )
    }

    private func connectAntigravity(verifyBeforeStop: Bool?) throws {
        let url = configPath(for: .antigravity)
        let snapshot = try readSnapshotIfExists(url: url)

        var root: [String: Any]
        if let existingData = snapshot.data {
            if existingData.trimmingWhitespace().isEmpty {
                root = [:]
            } else {
                guard let parsed = try? JSONSerialization.jsonObject(with: existingData, options: []),
                      let dict = parsed as? [String: Any]
                else {
                    throw HookConfigError.malformedConfig(path: url.path, reason: "expected a valid JSON object")
                }
                root = dict
            }
        } else {
            root = [:]
        }

        let existingStopGate = ((root["pixel-perch"] as? [String: Any])?["Stop"] as? [[String: Any]] ?? [])
            .contains { isManagedClaudeHookCommand($0) && hasVerifyBeforeStopFlag($0) }
        let effectiveStopGate = verifyBeforeStop ?? existingStopGate

        let handler: [String: Any] = [
            "type": "command",
            "command": antigravityHookCommand(verifyBeforeStop: false),
            "timeout": 5
        ]
        let stopHandler: [String: Any] = [
            "type": "command",
            "command": antigravityHookCommand(verifyBeforeStop: effectiveStopGate),
            "timeout": 5
        ]
        let grouped: [[String: Any]] = [
            [
                "matcher": "*",
                "hooks": [handler]
            ]
        ]

        root["pixel-perch"] = [
            "enabled": true,
            "SessionStart": [handler],
            "PreToolUse": grouped,
            "PostToolUse": grouped,
            "Stop": [stopHandler]
        ] as [String: Any]

        var finalData = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        finalData.append(0x0A)
        try atomicWriteCheckingConcurrentEdit(url: url, data: finalData, original: snapshot)
    }

    private func disconnectAntigravity() throws {
        let url = configPath(for: .antigravity)
        let snapshot = try readSnapshotIfExists(url: url)
        guard let existingData = snapshot.data else { return }

        guard let parsed = try? JSONSerialization.jsonObject(with: existingData, options: []),
              var root = parsed as? [String: Any]
        else {
            throw HookConfigError.malformedConfig(path: url.path, reason: "expected a valid JSON object")
        }

        guard root.removeValue(forKey: "pixel-perch") != nil else { return }

        var finalData = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        finalData.append(0x0A)
        try atomicWriteCheckingConcurrentEdit(url: url, data: finalData, original: snapshot)
    }

    // MARK: - Atomic IO & Permission Preservation

    private struct FileSnapshot {
        let resolvedURL: URL
        let existed: Bool
        let data: Data?
        let targetMode: mode_t
        let rawMode: mode_t?
    }

    /// Resolves symbolic links (including relative, chained, and dangling symlinks) so config
    /// writes update the target file without destroying dotfiles symlinks (Stow, chezmoi, Nix).
    private func resolveTargetURL(for url: URL) throws -> URL {
        let fm = FileManager.default
        var current = url
        var visited = Set<String>()
        for _ in 0..<16 {
            var lst = stat()
            guard lstat(current.path, &lst) == 0 else {
                let parent = current.deletingLastPathComponent().resolvingSymlinksInPath()
                return parent.appendingPathComponent(current.lastPathComponent)
            }
            let isSymlink = (lst.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK)
            if !isSymlink {
                return current.resolvingSymlinksInPath()
            }
            guard visited.insert(current.path).inserted else {
                throw HookConfigError.ioFailed(path: url.path, reason: "symbolic link loop detected")
            }
            let destination: String
            do {
                destination = try fm.destinationOfSymbolicLink(atPath: current.path)
            } catch {
                throw HookConfigError.ioFailed(path: url.path, reason: "could not resolve symlink: \(error.localizedDescription)")
            }
            if destination.hasPrefix("/") {
                current = URL(fileURLWithPath: destination).standardizedFileURL
            } else {
                current = current.deletingLastPathComponent()
                    .appendingPathComponent(destination)
                    .standardizedFileURL
            }
        }
        throw HookConfigError.ioFailed(path: url.path, reason: "too many levels of symbolic links")
    }

    private func verifyTargetWritable(resolvedURL: URL, displayPath: String, existed: Bool, rawMode: mode_t?) throws {
        if existed {
            let isReadOnlyMode = rawMode.map { ($0 & mode_t(0o222)) == 0 } ?? false
            if isReadOnlyMode || access(resolvedURL.path, W_OK) != 0 {
                throw HookConfigError.ioFailed(
                    path: displayPath,
                    reason: "target '\(resolvedURL.path)' is read-only (for example, Nix store or chmod 0444); left untouched"
                )
            }
        }
        let dir = resolvedURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: dir.path) && access(dir.path, W_OK) != 0 {
            throw HookConfigError.ioFailed(
                path: displayPath,
                reason: "target directory '\(dir.path)' is read-only; left untouched"
            )
        }
    }

    private func readSnapshotIfExists(url: URL) throws -> FileSnapshot {
        let resolvedURL = try resolveTargetURL(for: url)
        var st = stat()
        if stat(resolvedURL.path, &st) != 0 {
            if errno == ENOENT {
                return FileSnapshot(
                    resolvedURL: resolvedURL,
                    existed: false,
                    data: nil,
                    targetMode: mode_t(0o600),
                    rawMode: nil
                )
            }
            let err = String(cString: strerror(errno))
            throw HookConfigError.ioFailed(path: url.path, reason: err)
        }
        do {
            let data = try Data(contentsOf: resolvedURL)
            let rawMode = st.st_mode & mode_t(0o777)
            // Read target stat() permissions (never lstat() on a symlink) and clamp to safe
            // non-executable, non-group/world-writable bits (mode & 0o644).
            let clamped = rawMode & mode_t(0o644)
            let safeMode = (clamped & mode_t(0o600)) == mode_t(0o600) ? clamped : mode_t(0o600)
            return FileSnapshot(
                resolvedURL: resolvedURL,
                existed: true,
                data: data,
                targetMode: safeMode,
                rawMode: rawMode
            )
        } catch {
            throw HookConfigError.ioFailed(path: url.path, reason: error.localizedDescription)
        }
    }

    private func atomicWriteCheckingConcurrentEdit(url: URL, data: Data, original: FileSnapshot) throws {
        try verifyTargetWritable(
            resolvedURL: original.resolvedURL,
            displayPath: url.path,
            existed: original.existed,
            rawMode: original.rawMode
        )

        // Re-check disk contents right before swapping to detect concurrent edits.
        var currentStat = stat()
        let existsNow = (stat(original.resolvedURL.path, &currentStat) == 0)
        if original.existed != existsNow {
            throw HookConfigError.concurrentModification(path: url.path)
        }
        if original.existed {
            let currentData = try? Data(contentsOf: original.resolvedURL)
            if currentData != original.data {
                throw HookConfigError.concurrentModification(path: url.path)
            }
        }

        try atomicWritePrivateFile(
            to: original.resolvedURL,
            data: data,
            mode: original.targetMode,
            displayPath: url.path
        )
    }

    /// Atomically writes `data` to `targetURL` via POSIX `open(..., O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)`,
    /// `fchmod`, and `rename()`, ensuring zero `0644` TOCTOU exposure window and preserving symlinks.
    private func atomicWritePrivateFile(
        to targetURL: URL,
        data: Data,
        mode: mode_t,
        displayPath: String? = nil
    ) throws {
        let reportedPath = displayPath ?? targetURL.path
        let resolvedTarget = try resolveTargetURL(for: targetURL)
        let dir = resolvedTarget.deletingLastPathComponent()
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        } catch {
            throw HookConfigError.ioFailed(path: reportedPath, reason: error.localizedDescription)
        }

        let tempURL = dir.appendingPathComponent(".\(resolvedTarget.lastPathComponent).pixelperch.tmp.\(UUID().uuidString)")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        guard fd >= 0 else {
            let err = String(cString: strerror(errno))
            throw HookConfigError.ioFailed(path: reportedPath, reason: "could not create temporary file: \(err)")
        }

        var fdOpen = true
        func cleanup() {
            if fdOpen {
                _ = close(fd)
                fdOpen = false
            }
            _ = unlink(tempURL.path)
        }

        let writeError: String? = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress, rawBuffer.count > 0 else {
                return nil
            }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = write(fd, baseAddress.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    return String(cString: strerror(errno))
                }
                totalWritten += written
            }
            return nil
        }
        if let writeError {
            cleanup()
            throw HookConfigError.ioFailed(path: reportedPath, reason: writeError)
        }

        if fchmod(fd, mode) != 0 {
            let err = String(cString: strerror(errno))
            cleanup()
            throw HookConfigError.ioFailed(path: reportedPath, reason: "could not enforce file permissions: \(err)")
        }

        let closeResult = close(fd)
        fdOpen = false
        if closeResult != 0 {
            let err = String(cString: strerror(errno))
            _ = unlink(tempURL.path)
            throw HookConfigError.ioFailed(path: reportedPath, reason: err)
        }

        if rename(tempURL.path, resolvedTarget.path) != 0 {
            let err = String(cString: strerror(errno))
            _ = unlink(tempURL.path)
            throw HookConfigError.ioFailed(path: reportedPath, reason: err)
        }
    }

    private func shellQuote(_ value: String) -> String {
        if value.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "/" || $0 == "." || $0 == "-" || $0 == "_" }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private extension Data {
    func trimmingWhitespace() -> Data {
        guard let str = String(data: self, encoding: .utf8) else { return self }
        return Data(str.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }
}
