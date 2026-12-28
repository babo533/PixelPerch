import Foundation

/// Read-only git checkout metadata resolved directly from `.git` without spawning any subprocesses.
public struct GitContext: Codable, Equatable, Hashable, Sendable {
    /// Directory containing the active `.git` directory or `.git` worktree file.
    /// Two sessions with distinct `checkoutRoot` paths (such as separate `git worktree` checkouts)
    /// operate on separate working trees and do not collide.
    public let checkoutRoot: String
    /// Current branch name (or 7-character short SHA when detached).
    public let branch: String?
    /// `true` when `.git` is a gitdir pointer file created by `git worktree`.
    public let isWorktree: Bool

    public init(checkoutRoot: String, branch: String?, isWorktree: Bool) {
        self.checkoutRoot = checkoutRoot
        self.branch = branch
        self.isWorktree = isWorktree
    }

    /// Resolves git branch and worktree checkout root from `workingDirectory` by walking up
    /// at most 16 parent directories. Never throws and never launches external commands.
    public static func resolve(workingDirectory: String?) -> GitContext? {
        guard let workingDirectory, !workingDirectory.isEmpty else { return nil }
        let fm = FileManager.default
        var current = URL(fileURLWithPath: workingDirectory, isDirectory: true).standardizedFileURL

        // If the working directory itself doesn't exist yet (e.g. unit-test synthetic path), stop cleanly.
        var isDir = ObjCBool(false)
        guard fm.fileExists(atPath: current.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }

        for _ in 0..<16 {
            let dotGit = current.appendingPathComponent(".git")
            var dotGitIsDir = ObjCBool(false)
            if fm.fileExists(atPath: dotGit.path, isDirectory: &dotGitIsDir) {
                if dotGitIsDir.boolValue {
                    let headURL = dotGit.appendingPathComponent("HEAD")
                    let branch = readHeadBranch(at: headURL)
                    return GitContext(checkoutRoot: current.path, branch: branch, isWorktree: false)
                } else if let content = try? String(contentsOf: dotGit, encoding: .utf8),
                          let gitDirURL = parseGitDirPointer(content, relativeTo: current) {
                    let headURL = gitDirURL.appendingPathComponent("HEAD")
                    let branch = readHeadBranch(at: headURL)
                    return GitContext(checkoutRoot: current.path, branch: branch, isWorktree: true)
                }
            }

            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path || parent.path.isEmpty {
                break
            }
            current = parent
        }
        return nil
    }

    private static func parseGitDirPointer(_ content: String, relativeTo repoDir: URL) -> URL? {
        for rawLine in content.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("gitdir:") {
                let rawPath = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                guard !rawPath.isEmpty else { return nil }
                if rawPath.hasPrefix("/") {
                    return URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
                }
                return repoDir.appendingPathComponent(rawPath, isDirectory: true).standardizedFileURL
            }
        }
        return nil
    }

    private static func readHeadBranch(at headURL: URL) -> String? {
        guard let raw = try? String(contentsOf: headURL, encoding: .utf8) else {
            return nil
        }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return nil }

        let refPrefix = "ref:"
        if line.hasPrefix(refPrefix) {
            let ref = line.dropFirst(refPrefix.count).trimmingCharacters(in: .whitespaces)
            if ref.hasPrefix("refs/heads/") {
                return String(ref.dropFirst("refs/heads/".count))
            }
            if ref.hasPrefix("refs/tags/") {
                return String(ref.dropFirst("refs/tags/".count))
            }
            return ref
        }

        // Detached HEAD SHA -> show compact 7-char hash
        let isHex = line.count >= 7 && line.allSatisfy(\.isHexDigit)
        return isHex ? String(line.prefix(7)) : line
    }
}

// MARK: - Safe Worktree Promotion & Cleanup Models (ADR-008)

