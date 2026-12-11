import Foundation
import SessionCore
import SessionDiscovery

/// Launch context captured by the short-lived hook helper alongside a provider payload.
public struct HookLaunchContext: Sendable, Equatable {
    public let process: SessionCandidate.ProcessIdentity?
    public let terminal: String?
    public let terminalApp: SessionCandidate.TerminalApp?
    public let workingDirectory: String?
    public let timestamp: Date

    public init(
        process: SessionCandidate.ProcessIdentity? = nil,
        terminal: String? = nil,
        terminalApp: SessionCandidate.TerminalApp? = nil,
        workingDirectory: String? = nil,
        timestamp: Date = Date()
    ) {
        self.process = process
        self.terminal = terminal
        self.terminalApp = terminalApp
        self.workingDirectory = workingDirectory
        self.timestamp = timestamp
    }
}

public enum AdapterError: Error, LocalizedError, Sendable, Equatable {
    case invalidJSON
    case unsupportedMajorVersion(Int)
    case missingEventName

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:
            return "Hook payload is not a valid JSON object."
        case let .unsupportedMajorVersion(version):
            return "Hook payload major version \(version) is not supported by this version of Pixel Perch. Update Pixel Perch or reconnect the agent."
        case .missingEventName:
            return "Hook payload did not include a recognized event name."
        }
    }
}

/// Unified interface implemented by every agent hook translator (Claude Code, Codex CLI, etc.).
public protocol AgentAdapter: Sendable {
    var provider: SessionCandidate.Agent { get }
    func translate(payload: Data, context: HookLaunchContext) throws -> SessionEvent
}

/// Shared allowlist classifier that maps tool names and coarse command categories to
/// privacy-safe `ActivityHint` values without ever storing prompts, raw commands, or tool output.
public enum PrivacySafeClassifier {
    public static func activityHint(toolName: String?, commandCategoryHint: String?) -> ActivityHint {
        if let hint = commandCategoryHint?.lowercased(), !hint.isEmpty {
            if isTestCommand(hint) { return .runningTests }
            if isBuildCommand(hint) { return .building }
        }

        guard let rawTool = toolName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTool.isEmpty else {
            return .thinking
        }
        let lower = rawTool.lowercased()

        if ["edit", "write", "multiedit", "notebookedit", "apply_patch", "patch", "write_file", "edit_file"].contains(lower) {
            return .editingFiles(count: 1)
        }
        if ["read", "view_file", "read_file", "cat"].contains(lower) {
            return .readingCode
        }
        if ["grep", "glob", "find", "search", "ripgrep", "list_dir"].contains(lower) {
            return .searching
        }
        if ["bash", "shell", "sh", "zsh", "exec_command", "run_command", "terminal"].contains(lower) {
            return .runningCommand
        }
        if lower.contains("test") {
            return .runningTests
        }
        if lower.contains("build") {
            return .building
        }
        return .thinking
    }

    /// Maps an exit code + tool/command category to a verified outcome.
    /// Strictly reserves `.testsPassed` for an explicit zero exit code on a recognized test invocation.
    public static func verifiedOutcome(
        toolName: String?,
        commandCategoryHint: String?,
        exitCode: Int?,
        cancelled: Bool
    ) -> VerifiedOutcome? {
        if cancelled { return .cancelled }
        guard let exitCode else { return nil }

        let combined = [toolName, commandCategoryHint].compactMap { $0?.lowercased() }.joined(separator: " ")
        if isTestCommand(combined) {
            return exitCode == 0 ? .testsPassed : .testsFailed
        }
        if isBuildCommand(combined) {
            return exitCode == 0 ? .buildSucceeded : .buildFailed
        }
        return exitCode == 0 ? .completed : nil
    }

    /// Extracts ONLY the safe leading command verb (e.g. `swift test`, `npm test`, `pytest`)
    /// from an ephemeral tool input so raw arguments, secrets, and prompts are discarded immediately.
    public static func extractSafeCommandCategory(fromRawCommand command: String?) -> String? {
        guard let command else { return nil }
        let tokens = command
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            .prefix(3)
            .map { $0.lowercased() }

        guard let first = tokens.first else { return nil }
        let second = tokens.count > 1 ? tokens[1] : ""
        let pair = second.isEmpty ? first : "\(first) \(second)"

        if isTestCommand(pair) { return "test" }
        if isBuildCommand(pair) { return "build" }
        return nil
    }

    private static func isTestCommand(_ text: String) -> Bool {
        let patterns = [
            "swift test", "pytest", "npm test", "pnpm test", "yarn test",
            "bun test", "cargo test", "go test", "jest", "vitest", "mocha",
            "rspec", "xcodebuild test", "ctest", "unittest", "test"
        ]
        return patterns.contains { text == $0 || text.hasPrefix($0 + " ") || text.contains(" " + $0) }
    }

    private static func isBuildCommand(_ text: String) -> Bool {
        let patterns = [
            "swift build", "cargo build", "npm run build", "pnpm build",
            "yarn build", "go build", "xcodebuild", "cmake", "make", "tsc", "build"
        ]
        return patterns.contains { text == $0 || text.hasPrefix($0 + " ") || text.contains(" " + $0) }
    }
}

/// Internal helper for safely reading allowlisted keys from untrusted JSON objects.
enum SafeJSONObject {
    static func parse(_ data: Data) throws -> [String: Any] {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = raw as? [String: Any]
        else {
            throw AdapterError.invalidJSON
        }
        if let major = intValue(in: dict, keys: ["schema_version", "schemaVersion", "format_version"]) {
            guard major == 1 else {
                throw AdapterError.unsupportedMajorVersion(major)
            }
        }
        return dict
    }

    static func stringValue(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    static func intValue(in dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = dict[key] as? Int { return value }
            if let value = dict[key] as? NSNumber { return value.intValue }
            if let str = dict[key] as? String, let parsed = Int(str) { return parsed }
        }
        return nil
    }

    static func boolValue(in dict: [String: Any], keys: [String]) -> Bool {
        for key in keys {
            if let value = dict[key] as? Bool { return value }
        }
        return false
    }
}
