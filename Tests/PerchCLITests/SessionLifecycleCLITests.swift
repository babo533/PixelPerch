import AgentAdapters
import Foundation
import PerchCLI
import SessionCore
import SessionDiscovery
import Testing

private struct EmptyProcesses: ProcessProvider {
    func snapshot() throws -> [LocalProcess] { [] }
}

private func makeCLI(dataDir: URL, env: [String: String] = [:]) -> (PerchCLI, LocalEventJournal) {
    let journal = LocalEventJournal(directoryURL: dataDir)
    var mergedEnv = ["NO_COLOR": "1"]
    for (k, v) in env { mergedEnv[k] = v }
    let cli = PerchCLI(
        discovery: SessionDiscovery(provider: EmptyProcesses()),
        configManager: HookConfigManager(homeDirectory: dataDir, environment: [:], helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        environment: mergedEnv
    )
    return (cli, journal)
}

@Test func cliLifecycleCommandsStatusAllNextAndValidation() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-cli-lifecycle-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let (cli, journal) = makeCLI(dataDir: dir)
    let now = Date()

    // Single session allows omitting selector.
    try journal.append(SessionEvent(
        eventId: "e1", provider: .claudeCode, sessionId: "s-alpha", launchId: "s-alpha",
        kind: .turnCompleted, timestamp: now.addingTimeInterval(-30),
        terminal: "/dev/ttys001", terminalApp: .appleTerminal,
        workingDirectory: "/work/alpha", projectName: "alpha"
    ))

    // Invalid snooze durations always exit 2.
    for bad in ["0m", "-5m", "abc", "99d", "1.5h"] {
        let res = await cli.run(arguments: ["snooze", bad])
        #expect(res.exitCode == 2)
    }

    let pinRes = await cli.run(arguments: ["pin", "--json"])
    #expect(pinRes.exitCode == 0)
    #expect(pinRes.stdout.contains("\"pinned\" : true"))

    let statusPinned = await cli.run(arguments: ["status"])
    #expect(statusPinned.exitCode == 0)
    #expect(statusPinned.stdout.contains("[PIN]"))

    let unpinRes = await cli.run(arguments: ["unpin"])
    #expect(unpinRes.exitCode == 0)

    // Add second session so selector matching and ambiguity can be tested.
    try journal.append(SessionEvent(
        eventId: "e2", provider: .codex, sessionId: "s-beta", launchId: "s-beta",
        kind: .turnCompleted, timestamp: now.addingTimeInterval(-20),
        terminal: "/dev/ttys002", terminalApp: .appleTerminal,
        workingDirectory: "/work/beta", projectName: "beta"
    ))

    let snoozeRes = await cli.run(arguments: ["snooze", "alpha", "30m", "--json"])
    #expect(snoozeRes.exitCode == 0)
    #expect(snoozeRes.stdout.contains("snoozedUntil"))

    let settleRes = await cli.run(arguments: ["settle", "beta"])
    #expect(settleRes.exitCode == 0)

    // Default `status` hides collapsed rows and prints footer count; `--all` shows them.
    let statusCollapsed = await cli.run(arguments: ["status"])
    #expect(statusCollapsed.exitCode == 0)
    #expect(!statusCollapsed.stdout.contains("alpha"))
    #expect(!statusCollapsed.stdout.contains("beta"))
    #expect(statusCollapsed.stdout.contains("Collapsed: 1 settled, 1 snoozed (run `perch status --all` to show)"))

    let statusAll = await cli.run(arguments: ["status", "--all"])
    #expect(statusAll.exitCode == 0)
    #expect(statusAll.stdout.contains("[SNOOZED]"))
    #expect(statusAll.stdout.contains("[SETTLED]"))

    // `perch next` skips collapsed sessions.
    let nextRes = await cli.run(arguments: ["next", "--dry-run", "--json"])
    #expect(nextRes.exitCode == 0)
    #expect(nextRes.stdout.contains("\"hasTarget\" : false"))

    // Unsettle and exempt commands work cleanly (including targeting collapsed sessions).
    let unsettleRes = await cli.run(arguments: ["unsettle", "beta"])
    #expect(unsettleRes.exitCode == 0)
    let exemptOn = await cli.run(arguments: ["exempt", "beta", "--json"])
    #expect(exemptOn.exitCode == 0)
    #expect(exemptOn.stdout.contains("\"autoSettleExempt\" : true"))
    let exemptOff = await cli.run(arguments: ["exempt", "beta", "--off", "--json"])
    #expect(exemptOff.exitCode == 0)
    #expect(exemptOff.stdout.contains("\"autoSettleExempt\" : false"))

    // Ambiguous selector exits 1.
    let ambig = await cli.run(arguments: ["pin", "s-"])
    #expect(ambig.exitCode == 1)

    // Settling an attention session prints a stderr note and stays visible.
    try journal.append(SessionEvent(
        eventId: "e3", provider: .codex, sessionId: "s-beta", launchId: "s-beta",
        kind: .approvalRequested, timestamp: now.addingTimeInterval(-10),
        requestId: "req-9"
    ))
    let settleAttn = await cli.run(arguments: ["settle", "beta"])
    #expect(settleAttn.exitCode == 0)
    #expect(settleAttn.stderr.contains("stays visible"))
    let statusAttn = await cli.run(arguments: ["status"])
    #expect(statusAttn.stdout.contains("beta"))
}

@Test func cliHonorsAutoSettleEnvironmentVariable() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-cli-autosettle-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let (cliAuto, journal) = makeCLI(dataDir: dir, env: ["PIXEL_PERCH_AUTO_SETTLE_SECONDS": "60"])
    let (cliDisabled, _) = makeCLI(dataDir: dir, env: ["PIXEL_PERCH_AUTO_SETTLE_SECONDS": "0"])

    try journal.append(SessionEvent(
        eventId: "e1", provider: .claudeCode, sessionId: "s-old", launchId: "s-old",
        kind: .turnCompleted, timestamp: Date().addingTimeInterval(-120),
        terminal: "/dev/ttys001", terminalApp: .appleTerminal,
        workingDirectory: "/work/old", projectName: "oldproj"
    ))

    let autoStatus = await cliAuto.run(arguments: ["status"])
    #expect(autoStatus.stdout.contains("Collapsed: 1 settled, 0 snoozed"))
    // Auto-settle never persists settledAt to disk.
    #expect(journal.loadSessionLifecycles().isEmpty)

    let disabledStatus = await cliDisabled.run(arguments: ["status"])
    #expect(disabledStatus.stdout.contains("oldproj"))
    #expect(!disabledStatus.stdout.contains("Collapsed:"))
}