public enum WorktreeRefusalReason: String, Codable, Equatable, Hashable, Sendable {
    case notAGitRepository = "not-a-git-repository"
    case dirtyWorkingTree = "dirty-working-tree"
    case detachedHead = "detached-head"
    case unbornHead = "unborn-head"
    case invalidBranchName = "invalid-branch-name"
    case invalidDestinationPath = "invalid-destination-path"
    case branchCollision = "branch-collision"
    case pathCollision = "path-collision"
    case mainWorktreeProtected = "main-worktree-protected"
    case lockedWorktree = "locked-worktree"
    case unmergedBranch = "unmerged-branch"
    case baseBranchNotFound = "base-branch-not-found"
    case gitCommandFailed = "git-command-failed"
}

public struct WorktreeInspection: Codable, Equatable, Hashable, Sendable {
    public let repoRoot: String
    public let currentBranch: String?
    public let isDirty: Bool
    public let isDetachedHead: Bool
    public let isUnbornHead: Bool
    public let isWorktree: Bool
    public let proposedBranch: String
    public let proposedPath: String
    public let pathCollision: Bool
    public let branchCollision: Bool
    public let refusalReason: WorktreeRefusalReason?
    public let refusalDetail: String?

    public var canPromote: Bool { refusalReason == nil }

    public init(
        repoRoot: String,
        currentBranch: String?,
        isDirty: Bool,
        isDetachedHead: Bool,
        isUnbornHead: Bool,
        isWorktree: Bool,
        proposedBranch: String,
        proposedPath: String,
        pathCollision: Bool,
        branchCollision: Bool,
        refusalReason: WorktreeRefusalReason?,
        refusalDetail: String?
    ) {
        self.repoRoot = repoRoot
        self.currentBranch = currentBranch
        self.isDirty = isDirty
        self.isDetachedHead = isDetachedHead
        self.isUnbornHead = isUnbornHead
        self.isWorktree = isWorktree
        self.proposedBranch = proposedBranch
        self.proposedPath = proposedPath
        self.pathCollision = pathCollision
        self.branchCollision = branchCollision
        self.refusalReason = refusalReason
        self.refusalDetail = refusalDetail
    }

    private enum CodingKeys: String, CodingKey {
        case repoRoot, currentBranch, isDirty, isDetachedHead, isUnbornHead, isWorktree
        case proposedBranch, proposedPath, pathCollision, branchCollision
        case refusalReason, refusalDetail, canPromote
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repoRoot = try c.decode(String.self, forKey: .repoRoot)
        currentBranch = try c.decodeIfPresent(String.self, forKey: .currentBranch)
        isDirty = try c.decode(Bool.self, forKey: .isDirty)
        isDetachedHead = try c.decode(Bool.self, forKey: .isDetachedHead)
        isUnbornHead = try c.decode(Bool.self, forKey: .isUnbornHead)
        isWorktree = try c.decode(Bool.self, forKey: .isWorktree)
        proposedBranch = try c.decode(String.self, forKey: .proposedBranch)
        proposedPath = try c.decode(String.self, forKey: .proposedPath)
        pathCollision = try c.decode(Bool.self, forKey: .pathCollision)
        branchCollision = try c.decode(Bool.self, forKey: .branchCollision)
        refusalReason = try c.decodeIfPresent(WorktreeRefusalReason.self, forKey: .refusalReason)
        refusalDetail = try c.decodeIfPresent(String.self, forKey: .refusalDetail)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(repoRoot, forKey: .repoRoot)
        try c.encodeIfPresent(currentBranch, forKey: .currentBranch)
        try c.encode(isDirty, forKey: .isDirty)
        try c.encode(isDetachedHead, forKey: .isDetachedHead)
        try c.encode(isUnbornHead, forKey: .isUnbornHead)
        try c.encode(isWorktree, forKey: .isWorktree)
        try c.encode(proposedBranch, forKey: .proposedBranch)
        try c.encode(proposedPath, forKey: .proposedPath)
        try c.encode(pathCollision, forKey: .pathCollision)
        try c.encode(branchCollision, forKey: .branchCollision)
        try c.encodeIfPresent(refusalReason, forKey: .refusalReason)
        try c.encodeIfPresent(refusalDetail, forKey: .refusalDetail)
        try c.encode(canPromote, forKey: .canPromote)
    }
}

