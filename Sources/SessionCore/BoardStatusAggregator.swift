import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// ADR-004: per-repo agent-team status for the notch. Strictly read-only (no writes,
// no `.lock` access, no subprocesses, no network). No SwiftUI/AppKit here.

/// UI-ready, privacy-safe per-repo status. Contains no free text except optional sanitized title.
public struct AgentTeamBadge: Sendable, Equatable, Identifiable {
    public static let maxListedTicketIds = 8

    public var id: String { repoRoot }
    /// Canonical absolute path of the directory containing `.agent-team/board.json`.
    public let repoRoot: String
    /// `board.project` (sanitized, <= 80 chars).
    public let project: String
    public let activeTicketId: String?
    public let activeTicketStatus: String?
    /// nil unless the aggregator was created with `includeTitles == true`.
    public let activeTicketTitle: String?
    public let activeCount: Int
    /// Active tickets with `escalation_required`, board order, max 8.
    public let escalationTicketIds: [String]
    /// Active tickets with pending pause gates, board order, max 8.
    public let approvalTicketIds: [String]

    public var escalationCount: Int { escalationTicketIds.count }
    public var humanApprovalNeeded: Bool { !approvalTicketIds.isEmpty }
    public var needsAttention: Bool { escalationCount > 0 || humanApprovalNeeded }

    public init(
        repoRoot: String,
        project: String,
        activeTicketId: String?,
        activeTicketStatus: String?,
        activeTicketTitle: String?,
        activeCount: Int,
        escalationTicketIds: [String],
        approvalTicketIds: [String]
    ) {
        self.repoRoot = repoRoot
        self.project = project
        self.activeTicketId = activeTicketId
        self.activeTicketStatus = activeTicketStatus
        self.activeTicketTitle = activeTicketTitle
        self.activeCount = activeCount
        self.escalationTicketIds = escalationTicketIds
        self.approvalTicketIds = approvalTicketIds
    }

    /// Pure mapping; nonisolated, deterministic.
    public static func make(repoRoot: String, snapshot: BoardStatusSnapshot) -> AgentTeamBadge {
        let active = snapshot.activeTickets
        let policy = snapshot.approvalGates
        let escalations = active.filter(\.escalationRequired).map(\.id)
        let approvals = snapshot.humanApprovalTicketIds

        let ranked = active.map { ticket in
            (ticket: ticket, bucket: statusBucket(ticket, policy: policy), priority: priorityRank(ticket.priority))
        }
        let best = ranked.min { lhs, rhs in
            if lhs.bucket != rhs.bucket { return lhs.bucket < rhs.bucket }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.ticket.updatedAt != rhs.ticket.updatedAt { return lhs.ticket.updatedAt > rhs.ticket.updatedAt }
            return lhs.ticket.id < rhs.ticket.id
        }?.ticket

        return AgentTeamBadge(
            repoRoot: repoRoot,
            project: snapshot.project,
            activeTicketId: best?.id,
            activeTicketStatus: best?.status,
            activeTicketTitle: best?.title,
            activeCount: active.count,
            escalationTicketIds: Array(escalations.prefix(maxListedTicketIds)),
            approvalTicketIds: Array(approvals.prefix(maxListedTicketIds))
        )
    }

    private static let workingStatuses: Set<String> = ["in_progress", "in_review", "changes_requested", "in_qa"]
    private static let queuedStatuses: Set<String> = ["qa_passed", "ready"]

    private static func statusBucket(_ ticket: BoardStatusSnapshot.TicketSummary, policy: ApprovalGatePolicy) -> Int {
        if ticket.escalationRequired { return 0 }
        if ticket.humanApprovalNeeded(policy: policy) { return 1 }
        if workingStatuses.contains(ticket.status) { return 2 }
        if queuedStatuses.contains(ticket.status) { return 3 }
        return 4
    }

    private static func priorityRank(_ priority: String) -> Int {
        switch priority {
        case "P0": return 0
        case "P1": return 1
        case "P2": return 2
        case "P3": return 3
        default: return 4
        }
    }
}

