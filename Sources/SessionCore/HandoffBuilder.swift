import Foundation
import SessionDiscovery

/// Builds a concise, privacy-safe cross-agent handoff brief (zero prompts or transcripts)
/// so a developer can move work or request a second-opinion review across Claude Code, Codex CLI,
/// and Antigravity IDE without losing repo context.
public struct SessionHandoffBrief: Codable, Equatable, Sendable {
    public let sourceSessionId: String
    public let sourceCharacter: String
    public let sourceProvider: SessionCandidate.Agent
    public let targetProvider: SessionCandidate.Agent
    public let projectName: String
    public let customLabel: String?
    public let workingDirectory: String?
    public let gitBranch: String?
    public let isGitWorktree: Bool
    public let state: SessionState
    public let digestSummary: String
    public let hasUnverifiedEdits: Bool
    public let loopAlert: LoopAlert?
    public let collisionWarning: CollisionWarning?
    public let recentMilestones: [String]
    public let gitStatusShort: [String]
    public let gitDiffStat: [String]
    public let suggestedLaunchCommand: String
    public let worktreeIsolationCommand: String?
    public let markdownBrief: String

    public init(
        sourceSessionId: String,
        sourceCharacter: String,
        sourceProvider: SessionCandidate.Agent,
        targetProvider: SessionCandidate.Agent,
        projectName: String,
        customLabel: String? = nil,
        workingDirectory: String?,
        gitBranch: String?,
        isGitWorktree: Bool,
        state: SessionState,
        digestSummary: String,
        hasUnverifiedEdits: Bool,
        loopAlert: LoopAlert?,
        collisionWarning: CollisionWarning?,
        recentMilestones: [String],
        gitStatusShort: [String],
        gitDiffStat: [String],
        suggestedLaunchCommand: String,
        worktreeIsolationCommand: String?,
        markdownBrief: String
    ) {
        self.sourceSessionId = sourceSessionId
        self.sourceCharacter = sourceCharacter
        self.sourceProvider = sourceProvider
        self.targetProvider = targetProvider
        self.projectName = projectName
        self.customLabel = customLabel
        self.workingDirectory = workingDirectory
        self.gitBranch = gitBranch
        self.isGitWorktree = isGitWorktree
        self.state = state
        self.digestSummary = digestSummary
        self.hasUnverifiedEdits = hasUnverifiedEdits
        self.loopAlert = loopAlert
        self.collisionWarning = collisionWarning
        self.recentMilestones = recentMilestones
        self.gitStatusShort = gitStatusShort
        self.gitDiffStat = gitDiffStat
        self.suggestedLaunchCommand = suggestedLaunchCommand
        self.worktreeIsolationCommand = worktreeIsolationCommand
        self.markdownBrief = markdownBrief
    }
}

public protocol GitDiffInspecting: Sendable {
    func inspect(directory: String) -> (statusShort: [String], diffStat: [String])
}

public struct SystemGitInspector: GitDiffInspecting {
    public init() {}

    public func inspect(directory: String) -> (statusShort: [String], diffStat: [String]) {
        guard GitContext.resolve(workingDirectory: directory) != nil else {
            return ([], [])
        }
        let status = runGit(in: directory, args: ["status", "--short"])
        let diff = runGit(in: directory, args: ["diff", "--stat"])
        return (status, diff)
    }

    /// Returns a compact, privacy-safe summary of modified/untracked filenames in `directory`
    /// (e.g., `"2 changed: Auth.swift, Tests.swift"`), storing zero code or prompt content.
    public func shortChangedFilesSummary(directory: String) -> String? {
        guard GitContext.resolve(workingDirectory: directory) != nil else { return nil }
        let lines = runGit(in: directory, args: ["status", "--porcelain"])
        guard !lines.isEmpty else { return nil }

        let basenames: [String] = lines.compactMap { raw in
            let trimmed = raw.count > 3 ? String(raw.dropFirst(3)).trimmingCharacters(in: .whitespaces) : raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            // Handle renames (`old -> new`) cleanly
            let target = trimmed.components(separatedBy: " -> ").last ?? trimmed
            let cleaned = target.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let name = URL(fileURLWithPath: cleaned).lastPathComponent
            return name.isEmpty ? nil : name
        }
        guard !basenames.isEmpty else { return nil }
        let preview = basenames.prefix(3).joined(separator: ", ")
        let overflow = basenames.count > 3 ? " +\(basenames.count - 3)" : ""
        return "\(basenames.count) changed: \(preview)\(overflow)"
    }

    private func runGit(in directory: String, args: [String]) -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["git", "-C", directory] + args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        defer { try? pipe.fileHandleForReading.close() }
        do {
            try proc.run()
            // Drain stdout BEFORE waitUntilExit() to prevent 64KB OS pipe buffer deadlocks in large repos.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return [] }
            let text = String(decoding: data, as: UTF8.self)
            return text
                .split(separator: "\n", omittingEmptySubsequences: true)
                .prefix(20)
                .map(String.init)
        } catch {
            return []
        }
    }
}

public struct HandoffBuilder: Sendable {
    private let gitInspector: any GitDiffInspecting

