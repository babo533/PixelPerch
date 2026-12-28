import Foundation
import Testing
@testable import SessionDiscovery

#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

// MARK: - Helper for Real Temporary Git Repos

private func runGitCommand(_ args: [String], in dir: URL) throws -> String {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    proc.arguments = ["git", "-C", dir.path] + args
    var env = ProcessInfo.processInfo.environment
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["LC_ALL"] = "C"
    env["GIT_AUTHOR_NAME"] = "PixelPerch Test"
    env["GIT_AUTHOR_EMAIL"] = "test@pixelperch.local"
    env["GIT_COMMITTER_NAME"] = "PixelPerch Test"
    env["GIT_COMMITTER_EMAIL"] = "test@pixelperch.local"
    proc.environment = env

    let out = Pipe()
    let err = Pipe()
    proc.standardOutput = out
    proc.standardError = err
    try proc.run()
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        let msg = String(decoding: errData, as: UTF8.self)
        throw NSError(domain: "GitTestHelper", code: Int(proc.terminationStatus), userInfo: [
            NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) failed: \(msg)"
        ])
    }
    return String(decoding: outData, as: UTF8.self)
}

private func makeTempGitRepo(initialCommit: Bool = true, branch: String = "main") throws -> (sandbox: URL, repo: URL) {
    let sandbox = FileManager.default.temporaryDirectory
        .appendingPathComponent("pp-wt-test-\(UUID().uuidString)", isDirectory: true)
    let repo = sandbox.appendingPathComponent("my-app", isDirectory: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    _ = try runGitCommand(["init", "-b", branch], in: repo)
    _ = try runGitCommand(["config", "user.name", "PixelPerch Test"], in: repo)
    _ = try runGitCommand(["config", "user.email", "test@pixelperch.local"], in: repo)
    if initialCommit {
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "README.md"], in: repo)
        _ = try runGitCommand(["commit", "-m", "initial"], in: repo)
    }
    return (sandbox, repo)
}

// MARK: - Pure Safety & Deterministic Proposal Tests

@Test func sanitizeWorktreeSlugHandlesSpecialCharsUnicodeAndLength() {
    #expect(GitContext.sanitizeWorktreeSlug("feat/auth_v2") == "feat-auth-v2")
    #expect(GitContext.sanitizeWorktreeSlug("..//--My Repo!! 日本語") == "my-repo")
    #expect(GitContext.sanitizeWorktreeSlug("---...") == "work")
    #expect(GitContext.sanitizeWorktreeSlug("", fallback: "session") == "session")
    let longInput = String(repeating: "a", count: 39) + "--" + String(repeating: "b", count: 20)
    let slug = GitContext.sanitizeWorktreeSlug(longInput)
    #expect(slug.count <= 40)
    #expect(!slug.hasSuffix("-"))
    #expect(!slug.hasPrefix("-"))
}

@Test func validateGitBranchNameRejectsOptionInjectionAndInvalidRefs() {
    #expect(GitContext.validateGitBranchName("wt/feat-auth"))
    #expect(GitContext.validateGitBranchName("main"))
    #expect(GitContext.validateGitBranchName("release/v1.2_rc1"))

    let invalid = [
        "",
        "-evil",
        "--orphan",
        ".hidden",
        "foo/.hidden",
        "a..b",
        "a//b",
        "foo.lock",
        "wt/foo.lock",
        "has space",
        "has\nnewline",
        "has\ttab",
        "foo@{0}",
        "foo~1",
        "foo^2",
        "foo:bar",
        "foo?bar",
        "foo*bar",
        "foo[bar",
        "foo\\bar",
        "@",
        "/leading-slash",
        "trailing-slash/",
        "trailing-dot.",
        String(repeating: "x", count: 121)
    ]
    for candidate in invalid {
        #expect(!GitContext.validateGitBranchName(candidate), "Expected branch '\(candidate)' to be rejected")
    }
}

