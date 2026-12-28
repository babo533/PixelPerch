import Foundation

/// Freezes session slot assignments `1...maxSlots` (default `9`) while a hold-modifier
/// or Quick Jump palette is active so live event bursts never shift numbers and cause mis-jumps.
public struct StableSlotIndex: Equatable, Sendable {
    public static let defaultMaxSlots = 9

    public let maxSlots: Int
    public private(set) var isFrozen: Bool = false
    private var slotToSessionId: [Int: String] = [:]
    private var sessionIdToSlot: [String: Int] = [:]

    public init(maxSlots: Int = StableSlotIndex.defaultMaxSlots) {
        self.maxSlots = max(1, maxSlots)
    }

    /// Freezes slots `1...maxSlots` from unique IDs in `orderedSessionIds`.
    /// No-op if already frozen so re-entry during a burst never reshuffles numbers.
    public mutating func beginHold(order orderedSessionIds: [String]) {
        guard !isFrozen else { return }
        assign(order: orderedSessionIds)
        isFrozen = true
    }

    /// When unfrozen: reassigns slots from `orderedSessionIds`.
    /// When frozen: leaves all live bindings untouched and vacates (sets `nil`) any slot
    /// whose session exited — NEVER reusing vacated slots for another session mid-hold.
    public mutating func sync(order orderedSessionIds: [String]) {
        guard isFrozen else {
            assign(order: orderedSessionIds)
            return
        }
        let liveIds = Set(orderedSessionIds)
        let exited = slotToSessionId.filter { !liveIds.contains($0.value) }
        for (slot, sessionId) in exited {
            slotToSessionId.removeValue(forKey: slot)
            sessionIdToSlot.removeValue(forKey: sessionId)
        }
    }

    /// Unfreezes; if `orderedSessionIds` is provided, immediately recomputes slots `1...maxSlots`.
    public mutating func endHold(refreshWith orderedSessionIds: [String]? = nil) {
        isFrozen = false
        if let orderedSessionIds {
            assign(order: orderedSessionIds)
        }
    }

    /// Explicitly unfreezes and recomputes slots `1...maxSlots` from `orderedSessionIds`.
    public mutating func refresh(order orderedSessionIds: [String]) {
        isFrozen = false
        assign(order: orderedSessionIds)
    }

    public func sessionId(forSlot slot: Int) -> String? {
        slotToSessionId[slot]
    }

    public func slot(forSessionId sessionId: String) -> Int? {
        sessionIdToSlot[sessionId]
    }

    public var occupiedSlots: [(slot: Int, sessionId: String)] {
        slotToSessionId.keys.sorted().compactMap { slot in
            slotToSessionId[slot].map { (slot: slot, sessionId: $0) }
        }
    }

    private mutating func assign(order orderedSessionIds: [String]) {
        slotToSessionId.removeAll(keepingCapacity: true)
        sessionIdToSlot.removeAll(keepingCapacity: true)
        var nextSlot = 1
        for id in orderedSessionIds {
            guard !id.isEmpty, sessionIdToSlot[id] == nil else { continue }
            guard nextSlot <= maxSlots else { break }
            slotToSessionId[nextSlot] = id
            sessionIdToSlot[id] = nextSlot
            nextSlot += 1
        }
    }
}

/// Case-insensitive multi-token AND filter for the Quick Jump palette.
public enum SessionQuickJumpFilter: Sendable {
    /// Preserves input order. Empty/whitespace query returns `sessions` unchanged.
    /// Splits `query` on whitespace; every token must appear as a case-insensitive substring
    /// in at least one of: `projectName`, `gitBranch`, `customLabel`,
    /// `provider.displayName` / `provider.rawValue`, `workingDirectory` basename,
    /// or linked `AgentTeamBadge` ticket IDs passed via `ticketIdsBySessionId`.
    public static func filter(
        _ sessions: [SessionSnapshot],
        query: String,
        ticketIdsBySessionId: [String: [String]] = [:]
    ) -> [SessionSnapshot] {
        let tokens = query
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.lowercased() }
        guard !tokens.isEmpty else { return sessions }

        return sessions.filter { session in
            var fields: [String] = [
                session.projectName.lowercased(),
                session.provider.displayName.lowercased(),
                session.provider.rawValue.lowercased(),
            ]
            if let branch = session.gitBranch, !branch.isEmpty {
                fields.append(branch.lowercased())
            }
            if let label = session.customLabel, !label.isEmpty {
                fields.append(label.lowercased())
            }
            if let cwd = session.workingDirectory, !cwd.isEmpty {
                let basename = URL(fileURLWithPath: cwd).lastPathComponent.lowercased()
                if !basename.isEmpty {
                    fields.append(basename)
                }
            }
            if let tickets = ticketIdsBySessionId[session.id] {
                for ticket in tickets where !ticket.isEmpty {
                    fields.append(ticket.lowercased())
                }
            }
            return tokens.allSatisfy { token in
                fields.contains { $0.contains(token) }
            }
        }
    }

    /// Maps each session ID to ticket IDs (`activeTicketId` + `escalationTicketIds` +
    /// `approvalTicketIds`) from matching `AgentTeamBadge` entries whose `repoRoot` equals
    /// or strictly prefixes (`repoRoot + "/"`) the session's `gitCheckoutRoot ?? workingDirectory`.
    public static func ticketIdsBySessionId(
        sessions: [SessionSnapshot],
        badges: [AgentTeamBadge]
    ) -> [String: [String]] {
        guard !sessions.isEmpty, !badges.isEmpty else { return [:] }
        let normalizedBadges = badges.map { badge in
            (root: normalizePath(badge.repoRoot), badge: badge)
        }
        var result: [String: [String]] = [:]
        for session in sessions {
            guard let rawPath = session.gitCheckoutRoot ?? session.workingDirectory, !rawPath.isEmpty else {
                continue
            }
            let sessionPath = normalizePath(rawPath)
            var seen = Set<String>()
            var tickets: [String] = []
            for entry in normalizedBadges where pathMatches(sessionPath, root: entry.root) {
                if let active = entry.badge.activeTicketId, !active.isEmpty, seen.insert(active).inserted {
                    tickets.append(active)
                }
                for id in entry.badge.escalationTicketIds where !id.isEmpty && seen.insert(id).inserted {
                    tickets.append(id)
                }
                for id in entry.badge.approvalTicketIds where !id.isEmpty && seen.insert(id).inserted {
                    tickets.append(id)
                }
            }
            if !tickets.isEmpty {
                result[session.id] = tickets
            }
        }
        return result
    }

    private static func normalizePath(_ raw: String) -> String {
        var standardized = URL(fileURLWithPath: raw).standardizedFileURL.path
        while standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    private static func pathMatches(_ sessionPath: String, root: String) -> Bool {
        if sessionPath == root { return true }
        if root == "/" { return sessionPath.hasPrefix("/") }
        return sessionPath.hasPrefix(root + "/")
    }
}
