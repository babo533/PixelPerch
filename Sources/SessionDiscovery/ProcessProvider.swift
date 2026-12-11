import Foundation

/// A single raw process observation captured from the operating system.
public struct LocalProcess: Sendable, Equatable, Hashable {
    public let identity: SessionCandidate.ProcessIdentity
    public let parentPid: Int32?
    public let executablePath: String
    public let arguments: [String]
    public let terminal: String?
    public let workingDirectory: String?
    public let terminalApp: SessionCandidate.TerminalApp?

    public init(
        identity: SessionCandidate.ProcessIdentity,
        parentPid: Int32? = nil,
        executablePath: String,
        arguments: [String] = [],
        terminal: String?,
        workingDirectory: String? = nil,
        terminalApp: SessionCandidate.TerminalApp? = nil
    ) {
        self.identity = identity
        self.parentPid = parentPid
        self.executablePath = executablePath
        self.arguments = arguments
        self.terminal = terminal
        self.workingDirectory = workingDirectory
        self.terminalApp = terminalApp
    }
}

/// Errors raised while enumerating local user processes.
public enum DiscoveryError: Error, LocalizedError, Sendable, Equatable {
    case listingFailed
    case processListChanged
    case unsupportedPlatform(String)

    public var errorDescription: String? {
        switch self {
        case .listingFailed:
            return "Could not list processes for the current user."
        case .processListChanged:
            return "The process list changed rapidly during discovery. Try again."
        case let .unsupportedPlatform(platform):
            return "Live process discovery is not supported on \(platform)."
        }
    }
}

/// Abstraction over platform-specific process enumeration so discovery logic
/// can be tested deterministically on both macOS and Linux CI.
public protocol ProcessProvider: Sendable {
    func snapshot() throws -> [LocalProcess]
}

/// Default process provider for the active operating system.
public struct SystemProcessProvider: ProcessProvider {
    public init() {}

    public func snapshot() throws -> [LocalProcess] {
        #if canImport(Darwin)
        return try MacProcesses.snapshot()
        #elseif os(Linux)
        return try LinuxProcesses.snapshot()
        #else
        throw DiscoveryError.unsupportedPlatform("this operating system")
        #endif
    }
}