public struct AgentTeamAggregate: Sendable, Equatable {
    /// <= maxBoards, order = first appearance in input.
    public let badges: [AgentTeamBadge]
    /// Distinct board roots beyond the cap.
    public let droppedRootCount: Int

    public static let empty = AgentTeamAggregate(badges: [], droppedRootCount: 0)

    public init(badges: [AgentTeamBadge], droppedRootCount: Int) {
        self.badges = badges
        self.droppedRootCount = droppedRootCount
    }
}

/// Pure, synchronous repo-root discovery. All filesystem access goes through `probe` for tests.
public struct AgentTeamRootResolver: Sendable {
    public static let maxWalkDepth = 16
    static let maxSmallFileBytes = 4096

    public struct Probe: Sendable {
        /// lstat-based, does not follow symlinks.
        public var isRegularFile: @Sendable (String) -> Bool
        /// lstat-based, does not follow symlinks.
        public var isDirectory: @Sendable (String) -> Bool
        /// Reads <= 4096 bytes, nil on error.
        public var readSmallFile: @Sendable (String) -> String?

        public init(
            isRegularFile: @escaping @Sendable (String) -> Bool,
            readSmallFile: @escaping @Sendable (String) -> String?,
            isDirectory: @escaping @Sendable (String) -> Bool = { _ in false }
        ) {
            self.isRegularFile = isRegularFile
            self.isDirectory = isDirectory
            self.readSmallFile = readSmallFile
        }

        public static let live = Probe(
            isRegularFile: { path in
                var st = stat()
                guard lstat(path, &st) == 0 else { return false }
                return (st.st_mode & S_IFMT) == S_IFREG
            },
            readSmallFile: { path in
                AgentTeamRootResolver.liveReadSmallFile(path)
            },
            isDirectory: { path in
                var st = stat()
                guard lstat(path, &st) == 0 else { return false }
                return (st.st_mode & S_IFMT) == S_IFDIR
            }
        )
    }

    public let probe: Probe

    public init(probe: Probe = .live) {
        self.probe = probe
    }

    /// Returns the canonical directory containing `.agent-team/board.json`, or nil.
    public func boardRoot(forDirectory directory: String) -> String? {
        guard !directory.isEmpty else { return nil }
        let start = Self.canonicalize(directory)

        // Single bounded upward walk (including the start directory): stop at the
        // first `.git` boundary so a nested repo or linked worktree never inherits
        // a parent directory's board.
        var dir = start
        for _ in 0..<Self.maxWalkDepth {
            if hasBoard(dir) { return dir }
            let dotGit = Self.join(dir, ".git")
            if probe.isRegularFile(dotGit) {
                return worktreeCandidate(checkoutDir: dir, dotGitFile: dotGit)
            }
            if probe.isDirectory(dotGit) {
                return nil
            }
            if dir == "/" { break }
            dir = Self.parent(of: dir)
        }
        return nil
    }

    /// Dedupes by canonical board root preserving first-seen order; returns (kept <= cap, droppedCount).
    public func uniqueBoardRoots(forDirectories directories: [String], cap: Int) -> (roots: [String], dropped: Int) {
        Self.dedupe(directories.map { boardRoot(forDirectory: $0) }, cap: cap)
    }

    static func dedupe(_ candidates: [String?], cap: Int) -> (roots: [String], dropped: Int) {
        var seen = Set<String>()
        var distinct: [String] = []
        for case let root? in candidates where seen.insert(root).inserted {
            distinct.append(root)
        }
        let kept = Array(distinct.prefix(max(0, cap)))
        return (kept, distinct.count - kept.count)
    }

    private func hasBoard(_ dir: String) -> Bool {
        probe.isRegularFile(Self.join(Self.join(dir, ".agent-team"), "board.json"))
    }

