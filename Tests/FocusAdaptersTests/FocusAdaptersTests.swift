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

private final class SequencedCommandRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: ([String]) -> CommandExecutionResult
    private(set) var recordedCalls: [[String]] = []

    init(handler: @escaping ([String]) -> CommandExecutionResult) {
        self.handler = handler
    }

    func run(executable: String, arguments: [String]) throws -> CommandExecutionResult {
        lock.lock()
        recordedCalls.append([executable] + arguments)
        lock.unlock()
        return handler(arguments)
    }
}

@Test func tmuxFocusAdapterSwitchesPaneChainsToOuterTerminalAndRefusesAmbiguity() {
    let paneTarget = FocusTarget(agent: .claudeCode, terminal: "/dev/pts/4", terminalApp: .tmux)

    // 1. Unique match + outer client attached -> chains to mocked outer terminal!
    let chainedRunner = SequencedCommandRunner { args in
        if args.contains("list-panes") {
            return .init(exitCode: 0, stdout: "/dev/pts/2\tmain\t0\t%0\n/dev/pts/4\tdev\t1\t%3\n", stderr: "")
        }
        if args.contains("list-clients") {
            return .init(exitCode: 0, stdout: "/dev/ttys009\tdev\n", stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let outerMock = AppleTerminalFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "FOCUSED:/dev/ttys009\n", stderr: "")),
        isMacOS: true
    )
    let tmuxChained = TmuxFocusAdapter(
        runner: chainedRunner,
        tmuxExecutable: "/usr/bin/tmux",
        tmuxSocket: nil,
        outerHostAdapters: [outerMock]
    )
    let chainedOutcome = tmuxChained.focus(target: paneTarget)
    #expect(chainedOutcome == .focused(destination: "tmux (dev:1 %3) → Apple Terminal (/dev/ttys009)"))
    #expect(chainedRunner.recordedCalls.contains { $0.contains("select-window") && $0.contains("dev:1") })
    #expect(chainedRunner.recordedCalls.contains { $0.contains("select-pane") && $0.contains("%3") })

    // 2. Detached tmux (no clients) still switches pane cleanly!
    let detachedRunner = SequencedCommandRunner { args in
        if args.contains("list-panes") {
            return .init(exitCode: 0, stdout: "/dev/pts/4\tdev\t1\t%3\n", stderr: "")
        }
        if args.contains("list-clients") {
            return .init(exitCode: 0, stdout: "", stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let detachedOutcome = TmuxFocusAdapter(
        runner: detachedRunner,
        tmuxExecutable: "/usr/bin/tmux",
        tmuxSocket: "perch-test",
        outerHostAdapters: []
    ).focus(target: paneTarget)
    #expect(detachedOutcome == .focused(destination: "tmux (dev:1 %3)"))

    // 3. Ambiguous duplicate pane TTY -> refuses cleanly
    let ambiguousRunner = MockCommandRunner(result: .init(
        exitCode: 0,
        stdout: "/dev/pts/4\ts1\t0\t%1\n/dev/pts/4\ts2\t0\t%2\n",
        stderr: ""
    ))
    let ambiguous = TmuxFocusAdapter(
        runner: ambiguousRunner,
        tmuxExecutable: "/usr/bin/tmux",
        tmuxSocket: nil,
        outerHostAdapters: []
    ).focus(target: paneTarget)
    if case .ambiguous = ambiguous {} else { Issue.record("Expected ambiguous for duplicate tmux pane TTY") }
}

@Test func kittyAndWezTermAdaptersFocusByPIDAndTTYAndRefuseAmbiguity() {
    // 1. Kitty unique PID match
    let kittyJSON = #"[{"id":1,"tabs":[{"id":2,"windows":[{"id":42,"pid":100,"cwd":"/work/app","foreground_processes":[{"pid":777}]}]}]}]"#
    let kittyRunner = SequencedCommandRunner { args in
        if args == ["@", "ls"] {
            return .init(exitCode: 0, stdout: kittyJSON, stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let kittyTarget = FocusTarget(
        agent: .codex,
        process: .init(pid: 777, startSeconds: 100, startMicroseconds: 0),
        terminal: "/dev/ttys005",
        terminalApp: .kitty,
        workingDirectory: "/work/app"
    )
    let kittyResult = KittyFocusAdapter(runner: kittyRunner, kittyExecutable: "/usr/bin/kitty").focus(target: kittyTarget)
    #expect(kittyResult == .focused(destination: "kitty (window 42)"))
    #expect(kittyRunner.recordedCalls.contains { $0 == ["/usr/bin/kitty", "@", "focus-window", "--match", "id:42"] })

    // 2. WezTerm unique tty_name match
    let wezJSON = #"[{"pane_id":11,"tty_name":"/dev/ttys008"},{"pane_id":12,"tty_name":"/dev/ttys009"}]"#
    let wezRunner = SequencedCommandRunner { args in
        if args == ["cli", "list", "--format", "json"] {
            return .init(exitCode: 0, stdout: wezJSON, stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let wezTarget = FocusTarget(agent: .claudeCode, terminal: "/dev/ttys009", terminalApp: .wezterm)
    let wezResult = WezTermFocusAdapter(runner: wezRunner, weztermExecutable: "/usr/bin/wezterm").focus(target: wezTarget)
    #expect(wezResult == .focused(destination: "WezTerm (pane 12, /dev/ttys009)"))
    #expect(wezRunner.recordedCalls.contains { $0 == ["/usr/bin/wezterm", "cli", "activate-pane", "--pane-id", "12"] })
}

@Test func tmuxFocusAdapterRunsSwitchClientAcrossDifferentTmuxSessions() {
    let paneTarget = FocusTarget(agent: .codex, terminal: "/dev/pts/8", terminalApp: .tmux)
    let crossSessionRunner = SequencedCommandRunner { args in
        if args.contains("list-panes") {
            return .init(exitCode: 0, stdout: "/dev/pts/8\tapi-sess\t2\t%5\n", stderr: "")
        }
        if args.contains("list-clients") {
            return .init(exitCode: 0, stdout: "/dev/ttys012\tmain-sess\n", stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let outerMock = AppleTerminalFocusAdapter(
        runner: MockCommandRunner(result: .init(exitCode: 0, stdout: "FOCUSED:/dev/ttys012\n", stderr: "")),
        isMacOS: true
    )
    let outcome = TmuxFocusAdapter(
        runner: crossSessionRunner,
        tmuxExecutable: "/usr/bin/tmux",
        tmuxSocket: nil,
        outerHostAdapters: [outerMock]
    ).focus(target: paneTarget)

    #expect(outcome == .focused(destination: "tmux (api-sess:2 %5) → Apple Terminal (/dev/ttys012)"))
    #expect(crossSessionRunner.recordedCalls.contains {
        $0 == ["/usr/bin/tmux", "switch-client", "-c", "/dev/ttys012", "-t", "api-sess"]
    })
}


