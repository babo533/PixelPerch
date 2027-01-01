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

    /// Extracts ONLY the safe leading command category (`"test"` or `"build"`)
    /// from an ephemeral tool input so raw arguments, secrets, and prompts are discarded immediately.
    /// Handles shell env var prefixes (`CI=1`, `FOO=bar`), chained directory/export prefixes
    /// (`cd api && pytest`), and 3-token package manager commands (`npm run build`, `pnpm run test`).
    public static func extractSafeCommandCategory(fromRawCommand command: String?) -> String? {
        guard let command else { return nil }
        let segments = splitShellSegments(command)
        var detectedBuild = false

        for segment in segments {
            let tokens = normalizedCommandTokens(from: segment)
            guard let firstRaw = tokens.first else { continue }
            let first = executableBasename(firstRaw)

            // Skip setup-only shell builtins so subsequent chained segments decide the category.
            if ["cd", "pushd", "popd", "export", "unset", "set", "source", ".", "true"].contains(first) {
                continue
            }

            let second = tokens.count > 1 ? tokens[1] : ""
            let third = tokens.count > 2 ? tokens[2] : ""

            if matchesTestInvocation(first: first, second: second, third: third) {
                return "test"
            }
            if matchesBuildInvocation(first: first, second: second, third: third) {
                detectedBuild = true
            }
        }

        return detectedBuild ? "build" : nil
    }

    private static func splitShellSegments(_ command: String) -> [[String]] {
        var segments: [[String]] = []
        var currentSegment: [String] = []
        var currentToken = ""
        let chars = Array(command)
        var i = 0
        var inSingle = false
        var inDouble = false
        var escaped = false

        func flushToken() {
            if !currentToken.isEmpty {
                currentSegment.append(currentToken)
                currentToken = ""
            }
        }

        func flushSegment() {
            flushToken()
            if !currentSegment.isEmpty {
                segments.append(currentSegment)
                currentSegment = []
            }
        }

        while i < chars.count {
            let ch = chars[i]
            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    currentToken.append(ch)
                }
                i += 1
                continue
            }
            if inDouble {
                if escaped {
                    currentToken.append(ch)
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                } else {
                    currentToken.append(ch)
                }
                i += 1
                continue
            }

            if escaped {
                currentToken.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" {
                escaped = true
                i += 1
                continue
            }
            if ch == "'" {
                inSingle = true
                i += 1
                continue
            }
            if ch == "\"" {
                inDouble = true
                i += 1
                continue
            }
            if ch == ";" || ch == "\n" {
                flushSegment()
                i += 1
                continue
            }
            if (ch == "&" || ch == "|"), i + 1 < chars.count, chars[i + 1] == ch {
                flushSegment()
                i += 2
                continue
            }
            if ch == " " || ch == "\t" || ch == "\r" {
                flushToken()
                i += 1
                continue
            }
            currentToken.append(ch)
            i += 1
        }
        flushSegment()
        return segments
    }

    private static func normalizedCommandTokens(from rawTokens: [String]) -> [String] {
        var index = 0
        while index < rawTokens.count {
            let token = rawTokens[index]
            let lower = token.lowercased()
            if isEnvAssignment(token) {
                index += 1
                continue
            }
            if index == 0 || (index > 0 && (lower == "env" || lower == "command" || lower == "time")) {
                if lower == "env" {
                    index += 1
                    while index < rawTokens.count {
                        let flag = rawTokens[index]
                        if flag == "-u" || flag == "--unset" {
                            index += 2
                        } else if flag.hasPrefix("-") || isEnvAssignment(flag) {
                            index += 1
                        } else {
                            break
                        }
                    }
                    continue
                }
                if lower == "command" || lower == "time" {
                    index += 1
                    continue
                }
            }
            break
        }
        return rawTokens[index...].prefix(4).map { $0.lowercased() }
    }

    private static func isEnvAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq > token.startIndex else { return false }
        let name = token[..<eq]
        guard let first = name.first, first.isASCII && (first.isLetter || first == "_") else {
            return false
        }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    private static func executableBasename(_ token: String) -> String {
        if let slash = token.lastIndex(of: "/") {
            let base = String(token[token.index(after: slash)...])
            if !base.isEmpty { return base }
        }
        return token
    }

    private static func matchesTestInvocation(first: String, second: String, third: String) -> Bool {
        let singleTests: Set<String> = [
            "pytest", "jest", "vitest", "mocha", "rspec", "ctest", "unittest"
        ]
        if singleTests.contains(first) { return true }

        let pair = second.isEmpty ? first : "\(first) \(second)"
        let pairTests: Set<String> = [
            "swift test", "npm test", "npm t", "pnpm test", "yarn test", "bun test",
            "cargo test", "cargo nextest", "go test", "xcodebuild test", "bazel test",
            "make test", "make check", "rake test", "mix test", "dotnet test",
            "gradle test", "gradlew test", "mvn test", "npx vitest", "npx jest", "npx mocha"
        ]
        if pairTests.contains(pair) { return true }

        let triple = third.isEmpty ? pair : "\(first) \(second) \(third)"
        let tripleTests: Set<String> = [
            "python -m pytest", "python3 -m pytest",
            "python -m unittest", "python3 -m unittest",
            "uv run pytest", "poetry run pytest", "bundle exec rspec"
        ]
        if tripleTests.contains(triple) { return true }

        if ["npm", "pnpm", "yarn", "bun"].contains(first), second == "run", !third.isEmpty {
            if third == "test" || third.hasPrefix("test:") || third.hasPrefix("test-") {
                return true
            }
        }
        if first == "yarn", !second.isEmpty, (second.hasPrefix("test:") || second.hasPrefix("test-")) {
            return true
        }
        return false
    }

    private static func matchesBuildInvocation(first: String, second: String, third: String) -> Bool {
        let singleBuilds: Set<String> = ["xcodebuild", "cmake", "make", "tsc", "ninja"]
        if singleBuilds.contains(first) { return true }

        let pair = second.isEmpty ? first : "\(first) \(second)"
        let pairBuilds: Set<String> = [
            "swift build", "cargo build", "cargo check", "pnpm build", "yarn build",
            "bun build", "go build", "bazel build", "dotnet build", "gradle build",
            "gradlew build", "mvn compile", "mvn package", "npx tsc"
        ]
        if pairBuilds.contains(pair) { return true }

        if ["npm", "pnpm", "yarn", "bun"].contains(first), second == "run", !third.isEmpty {
            if third == "build" || third.hasPrefix("build:") || third.hasPrefix("build-") ||
               third == "compile" || third == "typecheck" {
                return true
            }
        }
        if first == "yarn", !second.isEmpty, (second.hasPrefix("build:") || second.hasPrefix("build-")) {
            return true
        }
        return false
    }

    private static func isTestCommand(_ text: String) -> Bool {
        let patterns = [
            "swift test", "pytest", "npm test", "npm run test", "pnpm test", "pnpm run test",
            "yarn test", "yarn run test", "bun test", "bun run test", "cargo test", "go test",
            "jest", "vitest", "mocha", "rspec", "xcodebuild test", "ctest", "unittest", "test"
        ]
        return patterns.contains { text == $0 || text.hasPrefix($0 + " ") || text.contains(" " + $0) }
    }

    private static func isBuildCommand(_ text: String) -> Bool {
        let patterns = [
            "swift build", "cargo build", "npm run build", "pnpm build", "pnpm run build",
            "yarn build", "yarn run build", "bun build", "bun run build",
            "go build", "xcodebuild", "cmake", "make", "tsc", "build"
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

    static func optionalBoolValue(in dict: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = dict[key] as? Bool { return value }
        }
        return nil
    }

    static func strictIntValue(in dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            guard let raw = dict[key], !(raw is Bool) else { continue }
            if let value = raw as? Int { return value }
            if let num = raw as? NSNumber {
                let d = num.doubleValue
                if d.isFinite, d >= Double(Int.min), d <= Double(Int.max), d.rounded() == d {
                    return Int(d)
                }
            }
        }
        return nil
    }

    static func strictDoubleValue(in dict: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            guard let raw = dict[key], !(raw is Bool) else { continue }
            if let value = raw as? Double { return value }
            if let value = raw as? Int { return Double(value) }
            if let num = raw as? NSNumber { return num.doubleValue }
        }
        return nil
    }

    /// Extracts ONLY allowlisted numeric/boolean usage and rate-limit metadata from a hook payload.
    /// Never reads headers, auth tokens, API keys, prompts, or transcript text.
    static func extractUsageMetrics(from dict: [String: Any]) -> SessionUsageMetrics? {
        let nestedUsage = dict["usage"] as? [String: Any]

        let inputKeys = ["input_tokens", "inputTokens"]
        let outputKeys = ["output_tokens", "outputTokens"]
        let cacheReadKeys = ["cache_read_input_tokens", "cache_read_tokens", "cacheReadTokens", "cacheReadInputTokens"]
        let rateLimitHitKeys = ["rate_limit_hit", "rateLimitHit"]
        let rateLimitWaitKeys = ["rate_limit_wait_seconds", "rateLimitWaitSeconds"]
        let quotaRemainingKeys = ["quota_percent_remaining", "quotaPercentRemaining"]

        let inputTokens = nestedUsage.flatMap { strictIntValue(in: $0, keys: inputKeys) }
            ?? strictIntValue(in: dict, keys: inputKeys)
        let outputTokens = nestedUsage.flatMap { strictIntValue(in: $0, keys: outputKeys) }
            ?? strictIntValue(in: dict, keys: outputKeys)
        let cacheReadTokens = nestedUsage.flatMap { strictIntValue(in: $0, keys: cacheReadKeys) }
            ?? strictIntValue(in: dict, keys: cacheReadKeys)
        let rateLimitHit = optionalBoolValue(in: dict, keys: rateLimitHitKeys)
            ?? nestedUsage.flatMap { optionalBoolValue(in: $0, keys: rateLimitHitKeys) }
        let rateLimitWaitSeconds = strictDoubleValue(in: dict, keys: rateLimitWaitKeys)
            ?? nestedUsage.flatMap { strictDoubleValue(in: $0, keys: rateLimitWaitKeys) }
        let quotaPercentRemaining = strictDoubleValue(in: dict, keys: quotaRemainingKeys)
            ?? nestedUsage.flatMap { strictDoubleValue(in: $0, keys: quotaRemainingKeys) }

        let metrics = SessionUsageMetrics(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            rateLimitHit: rateLimitHit,
            rateLimitWaitSeconds: rateLimitWaitSeconds,
            quotaPercentRemaining: quotaPercentRemaining
        )
        return metrics.hasAnySignal ? metrics : nil
    }
}

