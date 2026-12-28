import Foundation

#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

/// Subprocess-backed local Git worktree inspector, promoter, and merged-worktree cleaner.
/// Strictly zero-shell, zero-network, option-injection guarded, and never force-deletes.
public protocol GitWorktreeManaging: Sendable {
    func inspect(
        path: String,
        explicitBranch: String?,
        explicitDestinationPath: String?
    ) -> WorktreeInspection

    func promote(
        path: String,
        explicitBranch: String?,
        explicitDestinationPath: String?
    ) -> WorktreeOperationResult

    func pruneMerged(
        path: String,
        baseBranch: String?,
        dryRun: Bool
    ) -> WorktreeOperationResult
}

public struct SystemWorktreeManager: GitWorktreeManaging, Sendable {
    public let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 5.0) {
        self.timeoutSeconds = max(0.5, timeoutSeconds)
    }

    public func inspect(
        path: String,
        explicitBranch: String? = nil,
        explicitDestinationPath: String? = nil
    ) -> WorktreeInspection {
        // Guard against leading '-' option injection BEFORE spawning git.
        if let explicitBranch, explicitBranch.hasPrefix("-") {
            return WorktreeInspection(
                repoRoot: path,
                currentBranch: nil,
                isDirty: false,
                isDetachedHead: false,
                isUnbornHead: false,
                isWorktree: false,
                proposedBranch: explicitBranch,
                proposedPath: explicitDestinationPath ?? "",
                pathCollision: false,
                branchCollision: false,
                refusalReason: .invalidBranchName,
                refusalDetail: "Branch name '\(explicitBranch)' cannot start with '-'."
            )
        }
        if let explicitDestinationPath, explicitDestinationPath.hasPrefix("-") {
            return WorktreeInspection(
                repoRoot: path,
                currentBranch: nil,
                isDirty: false,
                isDetachedHead: false,
                isUnbornHead: false,
                isWorktree: false,
                proposedBranch: explicitBranch ?? "",
                proposedPath: explicitDestinationPath,
                pathCollision: false,
                branchCollision: false,
                refusalReason: .invalidDestinationPath,
                refusalDetail: "Destination path '\(explicitDestinationPath)' cannot start with '-'."
            )
        }

        guard let canonicalDir = canonicalExistingDirectory(path) else {
            return notAGitRepoInspection(path: path, detail: "Path '\(path)' is not an existing directory.")
        }

        let topLevel = runGit(in: canonicalDir, arguments: ["rev-parse", "--show-toplevel"], readOnly: true)
        guard topLevel.exitCode == 0 else {
            let detail = topLevel.timedOut
                ? "git rev-parse timed out."
                : "Directory '\(canonicalDir)' is not inside a Git repository."
            return notAGitRepoInspection(
                path: canonicalDir,
                reason: topLevel.timedOut ? .gitCommandFailed : .notAGitRepository,
                detail: detail
            )
        }

        let repoRoot = GitContext.normalizeStandardizedPath(
            topLevel.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !repoRoot.isEmpty else {
            return notAGitRepoInspection(path: canonicalDir, detail: "Could not resolve Git repository root.")
        }

        let isWorktree = detectIsWorktree(repoRoot: repoRoot)

        let headVerify = runGit(in: repoRoot, arguments: ["rev-parse", "--verify", "--quiet", "HEAD"], readOnly: true)
        if headVerify.timedOut {
            return failedInspection(repoRoot: repoRoot, isWorktree: isWorktree, detail: "git rev-parse HEAD timed out.")
        }
        let isUnbornHead = (headVerify.exitCode != 0)

        let symRef = runGit(in: repoRoot, arguments: ["symbolic-ref", "--quiet", "--short", "HEAD"], readOnly: true)
        if symRef.timedOut {
            return failedInspection(repoRoot: repoRoot, isWorktree: isWorktree, detail: "git symbolic-ref HEAD timed out.")
        }
        let currentBranch: String?
        let isDetachedHead: Bool
        if symRef.exitCode == 0 {
            let rawBranch = symRef.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            currentBranch = rawBranch.isEmpty ? nil : rawBranch
            isDetachedHead = false
        } else {
            currentBranch = nil
            isDetachedHead = !isUnbornHead
        }

        let statusOut = runGit(in: repoRoot, arguments: ["status", "--porcelain=v1", "--untracked-files=all"], readOnly: true)
        guard statusOut.exitCode == 0, !statusOut.timedOut else {
            return failedInspection(repoRoot: repoRoot, isWorktree: isWorktree, detail: "git status failed.")
        }
        let isDirty = !statusOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let branchesOut = runGit(in: repoRoot, arguments: ["for-each-ref", "--format=%(refname:short)", "refs/heads"], readOnly: true)
        guard branchesOut.exitCode == 0, !branchesOut.timedOut else {
            return failedInspection(repoRoot: repoRoot, isWorktree: isWorktree, detail: "git for-each-ref failed.")
        }
        let existingBranches = Set(
            branchesOut.stdout
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        var existingPaths = Set<String>()
        let wtListOut = runGit(in: repoRoot, arguments: ["worktree", "list", "--porcelain"], readOnly: true)
        if wtListOut.exitCode == 0, !wtListOut.timedOut {
            for entry in GitContext.parseWorktreeListPorcelain(wtListOut.stdout) {
                existingPaths.insert(entry.path)
            }
        }

        // Include existing sibling filesystem entries so auto-proposal skips occupied directories/files.
        let parentDir = GitContext.normalizeStandardizedPath(
            URL(fileURLWithPath: repoRoot, isDirectory: true).deletingLastPathComponent().path
        )
        if let siblingNames = try? FileManager.default.contentsOfDirectory(atPath: parentDir) {
            for name in siblingNames {
                let full = parentDir == "/" ? "/\(name)" : "\(parentDir)/\(name)"
                existingPaths.insert(GitContext.normalizeStandardizedPath(full))
            }
        }

        // Resolve symlinks on the nearest existing ancestor of explicitDestinationPath so
        // symlinked paths (e.g. /tmp -> /private/tmp or symlinks into repoRoot) cannot bypass
        // nested-path or collision checks.
        let resolvedExplicitDest: String?
        if let explicitDestinationPath {
            if let symlinkResolved = resolveDestinationPathResolvingSymlinks(
                explicitDestinationPath,
                relativeToRepoRoot: repoRoot
            ) {
                resolvedExplicitDest = symlinkResolved
                if pathExistsOnDisk(symlinkResolved) {
                    existingPaths.insert(symlinkResolved)
                }
            } else {
                resolvedExplicitDest = explicitDestinationPath
            }
        } else {
            resolvedExplicitDest = nil
        }

        return GitContext.evaluatePromotionSafety(
            repoRoot: repoRoot,
            currentBranch: currentBranch,
            isDirty: isDirty,
            isDetachedHead: isDetachedHead,
            isUnbornHead: isUnbornHead,
            isWorktree: isWorktree,
            existingPaths: existingPaths,
            existingBranches: existingBranches,
            preferredSlug: nil,
            explicitBranch: explicitBranch,
            explicitDestinationPath: resolvedExplicitDest
        )
    }

    public func promote(
        path: String,
        explicitBranch: String? = nil,
        explicitDestinationPath: String? = nil
    ) -> WorktreeOperationResult {
        let inspection = inspect(
            path: path,
            explicitBranch: explicitBranch,
            explicitDestinationPath: explicitDestinationPath
        )

        guard inspection.canPromote else {
            return WorktreeOperationResult(
                operation: "promote",
                succeeded: false,
                dryRun: false,
                inspection: inspection,
                refusalReason: inspection.refusalReason,
                message: inspection.refusalDetail ?? "Refused to promote worktree."
            )
        }

        // Defense-in-depth validation before spawning mutating git command.
        guard GitContext.validateGitBranchName(inspection.proposedBranch),
              !inspection.proposedBranch.hasPrefix("-") else {
            return WorktreeOperationResult(
                operation: "promote",
                succeeded: false,
                dryRun: false,
                inspection: inspection,
                refusalReason: .invalidBranchName,
                message: "Invalid git branch name '\(inspection.proposedBranch)'."
            )
        }
        guard GitContext.validateDestinationPath(inspection.proposedPath, repoRoot: inspection.repoRoot),
              !inspection.proposedPath.hasPrefix("-") else {
            return WorktreeOperationResult(
                operation: "promote",
                succeeded: false,
                dryRun: false,
                inspection: inspection,
                refusalReason: .invalidDestinationPath,
                message: "Invalid destination path '\(inspection.proposedPath)'."
            )
        }

        let addResult = runGit(
            in: inspection.repoRoot,
            arguments: [
                "worktree", "add",
                "-b", inspection.proposedBranch,
                "--",
                inspection.proposedPath,
                "HEAD"
            ],
            readOnly: false
        )

        guard addResult.exitCode == 0, !addResult.timedOut else {
            let detail = [addResult.stderr, addResult.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "exit code \(addResult.exitCode)"
            return WorktreeOperationResult(
                operation: "promote",
                succeeded: false,
                dryRun: false,
                inspection: inspection,
                refusalReason: .gitCommandFailed,
                message: "git worktree add failed: \(detail)"
            )
        }

        return WorktreeOperationResult(
            operation: "promote",
            succeeded: true,
            dryRun: false,
            createdPath: inspection.proposedPath,
            createdBranch: inspection.proposedBranch,
            inspection: inspection,
            message: "Created worktree at \(inspection.proposedPath) on branch \(inspection.proposedBranch)."
        )
    }

    public func pruneMerged(
        path: String,
        baseBranch: String? = nil,
        dryRun: Bool = true
    ) -> WorktreeOperationResult {
        // Guard against leading '-' option injection BEFORE spawning git.
        if let baseBranch {
            if baseBranch.hasPrefix("-") || !GitContext.validateGitBranchName(baseBranch) {
                return WorktreeOperationResult(
                    operation: "prune-merged",
                    succeeded: false,
                    dryRun: dryRun,
                    refusalReason: .invalidBranchName,
                    message: "Invalid base branch name '\(baseBranch)'."
                )
            }
        }

        guard let canonicalDir = canonicalExistingDirectory(path) else {
            return WorktreeOperationResult(
                operation: "prune-merged",
                succeeded: false,
                dryRun: dryRun,
                refusalReason: .notAGitRepository,
                message: "Path '\(path)' is not an existing directory."
            )
        }

        let topLevel = runGit(in: canonicalDir, arguments: ["rev-parse", "--show-toplevel"], readOnly: true)
        guard topLevel.exitCode == 0, !topLevel.timedOut else {
            return WorktreeOperationResult(
                operation: "prune-merged",
                succeeded: false,
                dryRun: dryRun,
                refusalReason: topLevel.timedOut ? .gitCommandFailed : .notAGitRepository,
                message: topLevel.timedOut ? "git rev-parse timed out." : "Directory '\(canonicalDir)' is not inside a Git repository."
            )
        }
        let repoRoot = GitContext.normalizeStandardizedPath(
            topLevel.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        let branchesOut = runGit(in: repoRoot, arguments: ["for-each-ref", "--format=%(refname:short)", "refs/heads"], readOnly: true)
        guard branchesOut.exitCode == 0, !branchesOut.timedOut else {
            return WorktreeOperationResult(
                operation: "prune-merged",
                succeeded: false,
                dryRun: dryRun,
                refusalReason: .gitCommandFailed,
                message: "Failed to list local Git branches."
            )
        }
        let localBranches = Set(
            branchesOut.stdout
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        let wtListOut = runGit(in: repoRoot, arguments: ["worktree", "list", "--porcelain"], readOnly: true)
        guard wtListOut.exitCode == 0, !wtListOut.timedOut else {
            return WorktreeOperationResult(
                operation: "prune-merged",
                succeeded: false,
                dryRun: dryRun,
                refusalReason: .gitCommandFailed,
                message: "Failed to list Git worktrees."
            )
        }
        let entries = GitContext.parseWorktreeListPorcelain(wtListOut.stdout)
        let mainWorktreePath = entries.first(where: { $0.isMain })?.path ?? repoRoot

        let resolvedBaseBranch: String
        if let explicitBase = baseBranch {
            guard localBranches.contains(explicitBase) else {
                return WorktreeOperationResult(
                    operation: "prune-merged",
                    succeeded: false,
                    dryRun: dryRun,
                    refusalReason: .baseBranchNotFound,
                    message: "Base branch '\(explicitBase)' does not exist locally."
                )
            }
            resolvedBaseBranch = explicitBase
        } else if localBranches.contains("main") {
            resolvedBaseBranch = "main"
        } else if localBranches.contains("master") {
            resolvedBaseBranch = "master"
        } else if let mainBranch = entries.first(where: { $0.isMain })?.branch,
                  localBranches.contains(mainBranch) {
            resolvedBaseBranch = mainBranch
        } else {
            return WorktreeOperationResult(
                operation: "prune-merged",
                succeeded: false,
                dryRun: dryRun,
                refusalReason: .baseBranchNotFound,
                message: "Could not detect a local base branch (checked main, master, and main worktree HEAD). Pass --base <branch>."
            )
        }

        var candidates: [MergedWorktreeCandidate] = []
        for entry in entries {
            let isDirty: Bool
            if entry.isBare {
                isDirty = false
            } else if let wtDir = canonicalExistingDirectory(entry.path) {
                let st = runGit(in: wtDir, arguments: ["status", "--porcelain=v1", "--untracked-files=all"], readOnly: true)
                if st.exitCode == 0 && !st.timedOut {
                    isDirty = !st.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } else {
                    // Fail closed if status cannot be verified.
                    isDirty = true
                }
            } else {
                // Missing directory on disk: fail closed rather than blindly removing.
                isDirty = true
            }

            let isMerged: Bool
            if let branch = entry.branch,
               !entry.isDetached,
               !entry.isBare,
               GitContext.validateGitBranchName(branch),
               localBranches.contains(branch) {
                let mb = runGit(
                    in: mainWorktreePath,
                    arguments: [
                        "merge-base", "--is-ancestor",
                        "refs/heads/\(branch)",
                        "refs/heads/\(resolvedBaseBranch)"
                    ],
                    readOnly: true
                )
                isMerged = (mb.exitCode == 0 && !mb.timedOut)
            } else {
                isMerged = false
            }

            let refusal: (WorktreeRefusalReason, String)?
            if entry.isMain || entry.isBare {
                refusal = (.mainWorktreeProtected, "Main worktree is protected.")
            } else if entry.isLocked {
                refusal = (.lockedWorktree, "Worktree is locked.")
            } else if entry.isDetached || entry.branch == nil {
                refusal = (.detachedHead, "Worktree is in detached HEAD state.")
            } else if entry.branch == resolvedBaseBranch {
                refusal = (.mainWorktreeProtected, "Base branch '\(resolvedBaseBranch)' checkout is protected.")
            } else if isDirty {
                refusal = (.dirtyWorkingTree, "Worktree has uncommitted or untracked changes.")
            } else if !isMerged {
                refusal = (.unmergedBranch, "Branch '\(entry.branch!)' is not merged into '\(resolvedBaseBranch)'.")
            } else {
                refusal = nil
            }

            candidates.append(MergedWorktreeCandidate(
                path: entry.path,
                branch: entry.branch,
                headSHA: entry.headSHA,
                baseBranch: resolvedBaseBranch,
                isDirty: isDirty,
                isMainWorktree: entry.isMain,
                isDetachedHead: entry.isDetached,
                isLocked: entry.isLocked,
                isMergedIntoBase: isMerged,
                eligibleForPrune: refusal == nil,
                refusalReason: refusal?.0,
                refusalDetail: refusal?.1
            ))
        }

        let eligible = candidates.filter(\.eligibleForPrune)

        if dryRun {
            let msg: String
            if eligible.isEmpty {
                msg = "Dry run: no merged clean worktrees eligible for removal (base: \(resolvedBaseBranch))."
            } else {
                msg = "Dry run: \(eligible.count) merged clean worktree(s) eligible for removal (base: \(resolvedBaseBranch)). Run with --apply to remove \(eligible.count) merged clean worktree(s)."
            }
            return WorktreeOperationResult(
                operation: "prune-merged",
                succeeded: true,
                dryRun: true,
                removedPaths: [],
                candidates: candidates,
                message: msg
            )
        }

        var removedPaths: [String] = []
        var failureMessages: [String] = []

        for candidate in eligible {
            let normalizedCandidatePath = GitContext.normalizeStandardizedPath(candidate.path)
            let hasControlChars = candidate.path.unicodeScalars.contains { $0.value == 0 || $0 == "\n" || $0 == "\r" }
            guard !candidate.path.isEmpty,
                  !candidate.path.hasPrefix("-"),
                  !hasControlChars,
                  normalizedCandidatePath != mainWorktreePath,
                  normalizedCandidatePath != "/" else {
                failureMessages.append("Skipped unsafe path '\(candidate.path)'.")
                continue
            }
            // NEVER pass --force / -f; NEVER delete git branches.
            let removeRes = runGit(
                in: mainWorktreePath,
                arguments: ["worktree", "remove", "--", candidate.path],
                readOnly: false
            )
            if removeRes.exitCode == 0 && !removeRes.timedOut {
                removedPaths.append(candidate.path)
            } else {
                let errText = [removeRes.stderr, removeRes.stdout]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty } ?? "exit code \(removeRes.exitCode)"
                failureMessages.append("Failed to remove '\(candidate.path)': \(errText)")
            }
        }

        if !failureMessages.isEmpty {
            return WorktreeOperationResult(
                operation: "prune-merged",
                succeeded: false,
                dryRun: false,
                removedPaths: removedPaths,
                candidates: candidates,
                refusalReason: .gitCommandFailed,
                message: failureMessages.joined(separator: " ")
            )
        }

        let summary = removedPaths.isEmpty
            ? "No merged clean worktrees were removed (base: \(resolvedBaseBranch))."
            : "Removed \(removedPaths.count) merged clean worktree(s) (base: \(resolvedBaseBranch); branches preserved)."
        return WorktreeOperationResult(
            operation: "prune-merged",
            succeeded: true,
            dryRun: false,
            removedPaths: removedPaths,
            candidates: candidates,
            message: summary
        )
    }

    // MARK: - Helpers

    private struct GitCommandOutput: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
    }

    private func canonicalExistingDirectory(_ path: String) -> String? {
        guard !path.isEmpty, !path.hasPrefix("-") else { return nil }
        for scalar in path.unicodeScalars where scalar.value == 0 || scalar == "\n" || scalar == "\r" {
            return nil
        }
        let expanded = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        var isDir = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: expanded.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return GitContext.normalizeStandardizedPath(expanded.path)
    }

    private func pathExistsOnDisk(_ path: String) -> Bool {
        if FileManager.default.fileExists(atPath: path) {
            return true
        }
        return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    /// Resolves symlinks on the nearest existing ancestor of `rawPath` and re-appends any
    /// non-existent tail components so symlinked paths (e.g. macOS `/tmp -> /private/tmp`
    /// or symlinks pointing inside `repoRoot`) are evaluated canonically.
    private func resolveDestinationPathResolvingSymlinks(
        _ rawPath: String,
        relativeToRepoRoot repoRoot: String
    ) -> String? {
        guard !rawPath.isEmpty, !rawPath.hasPrefix("-") else { return nil }
        for scalar in rawPath.unicodeScalars where scalar.value == 0 || scalar == "\n" || scalar == "\r" {
            return nil
        }
        let rawTrimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty, !rawTrimmed.hasPrefix("-") else { return nil }
        let rawComponents = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        if let rawLast = rawComponents.last, rawLast.hasPrefix("-") {
            return nil
        }

        let candidate = GitContext.resolveDestinationPath(rawPath, relativeToRepoRoot: repoRoot)
        var probe = URL(fileURLWithPath: candidate)
        var tailComponents: [String] = []

        while !pathExistsOnDisk(probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path || probe.path == "/" {
                break
            }
            tailComponents.append(probe.lastPathComponent)
            probe = parent
        }

        var resolved = probe.resolvingSymlinksInPath().standardizedFileURL
        for component in tailComponents.reversed() {
            resolved = resolved.appendingPathComponent(component)
        }
        return GitContext.normalizeStandardizedPath(resolved.path)
    }

    private func detectIsWorktree(repoRoot: String) -> Bool {
        let dotGitPath = URL(fileURLWithPath: repoRoot, isDirectory: true)
            .appendingPathComponent(".git").path
        var isDir = ObjCBool(false)
        if FileManager.default.fileExists(atPath: dotGitPath, isDirectory: &isDir) {
            return !isDir.boolValue
        }
        return false
    }

    private func notAGitRepoInspection(
        path: String,
        reason: WorktreeRefusalReason = .notAGitRepository,
        detail: String
    ) -> WorktreeInspection {
        WorktreeInspection(
            repoRoot: path,
            currentBranch: nil,
            isDirty: false,
            isDetachedHead: false,
            isUnbornHead: false,
            isWorktree: false,
            proposedBranch: "",
            proposedPath: "",
            pathCollision: false,
            branchCollision: false,
            refusalReason: reason,
            refusalDetail: detail
        )
    }

    private func failedInspection(repoRoot: String, isWorktree: Bool, detail: String) -> WorktreeInspection {
        WorktreeInspection(
            repoRoot: repoRoot,
            currentBranch: nil,
            isDirty: false,
            isDetachedHead: false,
            isUnbornHead: false,
            isWorktree: isWorktree,
            proposedBranch: "",
            proposedPath: "",
            pathCollision: false,
            branchCollision: false,
            refusalReason: .gitCommandFailed,
            refusalDetail: detail
        )
    }

    private func runGit(in directory: String, arguments: [String], readOnly: Bool) -> GitCommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory] + arguments

        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        if readOnly {
            env["GIT_OPTIONAL_LOCKS"] = "0"
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return GitCommandOutput(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)
        }

        // Drain stdout and stderr concurrently BEFORE waitUntilExit() to prevent 64 KiB OS pipe deadlocks.
        final class PipeDrainBox: @unchecked Sendable {
            let handle: FileHandle
            private let lock = NSLock()
            private var storage = Data()

            init(handle: FileHandle) { self.handle = handle }

            func set(_ data: Data) {
                lock.lock()
                storage = data
                lock.unlock()
            }

            func get() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }

        let outBox = PipeDrainBox(handle: stdoutPipe.fileHandleForReading)
        let errBox = PipeDrainBox(handle: stderrPipe.fileHandleForReading)
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(outBox.handle.readDataToEndOfFile())
            try? outBox.handle.close()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errBox.handle.readDataToEndOfFile())
            try? errBox.handle.close()
            group.leave()
        }

        let waitStatus = group.wait(timeout: .now() + timeoutSeconds)
        if waitStatus == .timedOut {
            if process.isRunning {
                process.terminate()
            }
            let graceStatus = group.wait(timeout: .now() + 0.5)
            if graceStatus == .timedOut, process.isRunning {
                #if canImport(Darwin)
                Darwin.kill(process.processIdentifier, SIGKILL)
                #elseif os(Linux)
                Glibc.kill(process.processIdentifier, SIGKILL)
                #endif
                _ = group.wait(timeout: .now() + 0.5)
            }
            if !process.isRunning {
                process.waitUntilExit()
            }
            return GitCommandOutput(
                exitCode: -1,
                stdout: "",
                stderr: "git command timed out after \(String(format: "%.1f", timeoutSeconds))s.",
                timedOut: true
            )
        }

        process.waitUntilExit()
        return GitCommandOutput(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBox.get(), as: UTF8.self),
            stderr: String(decoding: errBox.get(), as: UTF8.self),
            timedOut: false
        )
    }
}
