import Foundation
import SessionDiscovery

/// Single-writer actor that owns all live session state transitions, deduplication,
/// approval tracking, late-event suppression, PID-reuse reconciliation, and trustworthy summaries.
public actor SessionStore {
    public static let defaultCharacterRoster = ["owl", "robin", "cat", "penguin", "fox", "frog"]

    private struct MutableSession {
        let id: String
        let characterSlot: Int
        let characterId: String
        var provider: SessionCandidate.Agent
        var sessionId: String
        var launchId: String
        var workingDirectory: String?
        var projectName: String
        var terminal: String?
        var terminalApp: SessionCandidate.TerminalApp?
        var process: SessionCandidate.ProcessIdentity?
        var connectionState: ConnectionState
        var activityState: SessionState
        var activityLabel: String
        var activeTools: Set<String>
        var activeSubagents: Set<String>
        var pendingRequests: [PendingRequest]
        var editedFilesInTurn: Int
        var lastVerifiedOutcome: VerifiedOutcome?
        var milestones: [SessionMilestone]
        var revision: UInt64
        var lastSeenRevision: UInt64
        var lastUpdatedAt: Date
    }

    private var sessionsById: [String: MutableSession] = [:]
    private var closedLaunchIds: Set<String> = []
    private var closedProcesses: Set<SessionCandidate.ProcessIdentity> = []
    private var seenEventKeys: Set<String> = []
    private var seenEventOrder: [String] = []
    private var nextCharacterSlot: Int = 0
    private let maxMilestonesPerSession: Int
    private let maxDedupHistory: Int
    private let characterRoster: [String]

    public init(
        characterRoster: [String] = SessionStore.defaultCharacterRoster,
        maxMilestonesPerSession: Int = 12,
        maxDedupHistory: Int = 4096
    ) {
        self.characterRoster = characterRoster.isEmpty ? Self.defaultCharacterRoster : characterRoster
        self.maxMilestonesPerSession = max(1, maxMilestonesPerSession)
        self.maxDedupHistory = max(64, maxDedupHistory)
    }

    /// Applies an incoming hook/adapter event. Returns `true` if the event mutated state,
    /// or `false` if it was deduplicated, unsupported, or a late event from a closed launch.
    @discardableResult
    public func apply(_ event: SessionEvent) -> Bool {
        guard event.schemaVersion == SessionEvent.currentSchemaVersion else {
            return false
        }

        // Ignore late events from launches that have already exited.
        if closedLaunchIds.contains(event.launchId) {
            return false
        }
        if let proc = event.process, closedProcesses.contains(proc) {
            return false
        }

        // Deduplicate retried hooks deterministically.
        let dedupKey = deduplicationKey(for: event)
        guard recordDedupKey(dedupKey) else {
            return false
        }

        // Handle explicit session end.
        if event.kind == .sessionEnded {
            closedLaunchIds.insert(event.launchId)
            if let existing = findSessionId(for: event), let removed = sessionsById.removeValue(forKey: existing) {
                if let proc = removed.process {
                    closedProcesses.insert(proc)
                }
            }
            if let proc = event.process {
                closedProcesses.insert(proc)
            }
            return true
        }

        // Locate existing session (by launchId, verified process identity, or discovered candidate merge).
        let sessionKey = findOrCreateSession(for: event)
        guard var session = sessionsById[sessionKey] else { return false }

        // Guard against PID reuse: if the incoming event carries a different ProcessIdentity for the same PID,
        // reject merging into a stale launch.
        if let existingProc = session.process, let eventProc = event.process,
           existingProc.pid == eventProc.pid, existingProc != eventProc {
            return false
        }

        // Refresh metadata when newly provided
        if let cwd = event.workingDirectory, !cwd.isEmpty {
            session.workingDirectory = cwd
            session.projectName = event.projectName ?? SessionCandidate.deriveProjectName(from: cwd) ?? session.projectName
        } else if let name = event.projectName, !name.isEmpty {
            session.projectName = name
        }
        if let terminal = event.terminal, SessionDiscovery.isValidTerminalPath(terminal) {
            session.terminal = terminal
        }
        if let app = event.terminalApp {
            session.terminalApp = app
        }
        if let proc = event.process {
            session.process = proc
        }
        if !event.sessionId.isEmpty {
            session.sessionId = event.sessionId
        }
        session.launchId = event.launchId
        session.lastUpdatedAt = max(session.lastUpdatedAt, event.timestamp)

        switch event.kind {
        case .sessionStart, .sessionResume:
            session.connectionState = .connected
            if session.activityState == .stale {
                session.activityState = .idle
                session.activityLabel = "Connected"
            } else if session.activityLabel == "Discovered (waiting for hooks)" || session.activityLabel.isEmpty {
                session.activityState = .idle
                session.activityLabel = "Connected"
            }
            bumpRevision(&session, milestone: event.kind == .sessionResume ? "Resumed session" : nil, at: event.timestamp)

        case .activity:
            session.connectionState = .connected
            session.activityState = .working
            var hintEdited: Int?
            if let hint = event.activityHint {
                session.activityLabel = hint.displayLabel
                if case let .editingFiles(count) = hint {
                    hintEdited = max(1, count ?? 1)
                }
            } else {
                session.activityLabel = "Working"
            }
            if let edited = event.editedFileCount ?? hintEdited, edited > 0 {
                session.editedFilesInTurn += edited
            }
            bumpRevision(&session, milestone: nil, at: event.timestamp)

        case .toolStarted:
            session.connectionState = .connected
            session.activityState = .working
            if let toolId = event.toolId {
                session.activeTools.insert(toolId)
            }
            var hintEdited: Int?
            if let hint = event.activityHint {
                session.activityLabel = hint.displayLabel
                if case let .editingFiles(count) = hint {
                    hintEdited = max(1, count ?? 1)
                }
            } else {
                session.activityLabel = "Running tool"
            }
            if let edited = event.editedFileCount ?? hintEdited, edited > 0 {
                session.editedFilesInTurn += edited
            }
            bumpRevision(&session, milestone: nil, at: event.timestamp)

        case .toolFinished:
            session.connectionState = .connected
            if let toolId = event.toolId {
                session.activeTools.remove(toolId)
            }
            if let edited = event.editedFileCount, edited > 0 {
                session.editedFilesInTurn += edited
            }
            if let outcome = event.verifiedOutcome {
                session.lastVerifiedOutcome = outcome
                if let label = outcome.milestoneLabel {
                    bumpRevision(&session, milestone: label.capitalizedFirst, at: event.timestamp)
                } else {
                    bumpRevision(&session, milestone: nil, at: event.timestamp)
                }
                if outcome == .testsPassed && session.activeTools.isEmpty {
                    // Reserve "Tests passed" strictly for a verified pass result.
                    session.activityLabel = "Tests passed"
                } else if outcome == .testsFailed {
                    session.activityLabel = "Tests failed"
                } else if outcome == .buildFailed {
                    session.activityLabel = "Build failed"
                } else if outcome == .buildSucceeded && session.activeTools.isEmpty {
                    session.activityLabel = "Build succeeded"
                } else if outcome == .cancelled {
                    session.activityLabel = "Cancelled"
                }
            } else {
                bumpRevision(&session, milestone: nil, at: event.timestamp)
            }
            // Note: Finishing a background tool NEVER clears unrelated pendingRequests!

        case .approvalRequested:
            session.connectionState = .connected
            let reqId = event.requestId ?? "req-\(session.revision + 1)"
            let label: String
            if event.requestUnmatched {
                label = event.requestLabel ?? "Needs checking"
            } else {
                label = event.requestLabel ?? "Awaiting approval"
            }
            if !session.pendingRequests.contains(where: { $0.id == reqId }) {
                session.pendingRequests.append(PendingRequest(
                    id: reqId,
                    label: label,
                    createdAt: event.timestamp,
                    needsChecking: event.requestUnmatched
                ))
            }
            bumpRevision(&session, milestone: label, at: event.timestamp)

        case .approvalResolved:
            session.connectionState = .connected
            if let reqId = event.requestId {
                session.pendingRequests.removeAll { $0.id == reqId }
            } else if !session.pendingRequests.isEmpty {
                // Only clear oldest unmatched request if no specific requestId was given
                session.pendingRequests.removeFirst()
            }
            bumpRevision(&session, milestone: nil, at: event.timestamp)

        case .turnCompleted:
            session.connectionState = .connected
            session.activeTools.removeAll()
            session.activityState = .readyForReview
            if session.lastVerifiedOutcome == .testsPassed {
                session.activityLabel = "Tests passed"
            } else if session.lastVerifiedOutcome == .testsFailed {
                session.activityLabel = "Tests failed"
            } else {
                session.activityLabel = "Ready for review"
            }
            let milestoneText = buildTurnMilestone(
                editedFiles: session.editedFilesInTurn,
                outcome: session.lastVerifiedOutcome
            )
            bumpRevision(&session, milestone: milestoneText, at: event.timestamp)
            session.editedFilesInTurn = 0

        case .subagentStarted:
            session.connectionState = .connected
            session.activityState = .working
            let subId = event.subagentId ?? "sub-\(session.activeSubagents.count + 1)"
            session.activeSubagents.insert(subId)
            session.activityLabel = session.activeSubagents.count == 1
                ? "Running subagent"
                : "Running \(session.activeSubagents.count) subagents"
            bumpRevision(&session, milestone: nil, at: event.timestamp)

        case .subagentFinished:
            session.connectionState = .connected
            if let subId = event.subagentId {
                session.activeSubagents.remove(subId)
            } else if let first = session.activeSubagents.first {
                session.activeSubagents.remove(first)
            }
            if session.activeSubagents.isEmpty && session.activeTools.isEmpty && session.activityState == .working {
                session.activityLabel = "Working"
            }
            bumpRevision(&session, milestone: nil, at: event.timestamp)

        case .contextCompacted:
            session.connectionState = .connected
            session.activityLabel = "Compacting context"
            bumpRevision(&session, milestone: "Compacted context", at: event.timestamp)

        case .connectionLost:
            session.connectionState = .stale
            session.activityState = .stale
            session.activityLabel = "Stale — waiting for fresh update"
            bumpRevision(&session, milestone: "Connection lost", at: event.timestamp)

        case .sessionEnded:
            break
        }

        sessionsById[sessionKey] = session
        return true
    }

    /// Reconciles live OS-discovered processes against active sessions.
    /// - Discovers already-running CLIs that started before hooks were installed (shown with limited status).
    /// - Merges matching candidates into existing hook-backed sessions without duplicating characters.
    /// - Removes characters whose OS process exited even if their `SessionEnd` hook was lost.
    public func reconcile(discovered: [SessionCandidate], at now: Date = Date()) {
        let liveIdentities = Set(discovered.map(\.process))

        // 1. Remove any session bound to a confirmed OS process that is no longer running.
        let exitedKeys = sessionsById.compactMap { key, session -> String? in
            guard let proc = session.process else { return nil }
            return liveIdentities.contains(proc) ? nil : key
        }
        for key in exitedKeys {
            if let removed = sessionsById.removeValue(forKey: key) {
                closedLaunchIds.insert(removed.launchId)
                if let proc = removed.process {
                    closedProcesses.insert(proc)
                }
            }
        }

        // 2. Merge or create entries for live discovered processes.
        for candidate in discovered {
            if closedProcesses.contains(candidate.process) {
                continue
            }

            // First: exact process identity match
            if let existingKey = sessionsById.first(where: { $0.value.process == candidate.process })?.key,
               var session = sessionsById[existingKey] {
                session.terminal = candidate.terminal
                if let app = candidate.terminalApp { session.terminalApp = app }
                if let cwd = candidate.workingDirectory {
                    session.workingDirectory = cwd
                    session.projectName = candidate.projectName ?? session.projectName
                }
                sessionsById[existingKey] = session
                continue
            }

            // Second: merge into an existing hook session sharing (provider, terminal) that doesn't yet have a process identity
            if let existingKey = sessionsById.first(where: {
                $0.value.process == nil &&
                $0.value.provider == candidate.agent &&
                $0.value.terminal == candidate.terminal
            })?.key, var session = sessionsById[existingKey] {
                session.process = candidate.process
                if let app = candidate.terminalApp { session.terminalApp = app }
                if let cwd = candidate.workingDirectory, session.workingDirectory == nil {
                    session.workingDirectory = cwd
                    session.projectName = candidate.projectName ?? session.projectName
                }
                sessionsById[existingKey] = session
                continue
            }

            // Third: create a discovered-only candidate character (preserves slot & merges later hooks)
            let slot = nextCharacterSlot
            nextCharacterSlot += 1
            let charId = characterRoster[slot % characterRoster.count]
            let launchKey = "discovered:\(candidate.agent.rawValue):\(candidate.process.pid):\(candidate.process.startSeconds):\(candidate.process.startMicroseconds)"

            let session = MutableSession(
                id: launchKey,
                characterSlot: slot,
                characterId: charId,
                provider: candidate.agent,
                sessionId: launchKey,
                launchId: launchKey,
                workingDirectory: candidate.workingDirectory,
                projectName: candidate.projectName ?? "Terminal \(URL(fileURLWithPath: candidate.terminal).lastPathComponent)",
                terminal: candidate.terminal,
                terminalApp: candidate.terminalApp,
                process: candidate.process,
                connectionState: .discoveredOnly,
                activityState: .idle,
                activityLabel: "Discovered (waiting for hooks)",
                activeTools: [],
                activeSubagents: [],
                pendingRequests: [],
                editedFilesInTurn: 0,
                lastVerifiedOutcome: nil,
                milestones: [],
                revision: 1,
                lastSeenRevision: 1,
                lastUpdatedAt: now
            )
            sessionsById[launchKey] = session
        }
    }

    /// Marks active sessions (optionally filtered by provider) as stale after a disconnect.
    public func markDisconnected(provider: SessionCandidate.Agent? = nil, at now: Date = Date()) {
        for (key, var session) in sessionsById {
            if let provider, session.provider != provider { continue }
            session.connectionState = .stale
            session.activityState = .stale
            session.activityLabel = "Stale — disconnected"
            session.lastUpdatedAt = max(session.lastUpdatedAt, now)
            bumpRevision(&session, milestone: "Disconnected", at: now)
            sessionsById[key] = session
        }
    }

    /// Advances the last-seen marker strictly through `displayedRevision` ONLY after confirmed tab focus.
    /// Any events that arrived after `displayedRevision` remain unread!
    public func markFocused(sessionId: String, displayedRevision: UInt64) {
        guard var session = sessionsById[sessionId] else { return }
        session.lastSeenRevision = max(session.lastSeenRevision, min(displayedRevision, session.revision))
        sessionsById[sessionId] = session
    }

    /// Produces an immutable snapshot for the shelf UI, CLI, or status readers.
    public func snapshot(at now: Date = Date()) -> ShelfSnapshot {
        let snapshots = sessionsById.values.map(makeSnapshot)
        let slotOrdered = snapshots.sorted { $0.characterSlot < $1.characterSlot }
        let priorityOrdered = snapshots.sorted { lhs, rhs in
            if lhs.needsAttention != rhs.needsAttention {
                return lhs.needsAttention && !rhs.needsAttention
            }
            if lhs.hasUnreadUpdates != rhs.hasUnreadUpdates {
                return lhs.hasUnreadUpdates && !rhs.hasUnreadUpdates
            }
            if lhs.lastUpdatedAt != rhs.lastUpdatedAt {
                return lhs.lastUpdatedAt > rhs.lastUpdatedAt
            }
            return lhs.characterSlot < rhs.characterSlot
        }

        let pendingCount = snapshots.reduce(0) { $0 + $1.pendingRequests.count }
        let unreadCount = snapshots.filter(\.hasUnreadUpdates).count

        return ShelfSnapshot(
            generatedAt: now,
            sessions: slotOrdered,
            listOrder: priorityOrdered,
            pendingApprovalCount: pendingCount,
            unreadCount: unreadCount
        )
    }

    // MARK: - Private Helpers

    private func findSessionId(for event: SessionEvent) -> String? {
        if sessionsById[event.launchId] != nil {
            return event.launchId
        }
        if let proc = event.process,
           let match = sessionsById.first(where: { $0.value.process == proc })?.key {
            return match
        }
        // Merge hook event into a discovered-only process sharing (provider, terminal)
        if let terminal = event.terminal,
           let match = sessionsById.first(where: {
               $0.value.connectionState == .discoveredOnly &&
               $0.value.provider == event.provider &&
               $0.value.terminal == terminal
           })?.key {
            return match
        }
        return nil
    }

    private func findOrCreateSession(for event: SessionEvent) -> String {
        if let existing = findSessionId(for: event) {
            return existing
        }

        let slot = nextCharacterSlot
        nextCharacterSlot += 1
        let charId = characterRoster[slot % characterRoster.count]
        let key = event.launchId
        let fallbackName: String
        if let projectName = event.projectName, !projectName.isEmpty {
            fallbackName = projectName
        } else if let terminal = event.terminal {
            fallbackName = URL(fileURLWithPath: terminal).lastPathComponent
        } else {
            fallbackName = event.provider.displayName
        }

        let session = MutableSession(
            id: key,
            characterSlot: slot,
            characterId: charId,
            provider: event.provider,
            sessionId: event.sessionId,
            launchId: event.launchId,
            workingDirectory: event.workingDirectory,
            projectName: fallbackName,
            terminal: event.terminal,
            terminalApp: event.terminalApp,
            process: event.process,
            connectionState: .connected,
            activityState: .idle,
            activityLabel: "Connected",
            activeTools: [],
            activeSubagents: [],
            pendingRequests: [],
            editedFilesInTurn: 0,
            lastVerifiedOutcome: nil,
            milestones: [],
            revision: 0,
            lastSeenRevision: 0,
            lastUpdatedAt: event.timestamp
        )
        sessionsById[key] = session
        return key
    }

    private func makeSnapshot(_ session: MutableSession) -> SessionSnapshot {
        let effectiveState: SessionState
        if session.connectionState == .stale {
            effectiveState = .stale
        } else if !session.pendingRequests.isEmpty {
            effectiveState = .awaitingApproval
        } else {
            effectiveState = session.activityState
        }

        let animation: CharacterAnimationState
        switch effectiveState {
        case .awaitingApproval:
            animation = .alert
        case .working:
            animation = .typing
        case .readyForReview:
            animation = session.lastVerifiedOutcome == .testsPassed ? .celebrate : .idle
        case .stale:
            animation = .sleeping
        case .idle:
            animation = .idle
        }

        let digest = buildDigestSummary(for: session, effectiveState: effectiveState)
        let focusAvailable: Bool
        if let terminal = session.terminal, SessionDiscovery.isValidTerminalPath(terminal) {
            if let app = session.terminalApp {
                focusAvailable = app.supportsVerifiedTabFocus
            } else {
                // Unknown terminal app cannot guarantee verified focus
                focusAvailable = false
            }
        } else {
            focusAvailable = false
        }

        return SessionSnapshot(
            id: session.id,
            characterSlot: session.characterSlot,
            characterId: session.characterId,
            provider: session.provider,
            sessionId: session.sessionId,
            launchId: session.launchId,
            projectName: session.projectName,
            workingDirectory: session.workingDirectory,
            terminal: session.terminal,
            terminalApp: session.terminalApp,
            process: session.process,
            connectionState: session.connectionState,
            state: effectiveState,
            animationState: animation,
            activityLabel: session.activityLabel,
            digestSummary: digest,
            pendingRequests: session.pendingRequests,
            activeSubagentCount: session.activeSubagents.count,
            milestones: session.milestones,
            revision: session.revision,
            lastSeenRevision: session.lastSeenRevision,
            focusAvailable: focusAvailable,
            lastUpdatedAt: session.lastUpdatedAt
        )
    }

    private func buildDigestSummary(for session: MutableSession, effectiveState: SessionState) -> String {
        var parts: [String] = []

        if session.editedFilesInTurn > 0 {
            let n = session.editedFilesInTurn
            parts.append(n == 1 ? "Edited 1 file" : "Edited \(n) files")
        }
        if let outcome = session.lastVerifiedOutcome, let label = outcome.milestoneLabel {
            parts.append(label)
        }
        if !session.pendingRequests.isEmpty {
            if session.pendingRequests.contains(where: \.needsChecking) {
                parts.append("needs checking")
            } else {
                parts.append("awaiting approval")
            }
        }
        if session.activeSubagents.count > 0 {
            let n = session.activeSubagents.count
            parts.append(n == 1 ? "1 subagent active" : "\(n) subagents active")
        }

        if parts.isEmpty {
            return session.activityLabel
        }
        return parts.joined(separator: " · ")
    }

    private func buildTurnMilestone(editedFiles: Int, outcome: VerifiedOutcome?) -> String {
        var parts: [String] = []
        if editedFiles > 0 {
            parts.append(editedFiles == 1 ? "Edited 1 file" : "Edited \(editedFiles) files")
        }
        if let outcome, let label = outcome.milestoneLabel {
            parts.append(label)
        }
        if parts.isEmpty {
            return "Ready for review"
        }
        return parts.joined(separator: " · ")
    }

    private func bumpRevision(_ session: inout MutableSession, milestone: String?, at timestamp: Date) {
        session.revision += 1
        if let milestone, !milestone.isEmpty {
            session.milestones.append(SessionMilestone(
                revision: session.revision,
                summary: milestone,
                timestamp: timestamp
            ))
            if session.milestones.count > maxMilestonesPerSession {
                session.milestones.removeFirst(session.milestones.count - maxMilestonesPerSession)
            }
        }
    }

    private func deduplicationKey(for event: SessionEvent) -> String {
        if let eventId = event.eventId, !eventId.isEmpty {
            return "id:\(event.provider.rawValue):\(event.launchId):\(eventId)"
        }
        let tsMs = Int64((event.timestamp.timeIntervalSince1970 * 1000.0).rounded())
        return "fp:\(event.provider.rawValue):\(event.launchId):\(event.kind.rawValue):\(event.turnId ?? ""):\(event.toolId ?? ""):\(event.requestId ?? ""):\(event.subagentId ?? ""):\(tsMs)"
    }

    private func recordDedupKey(_ key: String) -> Bool {
        guard seenEventKeys.insert(key).inserted else {
            return false
        }
        seenEventOrder.append(key)
        if seenEventOrder.count > maxDedupHistory {
            let evicted = seenEventOrder.removeFirst()
            seenEventKeys.remove(evicted)
        }
        return true
    }
}

private extension String {
    var capitalizedFirst: String {
        guard let first else { return self }
        return String(first).uppercased() + dropFirst()
    }
}
