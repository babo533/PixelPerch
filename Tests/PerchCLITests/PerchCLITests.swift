import AgentAdapters
import Foundation
import PerchCLI
import SessionCore
import SessionDiscovery
import Testing

private struct EmptyProcessProvider: ProcessProvider {
    func snapshot() throws -> [LocalProcess] { [] }
}

private struct FixedProcessProvider: ProcessProvider {
    let processes: [LocalProcess]
    func snapshot() throws -> [LocalProcess] { processes }
}

@Test func cliHandlesHelpVersionInvalidArgsAndCleanEmptyJSON() async {
    let cli = PerchCLI(discovery: SessionDiscovery(provider: EmptyProcessProvider()))

    let help = await cli.run(arguments: ["--help"])
    #expect(help.exitCode == 0)
    #expect(help.stdout.contains("perch <command>"))

    let version = await cli.run(arguments: ["--version"])
    #expect(version.exitCode == 0)
    #expect(version.stdout.contains("perch \(PerchCLI.version)"))

    let bogus = await cli.run(arguments: ["--bogus-flag"])
    #expect(bogus.exitCode == 2)
    #expect(bogus.stderr.contains("Unknown flag"))

    let emptyJSON = await cli.run(arguments: ["discover", "--json"])
    #expect(emptyJSON.exitCode == 0)
    #expect(emptyJSON.stdout == "[]\n")

    let emptyHuman = await cli.run(arguments: ["discover"])
    #expect(emptyHuman.exitCode == 0)
    #expect(emptyHuman.stdout.contains("No live interactive coding sessions found"))
    #expect(emptyHuman.stdout.contains("perch demo"))
}

@Test func cliEndToEndConnectHookStatusDisconnectInIsolatedHome() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-cli-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)

    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    let cli = PerchCLI(
        discovery: SessionDiscovery(provider: EmptyProcessProvider()),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: [:], helperExecutablePath: "/usr/local/bin/perch"),
        journal: LocalEventJournal(directoryURL: dataDir),
        environment: ["NO_COLOR": "1"]
    )

    // 1. Bare `perch connect` does not blindly create configs for undetected agents in an empty sandbox
    let bareConnect = await cli.run(arguments: ["connect"])
    #expect(bareConnect.exitCode == 0)
    #expect(bareConnect.stdout.contains("No supported coding agents were detected") || bareConnect.stdout.contains("✓"))

    // 2. Explicit `perch connect all` installs all 3 agents cleanly
    let connectRes = await cli.run(arguments: ["connect", "all"])
    #expect(connectRes.exitCode == 0)
    #expect(connectRes.stdout.contains("Claude Code"))
    #expect(connectRes.stdout.contains("Codex CLI"))
    #expect(connectRes.stdout.contains("Antigravity"))

    // 3. Doctor reports all 3 connected
    let doctorRes = await cli.run(arguments: ["doctor"])
    #expect(doctorRes.exitCode == 0)
    #expect(doctorRes.stdout.contains("✓ Claude Code"))
    #expect(doctorRes.stdout.contains("✓ Codex CLI"))
    #expect(doctorRes.stdout.contains("✓ Antigravity"))

    // 4. Ingest an Antigravity hook payload via stdin -> returns `{}` cleanly and updates `perch status`!
    let hookPayload = Data(#"{"hookEventName":"PreToolUse","conversationId":"c-99","cwd":"/Users/dev/work/PixelPerch","toolCall":{"id":"t-1","name":"run_command","args":{"CommandLine":"swift test"}}}"#.utf8)
    let hookRes = await cli.run(arguments: ["hook", "--provider", "antigravity"], stdinData: hookPayload)
    #expect(hookRes.exitCode == 0)
    #expect(hookRes.stdout == "{}\n")

    let statusRes = await cli.run(arguments: ["status"])
    #expect(statusRes.exitCode == 0)
    #expect(statusRes.stdout.contains("PixelPerch"))
    #expect(statusRes.stdout.contains("Antigravity"))
    #expect(statusRes.stdout.contains("Running tests"))

    // 5. Watch mode works cleanly with bounded --iterations
    let watchRes = await cli.run(arguments: ["status", "--watch", "0.2", "--iterations", "2"])
    #expect(watchRes.exitCode == 0)
    #expect(watchRes.stdout.contains("PixelPerch"))

    // 6. Demo & privacy end with trailing newlines
    let demoRes = await cli.run(arguments: ["demo"])
    #expect(demoRes.exitCode == 0)
    #expect(demoRes.stdout.hasSuffix("\n"))
    let privacyRes = await cli.run(arguments: ["privacy"])
    #expect(privacyRes.exitCode == 0)
    #expect(privacyRes.stdout.hasSuffix("\n"))
    let helpRes = await cli.run(arguments: ["--help"])
    #expect(helpRes.stdout.hasSuffix("\n"))
    let packsRes = await cli.run(arguments: ["packs", "list"])
    #expect(packsRes.stdout.hasSuffix("\n"))

    // 7. Disconnect cleanly
    let disconnectRes = await cli.run(arguments: ["disconnect"])
    #expect(disconnectRes.exitCode == 0)
    let doctorAfter = await cli.run(arguments: ["doctor"])
    #expect(doctorAfter.stdout.contains("○ Claude Code"))
    #expect(doctorAfter.stdout.contains("○ Antigravity"))

    // 8. Doctor exits 1 and points to malformed file when a config is broken
    let badClaude = tempHome.appendingPathComponent(".claude/settings.json")
    try Data("{ broken".utf8).write(to: badClaude)
    let badDoctor = await cli.run(arguments: ["doctor"])
    #expect(badDoctor.exitCode == 1)
    #expect(badDoctor.stdout.contains("Action needed"))
}

