import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Snapshot of an `.agent-team/board.json` file containing only allowlisted,
/// non-sensitive workflow metadata. Never decodes descriptions, acceptance
/// criteria, history notes, review findings, QA summaries, messages, specs,
/// prompts, or transcripts.
public struct BoardStatusSnapshot: Sendable, Equatable {
    public struct TicketSummary: Sendable, Equatable, Identifiable {
        public let id: String
        public let status: String
        public let priority: String
        public let type: String
        public let owner: String?
        public let escalationRequired: Bool
        public let blockedBy: [String]
        public let codeRevision: Int
        public let reviewCycles: Int
        public let qaCycles: Int
        public let updatedAt: String
        public let title: String?

        public init(
            id: String,
            status: String,
            priority: String,
            type: String,
            owner: String? = nil,
            escalationRequired: Bool = false,
            blockedBy: [String] = [],
            codeRevision: Int = 0,
            reviewCycles: Int = 0,
            qaCycles: Int = 0,
            updatedAt: String = "",
            title: String? = nil
        ) {
            self.id = id
            self.status = status
            self.priority = priority
            self.type = type
            self.owner = owner
            self.escalationRequired = escalationRequired
            self.blockedBy = blockedBy
            self.codeRevision = codeRevision
            self.reviewCycles = reviewCycles
            self.qaCycles = qaCycles
            self.updatedAt = updatedAt
            self.title = title
        }
    }

    public let schemaVersion: String
    public let project: String
    public let updatedAt: String
    public let maxCycles: Int
    public let tickets: [TicketSummary]

    public var activeTickets: [TicketSummary] {
        tickets.filter { $0.status != "done" && $0.status != "wont_fix" }
    }

    public var escalationCount: Int {
        activeTickets.filter(\.escalationRequired).count
    }

    public init(
        schemaVersion: String,
        project: String,
        updatedAt: String,
        maxCycles: Int,
        tickets: [TicketSummary]
    ) {
        self.schemaVersion = schemaVersion
        self.project = project
        self.updatedAt = updatedAt
        self.maxCycles = maxCycles
        self.tickets = tickets
    }
}

/// Non-fatal result produced by `BoardStatusReader`.
public enum BoardStatusResult: Sendable, Equatable {
    case loaded(BoardStatusSnapshot)
    case unchanged(BoardStatusSnapshot)
    case absent
    case unreadable
    case tooLarge(bytes: Int64)
    case incompatibleSchema(found: String)
    case malformed
}

