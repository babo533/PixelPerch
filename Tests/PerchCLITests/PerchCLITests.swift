import AgentAdapters
import FocusAdapters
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

@Test func cliSupportsNextInsightsHandoffAndVerifyBeforeStopGate() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-w2-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)

    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path, "NO_COLOR": "1"]

    let cli = PerchCLI(
        processProvider: EmptyProcessProvider(),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: LocalEventJournal(directoryURL: dataDir),
        environment: env
    )

    // 1. Empty insights + empty next never fail or emit NaN
    let emptyInsights = await cli.run(arguments: ["insights", "--json"])
    #expect(emptyInsights.exitCode == 0)
    #expect(!emptyInsights.stdout.contains("nan"))
    let emptyNext = await cli.run(arguments: ["next", "--dry-run"])
    #expect(emptyNext.exitCode == 0)
    #expect(emptyNext.stdout.contains("All sessions are quiet"))

    // 2. Passive Antigravity edit + Stop (NO --verify-before-stop) returns `{}`
    let agyEdit = Data(#"{"hookEventName":"PreToolUse","conversationId":"c-gate","cwd":"/tmp/shop","toolCall":{"id":"e1","name":"replace_file_content"}}"#.utf8)
    let editRes = await cli.run(arguments: ["hook", "--provider", "antigravity"], stdinData: agyEdit)
    #expect(editRes.stdout == "{}\n")

    let agyStop = Data(#"{"hookEventName":"Stop","conversationId":"c-gate","cwd":"/tmp/shop","terminationReason":"NO_TOOL_CALL"}"#.utf8)
    let passiveStop = await cli.run(arguments: ["hook", "--provider", "antigravity"], stdinData: agyStop)
    #expect(passiveStop.stdout == "{}\n")

    // 3. Opt-in --verify-before-stop blocks/continues when edits occurred since last test pass
    let gatedStop = await cli.run(arguments: ["hook", "--provider", "antigravity", "--verify-before-stop"], stdinData: agyStop)
    #expect(gatedStop.exitCode == 0)
    #expect(gatedStop.stdout.contains("\"decision\" : \"continue\""))

    // 4. Anti-loop guard: continuationActive: true MUST allow stopping!
    let agyStopRetry = Data(#"{"hookEventName":"Stop","conversationId":"c-gate","cwd":"/tmp/shop","continuationActive":true,"terminationReason":"NO_TOOL_CALL"}"#.utf8)
    let allowedRetry = await cli.run(arguments: ["hook", "--provider", "antigravity", "--verify-before-stop"], stdinData: agyStopRetry)
    #expect(allowedRetry.stdout == "{}\n")

    // 5. Claude Code approval + next --dry-run priority + handoff + insights
    let claudeReq = Data(#"{"hook_event_name":"PermissionRequest","session_id":"s-prio","cwd":"/tmp/api","request_id":"req-1","tool_name":"Bash"}"#.utf8)
    _ = await cli.run(arguments: ["hook", "--provider", "claude-code"], stdinData: claudeReq)

    let nextDry = await cli.run(arguments: ["next", "--dry-run", "--json"])
    #expect(nextDry.exitCode == 0)
    #expect(nextDry.stdout.contains("\"hasTarget\" : true"))
    #expect(nextDry.stdout.contains("api"))

    let handoff = await cli.run(arguments: ["handoff", "shop", "--to", "codex"])
    #expect(handoff.exitCode == 0)
    #expect(handoff.stdout.contains("## Handoff: shop"))
    #expect(handoff.stdout.contains("cd /tmp/shop && codex"))

    let insights = await cli.run(arguments: ["insights"])
    #expect(insights.exitCode == 0)
    #expect(insights.stdout.contains("Pixel Perch Workflow Insights"))
    #expect(insights.stdout.hasSuffix("\n"))
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }
    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private struct MockFocusAdapter: FocusAdapter {
    let supportedApps: Set<SessionCandidate.TerminalApp> = [.tmux, .appleTerminal]
    let focusedCount: LockedFlag? = nil

    func focus(target: FocusTarget) -> FocusOutcome {
        .focused(destination: target.terminal ?? "mock")
    }
}

@Test func hookSkipsStdinProviderForHelpPayloadAndPositionalArgAndAssignsFallbackEventIds() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-stdin-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path, "NO_COLOR": "1"]
    let journal = LocalEventJournal(directoryURL: dataDir)

    let cli = PerchCLI(
        processProvider: EmptyProcessProvider(),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        environment: env
    )

    let invokedForHelp = LockedFlag()
    let helpRes = await cli.run(arguments: ["hook", "--help"], stdinProvider: { invokedForHelp.set(); return Data("{}".utf8) })
    #expect(helpRes.exitCode == 0)
    #expect(!invokedForHelp.value)

    let invokedForPayload = LockedFlag()
    let payloadRes = await cli.run(
        arguments: ["hook", "--provider", "claude-code", "--payload", #"{"hook_event_name":"PostToolUse","session_id":"s-rapid","tool_name":"Bash","tool_response":{"exit_code":1},"command":"swift test"}"#],
        stdinProvider: { invokedForPayload.set(); return Data("{}".utf8) }
    )
    #expect(payloadRes.exitCode == 0)
    #expect(!invokedForPayload.value)

    let invokedForPositional = LockedFlag()
    let posRes = await cli.run(
        arguments: ["hook", "--provider", "codex", #"{"type":"agent-turn-complete","thread-id":"cx-rapid","cwd":"/tmp/app"}"#],
        stdinProvider: { invokedForPositional.set(); return Data("{}".utf8) }
    )
    #expect(posRes.exitCode == 0)
    #expect(!invokedForPositional.value)

    // Payload omitting event_id gets unique UUID fallback so journal events don't collapse
    let loaded = journal.loadEvents()
    #expect(loaded.count == 2)
    #expect(loaded.allSatisfy { $0.eventId != nil })
    #expect(Set(loaded.compactMap(\.eventId)).count == 2)
}

@Test func cliConnectTogglesVerifyBeforeStopAndNextAdvancesFocusCursorsAcrossInvocations() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-next-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    try FileManager.default.createDirectory(at: tempHome.appendingPathComponent(".claude", isDirectory: true), withIntermediateDirectories: true)
    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path, "NO_COLOR": "1"]
    let journal = LocalEventJournal(directoryURL: dataDir)

    let proc1 = LocalProcess(
        identity: .init(pid: 5101, startSeconds: 100, startMicroseconds: 0),
        executablePath: "/usr/local/bin/claude",
        terminal: "/dev/ttys001",
        workingDirectory: "/tmp/proj1",
        terminalApp: .tmux
    )
    let proc2 = LocalProcess(
        identity: .init(pid: 5102, startSeconds: 101, startMicroseconds: 0),
        executablePath: "/usr/local/bin/codex",
        terminal: "/dev/ttys002",
        workingDirectory: "/tmp/proj2",
        terminalApp: .tmux
    )
    let discovery = SessionDiscovery(provider: FixedProcessProvider(processes: [proc1, proc2]))
    let coordinator = FocusCoordinator(discovery: discovery, adapters: [MockFocusAdapter()])

    let cli = PerchCLI(
        processProvider: FixedProcessProvider(processes: [proc1, proc2]),
        discovery: discovery,
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        focusCoordinator: coordinator,
        environment: env
    )

    // 1. connect --verify-before-stop, reconnect preservation, and --no-verify-before-stop
    let enableRes = await cli.run(arguments: ["connect", "claude-code", "--verify-before-stop"])
    #expect(enableRes.exitCode == 0)
    #expect(enableRes.stdout.contains("verify-before-stop quality gate enabled"))

    let doctorEnabled = await cli.run(arguments: ["doctor"])
    #expect(doctorEnabled.stdout.contains("verify-before-stop"))

    let disableRes = await cli.run(arguments: ["connect", "claude-code", "--no-verify-before-stop"])
    #expect(disableRes.exitCode == 0)
    #expect(!disableRes.stdout.contains("verify-before-stop quality gate enabled"))

    // 2. Two sessions both reach readyForReview with unread updates
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    try journal.append(SessionEvent(
        eventId: "n1", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .sessionStart, timestamp: t0, process: proc1.identity,
        terminal: "/dev/ttys001", terminalApp: .tmux, workingDirectory: "/tmp/proj1"
    ))
    try journal.append(SessionEvent(
        eventId: "n2", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .turnCompleted, timestamp: t0.addingTimeInterval(2), process: proc1.identity,
        terminal: "/dev/ttys001", terminalApp: .tmux, workingDirectory: "/tmp/proj1"
    ))
    try journal.append(SessionEvent(
        eventId: "n3", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .sessionStart, timestamp: t0.addingTimeInterval(1), process: proc2.identity,
        terminal: "/dev/ttys002", terminalApp: .tmux, workingDirectory: "/tmp/proj2"
    ))
    try journal.append(SessionEvent(
        eventId: "n4", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .turnCompleted, timestamp: t0.addingTimeInterval(3), process: proc2.identity,
        terminal: "/dev/ttys002", terminalApp: .tmux, workingDirectory: "/tmp/proj2"
    ))

    let firstNext = await cli.run(arguments: ["next", "--json"])
    #expect(firstNext.exitCode == 0)
    #expect(firstNext.stdout.contains("\"projectName\" : \"proj2\"")) // newer lastUpdatedAt first

    let secondNext = await cli.run(arguments: ["next", "--json"])
    #expect(secondNext.exitCode == 0)
    #expect(secondNext.stdout.contains("\"projectName\" : \"proj1\"")) // advances to unread session 2!

    let thirdNext = await cli.run(arguments: ["next", "--json"])
    #expect(thirdNext.exitCode == 0)
    #expect(thirdNext.stdout.contains("\"hasTarget\" : false")) // both seen -> quiet!

    // 3. privacy --json and insights singular grammar
    let privacyJSON = await cli.run(arguments: ["privacy", "--json"])
    #expect(privacyJSON.exitCode == 0)
    #expect(privacyJSON.stdout.contains("\"localOnly\" : true"))
    let badPrivacy = await cli.run(arguments: ["privacy", "--bogus"])
    #expect(badPrivacy.exitCode == 2)

    let singleJournalDir = tempHome.appendingPathComponent("single-insights", isDirectory: true)
    let singleJournal = LocalEventJournal(directoryURL: singleJournalDir)
    try singleJournal.append(SessionEvent(
        eventId: "si-1", provider: .claudeCode, sessionId: "si", launchId: "lsi",
        kind: .toolFinished, timestamp: t0, workingDirectory: "/tmp/one", toolId: "st", verifiedOutcome: .testsPassed
    ))
    try singleJournal.append(SessionEvent(
        eventId: "si-2", provider: .claudeCode, sessionId: "si", launchId: "lsi",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(1), requestId: "sr"
    ))
    try singleJournal.append(SessionEvent(
        eventId: "si-3", provider: .claudeCode, sessionId: "si", launchId: "lsi",
        kind: .turnCompleted, timestamp: t0.addingTimeInterval(2)
    ))
    let singleCLI = PerchCLI(
        processProvider: EmptyProcessProvider(),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: singleJournal,
        environment: env
    )
    let singleInsights = await singleCLI.run(arguments: ["insights"])
    #expect(singleInsights.exitCode == 0)
    #expect(singleInsights.stdout.contains("1 session, 1 turn, 1 test pass, 1 approval"))
    #expect(singleInsights.stdout.contains("1 turn, 1 approval, 0 loops"))
}

@Test func cliSupportsCodexNotifyChainingAndSessionLabeling() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-cli-ux-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    let codexURL = codexDir.appendingPathComponent("config.toml")
    try Data("model = \"o3\"\nnotify = [\"/usr/bin/true\"]\n".utf8).write(to: codexURL)

    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path, "NO_COLOR": "1"]
    let journal = LocalEventJournal(directoryURL: dataDir)
    let cli = PerchCLI(
        processProvider: EmptyProcessProvider(),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        environment: env
    )

    // 1. Default connect refuses safely, --chain connects and preserves original
    let refused = await cli.run(arguments: ["connect", "codex"])
    #expect(refused.exitCode == 1)
    #expect(refused.stderr.contains("--chain"))

    let chained = await cli.run(arguments: ["connect", "codex", "--chain"])
    #expect(chained.exitCode == 0)
    #expect(chained.stdout.contains("existing Codex notify preserved"))

    let disconnected = await cli.run(arguments: ["disconnect", "codex"])
    #expect(disconnected.exitCode == 0)
    #expect(try String(contentsOf: codexURL, encoding: .utf8).contains("notify = [\"/usr/bin/true\"]"))

    // 2. Pin and clear a local session label
    let startPayload = Data(#"{"hook_event_name":"SessionStart","session_id":"s-lbl","cwd":"/tmp/checkout"}"#.utf8)
    _ = await cli.run(arguments: ["hook", "--provider", "claude-code"], stdinData: startPayload)

    let pinRes = await cli.run(arguments: ["label", "checkout", "Stripe", "rounding", "fix"])
    #expect(pinRes.exitCode == 0)
    #expect(pinRes.stdout.contains("Stripe rounding fix"))

    let statusWithLabel = await cli.run(arguments: ["status"])
    #expect(statusWithLabel.exitCode == 0)
    #expect(statusWithLabel.stdout.contains("\"Stripe rounding fix\""))
    #expect(statusWithLabel.stdout.contains("idle ("))
    #expect(!statusWithLabel.stdout.contains("state="))

    let clearRes = await cli.run(arguments: ["label", "checkout", "--clear"])
    #expect(clearRes.exitCode == 0)
    let statusCleared = await cli.run(arguments: ["status"])
    #expect(!statusCleared.stdout.contains("Stripe rounding fix"))
}

