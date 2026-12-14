import Foundation
import SessionDiscovery

/// Verified focus outcome returned to the UI/CLI. Pixel Perch never guesses a destination
/// from an active window or title when the verified target cannot be matched reliably.
public enum FocusOutcome: Codable, Equatable, Sendable {
    case focused(destination: String)
    case unavailable(reason: String)
    case ambiguous(reason: String)
    case permissionDenied(guidance: String)

    public var isFocused: Bool {
        if case .focused = self { return true }
        return false
    }
}

/// A verified live target that a focus adapter must validate before switching windows, tabs, or panes.
public struct FocusTarget: Codable, Equatable, Sendable {
    public let agent: SessionCandidate.Agent
    public let process: SessionCandidate.ProcessIdentity?
    public let terminal: String?
    public let terminalApp: SessionCandidate.TerminalApp
    public let workingDirectory: String?
    public let conversationId: String?

    public init(
        agent: SessionCandidate.Agent,
        process: SessionCandidate.ProcessIdentity? = nil,
        terminal: String? = nil,
        terminalApp: SessionCandidate.TerminalApp,
        workingDirectory: String? = nil,
        conversationId: String? = nil
    ) {
        self.agent = agent
        self.process = process
        self.terminal = terminal
        self.terminalApp = terminalApp
        self.workingDirectory = workingDirectory
        self.conversationId = conversationId
    }
}

/// Injectable script/command runner so Apple Terminal, iTerm2, tmux, kitty, WezTerm,
/// and IDE focus adapters can be thoroughly tested on both macOS and Linux CI.
public struct CommandExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol CommandRunner: Sendable {
    func run(executable: String, arguments: [String]) throws -> CommandExecutionResult
}

public struct ProcessCommandRunner: CommandRunner {
    public init() {}

    public func run(executable: String, arguments: [String]) throws -> CommandExecutionResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        // Drain stdout and stderr concurrently BEFORE waitUntilExit() so >64KB output on either
        // stream can never fill the OS pipe buffer and deadlock the child process.
        final class PipeDrainBox: @unchecked Sendable {
            let handle: FileHandle
            var data = Data()
            init(handle: FileHandle) { self.handle = handle }
        }

        let outBox = PipeDrainBox(handle: stdoutPipe.fileHandleForReading)
        let errBox = PipeDrainBox(handle: stderrPipe.fileHandleForReading)
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outBox.handle.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errBox.handle.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()

        return CommandExecutionResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBox.data, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self)
        )
    }
}

/// Abstraction implemented by each terminal, multiplexer, or IDE focus adapter.
public protocol FocusAdapter: Sendable {
    var supportedApps: Set<SessionCandidate.TerminalApp> { get }
    func focus(target: FocusTarget) -> FocusOutcome
}

/// Routes a user-initiated focus request after first verifying that the target process
/// (PID + start time + TTY) is still alive and has not been reused.
public struct FocusCoordinator: Sendable {
    private let discovery: SessionDiscovery?
    private let adapters: [any FocusAdapter]

    public init(
        discovery: SessionDiscovery? = SessionDiscovery(),
        adapters: [any FocusAdapter] = [
            AppleTerminalFocusAdapter(),
            ITerm2FocusAdapter(),
            TmuxFocusAdapter(),
            KittyFocusAdapter(),
            WezTermFocusAdapter(),
            EditorFocusAdapter()
        ]
    ) {
        self.discovery = discovery
        self.adapters = adapters
    }

    /// Verifies the live destination first, then dispatches to the matching focus adapter.
    /// Leaves the current window completely untouched if the target exited, was reused, or is ambiguous.
    public func focus(target: FocusTarget) -> FocusOutcome {
        // 1. If a ProcessIdentity is attached and live discovery is available, verify no exit or PID reuse occurred.
        if let expectedProcess = target.process, let discovery {
            if let live = try? discovery.scan() {
                guard let matched = live.first(where: { $0.process == expectedProcess }) else {
                    return .unavailable(reason: "That session is no longer running (or its PID/TTY was reused). Left the current window untouched.")
                }
                if let expectedTTY = target.terminal, matched.terminal != expectedTTY {
                    return .unavailable(reason: "Terminal identity changed since the session started. Left the current window untouched.")
                }
            }
        }

        // 2. Find an adapter supporting this terminal, multiplexer, or IDE host.
        guard let adapter = adapters.first(where: { $0.supportedApps.contains(target.terminalApp) }) else {
            return .unavailable(reason: "Verified tab focus is not yet available for \(target.terminalApp.displayName). Tracking continues normally.")
        }

        return adapter.focus(target: target)
    }
}
