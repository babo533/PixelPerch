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

@Test func processCommandRunnerDrainsLargeStdoutAndStderrWithoutDeadlocking() throws {
    let runner = ProcessCommandRunner()
    // Emit >128KB to BOTH stdout and stderr concurrently using pure POSIX tools
    // (works in minimal Linux containers without python3 as well as macOS).
    let result = try runner.run(
        executable: "/bin/sh",
        arguments: ["-c", "dd if=/dev/zero bs=150000 count=1 2>/dev/null | tr '\\0' 'O'; dd if=/dev/zero bs=150000 count=1 2>/dev/null | tr '\\0' 'E' >&2"]
    )
    #expect(result.exitCode == 0)
    #expect(result.stdout.count == 150_000)
    #expect(result.stderr.count == 150_000)
}

@Test func appleScriptAdaptersGuardRunningAppsAndEscapeControlCharacters() {
    let terminalRunner = SequencedCommandRunner { _ in
        .init(exitCode: 0, stdout: "NOT_RUNNING\n", stderr: "")
    }
    let termTarget = FocusTarget(agent: .claudeCode, terminal: "/dev/ttys004", terminalApp: .appleTerminal)
    let termOutcome = AppleTerminalFocusAdapter(runner: terminalRunner, isMacOS: true).focus(target: termTarget)
    if case let .unavailable(reason) = termOutcome {
        #expect(reason.contains("not currently running"))
    } else {
        Issue.record("Expected unavailable when Apple Terminal is not running")
    }
    let termScript = terminalRunner.recordedCalls.first?.last ?? ""
    #expect(termScript.contains(#"if application "Terminal" is running then"#))

    let itermRunner = SequencedCommandRunner { _ in
        .init(exitCode: 0, stdout: "NOT_RUNNING\n", stderr: "")
    }
    let itermTarget = FocusTarget(agent: .claudeCode, terminal: "/dev/ttys005", terminalApp: .iTerm2)
    let itermOutcome = ITerm2FocusAdapter(runner: itermRunner, isMacOS: true).focus(target: itermTarget)
    if case let .unavailable(reason) = itermOutcome {
        #expect(reason.contains("not currently running"))
    } else {
        Issue.record("Expected unavailable when iTerm2 is not running")
    }
    let itermScript = itermRunner.recordedCalls.first?.last ?? ""
    #expect(itermScript.contains(#"if application "iTerm2" is running then"#))

    // EditorFocusAdapter must escape \r and \n in workspaceName so no raw newline breaks AppleScript literals.
    let editorRunner = SequencedCommandRunner { _ in
        .init(exitCode: 0, stdout: "NOT_FOUND\n", stderr: "")
    }
    let trickyTarget = FocusTarget(
        agent: .antigravity,
        terminalApp: .antigravityIDE,
        workingDirectory: "/tmp/repo\nwith\rcrlf"
    )
    _ = EditorFocusAdapter(runner: editorRunner, isMacOS: true).focus(target: trickyTarget)
    let editorScript = editorRunner.recordedCalls.first?.last ?? ""
    #expect(editorScript.contains(#"repo\nwith\rcrlf"#))
    #expect(!editorScript.contains("repo\nwith"))
}

