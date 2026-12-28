import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Gate classification policy mirrored from `team_board.py effective_approval_gates`
/// (ADR-003 §2.2). Default lists are duplicated from Python; any change must update both.
/// Fail-closed: any gate not in `auto` is treated as a pause gate.
public struct ApprovalGatePolicy: Sendable, Equatable {
    public static let defaultPause: [String] = ["schema_migration", "auth_permissions", "breaking_api", "push_to_main", "release_tag"]
    public static let defaultAuto: [String] = ["unit_tests", "docs", "chore"]
    public static let `default` = ApprovalGatePolicy(pause: defaultPause, auto: defaultAuto)

    public let pause: [String]
    public let auto: [String]

    public init(pause: [String], auto: [String]) {
        self.pause = pause
        self.auto = auto
    }
}

/// Snapshot of an `.agent-team/board.json` file containing only allowlisted,
/// non-sensitive workflow metadata. Never decodes descriptions, acceptance
/// criteria, history notes, review findings, QA summaries, messages, specs,
/// prompts, transcripts, `failed_attempts`, `config.routing`, or
/// `gate_approvals[].at`. Of gate data only gate names and approval actors are read.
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
        /// Sanitized gate names (<= 40 chars each, max 32).
        public let gates: [String]
        /// Gate names approved by actor `user` (max 32).
        public let userApprovedGates: [String]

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
            title: String? = nil,
            gates: [String] = [],
            userApprovedGates: [String] = []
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
            self.gates = gates
            self.userApprovedGates = userApprovedGates
        }

        /// Gates that still require human approval. Fail-closed: anything not in
        /// `policy.auto` and not approved by `user` is pending (mirrors ADR-003).
        public func pendingPauseGates(policy: ApprovalGatePolicy) -> [String] {
            gates.filter { !policy.auto.contains($0) && !userApprovedGates.contains($0) }
        }

        public func humanApprovalNeeded(policy: ApprovalGatePolicy) -> Bool {
            !pendingPauseGates(policy: policy).isEmpty
        }
    }

    public let schemaVersion: String
    public let project: String
    public let updatedAt: String
    public let maxCycles: Int
    public let tickets: [TicketSummary]
    public let approvalGates: ApprovalGatePolicy

    public var activeTickets: [TicketSummary] {
        tickets.filter { $0.status != "done" && $0.status != "wont_fix" }
    }

    public var escalationCount: Int {
        activeTickets.filter(\.escalationRequired).count
    }

    /// Active tickets with pending pause gates, in board order.
    public var humanApprovalTicketIds: [String] {
        activeTickets.filter { $0.humanApprovalNeeded(policy: approvalGates) }.map(\.id)
    }

    public var humanApprovalNeeded: Bool { !humanApprovalTicketIds.isEmpty }

    public init(
        schemaVersion: String,
        project: String,
        updatedAt: String,
        maxCycles: Int,
        tickets: [TicketSummary],
        approvalGates: ApprovalGatePolicy = .default
    ) {
        self.schemaVersion = schemaVersion
        self.project = project
        self.updatedAt = updatedAt
        self.maxCycles = maxCycles
        self.tickets = tickets
        self.approvalGates = approvalGates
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
        let approvalGates: RawApprovalGates?

        enum CodingKeys: String, CodingKey {
            case maxCycles = "max_cycles"
            case approvalGates = "approval_gates"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            maxCycles = try c.decodeIfPresent(Int.self, forKey: .maxCycles)
            // Lenient: a wrong-typed approval_gates section falls back to defaults.
            approvalGates = (try? c.decodeIfPresent(RawApprovalGates.self, forKey: .approvalGates)) ?? nil
        }
    }

    /// `config.approval_gates`; each key falls back to its default independently when
    /// missing or wrong-typed (mirrors Python `effective_approval_gates`).
    private struct RawApprovalGates: Decodable {
        let pause: [String]?
        let auto: [String]?

        enum CodingKeys: String, CodingKey {
            case pause, auto
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            pause = (try? c.decodeIfPresent([String].self, forKey: .pause)) ?? nil
            auto = (try? c.decodeIfPresent([String].self, forKey: .auto)) ?? nil
        }

        var policy: ApprovalGatePolicy {
            let resolvedPause: [String]
            if let pause, pause.allSatisfy(BoardStatusReader.isValidGateName) {
                resolvedPause = pause
            } else {
                resolvedPause = ApprovalGatePolicy.defaultPause
            }

            let resolvedAuto: [String]
            if let auto, auto.allSatisfy(BoardStatusReader.isValidGateName) {
                resolvedAuto = auto
            } else {
                resolvedAuto = ApprovalGatePolicy.defaultAuto
            }

            // Fail closed on pause/auto overlap: any gate listed in both stays a pause gate.
            let pauseSet = Set(resolvedPause)
            let safeAuto = resolvedAuto.filter { !pauseSet.contains($0) }
            return ApprovalGatePolicy(pause: resolvedPause, auto: safeAuto)
        }
    }

    /// Decodes only `gate` and `actor` of a `gate_approvals[]` entry; never `at`.
    private struct LossyApproval: Decodable {
        let gate: String?
        let actor: String?

        enum CodingKeys: String, CodingKey {
            case gate, actor
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            gate = (try? c.decodeIfPresent(String.self, forKey: .gate)) ?? nil
            actor = (try? c.decodeIfPresent(String.self, forKey: .actor)) ?? nil
        }
    }

    /// Placeholder used to advance an unkeyed container past an undecodable element.
    private struct EmptyDecodable: Decodable {
        init(from decoder: Decoder) throws {}
    }

    /// Array wrapper that drops elements which fail to decode instead of failing the whole array.
    private struct LossyArray<T: Decodable>: Decodable {
        let elements: [T]

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            var result: [T] = []
            while !container.isAtEnd {
                if let value = try? container.decode(T.self) {
                    result.append(value)
                } else {
                    // Advance past the failed element; bail out if even that fails.
                    guard (try? container.decode(EmptyDecodable.self)) != nil else { break }
                }
            }
            elements = result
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
        let gates: [String]
        let gateApprovals: [LossyApproval]

        enum CodingKeys: String, CodingKey {
            case id, status, priority, type, owner, title, gates
            case escalationRequired = "escalation_required"
            case blockedBy = "blocked_by"
            case codeRevision = "code_revision"
            case reviewCycles = "review_cycles"
            case qaCycles = "qa_cycles"
            case updatedAt = "updated_at"
            case gateApprovals = "gate_approvals"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // Pre-1.1 fields keep their existing (strict) semantics.
            id = try c.decode(String.self, forKey: .id)
            status = try c.decode(String.self, forKey: .status)
            priority = try c.decode(String.self, forKey: .priority)
            type = try c.decode(String.self, forKey: .type)
            owner = try c.decodeIfPresent(String.self, forKey: .owner)
            escalationRequired = try c.decodeIfPresent(Bool.self, forKey: .escalationRequired)
            blockedBy = try c.decodeIfPresent([String].self, forKey: .blockedBy)
            codeRevision = try c.decodeIfPresent(Int.self, forKey: .codeRevision)
            reviewCycles = try c.decodeIfPresent(Int.self, forKey: .reviewCycles)
            qaCycles = try c.decodeIfPresent(Int.self, forKey: .qaCycles)
            updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt)
            title = try c.decodeIfPresent(String.self, forKey: .title)
            // Schema 1.1 fields are lenient: wrong types yield [] rather than .malformed.
            gates = (try? c.decodeIfPresent([String].self, forKey: .gates)) ?? nil ?? []
            gateApprovals = ((try? c.decodeIfPresent(LossyArray<LossyApproval>.self, forKey: .gateApprovals)) ?? nil)?.elements ?? []
        }
    }

    private static let maxGatesPerTicket = 32

    /// Matches ASCII `^[a-z][a-z0-9_]{0,39}$` at the UTF-8 byte level.
    static func isValidGateName(_ s: String) -> Bool {
        let bytes = s.utf8
        guard (1...40).contains(bytes.count), let first = bytes.first else {
            return false
        }
        guard first >= UInt8(ascii: "a") && first <= UInt8(ascii: "z") else {
            return false
        }
        return bytes.dropFirst().allSatisfy { b in
            (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: "_")
        }
    }

    private static func sanitizeGateList(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for name in raw {
            let clean = sanitizeSingleLine(name, maxLength: 40)
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            result.append(clean)
            if result.count >= maxGatesPerTicket { break }
        }
        return result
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
                title: includeTitles ? raw.title.map { sanitizeSingleLine($0, maxLength: 120) } : nil,
                gates: sanitizeGateList(raw.gates),
                userApprovedGates: sanitizeGateList(
                    raw.gateApprovals.compactMap { $0.actor == "user" ? $0.gate : nil }
                )
            )
        }

        let snapshot = BoardStatusSnapshot(
            schemaVersion: rawBoard.schemaVersion,
            project: sanitizeSingleLine(rawBoard.project, maxLength: 80),
            updatedAt: sanitizeSingleLine(rawBoard.updatedAt, maxLength: 40),
            maxCycles: rawBoard.config.maxCycles ?? 3,
            tickets: tickets,
            approvalGates: rawBoard.config.approvalGates?.policy ?? .default
        )
        return .loaded(snapshot)
    }
}