    public init(gitInspector: any GitDiffInspecting = SystemGitInspector()) {
        self.gitInspector = gitInspector
    }

    /// Quotes an arbitrary argument safely for POSIX sh/bash/zsh.
    /// Strict bare-safe tokens matching `[A-Za-z0-9._/-]+` (not starting with `-`) remain unquoted
    /// for readability; everything else (spaces, `$()`, backticks, quotes, `;`, control chars, etc.)
    /// is wrapped in strict POSIX single quotes (`'...'` with `'` escaped as `'\''`).
    public static func posixShellQuote(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        let isBareSafe = !value.hasPrefix("-") && value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "." || scalar == "_" || scalar == "/" || scalar == "-"
        }
        if isBareSafe {
            return value
        }
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Sanitizes an untrusted project or branch name into a safe worktree/branch slug
    /// containing only `[A-Za-z0-9._-]`, with no path traversal (`..`) or leading `.`/`-`.
    public static func sanitizeWorktreeSlug(_ raw: String, fallback: String) -> String {
        var result = ""
        var lastWasDash = false
        for scalar in raw.unicodeScalars {
            let allowed = (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "." || scalar == "_" || scalar == "-"
            if allowed {
                result.unicodeScalars.append(scalar)
                lastWasDash = (scalar == "-")
            } else if !lastWasDash {
                result.append("-")
                lastWasDash = true
            }
        }
        while result.contains("..") {
            result = result.replacingOccurrences(of: "..", with: "-")
        }
        while result.contains("--") {
            result = result.replacingOccurrences(of: "--", with: "-")
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// Builds a shell-safe `git worktree add` command from project and branch names.
    public static func worktreeCommand(projectName: String, branch: String?, suffix: String) -> String {
        let safeProject = sanitizeWorktreeSlug(projectName, fallback: "repo")
        let safeBranch = sanitizeWorktreeSlug(branch ?? "agent", fallback: "agent")
        let safeSuffix = sanitizeWorktreeSlug(suffix, fallback: "wt")
        let dirArg = posixShellQuote("../\(safeProject)-\(safeBranch)-\(safeSuffix)")
        let branchArg = posixShellQuote("\(safeBranch)-\(safeSuffix)")
        return "git worktree add \(dirArg) -b \(branchArg)"
    }

    public func build(
        from session: SessionSnapshot,
        targetProvider: SessionCandidate.Agent? = nil,
        availableAgents: [SessionCandidate.Agent]? = nil
    ) -> SessionHandoffBrief {
        let target = targetProvider ?? Self.defaultAlternateProvider(
            from: session.provider,
            availableAgents: availableAgents
        )
        let gitContext = GitContext.resolve(workingDirectory: session.workingDirectory)
        let rawBranch = session.gitBranch ?? gitContext?.branch
        let isWorktree = gitContext?.isWorktree ?? false

        let gitLines: (statusShort: [String], diffStat: [String])
        if let cwd = session.workingDirectory, !cwd.isEmpty {
            gitLines = gitInspector.inspect(directory: cwd)
        } else {
            gitLines = ([], [])
        }

        let sourceSessionId = SecretScrubber.scrub(session.id, preserveNewlinesAndTabs: false)
        let charName = SecretScrubber.scrub(Self.displayCharacterName(session.characterId), preserveNewlinesAndTabs: false)
        let projectName = SecretScrubber.scrub(session.projectName, preserveNewlinesAndTabs: false)
        let customLabel = session.customLabel.map { SecretScrubber.scrub($0, preserveNewlinesAndTabs: false) }
        let workingDirectory = session.workingDirectory.map {
            SecretScrubber.scrub($0, preserveNewlinesAndTabs: false, collapseSpaces: false)
        }
        let branch = rawBranch.map { SecretScrubber.scrub($0, preserveNewlinesAndTabs: false) }
        let digestSummary = SecretScrubber.scrub(session.digestSummary, preserveNewlinesAndTabs: false)
        let milestones = session.milestones.suffix(6).map {
            SecretScrubber.scrub($0.summary, preserveNewlinesAndTabs: false)
        }
        let statusShort = gitLines.statusShort.map {
            SecretScrubber.scrub($0, preserveNewlinesAndTabs: true).replacingOccurrences(of: "\n", with: " ")
        }
        let diffStat = gitLines.diffStat.map {
            SecretScrubber.scrub($0, preserveNewlinesAndTabs: true).replacingOccurrences(of: "\n", with: " ")
        }
        let collisionWarning = session.collisionWarning.map { warning in
            CollisionWarning(
                conflictingSessionIds: warning.conflictingSessionIds.map {
                    SecretScrubber.scrub($0, preserveNewlinesAndTabs: false)
                },
                conflictingCharacters: warning.conflictingCharacters.map {
                    SecretScrubber.scrub($0, preserveNewlinesAndTabs: false)
                },
                checkoutRoot: SecretScrubber.scrub(
                    warning.checkoutRoot,
                    preserveNewlinesAndTabs: false,
                    collapseSpaces: false
                ),
                branch: warning.branch.map {
                    SecretScrubber.scrub($0, preserveNewlinesAndTabs: false)
                },
                recommendation: SecretScrubber.scrub(
                    warning.recommendation,
                    preserveNewlinesAndTabs: false,
                    collapseSpaces: false
                )
            )
        }

        let rawLaunchCommand: String
        let cwdDisplay = workingDirectory ?? "."
        let quotedCwd = Self.posixShellQuote(cwdDisplay)
        let cdPrefix = cwdDisplay.hasPrefix("-") ? "cd -- \(quotedCwd)" : "cd \(quotedCwd)"
        switch target {
        case .claudeCode:
            rawLaunchCommand = "\(cdPrefix) && claude"
        case .codex:
            rawLaunchCommand = "\(cdPrefix) && codex"
        case .antigravity:
            rawLaunchCommand = "\(cdPrefix) && agy"
        }
        let launchCommand = SecretScrubber.scrub(
            rawLaunchCommand,
            preserveNewlinesAndTabs: false,
            collapseSpaces: false
        )

        let worktreeCmd: String?
        if let collision = collisionWarning {
            worktreeCmd = collision.recommendation
        } else if gitContext != nil {
            worktreeCmd = SecretScrubber.scrub(
                Self.worktreeCommand(
                    projectName: projectName,
                    branch: branch ?? "handoff",
                    suffix: "review"
                ),
                preserveNewlinesAndTabs: false,
                collapseSpaces: false
            )
        } else {
            worktreeCmd = nil
        }

        var md: [String] = []
        let branchSuffix = branch.map { " (@\($0)\(isWorktree ? ", worktree" : ""))" } ?? ""
        md.append("## Handoff: \(projectName)\(branchSuffix)")
        md.append("- **From:** \(session.provider.displayName) (\(charName)) -> **To:** \(target.displayName)")
        if let label = customLabel, !label.isEmpty {
            md.append("- **Task:** \(label)")
        }
        if let cwd = workingDirectory {
            md.append("- **Directory:** `\(cwd)`")
        }
        md.append("- **Current Status:** \(digestSummary)")
        if session.hasUnverifiedEdits {
            md.append("- **Verification:** Unverified edits exist since the last passing test/build check — run verification first.")
        }
        if let loop = session.loopAlert {
            md.append("- **Warning:** Agent hit \(loop.summary). Inspect failing assertion before retrying blindly.")
        }
        if let collision = collisionWarning {
            md.append("- **Collision Guard:** Shares checkout with \(collision.conflictingCharacters.joined(separator: ", ")). Isolate in a worktree: `\(collision.recommendation)`")
        }
        if !milestones.isEmpty {
            md.append("- **Recent Milestones:**")
            for m in milestones {
                md.append("  - \(m)")
            }
        }
        if !statusShort.isEmpty {
            md.append("- **Working Tree (`git status --short`):**")
            md.append("```text")
            md.append(contentsOf: statusShort)
            md.append("```")
        }
        if !diffStat.isEmpty {
            md.append("- **Diff Summary (`git diff --stat`):**")
            md.append("```text")
            md.append(contentsOf: diffStat)
            md.append("```")
        }
        md.append("- **Launch Command:** `\(launchCommand)`")

        let markdownBrief = SecretScrubber.scrub(
            md.joined(separator: "\n") + "\n",
            preserveNewlinesAndTabs: true
        )

        return SessionHandoffBrief(
            sourceSessionId: sourceSessionId,
            sourceCharacter: charName,
            sourceProvider: session.provider,
            targetProvider: target,
            projectName: projectName,
            customLabel: customLabel,
            workingDirectory: workingDirectory,
            gitBranch: branch,
            isGitWorktree: isWorktree,
            state: session.state,
            digestSummary: digestSummary,
            hasUnverifiedEdits: session.hasUnverifiedEdits,
            loopAlert: session.loopAlert,
            collisionWarning: collisionWarning,
            recentMilestones: milestones,
            gitStatusShort: statusShort,
            gitDiffStat: diffStat,
            suggestedLaunchCommand: launchCommand,
            worktreeIsolationCommand: worktreeCmd,
            markdownBrief: markdownBrief
        )
    }

    private static func defaultAlternateProvider(
        from source: SessionCandidate.Agent,
        availableAgents: [SessionCandidate.Agent]?
    ) -> SessionCandidate.Agent {
        let preferredAlternates: [SessionCandidate.Agent]
        switch source {
        case .claudeCode:
            preferredAlternates = [.codex, .antigravity]
        case .codex:
            preferredAlternates = [.claudeCode, .antigravity]
        case .antigravity:
            preferredAlternates = [.claudeCode, .codex]
        }

        if let availableAgents, !availableAgents.isEmpty {
            if let installedAlternate = preferredAlternates.first(where: { availableAgents.contains($0) }) {
                return installedAlternate
            }
            if availableAgents.contains(source) {
                return source
            }
        }
        return preferredAlternates[0]
    }

    private static func displayCharacterName(_ id: String) -> String {
        switch id.lowercased() {
        case "pip": return "Pip"
        case "moss": return "Moss"
        case "fig": return "Fig"
        case "sunny": return "Sunny"
        default: return id
        }
    }
}