    private func worktreeCandidate(checkoutDir: String, dotGitFile: String) -> String? {
        guard let contents = probe.readSmallFile(dotGitFile) else { return nil }
        let line = contents
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let prefix = "gitdir:"
        guard line.hasPrefix(prefix) else { return nil }
        let rawGitDir = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard !rawGitDir.isEmpty else { return nil }
        let gitDir = Self.resolve(rawGitDir, relativeTo: checkoutDir)

        let rawCommon = probe.readSmallFile(Self.join(gitDir, "commondir"))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let commonRel = (rawCommon?.isEmpty ?? true) ? "../.." : rawCommon!
        let common = Self.resolve(commonRel, relativeTo: gitDir)

        let lastComponent = common.split(separator: "/").last.map(String.init) ?? ""
        let candidate = lastComponent == ".git" ? Self.parent(of: common) : common
        let canonical = Self.canonicalize(candidate)
        return hasBoard(canonical) ? canonical : nil
    }

    // MARK: - Path helpers (pure string ops on absolute paths)

    static func canonicalize(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func resolve(_ path: String, relativeTo base: String) -> String {
        let absolute = path.hasPrefix("/") ? path : join(base, path)
        return URL(fileURLWithPath: absolute).standardizedFileURL.path
    }

    static func join(_ dir: String, _ component: String) -> String {
        dir.hasSuffix("/") ? dir + component : dir + "/" + component
    }

    static func parent(of path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
        if slash == trimmed.startIndex { return "/" }
        return String(trimmed[trimmed.startIndex..<slash])
    }

    static func liveReadSmallFile(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxSmallFileBytes)
        var total = 0
        while total < maxSmallFileBytes {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                #if canImport(Darwin)
                return Darwin.read(fd, base + total, maxSmallFileBytes - total)
                #else
                return Glibc.read(fd, base + total, maxSmallFileBytes - total)
                #endif
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            total += n
        }
        return String(decoding: buffer[0..<total], as: UTF8.self)
    }
}

/// Owns one BoardStatusReader per root so each keeps its own stat-fingerprint cache.
public actor BoardStatusAggregator {
    public static let defaultMaxBoards = 4

    private struct RootMemo {
        let root: String?
        let expires: Date
    }

    private let maxBoards: Int
    private let includeTitles: Bool
    private let resolver: AgentTeamRootResolver
    private let rootCacheTTL: TimeInterval
    private let now: @Sendable () -> Date
    private var rootMemo: [String: RootMemo] = [:]
    private var readers: [String: BoardStatusReader] = [:]

    public init(
        maxBoards: Int = BoardStatusAggregator.defaultMaxBoards,
        includeTitles: Bool = false,
        resolver: AgentTeamRootResolver = AgentTeamRootResolver(),
        rootCacheTTL: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxBoards = maxBoards
        self.includeTitles = includeTitles
        self.resolver = resolver
        self.rootCacheTTL = rootCacheTTL
        self.now = now
    }

    /// `directories`: for each live session, `gitCheckoutRoot ?? workingDirectory` (empties ignored),
    /// passed in session display order. Never throws; never writes.
    public func refresh(directories: [String]) async -> AgentTeamAggregate {
        let timestamp = now()
        let inputs = directories.filter { !$0.isEmpty }

        var nextMemo: [String: RootMemo] = [:]
        var candidates: [String?] = []
        candidates.reserveCapacity(inputs.count)
        for directory in inputs {
            if let memo = nextMemo[directory] {
                candidates.append(memo.root)
                continue
            }
            let memo: RootMemo
            if let cached = rootMemo[directory], cached.expires > timestamp {
                memo = cached
            } else {
                memo = RootMemo(
                    root: resolver.boardRoot(forDirectory: directory),
                    expires: timestamp.addingTimeInterval(rootCacheTTL)
                )
            }
            nextMemo[directory] = memo
            candidates.append(memo.root)
        }
        // Prune memo to directories seen in this call (bounded by live sessions).
        rootMemo = nextMemo

        let (roots, dropped) = AgentTeamRootResolver.dedupe(candidates, cap: maxBoards)

        // Evict readers for roots no longer kept (at most `maxBoards` live readers).
        var keptReaders: [String: BoardStatusReader] = [:]
        for root in roots {
            keptReaders[root] = readers[root] ?? BoardStatusReader(includeTitles: includeTitles)
        }
        readers = keptReaders

        var badges: [AgentTeamBadge] = []
        var absentRoots: Set<String> = []
        for root in roots {
            guard let reader = keptReaders[root] else { continue }
            let result = await reader.read(fromRepositoryRoot: URL(fileURLWithPath: root, isDirectory: true))
            switch result {
            case .loaded(let snapshot), .unchanged(let snapshot):
                let badge = AgentTeamBadge.make(repoRoot: root, snapshot: snapshot)
                if badge.activeCount > 0 {
                    badges.append(badge)
                }
            case .absent:
                absentRoots.insert(root)
            case .unreadable, .tooLarge, .incompatibleSchema, .malformed:
                break
            }
        }

        if !absentRoots.isEmpty {
            // Invalidate memo entries pointing at boards that disappeared.
            rootMemo = rootMemo.filter { entry in
                guard let root = entry.value.root else { return true }
                return !absentRoots.contains(root)
            }
        }

        return AgentTeamAggregate(badges: badges, droppedRootCount: dropped)
    }
}