@Test func validateDestinationPathRejectsOptionInjectionAndNestedPaths() {
    let repoRoot = "/work/projects/my-app"
    #expect(GitContext.validateDestinationPath("/work/projects/my-app-wt-main", repoRoot: repoRoot))
    #expect(GitContext.validateDestinationPath("../my-app-wt-feat", repoRoot: repoRoot))

    let invalid = [
        "",
        "   ",
        "-dest",
        "--force",
        "/work/projects/-rf",
        "/work/projects/my-app",
        "/work/projects/my-app/",
        "/work/projects/my-app/nested",
        "./nested",
        "../my-app",
        "/",
        "/work/projects/bad\npath",
        "/work/projects/bad\0path"
    ]
    for candidate in invalid {
        #expect(!GitContext.validateDestinationPath(candidate, repoRoot: repoRoot), "Expected path '\(candidate)' to be rejected")
    }
}

@Test func proposeSiblingWorktreeDeterministicallyIncrementsAndPreservesExplicitOverrides() {
    let repo = "/work/PixelPerch"
    let first = GitContext.proposeSiblingWorktree(
        repoRoot: repo,
        currentBranch: "feat/login",
        existingPaths: [],
        existingBranches: ["main", "feat/login"]
    )
    #expect(first.branch == "wt/feat-login")
    #expect(first.path == "/work/pixelperch-wt-feat-login")
    #expect(!first.pathCollision)
    #expect(!first.branchCollision)

    // Path OR branch collision increments to -2, then -3.
    let second = GitContext.proposeSiblingWorktree(
        repoRoot: repo,
        currentBranch: "feat/login",
        existingPaths: ["/work/pixelperch-wt-feat-login"],
        existingBranches: ["wt/feat-login-2"]
    )
    #expect(second.branch == "wt/feat-login-3")
    #expect(second.path == "/work/pixelperch-wt-feat-login-3")
    #expect(!second.pathCollision)
    #expect(!second.branchCollision)

    // Explicit overrides NEVER silently rename; they report exact collisions.
    let explicit = GitContext.proposeSiblingWorktree(
        repoRoot: repo,
        currentBranch: "main",
        existingPaths: ["/work/custom-wt"],
        existingBranches: ["custom/branch"],
        explicitBranch: "custom/branch",
        explicitDestinationPath: "/work/custom-wt"
    )
    #expect(explicit.branch == "custom/branch")
    #expect(explicit.path == "/work/custom-wt")
    #expect(explicit.branchCollision)
    #expect(explicit.pathCollision)
}

@Test func evaluatePromotionSafetyFollowsStrictRefusalPrecedence() {
    let unborn = GitContext.evaluatePromotionSafety(
        repoRoot: "/work/repo",
        currentBranch: "main",
        isDirty: true,
        isDetachedHead: true,
        isUnbornHead: true,
        isWorktree: false,
        existingPaths: [],
        existingBranches: []
    )
    #expect(unborn.refusalReason == .unbornHead)
    #expect(!unborn.canPromote)

    let detached = GitContext.evaluatePromotionSafety(
        repoRoot: "/work/repo",
        currentBranch: nil,
        isDirty: true,
        isDetachedHead: true,
        isUnbornHead: false,
        isWorktree: false,
        existingPaths: [],
        existingBranches: []
    )
    #expect(detached.refusalReason == .detachedHead)

    let dirty = GitContext.evaluatePromotionSafety(
        repoRoot: "/work/repo",
        currentBranch: "main",
        isDirty: true,
        isDetachedHead: false,
        isUnbornHead: false,
        isWorktree: false,
        existingPaths: [],
        existingBranches: [],
        explicitBranch: "--bad"
    )
    #expect(dirty.refusalReason == .dirtyWorkingTree)

    let branchCollide = GitContext.evaluatePromotionSafety(
        repoRoot: "/work/repo",
        currentBranch: "main",
        isDirty: false,
        isDetachedHead: false,
        isUnbornHead: false,
        isWorktree: false,
        existingPaths: ["/work/other"],
        existingBranches: ["existing"],
        explicitBranch: "existing",
        explicitDestinationPath: "/work/other"
    )
    #expect(branchCollide.refusalReason == .branchCollision)
}

