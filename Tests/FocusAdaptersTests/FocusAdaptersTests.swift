import FocusAdapters
import Foundation
import SessionDiscovery
import Testing

private struct MockCommandRunner: CommandRunner {
    let result: CommandExecutionResult
    func run(executable: String, arguments: [String]) throws -> CommandExecutionResult {
        result
    }
}

private struct MockProcessProvider: ProcessProvider {
    let processes: [LocalProcess]
    func snapshot() throws -> [LocalProcess] { processes }
}

@Test func appleTerminalFocusHandlesSuccessMovedTabClosedTabAmbiguousAndDeniedAutomation() {
    let target = FocusTarget(
        agent: .claudeCode,
        terminal: "/dev/ttys004",
        terminalApp: .appleTerminal
    )

    let focused = AppleTerminalFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "FOCUSED:/dev/ttys004\n", stderr: "")),
        isMacOS: true
    ).focus(target: target)
    #expect(focused == .focused(destination: "Apple Terminal (/dev/ttys004)"))

    let notFound = AppleTerminalFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "NOT_FOUND\n", stderr: "")),
        isMacOS: true
    ).focus(target: target)
    if case .unavailable = notFound {} else { Issue.record("Expected unavailable for closed tab") }

    let ambiguous = AppleTerminalFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "AMBIGUOUS\n", stderr: "")),
        isMacOS: true
    ).focus(target: target)
    if case .ambiguous = ambiguous {} else { Issue.record("Expected ambiguous for duplicate TTY") }

    let denied = AppleTerminalFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 1, stdout: "", stderr: "execution error: Not authorized to send Apple events to Terminal. (-1743)")),
        isMacOS: true
    ).focus(target: target)
    if case let .permissionDenied(guidance) = denied {
        #expect(guidance.contains("Automation"))
    } else {
        Issue.record("Expected permissionDenied")
    }
}

@Test func editorFocusAdapterSupportsAntigravityIDEAndRefusesAmbiguousOrMissingWorkspace() {
    let target = FocusTarget(
        agent: .antigravity,
        terminalApp: .antigravityIDE,
        workingDirectory: "/Users/dev/work/PixelPerch"
    )

    let focused = EditorFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "FOCUSED:PixelPerch\n", stderr: "")),
        isMacOS: true
    ).focus(target: target)
    #expect(focused == .focused(destination: "Antigravity IDE (PixelPerch)"))

    let ambiguous = EditorFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "AMBIGUOUS\n", stderr: "")),
        isMacOS: true
    ).focus(target: target)
    if case .ambiguous = ambiguous {} else { Issue.record("Expected ambiguous for duplicate IDE windows") }

    let noWorkspace = FocusTarget(agent: .antigravity, terminalApp: .antigravityIDE, workingDirectory: nil)
    let refused = EditorFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "FOCUSED:ignored", stderr: "")),
        isMacOS: true
    ).focus(target: noWorkspace)
    if case .unavailable = refused {} else { Issue.record("Expected unavailable when workspace path is missing") }
}

@Test func focusCoordinatorRefusesStaleSessionAfterPIDReuseOrTTYReuse() {
    let originalIdentity = SessionCandidate.ProcessIdentity(pid: 900, startSeconds: 1000, startMicroseconds: 0)
    let reusedIdentity = SessionCandidate.ProcessIdentity(pid: 900, startSeconds: 2000, startMicroseconds: 0)

    // Live OS now has a brand new process on the SAME PID & TTY!
    let liveProvider = MockProcessProvider(processes: [
        LocalProcess(
            identity: reusedIdentity,
            executablePath: "/usr/local/bin/claude",
            terminal: "/dev/ttys003",
            terminalApp: .appleTerminal
        )
    ])

    let coordinator = FocusCoordinator(
        discovery: SessionDiscovery(provider: liveProvider),
        adapters: [
            AppleTerminalFocusAdapter(
                runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "FOCUSED:/dev/ttys003", stderr: "")),
                isMacOS: true
            )
        ]
    )

    let staleTarget = FocusTarget(
        agent: .claudeCode,
        process: originalIdentity,
        terminal: "/dev/ttys003",
        terminalApp: .appleTerminal
    )
    let outcome = coordinator.focus(target: staleTarget)
    if case let .unavailable(reason) = outcome {
        #expect(reason.contains("untouched"))
    } else {
        Issue.record("Expected FocusCoordinator to refuse stale PID-reused session")
    }
}