@Test func wezTermAndKittyActivateMacOSAppsAndTmuxMultiClientChainsToWezTermAndKitty() {
    // 1. WezTerm activates macOS app with is-running guard
    let wezJSON = #"[{"pane_id":21,"tty_name":"/dev/ttys021"}]"#
    let wezRunner = SequencedCommandRunner { args in
        if args == ["cli", "list", "--format", "json"] {
            return .init(exitCode: 0, stdout: wezJSON, stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let wezAdapter = WezTermFocusAdapter(runner: wezRunner, weztermExecutable: "/usr/bin/wezterm", isMacOS: true)
    let wezOutcome = wezAdapter.focus(target: FocusTarget(agent: .claudeCode, terminal: "/dev/ttys021", terminalApp: .wezterm))
    #expect(wezOutcome == .focused(destination: "WezTerm (pane 21, /dev/ttys021)"))
    #expect(wezRunner.recordedCalls.contains { call in
        call.first == "/usr/bin/osascript" && (call.last?.contains(#"if application "WezTerm" is running then"#) == true)
    })

    // 2. Kitty activates macOS app with is-running guard
    let kittyJSON = #"[{"id":1,"tabs":[{"id":2,"windows":[{"id":88,"pid":200,"cwd":"/work/app","foreground_processes":[{"pid":9001}]}]}]}]"#
    let kittyRunner = SequencedCommandRunner { args in
        if args == ["@", "ls"] {
            return .init(exitCode: 0, stdout: kittyJSON, stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let kittyAdapter = KittyFocusAdapter(runner: kittyRunner, kittyExecutable: "/usr/bin/kitty", isMacOS: true)
    let kittyOutcome = kittyAdapter.focus(target: FocusTarget(
        agent: .codex,
        process: .init(pid: 9001, startSeconds: 100, startMicroseconds: 0),
        terminal: "/dev/ttys022",
        terminalApp: .kitty,
        workingDirectory: "/work/app"
    ))
    #expect(kittyOutcome == .focused(destination: "kitty (window 88)"))
    #expect(kittyRunner.recordedCalls.contains { call in
        call.first == "/usr/bin/osascript" && (call.last?.contains(#"if application "kitty" is running then"#) == true)
    })

    // 3. Multi-client tmux (2 clients on target session): chooses most recently active client and chains to WezTerm!
    let multiSameSessionRunner = SequencedCommandRunner { args in
        if args.contains("list-panes") {
            return .init(exitCode: 0, stdout: "/dev/pts/10\tdev\t0\t%7\n", stderr: "")
        }
        if args.contains("list-clients") {
            return .init(exitCode: 0, stdout: "/dev/ttys010\tdev\t1700000100\t4001\n/dev/ttys021\tdev\t1700000900\t4002\n", stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let tmuxMultiSame = TmuxFocusAdapter(
        runner: multiSameSessionRunner,
        tmuxExecutable: "/usr/bin/tmux",
        tmuxSocket: nil,
        outerHostAdapters: [wezAdapter]
    )
    let multiSameOutcome = tmuxMultiSame.focus(target: FocusTarget(agent: .claudeCode, terminal: "/dev/pts/10", terminalApp: .tmux))
    #expect(multiSameOutcome == .focused(destination: "tmux (dev:0 %7) → WezTerm (pane 21, /dev/ttys021)"))

    // 4. Multi-client tmux (2 clients on OTHER sessions, target detached): switches most recent client and chains to Kitty via client_pid!
    let multiDetachedRunner = SequencedCommandRunner { args in
        if args.contains("list-panes") {
            return .init(exitCode: 0, stdout: "/dev/pts/11\tbg-sess\t1\t%9\n", stderr: "")
        }
        if args.contains("list-clients") {
            return .init(exitCode: 0, stdout: "/dev/ttys030\tmain\t1700000100\t8001\n/dev/ttys031\tops\t1700000999\t9001\n", stderr: "")
        }
        return .init(exitCode: 0, stdout: "", stderr: "")
    }
    let tmuxMultiDetached = TmuxFocusAdapter(
        runner: multiDetachedRunner,
        tmuxExecutable: "/usr/bin/tmux",
        tmuxSocket: nil,
        outerHostAdapters: [kittyAdapter]
    )
    let multiDetachedOutcome = tmuxMultiDetached.focus(target: FocusTarget(agent: .codex, terminal: "/dev/pts/11", terminalApp: .tmux))
    #expect(multiDetachedOutcome == .focused(destination: "tmux (bg-sess:1 %9) → kitty (window 88)"))
    #expect(multiDetachedRunner.recordedCalls.contains {
        $0 == ["/usr/bin/tmux", "switch-client", "-c", "/dev/ttys031", "-t", "bg-sess"]
    })
}


