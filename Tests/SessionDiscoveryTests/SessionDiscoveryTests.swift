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

@Test func keepsSeparateRunsAndDeduplicatesIdenticalObservations() {
    let first = process(11, path: "/usr/local/bin/claude")
    let second = process(12, path: "/usr/local/bin/claude", terminal: "/dev/ttys002")
    let reusedPID = process(11, start: 200, path: "/usr/local/bin/claude")

    let candidates = SessionDiscovery.candidates(in: [second, first, second])
    let later = SessionDiscovery.candidates(in: [reusedPID])

    #expect(candidates.map(\.process.pid) == [11, 12])
    #expect(candidates.map(\.terminal) == ["/dev/ttys001", "/dev/ttys002"])
    #expect(candidates.first?.process != later.first?.process)
}

private func process(
    _ pid: Int32, start: UInt64 = 100, path: String, terminal: String? = "/dev/ttys001"
) -> LocalProcess {
    LocalProcess(
        identity: .init(pid: pid, startSeconds: start, startMicroseconds: 0),
        executablePath: path,
        terminal: terminal
    )
}