/// Strictly read-only, lock-free atomic-inode reader for `.agent-team/board.json`
/// implementing the ADR-002 §6.2 contract.
///
/// Guarantees:
/// - Never writes, creates, renames, chmods, or locks any file inside `.agent-team/`.
/// - Opens `board.json` with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` and verifies `S_ISREG`.
/// - Enforces a hard `maxFileBytes` ceiling (default 16 MiB).
/// - Uses `(st_dev, st_ino, st_mtime_ns, st_size)` stat-cache skipping to avoid redundant JSON decoding.
/// - Enforces SemVer major version `1` compatibility and allowlist-only decoding.
public actor BoardStatusReader {
    public static let defaultMaxFileBytes: Int64 = 16 * 1024 * 1024
    public static let supportedMajorVersion: Int = 1

    private struct StatFingerprint: Equatable {
        let dev: Int64
        let ino: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    private let maxFileBytes: Int64
    private let includeTitles: Bool
    private var lastFingerprint: StatFingerprint?
    private var lastSnapshot: BoardStatusSnapshot?

    public init(
        maxFileBytes: Int64 = BoardStatusReader.defaultMaxFileBytes,
        includeTitles: Bool = true
    ) {
        self.maxFileBytes = maxFileBytes
        self.includeTitles = includeTitles
    }

    /// Reads `<repoRoot>/.agent-team/board.json` safely without creating or locking any files.
    public func read(fromRepositoryRoot repoRoot: URL) -> BoardStatusResult {
        let boardURL = repoRoot
            .appendingPathComponent(".agent-team", isDirectory: true)
            .appendingPathComponent("board.json", isDirectory: false)
        return read(boardFileURL: boardURL)
    }

    /// Reads an explicit `board.json` file URL safely with zero writes.
    public func read(boardFileURL: URL) -> BoardStatusResult {
        let path = boardFileURL.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                lastFingerprint = nil
                lastSnapshot = nil
                return .absent
            }
            return .unreadable
        }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return .unreadable
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .unreadable
        }

        let fileSize = Int64(st.st_size)
        if fileSize > maxFileBytes {
            return .tooLarge(bytes: fileSize)
        }

        #if os(macOS)
        let mtimeSec = Int(st.st_mtimespec.tv_sec)
        let mtimeNsec = Int(st.st_mtimespec.tv_nsec)
        #else
        let mtimeSec = Int(st.st_mtim.tv_sec)
        let mtimeNsec = Int(st.st_mtim.tv_nsec)
        #endif

        let fingerprint = StatFingerprint(
            dev: Int64(st.st_dev),
            ino: UInt64(st.st_ino),
            mtimeSec: mtimeSec,
            mtimeNsec: mtimeNsec,
            size: fileSize
        )
        if fingerprint == lastFingerprint, let cached = lastSnapshot {
            return .unchanged(cached)
        }

        guard let data = readAllBytes(fd: fd, expectedMax: Int(maxFileBytes)) else {
            return .unreadable
        }

        let decoded = Self.decodeAllowlist(data: data, includeTitles: includeTitles)
        if case .loaded(let snapshot) = decoded {
            lastFingerprint = fingerprint
            lastSnapshot = snapshot
        }
        return decoded
    }

    private func readAllBytes(fd: Int32, expectedMax: Int) -> Data? {
        var result = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return GlibcOrDarwinRead(fd: fd, buf: base, count: chunkSize)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 {
                break
            }
            result.append(contentsOf: buffer[0..<count])
            if result.count > expectedMax {
                return nil
            }
        }
        return result
    }

    private func GlibcOrDarwinRead(fd: Int32, buf: UnsafeMutableRawPointer, count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.read(fd, buf, count)
        #else
        return Glibc.read(fd, buf, count)
        #endif
    }

    /// Parses canonical ASCII SemVer `MAJOR.MINOR[.PATCH]` and returns `(major, minor)`.
    public static func parseSchemaVersion(_ raw: String) -> (major: Int, minor: Int)? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var nums: [Int] = []
        for part in parts {
            guard !part.isEmpty else { return nil }
            guard part.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            if part.count > 1 && part.first == "0" { return nil }
            guard let val = Int(part) else { return nil }
            nums.append(val)
        }
        return (nums[0], nums[1])
    }

    static func sanitizeSingleLine(_ raw: String, maxLength: Int) -> String {
        let scalars = raw.unicodeScalars.map { scalar -> Character in
            if CharacterSet.newlines.contains(scalar) || scalar.value < 0x20 || scalar.value == 0x7F {
                return " "
            }
            return Character(scalar)
        }
        let collapsed = String(scalars)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
        if collapsed.count <= maxLength {
            return collapsed
        }
        return String(collapsed.prefix(maxLength))
    }

    // Strict allowlist-only Decodable structs. All other fields are silently dropped.
    private struct RawBoard: Decodable {
        let schemaVersion: String
        let project: String
        let updatedAt: String
        let config: RawConfig
        let tickets: [RawTicket]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case project
            case updatedAt = "updated_at"
            case config
            case tickets
        }
    }

    private struct RawConfig: Decodable {
        let maxCycles: Int?

        enum CodingKeys: String, CodingKey {
            case maxCycles = "max_cycles"
        }
    }

    private struct RawTicket: Decodable {
        let id: String
        let status: String
        let priority: String
        let type: String
        let owner: String?
        let escalationRequired: Bool?
        let blockedBy: [String]?
        let codeRevision: Int?
        let reviewCycles: Int?
        let qaCycles: Int?
        let updatedAt: String?
        let title: String?

        enum CodingKeys: String, CodingKey {
            case id, status, priority, type, owner, title
            case escalationRequired = "escalation_required"
            case blockedBy = "blocked_by"
            case codeRevision = "code_revision"
            case reviewCycles = "review_cycles"
            case qaCycles = "qa_cycles"
            case updatedAt = "updated_at"
        }
    }

    public static func decodeAllowlist(data: Data, includeTitles: Bool = true) -> BoardStatusResult {
        // Peek schema_version first so incompatible major versions return a typed error.
        if let rootObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawVersion = rootObj["schema_version"] as? String {
            guard let parsed = parseSchemaVersion(rawVersion) else {
                return .incompatibleSchema(found: rawVersion)
            }
            guard parsed.major == supportedMajorVersion else {
                return .incompatibleSchema(found: rawVersion)
            }
        } else {
            return .malformed
        }

        let decoder = JSONDecoder()
        guard let rawBoard = try? decoder.decode(RawBoard.self, from: data) else {
            return .malformed
        }

        let tickets = rawBoard.tickets.map { raw in
            BoardStatusSnapshot.TicketSummary(
                id: sanitizeSingleLine(raw.id, maxLength: 32),
                status: sanitizeSingleLine(raw.status, maxLength: 32),
                priority: sanitizeSingleLine(raw.priority, maxLength: 8),
                type: sanitizeSingleLine(raw.type, maxLength: 24),
                owner: raw.owner.map { sanitizeSingleLine($0, maxLength: 32) },
                escalationRequired: raw.escalationRequired ?? false,
                blockedBy: (raw.blockedBy ?? []).map { sanitizeSingleLine($0, maxLength: 32) },
                codeRevision: raw.codeRevision ?? 0,
                reviewCycles: raw.reviewCycles ?? 0,
                qaCycles: raw.qaCycles ?? 0,
                updatedAt: sanitizeSingleLine(raw.updatedAt ?? "", maxLength: 40),
                title: includeTitles ? raw.title.map { sanitizeSingleLine($0, maxLength: 120) } : nil
            )
        }

        let snapshot = BoardStatusSnapshot(
            schemaVersion: rawBoard.schemaVersion,
            project: sanitizeSingleLine(rawBoard.project, maxLength: 80),
            updatedAt: sanitizeSingleLine(rawBoard.updatedAt, maxLength: 40),
            maxCycles: rawBoard.config.maxCycles ?? 3,
            tickets: tickets
        )
        return .loaded(snapshot)
    }
}