/// Edge-trigger detector for notifications; pure value type.
public struct AgentTeamAlert: Sendable, Equatable, Hashable {
    public enum Kind: String, Sendable {
        case escalation, approval
    }

    public let kind: Kind
    public let repoRoot: String
    public let project: String
    public let ticketId: String

    public var key: String { "board:\(repoRoot):\(ticketId):\(kind.rawValue)" }

    public init(kind: Kind, repoRoot: String, project: String, ticketId: String) {
        self.kind = kind
        self.repoRoot = repoRoot
        self.project = project
        self.ticketId = ticketId
    }
}

public struct AgentTeamAlertTracker: Sendable, Equatable {
    private var primedRoots: Set<String> = []
    private var activeKeysByRoot: [String: Set<String>] = [:]

    public var activeKeys: Set<String> {
        activeKeysByRoot.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    }

    public var isPrimed: Bool { !primedRoots.isEmpty }

    public init() {}

    /// Returns alerts for keys that are active now but were not previously active for that root.
    /// Each `repoRoot` primes silently the first time it is observed (returns []), so app launch,
    /// an initial empty refresh, or a newly discovered repo never re-notifies existing alerts.
    /// Absent roots retain their stored keys so temporary drops (e.g. top-4 cap or closed session)
    /// do not re-notify on return; keys cleared while a root is present alert again if re-entered.
    public mutating func update(with badges: [AgentTeamBadge]) -> [AgentTeamAlert] {
        var alertsByRoot: [String: [AgentTeamAlert]] = [:]
        var keysByRoot: [String: Set<String>] = [:]
        var rootOrder: [String] = []

        for badge in badges {
            let root = badge.repoRoot
            if keysByRoot[root] == nil {
                keysByRoot[root] = []
                alertsByRoot[root] = []
                rootOrder.append(root)
            }
            let escalations = badge.escalationTicketIds.map {
                AgentTeamAlert(kind: .escalation, repoRoot: root, project: badge.project, ticketId: $0)
            }
            let approvals = badge.approvalTicketIds.map {
                AgentTeamAlert(kind: .approval, repoRoot: root, project: badge.project, ticketId: $0)
            }
            for alert in escalations + approvals where keysByRoot[root]!.insert(alert.key).inserted {
                alertsByRoot[root]!.append(alert)
            }
        }

        var emitted: [AgentTeamAlert] = []
        for root in rootOrder {
            let currentKeys = keysByRoot[root] ?? []
            let currentAlerts = alertsByRoot[root] ?? []
            if primedRoots.insert(root).inserted {
                activeKeysByRoot[root] = currentKeys
            } else {
                let previousKeys = activeKeysByRoot[root] ?? []
                emitted.append(contentsOf: currentAlerts.filter { !previousKeys.contains($0.key) })
                activeKeysByRoot[root] = currentKeys
            }
        }
        return emitted
    }
}
