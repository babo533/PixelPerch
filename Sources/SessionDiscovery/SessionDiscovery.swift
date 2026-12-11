import Foundation

public struct SessionCandidate: Codable, Equatable {
    public enum Agent: String, Codable {
        case claudeCode = "claude-code"
        case codex
    }

    public struct ProcessIdentity: Codable, Equatable, Hashable {
        public let pid: Int32
        public let startSeconds: UInt64
        public let startMicroseconds: UInt64
    }

    public let agent: Agent
    public let process: ProcessIdentity
    public let terminal: String
}

struct LocalProcess {
    let identity: SessionCandidate.ProcessIdentity
    let executablePath: String
    let terminal: String?
}

public struct SessionDiscovery {
    public init() {}

    public func scan() throws -> [SessionCandidate] {
        try Self.candidates(in: MacProcesses.snapshot())
    }

    static func candidates(in processes: [LocalProcess]) -> [SessionCandidate] {
        var seen = Set<SessionCandidate.ProcessIdentity>()
        return processes.compactMap { process in
            guard let terminal = process.terminal,
                  let agent = Self.agent(at: process.executablePath),
                  seen.insert(process.identity).inserted
            else { return nil }
            return SessionCandidate(agent: agent, process: process.identity, terminal: terminal)
        }
        .sorted { $0.process.pid < $1.process.pid }
    }

    private static func agent(at path: String) -> SessionCandidate.Agent? {
        let components = URL(fileURLWithPath: path).pathComponents
        switch components.last {
        case "claude":
            return .claudeCode
        case "codex":
            return .codex
        case let version? where components.dropLast().suffix(4) == [".local", "share", "claude", "versions"]:
            let versionParts = version.split(separator: ".", omittingEmptySubsequences: false)
            guard versionParts.count == 3, versionParts.allSatisfy({ Int($0) != nil }) else {
                return nil
            }
            return .claudeCode
        default:
            return nil
        }
    }
}