@Test func cliSupportsMultiSessionTargetingFocusFallbackSingleSessionDefaultsAndDoctorChainTip() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("perch-multi-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }
    let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

    // Existing Codex notify conflict -> `perch doctor` must recommend `perch connect codex --chain`
    try Data("model = \"o3\"\nnotify = [\"/usr/bin/true\"]\n".utf8).write(to: codexDir.appendingPathComponent("config.toml"))

    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path, "NO_COLOR": "1"]
    let journal = LocalEventJournal(directoryURL: dataDir)
    let coordinator = FocusCoordinator(discovery: nil, adapters: [MockFocusAdapter()])
    let cli = PerchCLI(
        processProvider: EmptyProcessProvider(),
        discovery: SessionDiscovery(provider: EmptyProcessProvider()),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        focusCoordinator: coordinator,
        environment: env
    )

    // 1. Help copy uses "max 60 chars" (not "3-word") and doctor recommends `--chain`
    let help = await cli.run(arguments: ["--help"])
    #expect(help.stdout.contains("max 60 chars"))
    #expect(!help.stdout.contains("3-word"))

    let doctor = await cli.run(arguments: ["doctor"])
    #expect(doctor.exitCode == 0)
    #expect(doctor.stdout.contains("perch connect codex --chain"))

    // 2. Single-session ergonomics: 1-arg `perch label "<note>"`, 0-arg `perch handoff`, 0-arg `perch label --clear`
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    try journal.append(SessionEvent(
        eventId: "solo-1", provider: .claudeCode, sessionId: "solo-sess", launchId: "claude:solo-alpha",
        kind: .sessionStart, timestamp: t0, workingDirectory: "/tmp/payments-api", gitBranch: "feat/apple-pay"
    ))
    let soloLabel = await cli.run(arguments: ["label", "Stripe Apple Pay"])
    #expect(soloLabel.exitCode == 0)
    #expect(soloLabel.stdout.contains("Stripe Apple Pay"))

    let soloHandoff = await cli.run(arguments: ["handoff"])
    #expect(soloHandoff.exitCode == 0)
    #expect(soloHandoff.stdout.contains("## Handoff: payments-api"))

    let soloClear = await cli.run(arguments: ["label", "--clear"])
    #expect(soloClear.exitCode == 0)

    // 3. Add 5 more sessions (total 6 -> character names wrap/duplicate)
    // Session #1 (highest priority): awaiting approval, UNFOCUSABLE (no terminal)
    try journal.append(SessionEvent(
        eventId: "m-1", provider: .claudeCode, sessionId: "s-unfocus", launchId: "claude:unfocus-0001",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(10),
        workingDirectory: "/tmp/payments-api-wt", gitBranch: "feat/unfocus",
        requestId: "req-u1", requestLabel: "Awaiting approval"
    ))
    // Session #2: awaiting approval, FOCUSABLE (tmux + /dev/ttys002)
    try journal.append(SessionEvent(
        eventId: "m-2", provider: .codex, sessionId: "s-focusable", launchId: "codex:focus-0002",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(9),
        terminal: "/dev/ttys002", terminalApp: .tmux,
        workingDirectory: "/tmp/billing-worker", gitBranch: "feat/webhooks",
        requestId: "req-f2", requestLabel: "Awaiting command approval"
    ))
    for i in 3...5 {
        try journal.append(SessionEvent(
            eventId: "m-\(i)", provider: .claudeCode, sessionId: "s-extra-\(i)", launchId: "claude:extra-000\(i)",
            kind: .sessionStart, timestamp: t0.addingTimeInterval(Double(i)),
            workingDirectory: "/tmp/payments-api-wt", gitBranch: "feat/branch-\(i)"
        ))
    }

    // `perch status` shows #1..#6, unique short IDs, and unified "awaiting approval"
    let status = await cli.run(arguments: ["status"])
    #expect(status.exitCode == 0)
    #expect(status.stdout.contains("#1 "))
    #expect(status.stdout.contains("#6 "))
    #expect(status.stdout.contains("id="))
    #expect(status.stdout.contains("awaiting approval"))
    #expect(!status.stdout.contains("state=awaiting-approval"))

    // Target #6 unambiguously by `#6`, then target it by customLabel, gitBranch, and session.id prefix!
    let labelSix = await cli.run(arguments: ["label", "#6", "refund webhook"])
    #expect(labelSix.exitCode == 0)

    let handoffByLabel = await cli.run(arguments: ["handoff", "refund webhook"])
    #expect(handoffByLabel.exitCode == 0)

    let handoffByBranch = await cli.run(arguments: ["handoff", "@feat/webhooks"])
    #expect(handoffByBranch.exitCode == 0)
    #expect(handoffByBranch.stdout.contains("## Handoff: billing-worker"))

    let focusByPrefix = await cli.run(arguments: ["focus", "codex:focus"])
    #expect(focusByPrefix.exitCode == 0)
    #expect(focusByPrefix.stdout.contains("Focused /dev/ttys002"))

    // 4. `perch next` skips unfocusable Session #1 and focuses focusable Session #2!
    let nextRes = await cli.run(arguments: ["next"])
    #expect(nextRes.exitCode == 0)
    #expect(nextRes.stdout.contains("billing-worker"))
    #expect(nextRes.stdout.contains("Focused /dev/ttys002"))
    #expect(nextRes.stdout.contains("skipped 1 unfocusable session"))

    // 5. When NO attention sessions are focusable, `perch next` reports clearly with exit 1
    let unfocusOnlyDir = tempHome.appendingPathComponent("unfocus-only", isDirectory: true)
    let unfocusJournal = LocalEventJournal(directoryURL: unfocusOnlyDir)
    try unfocusJournal.append(SessionEvent(
        eventId: "uo-1", provider: .claudeCode, sessionId: "uo-s1", launchId: "claude:uo-1",
        kind: .approvalRequested, timestamp: t0, workingDirectory: "/tmp/no-tty-app", requestId: "r1"
    ))
    let unfocusCLI = PerchCLI(
        processProvider: EmptyProcessProvider(),
        discovery: SessionDiscovery(provider: EmptyProcessProvider()),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: unfocusJournal,
        focusCoordinator: coordinator,
        environment: env
    )
    let unfocusNext = await unfocusCLI.run(arguments: ["next"])
    #expect(unfocusNext.exitCode == 1)
    #expect(unfocusNext.stderr.contains("Focus unavailable"))
}

