import AgentAdapters
import Foundation
import PerchCLI
import SessionCore
import SessionDiscovery
import Testing

private struct EmptyProcesses: ProcessProvider {
    func snapshot() throws -> [LocalProcess] { [] }
}

private func makeCLI(dataDir: URL) -> (PerchCLI, LocalEventJournal) {
    let journal = LocalEventJournal(directoryURL: dataDir)
    let cli = PerchCLI(
        discovery: SessionDiscovery(provider: EmptyProcesses()),
        configManager: HookConfigManager(homeDirectory: dataDir, environment: [:], helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        environment: ["NO_COLOR": "1"]
    )
    return (cli, journal)
}

private func runGit(_ args: [String], in dir: URL) throws {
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
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    try proc.run()
    _ = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        throw NSError(domain: "CLIGitHelper", code: Int(proc.terminationStatus))
    }
}

private func makeCLITempGitRepo(initialCommit: Bool = true) throws -> (sandbox: URL, repo: URL) {
    let sandbox = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-cli-wt-\(UUID().uuidString)", isDirectory: true)
    let repo = sandbox.appendingPathComponent("demo-repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    try runGit(["init", "-b", "main"], in: repo)
    try runGit(["config", "user.name", "PixelPerch Test"], in: repo)
    try runGit(["config", "user.email", "test@pixelperch.local"], in: repo)
    if initialCommit {
        try "init\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "README.md"], in: repo)
        try runGit(["commit", "-m", "init"], in: repo)
    }
    return (sandbox, repo)
}

// MARK: - TKT-021 CLI Tests

@Test func cliWorktreeInspectPromoteAndOptionInjectionSafety() async throws {
    let dataDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-cli-wt-data-\(UUID().uuidString)", isDirectory: true)
    let (sandbox, repo) = try makeCLITempGitRepo(initialCommit: true)
    defer {
        try? FileManager.default.removeItem(at: dataDir)
        try? FileManager.default.removeItem(at: sandbox)
    }
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    let (cli, _) = makeCLI(dataDir: dataDir)

    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    // 1. Clean inspect --json -> exit 0, canPromote == true
    let inspectRes = await cli.run(arguments: ["worktree", "inspect", repo.path, "--json"])
    #expect(inspectRes.exitCode == 0)
    #expect(inspectRes.stdout.contains("\"canPromote\" : true"))
    let inspected = try decoder.decode(WorktreeInspection.self, from: Data(inspectRes.stdout.utf8))
    #expect(inspected.canPromote)
    #expect(inspected.proposedBranch == "wt/main")

    // 2. Clean promote --json -> exit 0, creates sibling directory & branch
    let promoteRes = await cli.run(arguments: ["worktree", "promote", repo.path, "--json"])
    #expect(promoteRes.exitCode == 0)
    let promoted = try decoder.decode(WorktreeOperationResult.self, from: Data(promoteRes.stdout.utf8))
    #expect(promoted.succeeded)
    let createdPath = try #require(promoted.createdPath)
    #expect(FileManager.default.fileExists(atPath: createdPath))

    // 3. Option-injection payloads refused with exit 2 and zero side effects
    let injBranch = await cli.run(arguments: ["worktree", "promote", repo.path, "--branch", "--orphan", "--json"])
    #expect(injBranch.exitCode == 2)
    #expect(injBranch.stdout.contains("invalid-branch-name"))

    let injDest = await cli.run(arguments: ["worktree", "promote", repo.path, "--dest", "-rf", "--json"])
    #expect(injDest.exitCode == 2)
    #expect(injDest.stdout.contains("invalid-destination-path"))

    let injBase = await cli.run(arguments: ["worktree", "prune-merged", repo.path, "--base", "--all", "--json"])
    #expect(injBase.exitCode == 2)
    #expect(injBase.stdout.contains("invalid-branch-name"))

    // 4. Dirty repo refused with exit 2
    let dirtyFile = repo.appendingPathComponent("dirty.txt")
    try "dirty\n".write(to: dirtyFile, atomically: true, encoding: .utf8)
    let dirtyPromote = await cli.run(arguments: ["worktree", "promote", repo.path, "--json"])
    #expect(dirtyPromote.exitCode == 2)
    #expect(dirtyPromote.stdout.contains("dirty-working-tree"))

    // Inspect on dirty repo still exits 0 and reports refusal truthfully
    let dirtyInspect = await cli.run(arguments: ["worktree", "inspect", repo.path, "--json"])
    #expect(dirtyInspect.exitCode == 0)
    #expect(dirtyInspect.stdout.contains("dirty-working-tree"))
    try FileManager.default.removeItem(at: dirtyFile)

    // 5. Non-git directory exits 2
    let nonGitInspect = await cli.run(arguments: ["worktree", "inspect", dataDir.path])
    #expect(nonGitInspect.exitCode == 2)
}

@Test func cliWorktreePruneMergedDryRunDefaultConflictAndApply() async throws {
    let dataDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-cli-prune-data-\(UUID().uuidString)", isDirectory: true)
    let (sandbox, repo) = try makeCLITempGitRepo(initialCommit: true)
    defer {
        try? FileManager.default.removeItem(at: dataDir)
        try? FileManager.default.removeItem(at: sandbox)
    }
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    let (cli, _) = makeCLI(dataDir: dataDir)

    let cleanMerged = sandbox.appendingPathComponent("wt-clean").path
    let dirtyMerged = sandbox.appendingPathComponent("wt-dirty").path
    let unmerged = sandbox.appendingPathComponent("wt-unmerged").path
    let locked = sandbox.appendingPathComponent("wt-locked").path

    try runGit(["worktree", "add", "-b", "wt/clean", "--", cleanMerged, "HEAD"], in: repo)
    try runGit(["worktree", "add", "-b", "wt/dirty", "--", dirtyMerged, "HEAD"], in: repo)
    try "x\n".write(to: URL(fileURLWithPath: dirtyMerged).appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
    try runGit(["worktree", "add", "-b", "wt/unmerged", "--", unmerged, "HEAD"], in: repo)
    try "u\n".write(to: URL(fileURLWithPath: unmerged).appendingPathComponent("u.txt"), atomically: true, encoding: .utf8)
    try runGit(["add", "u.txt"], in: URL(fileURLWithPath: unmerged))
    try runGit(["commit", "-m", "unmerged"], in: URL(fileURLWithPath: unmerged))
    try runGit(["worktree", "add", "-b", "wt/locked", "--", locked, "HEAD"], in: repo)
    try runGit(["worktree", "lock", "--", locked], in: repo)

    // Combining --dry-run and --apply exits 2
    let conflict = await cli.run(arguments: ["worktree", "prune-merged", repo.path, "--dry-run", "--apply"])
    #expect(conflict.exitCode == 2)
    #expect(conflict.stderr.contains("cannot combine --dry-run and --apply"))

    // Default (no flag) is dry-run: deletes NOTHING and prints apply hint
    let defaultDry = await cli.run(arguments: ["worktree", "prune-merged", repo.path])
    #expect(defaultDry.exitCode == 0)
    #expect(defaultDry.stdout.contains("Run with --apply to remove 1 merged clean worktree(s)."))
    #expect(FileManager.default.fileExists(atPath: cleanMerged))

    // Explicit --dry-run --json also deletes NOTHING
    let explicitDry = await cli.run(arguments: ["worktree", "prune-merged", repo.path, "--dry-run", "--json"])
    #expect(explicitDry.exitCode == 0)
    let dryParsed = try JSONDecoder().decode(WorktreeOperationResult.self, from: Data(explicitDry.stdout.utf8))
    #expect(dryParsed.dryRun)
    #expect(dryParsed.removedPaths.isEmpty)
    #expect(dryParsed.candidates.filter(\.eligibleForPrune).count == 1)

    // --apply deletes ONLY cleanMerged
    let applied = await cli.run(arguments: ["worktree", "prune-merged", repo.path, "--apply", "--json"])
    #expect(applied.exitCode == 0)
    let appliedParsed = try JSONDecoder().decode(WorktreeOperationResult.self, from: Data(applied.stdout.utf8))
    #expect(appliedParsed.succeeded)
    #expect(!appliedParsed.dryRun)
    #expect(appliedParsed.removedPaths.count == 1)
    #expect(!FileManager.default.fileExists(atPath: cleanMerged))
    #expect(FileManager.default.fileExists(atPath: repo.path))
    #expect(FileManager.default.fileExists(atPath: dirtyMerged))
    #expect(FileManager.default.fileExists(atPath: unmerged))
    #expect(FileManager.default.fileExists(atPath: locked))
}

// MARK: - TKT-022 CLI Tests

@Test func cliInsightsDefaultBackwardCompatibilityAndOptInUsageReadout() async throws {
    let dataDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-cli-usage-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dataDir) }
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    let (cli, journal) = makeCLI(dataDir: dataDir)

    // 1. --window without --usage exits 2
    let windowNoUsage = await cli.run(arguments: ["insights", "--window", "24h"])
    #expect(windowNoUsage.exitCode == 2)
    #expect(windowNoUsage.stderr.contains("--window requires --usage"))

    // 2. Invalid --window exits 2
    let badWindow = await cli.run(arguments: ["insights", "--usage", "--window", "30d"])
    #expect(badWindow.exitCode == 2)

    // 3. Empty journal with --usage degrades cleanly with unavailable state
    let emptyUsage = await cli.run(arguments: ["insights", "--usage"])
    #expect(emptyUsage.exitCode == 0)
    #expect(emptyUsage.stdout.contains("Local Usage & Quota Headroom (24h · Zero-Network):"))
    #expect(emptyUsage.stdout.contains("UNAVAILABLE"))
    #expect(emptyUsage.stdout.contains("unavailable — not reported by local hooks"))

    // 4. Add events WITHOUT usage fields -> default insights omits "usage"; --usage shows unavailable
    let now = Date()
    try journal.append(SessionEvent(
        eventId: "u1", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .toolStarted, timestamp: now.addingTimeInterval(-120),
        projectName: "Alpha"
    ))
    try journal.append(SessionEvent(
        eventId: "u2", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .turnCompleted, timestamp: now.addingTimeInterval(-60),
        projectName: "Alpha"
    ))

    let defaultJSON = await cli.run(arguments: ["insights", "--json"])
    #expect(defaultJSON.exitCode == 0)
    #expect(!defaultJSON.stdout.contains("\"usage\""))

    let defaultText = await cli.run(arguments: ["insights"])
    #expect(defaultText.exitCode == 0)
    #expect(!defaultText.stdout.contains("Local Usage & Quota Headroom"))

    let noUsageText = await cli.run(arguments: ["insights", "--usage"])
    #expect(noUsageText.exitCode == 0)
    #expect(noUsageText.stdout.contains("UNAVAILABLE"))
    #expect(noUsageText.stdout.contains("unavailable — not reported by local hooks"))

    // 5. Add events WITH usage fields (both 24h and 48h ago)
    try journal.append(SessionEvent(
        eventId: "u3", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .turnCompleted, timestamp: now.addingTimeInterval(-48 * 3600),
        projectName: "Beta",
        usage: SessionUsageMetrics(inputTokens: 500, outputTokens: 200, quotaPercentRemaining: 75.0)
    ))
    try journal.append(SessionEvent(
        eventId: "u4", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .turnCompleted, timestamp: now.addingTimeInterval(-30),
        projectName: "Alpha",
        usage: SessionUsageMetrics(inputTokens: 1000, outputTokens: 250, cacheReadTokens: 400, rateLimitHit: true, rateLimitWaitSeconds: 12.0, quotaPercentRemaining: 16.0)
    ))

    let withUsageJSON = await cli.run(arguments: ["insights", "--usage", "--window", "7d", "--json"])
    #expect(withUsageJSON.exitCode == 0)
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(WorkflowInsightsReport.self, from: Data(withUsageJSON.stdout.utf8))
    let usage = try #require(decoded.usage)
    #expect(usage.isEnabled)
    #expect(usage.overallWarningLevel == .warning)
    #expect(usage.last24h.totalInputTokens == 1000)
    #expect(usage.last7d.totalInputTokens == 1500)
    #expect(usage.last24h.totalRateLimitHits == 1)

    let withUsageText7d = await cli.run(arguments: ["insights", "--usage", "--window", "7d"])
    #expect(withUsageText7d.exitCode == 0)
    #expect(withUsageText7d.stdout.contains("Local Usage & Quota Headroom (7d · Zero-Network):"))
    #expect(withUsageText7d.stdout.contains("in 1500 / out 450 / cache 400"))
    #expect(withUsageText7d.stdout.contains("Claude Code"))
    #expect(withUsageText7d.stdout.contains("Codex"))
}