@Test func parseWorktreeListPorcelainParsesMainLockedDetachedAndBareEntries() {
    let sample = """
    worktree /work/app
    HEAD 1111111111111111111111111111111111111111
    branch refs/heads/main

    worktree /work/app-wt-merged
    HEAD 2222222222222222222222222222222222222222
    branch refs/heads/wt/merged

    worktree /work/app-wt-locked
    HEAD 3333333333333333333333333333333333333333
    branch refs/heads/wt/locked
    locked external drive

    worktree /work/app-wt-detached
    HEAD 4444444444444444444444444444444444444444
    detached

    worktree /work/app-bare
    bare
    """

    let entries = GitContext.parseWorktreeListPorcelain(sample)
    #expect(entries.count == 5)
    #expect(entries[0].isMain && entries[0].branch == "main" && !entries[0].isLocked)
    #expect(!entries[1].isMain && entries[1].branch == "wt/merged")
    #expect(!entries[2].isMain && entries[2].isLocked && entries[2].branch == "wt/locked")
    #expect(!entries[3].isMain && entries[3].isDetached && entries[3].branch == nil)
    #expect(!entries[4].isMain && entries[4].isBare && entries[4].branch == nil)
}

// MARK: - Real Temporary Git Repository Integration Tests

@Test func systemWorktreeManagerPromotesCleanRepoAndRefusesDirtyDetachedUnbornAndCollisions() throws {
    let (sandbox, repo) = try makeTempGitRepo(initialCommit: true, branch: "main")
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let manager = SystemWorktreeManager()

    // 1. Clean repo inspect & promote
    let cleanInspect = manager.inspect(path: repo.path)
    #expect(cleanInspect.canPromote)
    #expect(cleanInspect.currentBranch == "main")
    #expect(!cleanInspect.isDirty)
    #expect(cleanInspect.proposedBranch == "wt/main")
    #expect(cleanInspect.proposedPath.hasSuffix("/my-app-wt-main"))

    let promoteRes = manager.promote(path: repo.path)
    #expect(promoteRes.succeeded)
    let createdPath = try #require(promoteRes.createdPath)
    #expect(promoteRes.createdBranch == "wt/main")
    #expect(FileManager.default.fileExists(atPath: createdPath))

    // 2. Colliding explicit branch & colliding explicit destination path are refused
    let branchCol = manager.promote(path: repo.path, explicitBranch: "wt/main")
    #expect(!branchCol.succeeded)
    #expect(branchCol.refusalReason == .branchCollision)

    let pathCol = manager.promote(path: repo.path, explicitBranch: "wt/fresh", explicitDestinationPath: createdPath)
    #expect(!pathCol.succeeded)
    #expect(pathCol.refusalReason == .pathCollision)

    // 3. Option injection payloads refused with zero side effects
    let badBranch = manager.promote(path: repo.path, explicitBranch: "--orphan")
    #expect(!badBranch.succeeded)
    #expect(badBranch.refusalReason == .invalidBranchName)

    let badDest = manager.promote(path: repo.path, explicitDestinationPath: "-rf")
    #expect(!badDest.succeeded)
    #expect(badDest.refusalReason == .invalidDestinationPath)

    // 4. Dirty cases: untracked, unstaged, staged
    let untracked = repo.appendingPathComponent("untracked.txt")
    try "untracked".write(to: untracked, atomically: true, encoding: .utf8)
    let dirtyUntracked = manager.promote(path: repo.path)
    #expect(!dirtyUntracked.succeeded)
    #expect(dirtyUntracked.refusalReason == .dirtyWorkingTree)
    try FileManager.default.removeItem(at: untracked)

    try "modified\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    let dirtyUnstaged = manager.promote(path: repo.path)
    #expect(!dirtyUnstaged.succeeded)
    #expect(dirtyUnstaged.refusalReason == .dirtyWorkingTree)

    _ = try runGitCommand(["add", "README.md"], in: repo)
    let dirtyStaged = manager.promote(path: repo.path)
    #expect(!dirtyStaged.succeeded)
    #expect(dirtyStaged.refusalReason == .dirtyWorkingTree)

    _ = try runGitCommand(["reset", "--hard", "HEAD"], in: repo)

    // 5. Detached HEAD refused
    _ = try runGitCommand(["checkout", "--detach", "HEAD"], in: repo)
    let detachedRes = manager.promote(path: repo.path)
    #expect(!detachedRes.succeeded)
    #expect(detachedRes.refusalReason == .detachedHead)

    // 6. Unborn HEAD refused (fresh git init with zero commits)
    let (unbornSandbox, unbornRepo) = try makeTempGitRepo(initialCommit: false, branch: "main")
    defer { try? FileManager.default.removeItem(at: unbornSandbox) }
    let unbornRes = manager.promote(path: unbornRepo.path)
    #expect(!unbornRes.succeeded)
    #expect(unbornRes.refusalReason == .unbornHead)
}