@Test func cliCustomizeSetsThemesAccessoriesNicknamesAndResetsCleanly() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("pp-cli-custom-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path]
    let cli = PerchCLI(
        processProvider: EmptyProcessProvider(),
        discovery: SessionDiscovery(provider: EmptyProcessProvider()),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: LocalEventJournal(directoryURL: dataDir),
        environment: env
    )

    let setRes = await cli.run(arguments: ["customize", "pip", "--theme", "midnight", "--accessory", "headphones", "--name", "Nova"])
    #expect(setRes.exitCode == 0)
    #expect(setRes.stdout.contains("Updated Nova (pip)"))
    #expect(setRes.stdout.contains("theme=midnight · accessory=headphones"))

    let jsonRes = await cli.run(arguments: ["customize", "--json"])
    #expect(jsonRes.exitCode == 0)
    #expect(jsonRes.stdout.contains("\"displayName\" : \"Nova\""))
    #expect(jsonRes.stdout.contains("\"accessory\" : \"headphones\""))

    let badTheme = await cli.run(arguments: ["customize", "pip", "--theme", "neon-unicorn"])
    #expect(badTheme.exitCode == 2)
    #expect(badTheme.stderr.contains("unknown theme"))

    let resetPip = await cli.run(arguments: ["customize", "--reset", "pip"])
    #expect(resetPip.exitCode == 0)
    #expect(resetPip.stdout.contains("[pip] Pip — theme=classic · accessory=none"))
}

