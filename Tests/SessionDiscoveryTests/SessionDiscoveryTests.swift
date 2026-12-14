import Foundation
import Testing
@testable import SessionDiscovery

@Test func detectsNativeInstallationsAndSkipsProcessesWithoutATerminal() {
    let processes = [
        process(11, path: "/Users/example/.local/share/claude/versions/2.1.337"),
        process(12, path: "/opt/homebrew/vendor/aarch64-apple-darwin/bin/codex"),
        process(13, path: "/usr/local/bin/claude", terminal: nil),
        process(14, path: "/usr/local/bin/node"),
        process(15, path: "/Users/example/.local/share/claude/versions/helper"),
        process(16, path: "/tmp/versions/2.1.337")
    ]

    let candidates = SessionDiscovery.candidates(in: processes)

    #expect(candidates.map(\.agent) == [.claudeCode, .codex])
    #expect(candidates.map(\.process.pid) == [11, 12])
}

@Test func detectsNodeBunNvmVoltaWrappersAndPlatformSuffixedBinaries() {
    let processes = [
        process(
            21,
            path: "/opt/homebrew/Cellar/node/22.11.0/bin/node",
            arguments: ["node", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"]
        ),
        process(
            22,
            path: "/Users/dev/.nvm/versions/node/v22.12.0/bin/node",
            arguments: ["node", "--no-warnings", "/Users/dev/.nvm/versions/node/v22.12.0/bin/claude"]
        ),
        process(
            23,
            path: "/Users/dev/.volta/tools/image/node/22.11.0/bin/node",
            arguments: ["node", "/Users/dev/.volta/tools/image/packages/@openai/codex/bin/codex.js"]
        ),
        process(
            24,
            path: "/Users/dev/.bun/bin/bun",
            arguments: ["bun", "/Users/dev/.bun/install/global/node_modules/@anthropic-ai/claude-code/cli.js"]
        ),
        process(
            25,
            path: "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex-aarch64-apple-darwin"
        ),
        process(
            26,
            path: "/opt/antigravity/bin/agy",
            terminalApp: .antigravityIDE
        ),
        // Inline `node -e` mentioning claude should NOT match
        process(
            27,
            path: "/opt/homebrew/bin/node",
            arguments: ["node", "-e", "console.log('claude')"]
        )
    ]

    let candidates = SessionDiscovery.candidates(in: processes)

    #expect(candidates.map(\.process.pid) == [21, 22, 23, 24, 25, 26])
    #expect(candidates.map(\.agent) == [.claudeCode, .claudeCode, .codex, .claudeCode, .codex, .antigravity])
}

@Test func supportsPrereleaseSemVerAndRejectsSignedMalformedVersions() {
    let processes = [
        process(31, path: "/Users/dev/.local/share/claude/versions/2.1.337-beta.1"),
        process(32, path: "/Users/dev/.local/share/claude/versions/2.1.337-rc.2"),
        process(33, path: "/Users/dev/.local/share/claude/versions/2.1.337+build.42"),
        process(34, path: "/Users/dev/.local/share/claude/versions/-1.0.0"),
        process(35, path: "/Users/dev/.local/share/claude/versions/+2.1.3")
    ]

    let candidates = SessionDiscovery.candidates(in: processes)

    #expect(candidates.map(\.process.pid) == [31, 32, 33])
}

@Test func rejectsUntrustedPathsInvalidTerminalsAndNonInteractiveInvocations() {
    let processes = [
        // Untrusted random binaries named claude/codex
        process(41, path: "/tmp/claude"),
        process(42, path: "/Users/dev/work/my-go-app/bin/claude"),
        process(43, path: "/Users/dev/games/codex"),
        // Invalid / revoked TTY paths (`devname_r` returning "??")
        process(44, path: "/usr/local/bin/claude", terminal: "/dev/??"),
        process(45, path: "/usr/local/bin/claude", terminal: "/dev/"),
        // Non-interactive one-shots with inherited TTY
        process(46, path: "/usr/local/bin/claude", arguments: ["claude", "-p", "summarize this diff"]),
        process(47, path: "/usr/local/bin/claude", arguments: ["claude", "--version"]),
        process(48, path: "/opt/homebrew/bin/codex", arguments: ["codex", "exec", "run tests"]),
        process(49, path: "/opt/antigravity/bin/agy", arguments: ["agy", "--help"]),
        // Valid interactive run with flags
        process(50, path: "/usr/local/bin/claude", arguments: ["claude", "--model", "opus"], cwd: "/Users/dev/work/PixelPerch", terminalApp: .appleTerminal)
    ]

    let report = SessionDiscovery.analyze(processes: processes)

    #expect(report.candidates.map(\.process.pid) == [50])
    #expect(report.candidates.first?.projectName == "PixelPerch")
    #expect(report.candidates.first?.terminalApp == .appleTerminal)
    #expect(report.diagnostics.contains { $0.pid == 41 && $0.outcome == .skippedUntrustedPath })
    #expect(report.diagnostics.contains { $0.pid == 44 && $0.outcome == .skippedInvalidTerminal })
    #expect(report.diagnostics.contains { $0.pid == 46 && $0.outcome == .skippedNonInteractive })
    #expect(report.diagnostics.contains { $0.pid == 48 && $0.outcome == .skippedNonInteractive })
}

@Test func deduplicatesWrapperParentWhenChildBinaryRunsOnSameTerminal() {
    let parentWrapper = LocalProcess(
        identity: .init(pid: 100, startSeconds: 100, startMicroseconds: 0),
        parentPid: 90,
        executablePath: "/opt/homebrew/bin/node",
        arguments: ["node", "/opt/homebrew/bin/codex"],
        terminal: "/dev/ttys004",
        workingDirectory: "/Users/dev/work/api",
        terminalApp: .iTerm2
    )
    let childBinary = LocalProcess(
        identity: .init(pid: 101, startSeconds: 100, startMicroseconds: 500),
        parentPid: 100,
        executablePath: "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex-aarch64-apple-darwin",
        arguments: ["codex"],
        terminal: "/dev/ttys004",
        workingDirectory: "/Users/dev/work/api",
        terminalApp: .iTerm2
    )

    let report = SessionDiscovery.analyze(processes: [parentWrapper, childBinary])

    #expect(report.candidates.map(\.process.pid) == [101])
    #expect(report.diagnostics.contains { $0.pid == 100 && $0.outcome == .skippedWrapperParent })
}

@Test func keepsSeparateRunsDeduplicatesObservationsAndSortsDeterministically() {
    let first = process(11, start: 100, path: "/usr/local/bin/claude", terminal: "/dev/ttys001")
    let second = process(12, start: 100, path: "/usr/local/bin/claude", terminal: "/dev/ttys002")
    let reusedPID = process(11, start: 200, path: "/usr/local/bin/claude", terminal: "/dev/ttys001")

    let candidates = SessionDiscovery.candidates(in: [second, reusedPID, first, second])

    #expect(candidates.map(\.process) == [first.identity, reusedPID.identity, second.identity])
    #expect(candidates.first?.process != reusedPID.identity)
}

@Test func publicTypesAreSendableAcrossSwift6Actors() async {
    actor Collector {
        var stored: [SessionCandidate] = []
        func save(_ items: [SessionCandidate]) { stored = items }
    }

    let collector = Collector()
    let discovered = await Task.detached {
        SessionDiscovery.candidates(in: [
            LocalProcess(
                identity: .init(pid: 77, startSeconds: 500, startMicroseconds: 12),
                executablePath: "/usr/local/bin/claude",
                terminal: "/dev/ttys009",
                workingDirectory: "/Users/dev/work/app",
                terminalApp: .antigravityIDE
            )
        ])
    }.value

    await collector.save(discovered)
    let count = await collector.stored.count
    #expect(count == 1)
}

@Test func resolvesGitBranchSubdirDetachedHeadAndWorktree() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("perch-git-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }

    // 1. Standard repo with nested subdir
    let repoDir = base.appendingPathComponent("main-repo", isDirectory: true)
    let dotGit = repoDir.appendingPathComponent(".git", isDirectory: true)
    let subDir = repoDir.appendingPathComponent("Sources/Core", isDirectory: true)
    try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    try Data("ref: refs/heads/feat/deep-routing\n".utf8).write(to: dotGit.appendingPathComponent("HEAD"))

    let resolvedMain = try #require(GitContext.resolve(workingDirectory: subDir.path))
    #expect(resolvedMain.checkoutRoot == repoDir.standardizedFileURL.path)
    #expect(resolvedMain.branch == "feat/deep-routing")
    #expect(resolvedMain.isWorktree == false)

    // 2. Detached HEAD -> 7-char short SHA
    try Data("0123456789abcdef0123456789abcdef01234567\n".utf8).write(to: dotGit.appendingPathComponent("HEAD"))
    let detached = try #require(GitContext.resolve(workingDirectory: repoDir.path))
    #expect(detached.branch == "0123456")

    // 3. Separate git worktree using a `.git` gitdir pointer file
    let worktreeGitDir = dotGit.appendingPathComponent("worktrees/wt-codex", isDirectory: true)
    try FileManager.default.createDirectory(at: worktreeGitDir, withIntermediateDirectories: true)
    try Data("ref: refs/heads/codex/review\n".utf8).write(to: worktreeGitDir.appendingPathComponent("HEAD"))

    let worktreeDir = base.appendingPathComponent("main-repo-wt", isDirectory: true)
    try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
    try Data("gitdir: \(worktreeGitDir.path)\n".utf8).write(to: worktreeDir.appendingPathComponent(".git"))

    let wt = try #require(GitContext.resolve(workingDirectory: worktreeDir.path))
    #expect(wt.checkoutRoot == worktreeDir.standardizedFileURL.path)
    #expect(wt.checkoutRoot != resolvedMain.checkoutRoot)
    #expect(wt.branch == "codex/review")
    #expect(wt.isWorktree == true)
}

@Test func classifiesTerminalHostsFromAllowlistedEnvironment() {
    #expect(SessionDiscovery.terminalApp(fromEnvironment: ["TERM_PROGRAM": "Apple_Terminal"]) == .appleTerminal)
    #expect(SessionDiscovery.terminalApp(fromEnvironment: ["TERM_PROGRAM": "iTerm.app"]) == .iTerm2)
    #expect(SessionDiscovery.terminalApp(fromEnvironment: ["__CFBundleIdentifier": "com.apple.Terminal"]) == .appleTerminal)
    // TMUX takes precedence over outer TERM_PROGRAM so tmux focus chains to outer terminal
    #expect(SessionDiscovery.terminalApp(fromEnvironment: ["TMUX": "/tmp/tmux-501/default,123,0", "TERM_PROGRAM": "Apple_Terminal"]) == .tmux)
    // Electron IDEs setting TERM_PROGRAM=vscode resolve via __CFBundleIdentifier
    #expect(SessionDiscovery.terminalApp(fromEnvironment: ["TERM_PROGRAM": "vscode", "__CFBundleIdentifier": "com.google.antigravity"]) == .antigravityIDE)
    #expect(SessionDiscovery.terminalApp(fromEnvironment: ["TERM_PROGRAM": "vscode", "__CFBundleIdentifier": "com.todesktop.230313mzl4w4u92"]) == .cursor)
    #expect(SessionDiscovery.terminalApp(fromEnvironment: ["TERM_PROGRAM": "vscode"]) == .vscode)
}

@Test func processPreFilterSkipsNonTTYAndNonCandidateExecutablesWhilePreservingAgentCandidates() {
    // Non-TTY background processes must never trigger expensive inspection
    #expect(!SessionDiscovery.shouldInspectProcessDetails(executablePath: "/usr/local/bin/claude", terminal: nil))
    #expect(!SessionDiscovery.shouldInspectProcessDetails(executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome Helper", terminal: nil))
    #expect(!SessionDiscovery.shouldInspectProcessDetails(executablePath: "/usr/local/bin/claude", terminal: "/dev/??"))

    // Non-agent TTY processes (shells, editors, utilities) are also skipped
    #expect(!SessionDiscovery.shouldInspectProcessDetails(executablePath: "/bin/zsh", terminal: "/dev/ttys001"))
    #expect(!SessionDiscovery.shouldInspectProcessDetails(executablePath: "/usr/bin/vim", terminal: "/dev/ttys001"))
    #expect(!SessionDiscovery.shouldInspectProcessDetails(executablePath: "/opt/homebrew/bin/tmux", terminal: "/dev/ttys001"))

    // All interactive agent executables and JS/TS wrappers on a valid TTY pass through
    #expect(SessionDiscovery.shouldInspectProcessDetails(executablePath: "/usr/local/bin/claude", terminal: "/dev/ttys001"))
    #expect(SessionDiscovery.shouldInspectProcessDetails(executablePath: "/Users/dev/.local/share/claude/versions/2.1.337", terminal: "/dev/ttys001"))
    #expect(SessionDiscovery.shouldInspectProcessDetails(executablePath: "/opt/homebrew/bin/codex", terminal: "/dev/ttys002"))
    #expect(SessionDiscovery.shouldInspectProcessDetails(executablePath: "/opt/homebrew/lib/node_modules/@openai/codex/bin/codex-aarch64-apple-darwin", terminal: "/dev/ttys002"))
    #expect(SessionDiscovery.shouldInspectProcessDetails(executablePath: "/opt/antigravity/bin/agy", terminal: "/dev/ttys003"))
    #expect(SessionDiscovery.shouldInspectProcessDetails(executablePath: "/opt/homebrew/bin/node", terminal: "/dev/ttys004"))
    #expect(SessionDiscovery.shouldInspectProcessDetails(executablePath: "/Users/dev/.bun/bin/bun", terminal: "/dev/ttys005"))
}

private func process(
    _ pid: Int32,
    start: UInt64 = 100,
    path: String,
    arguments: [String] = [],
    terminal: String? = "/dev/ttys001",
    cwd: String? = nil,
    terminalApp: SessionCandidate.TerminalApp? = nil
) -> LocalProcess {
    LocalProcess(
        identity: .init(pid: pid, startSeconds: start, startMicroseconds: 0),
        executablePath: path,
        arguments: arguments,
        terminal: terminal,
        workingDirectory: cwd,
        terminalApp: terminalApp
    )
}