public struct MergedWorktreeCandidate: Codable, Equatable, Hashable, Sendable {
    public let path: String
    public let branch: String?
    public let headSHA: String?
    public let baseBranch: String
    public let isDirty: Bool
    public let isMainWorktree: Bool
    public let isDetachedHead: Bool
    public let isLocked: Bool
    public let isMergedIntoBase: Bool
    public let eligibleForPrune: Bool
    public let refusalReason: WorktreeRefusalReason?
    public let refusalDetail: String?

    public init(
        path: String,
        branch: String?,
        headSHA: String?,
        baseBranch: String,
        isDirty: Bool,
        isMainWorktree: Bool,
        isDetachedHead: Bool,
        isLocked: Bool,
        isMergedIntoBase: Bool,
        eligibleForPrune: Bool,
        refusalReason: WorktreeRefusalReason?,
        refusalDetail: String?
    ) {
        self.path = path
        self.branch = branch
        self.headSHA = headSHA
        self.baseBranch = baseBranch
        self.isDirty = isDirty
        self.isMainWorktree = isMainWorktree
        self.isDetachedHead = isDetachedHead
        self.isLocked = isLocked
        self.isMergedIntoBase = isMergedIntoBase
        self.eligibleForPrune = eligibleForPrune
        self.refusalReason = refusalReason
        self.refusalDetail = refusalDetail
    }
}

public struct WorktreeOperationResult: Codable, Equatable, Hashable, Sendable {
    public let operation: String
    public let succeeded: Bool
    public let dryRun: Bool
    public let createdPath: String?
    public let createdBranch: String?
    public let removedPaths: [String]
    public let candidates: [MergedWorktreeCandidate]
    public let inspection: WorktreeInspection?
    public let refusalReason: WorktreeRefusalReason?
    public let message: String

    public init(
        operation: String,
        succeeded: Bool,
        dryRun: Bool,
        createdPath: String? = nil,
        createdBranch: String? = nil,
        removedPaths: [String] = [],
        candidates: [MergedWorktreeCandidate] = [],
        inspection: WorktreeInspection? = nil,
        refusalReason: WorktreeRefusalReason? = nil,
        message: String
    ) {
        self.operation = operation
        self.succeeded = succeeded
        self.dryRun = dryRun
        self.createdPath = createdPath
        self.createdBranch = createdBranch
        self.removedPaths = removedPaths
        self.candidates = candidates
        self.inspection = inspection
        self.refusalReason = refusalReason
        self.message = message
    }
}

public struct WorktreeListEntry: Codable, Equatable, Hashable, Sendable {
    public let path: String
    public let headSHA: String?
    public let branch: String?
    public let isDetached: Bool
    public let isBare: Bool
    public let isLocked: Bool
    public let isMain: Bool

    public init(
        path: String,
        headSHA: String?,
        branch: String?,
        isDetached: Bool,
        isBare: Bool,
        isLocked: Bool,
        isMain: Bool
    ) {
        self.path = path
        self.headSHA = headSHA
        self.branch = branch
        self.isDetached = isDetached
        self.isBare = isBare
        self.isLocked = isLocked
        self.isMain = isMain
    }
}