private struct StaticOSProcessProvider: ProcessProvider {
    let entries: [LocalProcess]
    func snapshot() throws -> [LocalProcess] { entries }
}

@Test func cliAutoRetiresClosedSessionsWithTombstoneAndSupportsManualDismiss() async throws {
    let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("pp-cli-dismiss-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let dataDir = tempHome.appendingPathComponent("data", isDirectory: true)
    let env = ["HOME": tempHome.path, "PIXEL_PERCH_DATA_DIR": dataDir.path]
    let journal = LocalEventJournal(directoryURL: dataDir)

    let oldTime = Date().addingTimeInterval(-120)
    // Stale orphaned Claude hook session (its terminal/CLI already exited; no claude process in OS scan).
    try journal.append(SessionEvent(
        eventId: "dead-claude-1",
        provider: .claudeCode,
        sessionId: "dead-s1",
        launchId: "dead-l1",
        kind: .sessionStart,
        timestamp: oldTime,
        workingDirectory: "/tmp/closed-project",
        projectName: "closed-project"
    ))
    // Active Antigravity IDE session while Antigravity host process is running.
    try journal.append(SessionEvent(
        eventId: "live-agy-1",
        provider: .antigravity,
        sessionId: "agy-s1",
        launchId: "agy-l1",
        kind: .sessionStart,
        timestamp: Date().addingTimeInterval(-10),
        workingDirectory: "/tmp/active-ide",
        projectName: "active-ide"
    ))

    // Authoritative OS scan: shell + Antigravity host running, NO claude process.
    let provider = StaticOSProcessProvider(entries: [
        LocalProcess(
            identity: SessionCandidate.ProcessIdentity(pid: 100, startSeconds: 1_760_000_000, startMicroseconds: 0),
            parentPid: 1,
            executablePath: "/bin/zsh",
            arguments: ["-zsh"],
            terminal: "/dev/ttys001",
            workingDirectory: "/tmp"
        ),
        LocalProcess(
            identity: SessionCandidate.ProcessIdentity(pid: 200, startSeconds: 1_760_000_001, startMicroseconds: 0),
            parentPid: 1,
            executablePath: "/Applications/Antigravity.app/Contents/MacOS/Antigravity",
            arguments: ["Antigravity"],
            terminal: nil,
            workingDirectory: "/tmp/active-ide"
        )
    ])

    let cli = PerchCLI(
        processProvider: provider,
        discovery: SessionDiscovery(provider: provider),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        environment: env
    )

    // `perch status` auto-retires the closed Claude session and persists a `.sessionEnded` tombstone,
    // while keeping the live Antigravity IDE session.
    let status1 = await cli.run(arguments: ["status"])
    #expect(status1.exitCode == 0)
    #expect(!status1.stdout.contains("closed-project"))
    #expect(status1.stdout.contains("active-ide"))

    let persistedEvents = journal.loadEvents()
    #expect(persistedEvents.contains(where: { $0.kind == .sessionEnded && $0.launchId == "dead-l1" }))

    // Even a fresh CLI with EmptyProcessProvider (restart / non-authoritative replay) does NOT resurrect closed-project!
    let restartCLI = PerchCLI(
        processProvider: EmptyProcessProvider(),
        discovery: SessionDiscovery(provider: EmptyProcessProvider()),
        configManager: HookConfigManager(homeDirectory: tempHome, environment: env, helperExecutablePath: "/usr/local/bin/perch"),
        journal: journal,
        environment: env
    )
    let statusAfterRestart = await restartCLI.run(arguments: ["status"])
    #expect(!statusAfterRestart.stdout.contains("closed-project"))
    #expect(statusAfterRestart.stdout.contains("active-ide"))

    // Manual `perch dismiss #1 --json` dismisses the remaining Antigravity session persistently.
    let dismissRes = await cli.run(arguments: ["dismiss", "#1", "--json"])
    #expect(dismissRes.exitCode == 0)
    #expect(dismissRes.stdout.contains("\"dismissedCount\" : 1"))

    let statusFinal = await cli.run(arguments: ["status"])
    #expect(statusFinal.exitCode == 0)
    #expect(statusFinal.stdout.contains("0 active sessions"))
}