@Test func systemWorktreeManagerPruneMergedDryRunAndApplyOnlyDeletesCleanMergedWorktrees() throws {
    let (sandbox, repo) = try makeTempGitRepo(initialCommit: true, branch: "main")
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let manager = SystemWorktreeManager()

    // Create 4 secondary worktrees:
    // (a) clean merged
    let cleanMergedPath = sandbox.appendingPathComponent("wt-clean-merged").path
    _ = try runGitCommand(["worktree", "add", "-b", "feat/clean-merged", "--", cleanMergedPath, "HEAD"], in: repo)

    // (b) dirty merged
    let dirtyMergedPath = sandbox.appendingPathComponent("wt-dirty-merged").path
    _ = try runGitCommand(["worktree", "add", "-b", "feat/dirty-merged", "--", dirtyMergedPath, "HEAD"], in: repo)
    try "wip\n".write(to: URL(fileURLWithPath: dirtyMergedPath).appendingPathComponent("wip.txt"), atomically: true, encoding: .utf8)

    // (c) clean unmerged (new commit not in main)
    let unmergedPath = sandbox.appendingPathComponent("wt-unmerged").path
    _ = try runGitCommand(["worktree", "add", "-b", "feat/unmerged", "--", unmergedPath, "HEAD"], in: repo)
    let unmergedURL = URL(fileURLWithPath: unmergedPath)
    try "feature\n".write(to: unmergedURL.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
    _ = try runGitCommand(["add", "feature.txt"], in: unmergedURL)
    _ = try runGitCommand(["commit", "-m", "unmerged feature"], in: unmergedURL)

    // (d) locked merged
    let lockedPath = sandbox.appendingPathComponent("wt-locked-merged").path
    _ = try runGitCommand(["worktree", "add", "-b", "feat/locked-merged", "--", lockedPath, "HEAD"], in: repo)
    _ = try runGitCommand(["worktree", "lock", "--", lockedPath], in: repo)

    // Dry run deletes NOTHING and marks ONLY clean-merged eligible.
    let dryResult = manager.pruneMerged(path: repo.path, baseBranch: "main", dryRun: true)
    #expect(dryResult.succeeded)
    #expect(dryResult.dryRun)
    #expect(dryResult.removedPaths.isEmpty)
    #expect(FileManager.default.fileExists(atPath: cleanMergedPath))
    #expect(FileManager.default.fileExists(atPath: dirtyMergedPath))
    #expect(FileManager.default.fileExists(atPath: unmergedPath))
    #expect(FileManager.default.fileExists(atPath: lockedPath))

    let eligible = dryResult.candidates.filter(\.eligibleForPrune)
    #expect(eligible.count == 1)
    #expect(eligible.first?.branch == "feat/clean-merged")

    let byBranch = Dictionary(uniqueKeysWithValues: dryResult.candidates.compactMap { c in
        c.branch.map { ($0, c) }
    })
    #expect(byBranch["main"]?.refusalReason == .mainWorktreeProtected)
    #expect(byBranch["feat/dirty-merged"]?.refusalReason == .dirtyWorkingTree)
    #expect(byBranch["feat/unmerged"]?.refusalReason == .unmergedBranch)
    #expect(byBranch["feat/locked-merged"]?.refusalReason == .lockedWorktree)

    // Option injection on --base rejected before git.
    let badBase = manager.pruneMerged(path: repo.path, baseBranch: "--all", dryRun: true)
    #expect(!badBase.succeeded)
    #expect(badBase.refusalReason == .invalidBranchName)

    // Apply deletes ONLY clean-merged, leaving main, dirty, unmerged, and locked intact AND preserving branch refs.
    let applyResult = manager.pruneMerged(path: repo.path, baseBranch: "main", dryRun: false)
    #expect(applyResult.succeeded)
    #expect(!applyResult.dryRun)
    #expect(applyResult.removedPaths.count == 1)
    #expect(!FileManager.default.fileExists(atPath: cleanMergedPath))
    #expect(FileManager.default.fileExists(atPath: repo.path))
    #expect(FileManager.default.fileExists(atPath: dirtyMergedPath))
    #expect(FileManager.default.fileExists(atPath: unmergedPath))
    #expect(FileManager.default.fileExists(atPath: lockedPath))

    // Verify branch ref was NOT deleted (commits/refs stay recoverable).
    let branches = try runGitCommand(["for-each-ref", "--format=%(refname:short)", "refs/heads"], in: repo)
    #expect(branches.contains("feat/clean-merged"))
}

@Test func systemWorktreeManagerPruneMergedHandlesNestedWorktreeUnderClaudeWorktrees() throws {
    let (sandbox, repo) = try makeTempGitRepo(initialCommit: true, branch: "main")
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let manager = SystemWorktreeManager()

    // Ensure `.claude/` is ignored so creating a nested worktree under `.claude/worktrees/` keeps main clean.
    try ".claude/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
    _ = try runGitCommand(["add", ".gitignore"], in: repo)
    _ = try runGitCommand(["commit", "-m", "ignore .claude"], in: repo)

    let claudeWtDir = repo.appendingPathComponent(".claude/worktrees", isDirectory: true)
    try FileManager.default.createDirectory(at: claudeWtDir, withIntermediateDirectories: true)
    let nestedPath = claudeWtDir.appendingPathComponent("merged-nested").path
    _ = try runGitCommand(["worktree", "add", "-b", "wt/nested-merged", "--", nestedPath, "HEAD"], in: repo)

    let dryRun = manager.pruneMerged(path: repo.path, baseBranch: "main", dryRun: true)
    #expect(dryRun.succeeded)
    let eligibleDry = dryRun.candidates.filter(\.eligibleForPrune)
    #expect(eligibleDry.count == 1)
    #expect(eligibleDry.first?.branch == "wt/nested-merged")
    #expect(FileManager.default.fileExists(atPath: nestedPath))

    let applied = manager.pruneMerged(path: repo.path, baseBranch: "main", dryRun: false)
    #expect(applied.succeeded)
    #expect(applied.removedPaths.count == 1)
    #expect(!FileManager.default.fileExists(atPath: nestedPath))
    #expect(FileManager.default.fileExists(atPath: repo.path))
}

@Test func systemWorktreeManagerResolvesSymlinkAncestorsForExplicitDestinationPath() throws {
    let (sandbox, repo) = try makeTempGitRepo(initialCommit: true, branch: "main")
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let manager = SystemWorktreeManager()

    // 1. Symlink pointing directly to repoRoot must NOT bypass nested-path refusal.
    let linkToRepo = sandbox.appendingPathComponent("link-to-repo")
    try FileManager.default.createSymbolicLink(at: linkToRepo, withDestinationURL: repo)
    let nestedViaSymlink = linkToRepo.appendingPathComponent("sneaky-nested").path
    let nestedInspect = manager.inspect(
        path: repo.path,
        explicitBranch: "wt/sneaky",
        explicitDestinationPath: nestedViaSymlink
    )
    #expect(!nestedInspect.canPromote)
    #expect(nestedInspect.refusalReason == .invalidDestinationPath)

    let nestedPromote = manager.promote(
        path: repo.path,
        explicitBranch: "wt/sneaky",
        explicitDestinationPath: nestedViaSymlink
    )
    #expect(!nestedPromote.succeeded)
    #expect(nestedPromote.refusalReason == .invalidDestinationPath)
    #expect(!FileManager.default.fileExists(atPath: nestedViaSymlink))

    // 2. Symlink pointing to a valid sibling parent directory resolves canonically and promotes cleanly.
    let realParent = sandbox.appendingPathComponent("real-sibling-parent", isDirectory: true)
    try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
    let linkToParent = sandbox.appendingPathComponent("symlink-parent")
    try FileManager.default.createSymbolicLink(at: linkToParent, withDestinationURL: realParent)

    let validViaSymlink = linkToParent.appendingPathComponent("clean-wt").path
    let promoteRes = manager.promote(
        path: repo.path,
        explicitBranch: "wt/via-symlink",
        explicitDestinationPath: validViaSymlink
    )
    #expect(promoteRes.succeeded)
    let createdPath = try #require(promoteRes.createdPath)
    #expect(FileManager.default.fileExists(atPath: createdPath))
    #expect(createdPath == GitContext.normalizeStandardizedPath(
        realParent.resolvingSymlinksInPath().appendingPathComponent("clean-wt").path
    ))
}