extension GitContext {
    /// Sanitizes an arbitrary string to an ASCII-safe slug `[a-z0-9-]`, max 40 chars,
    /// never starting or ending with `-` or `.`, collapsing runs, rejecting `..`.
    public static func sanitizeWorktreeSlug(_ raw: String, fallback: String = "work") -> String {
        var result = ""
        var lastWasDash = false

        for scalar in raw.unicodeScalars {
            if scalar.value >= 0x41 && scalar.value <= 0x5A {
                // ASCII uppercase -> lowercase
                if let lower = UnicodeScalar(scalar.value + 32) {
                    result.unicodeScalars.append(lower)
                    lastWasDash = false
                }
            } else if (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39) {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash {
                result.append("-")
                lastWasDash = true
            }
        }

        var trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        if trimmed.count > 40 {
            trimmed = String(trimmed.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        }
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// Strict local git branch name validator (ASCII safe, never empty, never starts with `-` or `.`,
    /// no whitespace/control chars/`..`/`//`/`@{`/`~`/`^`/`:`/`?`/`*`/`[`/`\`/`.lock` suffix, len <= 120).
    public static func validateGitBranchName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 120 else { return false }
        guard name != "@" else { return false }
        guard !name.hasPrefix("-"), !name.hasPrefix("."), !name.hasPrefix("/") else { return false }
        guard !name.hasSuffix("."), !name.hasSuffix("/"), !name.hasSuffix(".lock") else { return false }

        let forbiddenSubstrings = ["..", "//", "@{"]
        for bad in forbiddenSubstrings where name.contains(bad) {
            return false
        }

        let forbiddenScalars: Set<UnicodeScalar> = ["~", "^", ":", "?", "*", "[", "\\"]
        for scalar in name.unicodeScalars {
            // Printable ASCII excluding space (0x21...0x7E)
            guard scalar.value >= 0x21 && scalar.value <= 0x7E else { return false }
            if forbiddenScalars.contains(scalar) {
                return false
            }
        }

        for component in name.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty
                || component.hasPrefix(".")
                || component.hasSuffix(".")
                || component.hasSuffix(".lock") {
                return false
            }
        }

        return true
    }

    /// Validates a worktree destination path: non-empty, no NUL/newlines, raw string and basename
    /// do not start with `-`, and standardized path is NOT equal to or nested inside `repoRoot`.
    public static func validateDestinationPath(_ path: String, repoRoot: String) -> Bool {
        guard !path.isEmpty else { return false }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !path.hasPrefix("-"), !trimmed.hasPrefix("-") else { return false }

        for scalar in path.unicodeScalars {
            if scalar.value == 0 || scalar == "\n" || scalar == "\r" {
                return false
            }
        }

        let rawComponents = path.split(separator: "/", omittingEmptySubsequences: true)
        if let rawLast = rawComponents.last, rawLast.hasPrefix("-") {
            return false
        }

        let normRepo = normalizeStandardizedPath(repoRoot)
        let normDest = resolveDestinationPath(path, relativeToRepoRoot: normRepo)

        guard !normDest.isEmpty, normDest != "/" else { return false }
        let basename = URL(fileURLWithPath: normDest).lastPathComponent
        guard !basename.isEmpty, !basename.hasPrefix("-"), basename != ".", basename != ".." else {
            return false
        }

        if normDest == normRepo {
            return false
        }
        let repoPrefix = normRepo == "/" ? "/" : normRepo + "/"
        if normDest.hasPrefix(repoPrefix) {
            return false
        }

        return true
    }

    /// Deterministically computes sibling worktree branch + directory path and collision flags.
    public static func proposeSiblingWorktree(
        repoRoot: String,
        currentBranch: String?,
        existingPaths: Set<String>,
        existingBranches: Set<String>,
        preferredSlug: String? = nil,
        explicitBranch: String? = nil,
        explicitDestinationPath: String? = nil
    ) -> (branch: String, path: String, pathCollision: Bool, branchCollision: Bool) {
        let normRepo = normalizeStandardizedPath(repoRoot)
        let repoURL = URL(fileURLWithPath: normRepo, isDirectory: true)
        let repoBase = repoURL.lastPathComponent
        let parentDir = normalizeStandardizedPath(repoURL.deletingLastPathComponent().path)

        let repoSlug = sanitizeWorktreeSlug(repoBase, fallback: "repo")
        let defaultBranchSlug = sanitizeWorktreeSlug(preferredSlug ?? currentBranch ?? "session", fallback: "session")
        let normExistingPaths = Set(existingPaths.map { normalizeStandardizedPath($0) })

        func siblingPath(for suffix: String) -> String {
            let folderName = "\(repoSlug)-wt-\(suffix)"
            if parentDir == "/" {
                return "/\(folderName)"
            }
            return "\(parentDir)/\(folderName)"
        }

        if let explicitBranch, let explicitDestinationPath {
            let resolvedPath = normalizedExplicitDestination(explicitDestinationPath, repoRoot: normRepo)
            return (
                branch: explicitBranch,
                path: resolvedPath,
                pathCollision: normExistingPaths.contains(resolvedPath),
                branchCollision: existingBranches.contains(explicitBranch)
            )
        }

        if let explicitBranch {
            let slugSource = preferredSlug ?? explicitBranch
            let slug = sanitizeWorktreeSlug(slugSource, fallback: "session")
            let branchCollides = existingBranches.contains(explicitBranch)
            for n in 1...99 {
                let suffix = (n == 1) ? slug : "\(slug)-\(n)"
                let candidatePath = siblingPath(for: suffix)
                if !normExistingPaths.contains(candidatePath) {
                    return (
                        branch: explicitBranch,
                        path: candidatePath,
                        pathCollision: false,
                        branchCollision: branchCollides
                    )
                }
            }
            let fallbackPath = siblingPath(for: slug)
            return (
                branch: explicitBranch,
                path: fallbackPath,
                pathCollision: normExistingPaths.contains(fallbackPath),
                branchCollision: branchCollides
            )
        }

        if let explicitDestinationPath {
            let resolvedPath = normalizedExplicitDestination(explicitDestinationPath, repoRoot: normRepo)
            let pathCollides = normExistingPaths.contains(resolvedPath)
            for n in 1...99 {
                let suffix = (n == 1) ? defaultBranchSlug : "\(defaultBranchSlug)-\(n)"
                let candidateBranch = "wt/\(suffix)"
                if !existingBranches.contains(candidateBranch) {
                    return (
                        branch: candidateBranch,
                        path: resolvedPath,
                        pathCollision: pathCollides,
                        branchCollision: false
                    )
                }
            }
            let fallbackBranch = "wt/\(defaultBranchSlug)"
            return (
                branch: fallbackBranch,
                path: resolvedPath,
                pathCollision: pathCollides,
                branchCollision: existingBranches.contains(fallbackBranch)
            )
        }

        // Auto-proposal: find first n in 1...99 where neither branch nor path collides.
        for n in 1...99 {
            let suffix = (n == 1) ? defaultBranchSlug : "\(defaultBranchSlug)-\(n)"
            let candidateBranch = "wt/\(suffix)"
            let candidatePath = siblingPath(for: suffix)
            if !existingBranches.contains(candidateBranch) && !normExistingPaths.contains(candidatePath) {
                return (
                    branch: candidateBranch,
                    path: candidatePath,
                    pathCollision: false,
                    branchCollision: false
                )
            }
        }

        let fallbackBranch = "wt/\(defaultBranchSlug)"
        let fallbackPath = siblingPath(for: defaultBranchSlug)
        return (
            branch: fallbackBranch,
            path: fallbackPath,
            pathCollision: normExistingPaths.contains(fallbackPath),
            branchCollision: existingBranches.contains(fallbackBranch)
        )
    }

    /// Pure safety evaluator combining raw git facts into a `WorktreeInspection` with deterministic
    /// refusal precedence:
    ///   unbornHead > detachedHead > dirtyWorkingTree > invalidBranchName >
    ///   invalidDestinationPath > branchCollision > pathCollision.
    public static func evaluatePromotionSafety(
        repoRoot: String,
        currentBranch: String?,
        isDirty: Bool,
        isDetachedHead: Bool,
        isUnbornHead: Bool,
        isWorktree: Bool,
        existingPaths: Set<String>,
        existingBranches: Set<String>,
        preferredSlug: String? = nil,
        explicitBranch: String? = nil,
        explicitDestinationPath: String? = nil
    ) -> WorktreeInspection {
        let normRepo = normalizeStandardizedPath(repoRoot)
        let proposal = proposeSiblingWorktree(
            repoRoot: normRepo,
            currentBranch: currentBranch,
            existingPaths: existingPaths,
            existingBranches: existingBranches,
            preferredSlug: preferredSlug,
            explicitBranch: explicitBranch,
            explicitDestinationPath: explicitDestinationPath
        )

        let rawDestToValidate = explicitDestinationPath ?? proposal.path
        let refusal: (WorktreeRefusalReason, String)?

        if isUnbornHead {
            refusal = (
                .unbornHead,
                "Repository has no commits yet (unborn HEAD) — create an initial commit first."
            )
        } else if isDetachedHead {
            refusal = (
                .detachedHead,
                "Repository is in detached HEAD state — checkout a branch before promoting a worktree."
            )
        } else if isDirty {
            refusal = (
                .dirtyWorkingTree,
                "Dirty working tree — commit or stash uncommitted changes first."
            )
        } else if !validateGitBranchName(proposal.branch) {
            refusal = (
                .invalidBranchName,
                "Invalid git branch name '\(proposal.branch)'."
            )
        } else if !validateDestinationPath(rawDestToValidate, repoRoot: normRepo) {
            refusal = (
                .invalidDestinationPath,
                "Invalid destination path '\(rawDestToValidate)' (must be a safe sibling outside the repository)."
            )
        } else if proposal.branchCollision {
            refusal = (
                .branchCollision,
                "Branch '\(proposal.branch)' already exists."
            )
        } else if proposal.pathCollision {
            refusal = (
                .pathCollision,
                "Destination path '\(proposal.path)' already exists."
            )
        } else {
            refusal = nil
        }

        return WorktreeInspection(
            repoRoot: normRepo,
            currentBranch: currentBranch,
            isDirty: isDirty,
            isDetachedHead: isDetachedHead,
            isUnbornHead: isUnbornHead,
            isWorktree: isWorktree,
            proposedBranch: proposal.branch,
            proposedPath: proposal.path,
            pathCollision: proposal.pathCollision,
            branchCollision: proposal.branchCollision,
            refusalReason: refusal?.0,
            refusalDetail: refusal?.1
        )
    }

    /// Pure porcelain parser for `git worktree list --porcelain` (testable without spawning git).
    public static func parseWorktreeListPorcelain(_ output: String) -> [WorktreeListEntry] {
        var entries: [WorktreeListEntry] = []

        var currentPath: String?
        var currentHead: String?
        var currentBranch: String?
        var isDetached = false
        var isBare = false
        var isLocked = false

        func flush() {
            guard let path = currentPath else { return }
            entries.append(WorktreeListEntry(
                path: normalizeStandardizedPath(path),
                headSHA: currentHead,
                branch: (isDetached || isBare) ? nil : currentBranch,
                isDetached: isDetached,
                isBare: isBare,
                isLocked: isLocked,
                isMain: entries.isEmpty
            ))
            currentPath = nil
            currentHead = nil
            currentBranch = nil
            isDetached = false
            isBare = false
            isLocked = false
        }

        let normalized = output.replacingOccurrences(of: "\r\n", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.isEmpty {
                flush()
                continue
            }
            if line.hasPrefix("worktree ") {
                if currentPath != nil {
                    flush()
                }
                currentPath = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("HEAD ") {
                currentHead = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let rawRef = String(line.dropFirst("branch ".count))
                if rawRef.hasPrefix("refs/heads/") {
                    currentBranch = String(rawRef.dropFirst("refs/heads/".count))
                } else {
                    currentBranch = rawRef
                }
            } else if line == "detached" {
                isDetached = true
            } else if line == "bare" {
                isBare = true
            } else if line == "locked" || line.hasPrefix("locked ") {
                isLocked = true
            }
        }
        flush()

        return entries
    }

    internal static func normalizeStandardizedPath(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let standardized = URL(fileURLWithPath: raw).standardizedFileURL.path
        if standardized.count > 1 && standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    internal static func resolveDestinationPath(_ path: String, relativeToRepoRoot repoRoot: String) -> String {
        if path.hasPrefix("/") {
            return normalizeStandardizedPath(path)
        }
        let repoURL = URL(fileURLWithPath: normalizeStandardizedPath(repoRoot), isDirectory: true)
        return normalizeStandardizedPath(repoURL.appendingPathComponent(path).path)
    }

    private static func normalizedExplicitDestination(_ raw: String, repoRoot: String) -> String {
        if raw.isEmpty || raw.hasPrefix("-") {
            return raw
        }
        for scalar in raw.unicodeScalars {
            if scalar.value == 0 || scalar == "\n" || scalar == "\r" {
                return raw
            }
        }
        return resolveDestinationPath(raw, relativeToRepoRoot: repoRoot)
    }
}

