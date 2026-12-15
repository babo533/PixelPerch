import Foundation
import SessionDiscovery

/// Single-writer actor that owns all live session state transitions, deduplication,
/// approval tracking, stuck-loop detection, cross-agent collision detection,
/// late-event suppression, PID-reuse reconciliation, and trustworthy summaries.
public actor SessionStore {
    public static let defaultCharacterRoster = ["pip", "moss", "fig", "sunny"]
    public static let loopAlertThreshold = 3

    private struct MutableSession {
        let id: String
        let characterSlot: Int
        let characterId: String
        var provider: SessionCandidate.Agent
        var sessionId: String
        var launchId: String
        var workingDirectory: String?
        var projectName: String
        var gitBranch: String?
        var gitCheckoutRoot: String?
        var terminal: String?
        var terminalApp: SessionCandidate.TerminalApp?
        var process: SessionCandidate.ProcessIdentity?
        var connectionState: ConnectionState
        var activityState: SessionState
        var activityLabel: String
        var activeTools: Set<String>
        var editedToolIds: Set<String>
        var activeSubagents: Set<String>
        var pendingRequests: [PendingRequest]
        var editedFilesInTurn: Int
        var hasEditedInSession: Bool
        var editedSinceLastVerification: Bool
        var consecutiveTestFailures: Int
        var consecutiveBuildFailures: Int
        var lastVerifiedOutcome: VerifiedOutcome?
        var milestones: [SessionMilestone]
        var revision: UInt64
        var lastSeenRevision: UInt64
        var customLabel: String?
        var stateEnteredAt: Date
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
                closedLaunchIds.insert(removed.launchId)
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

        let previousEffectiveState = effectiveState(for: session)
        let wasDiscoveredOnly = session.connectionState == .discoveredOnly

        // Refresh metadata when newly provided
        if let cwd = event.workingDirectory, !cwd.isEmpty {
            session.workingDirectory = cwd
            session.projectName = event.projectName ?? SessionCandidate.deriveProjectName(from: cwd) ?? session.projectName
            if let git = GitContext.resolve(workingDirectory: cwd) {
                session.gitBranch = event.gitBranch ?? git.branch ?? session.gitBranch
                session.gitCheckoutRoot = event.gitCheckoutRoot ?? git.checkoutRoot
            } else if event.gitCheckoutRoot == nil {
                // Moving out of a git repo clears stale checkout root and branch
                session.gitCheckoutRoot = nil
                if event.gitBranch == nil {
                    session.gitBranch = nil
                }
            }
        } else if let name = event.projectName, !name.isEmpty {
            session.projectName = name
        }
        if let branch = event.gitBranch, !branch.isEmpty {
            session.gitBranch = branch
        }
        if let root = event.gitCheckoutRoot, !root.isEmpty {
            session.gitCheckoutRoot = root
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
            session.consecutiveTestFailures = 0
            session.consecutiveBuildFailures = 0
            if session.activityState == .stale {
                session.activityState = .idle
                session.activityLabel = "Connected"
            } else if wasDiscoveredOnly || session.activityLabel.isEmpty {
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
                session.hasEditedInSession = true
                session.editedSinceLastVerification = true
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
                session.hasEditedInSession = true
                session.editedSinceLastVerification = true
                if let toolId = event.toolId {
                    session.editedToolIds.insert(toolId)
                }
            }
            bumpRevision(&session, milestone: nil, at: event.timestamp)

        case .toolFinished:
            session.connectionState = .connected
            if let toolId = event.toolId {
                session.activeTools.remove(toolId)
                // If this exact tool call had an active approval request (e.g. Claude PermissionRequest -> PostToolUse),
                // resolve ONLY that matching request while preserving unrelated pending requests.
                session.pendingRequests.removeAll { $0.id == toolId }
            }
            if let edited = event.editedFileCount, edited > 0 {
                let alreadyCounted = event.toolId.map { session.editedToolIds.contains($0) } ?? false
                if !alreadyCounted {
                    session.editedFilesInTurn += edited
                    session.hasEditedInSession = true
                    session.editedSinceLastVerification = true
                    if let toolId = event.toolId {
                        session.editedToolIds.insert(toolId)
                    }
                }
            }
            if let outcome = event.verifiedOutcome {
                session.lastVerifiedOutcome = outcome

                switch outcome {
                case .testsFailed:
                    session.consecutiveTestFailures += 1
                    session.activityLabel = "Tests failed"
                    if session.consecutiveTestFailures >= Self.loopAlertThreshold {
                        bumpRevision(&session, milestone: "Stuck in test loop (\(session.consecutiveTestFailures)x)", at: event.timestamp)
                    } else {
                        bumpRevision(&session, milestone: outcome.milestoneLabel?.capitalizedFirst, at: event.timestamp)
                    }

                case .testsPassed:
                    session.consecutiveTestFailures = 0
                    session.editedSinceLastVerification = false
                    if session.activeTools.isEmpty {
                        // Reserve "Tests passed" strictly for a verified pass result.
                        session.activityLabel = "Tests passed"
                    }
                    bumpRevision(&session, milestone: outcome.milestoneLabel?.capitalizedFirst, at: event.timestamp)

                case .buildFailed:
                    session.consecutiveBuildFailures += 1
                    session.activityLabel = "Build failed"
                    if session.consecutiveBuildFailures >= Self.loopAlertThreshold {
                        bumpRevision(&session, milestone: "Stuck in build loop (\(session.consecutiveBuildFailures)x)", at: event.timestamp)
                    } else {
                        bumpRevision(&session, milestone: outcome.milestoneLabel?.capitalizedFirst, at: event.timestamp)
                    }

                case .buildSucceeded:
                    session.consecutiveBuildFailures = 0
                    session.editedSinceLastVerification = false
                    if session.activeTools.isEmpty {
                        session.activityLabel = "Build succeeded"
                    }
                    bumpRevision(&session, milestone: outcome.milestoneLabel?.capitalizedFirst, at: event.timestamp)

                case .cancelled:
                    session.activityLabel = "Cancelled"
                    bumpRevision(&session, milestone: outcome.milestoneLabel?.capitalizedFirst, at: event.timestamp)

                case .completed:
                    bumpRevision(&session, milestone: nil, at: event.timestamp)
                }
            } else {
                bumpRevision(&session, milestone: nil, at: event.timestamp)
            }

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
                session.pendingRequests.removeFirst()
            }
            bumpRevision(&session, milestone: nil, at: event.timestamp)

        case .turnCompleted:
            session.connectionState = .connected
            session.activeTools.removeAll()
            session.editedToolIds.removeAll()
            // Any pending turn approvals were answered before the turn could finish.
            session.pendingRequests.removeAll()
            session.activityState = .readyForReview
            if session.lastVerifiedOutcome == .testsPassed && !session.editedSinceLastVerification {
                session.activityLabel = "Tests passed"
            } else if session.lastVerifiedOutcome == .testsFailed {
                session.activityLabel = "Tests failed"
            } else {
                session.activityLabel = "Ready for review"
            }
            let milestoneText = buildTurnMilestone(
                editedFiles: session.editedFilesInTurn,
                outcome: session.lastVerifiedOutcome,
                unverifiedEdits: session.editedSinceLastVerification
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

        let newEffectiveState = effectiveState(for: session)
        if newEffectiveState != previousEffectiveState || (wasDiscoveredOnly && session.connectionState == .connected) {
            session.stateEnteredAt = event.timestamp
        }

        sessionsById[sessionKey] = session
        return true
    }

    /// Reconciles live OS-discovered processes against active sessions.
    /// - Discovers already-running CLIs that started before hooks were installed (shown with limited status).
    /// - Merges matching candidates into existing hook-backed sessions (by exact process, terminal, or unique cwd)
    ///   without duplicating characters.
    /// - Removes characters whose OS process exited even if their `SessionEnd` hook never fired (e.g. `⌘W`, `Ctrl+C`,
    ///   Codex/Antigravity without `SessionEnd`, or unlinked hook sessions whose process is gone).
    /// - Returns retired hook-backed sessions so callers can record `.sessionEnded` tombstones and prevent zombie resurrection.
    @discardableResult
    public func reconcile(
        discovered: [SessionCandidate],
        at now: Date = Date(),
        osProcessScanAuthoritative: Bool = false,
        isAntigravityHostRunning: Bool = true,
        unlinkedCLIGraceSeconds: TimeInterval = 6.0,
        unbackedIDEIdleTimeoutSeconds: TimeInterval = 900.0
    ) -> [SessionSnapshot] {
        let liveIdentities = Set(discovered.map(\.process))
        var retiredHookSessions: [SessionSnapshot] = []

        func retireSession(key: String) {
            guard let removed = sessionsById.removeValue(forKey: key) else { return }
            closedLaunchIds.insert(removed.launchId)
            if let proc = removed.process {
                closedProcesses.insert(proc)
            }
            if removed.connectionState != .discoveredOnly {
                retiredHookSessions.append(makeSnapshot(removed, collisionWarning: nil))
            }
        }

        // 1. Remove any session bound to a confirmed OS process that is no longer running.
        let exitedKeys = sessionsById.compactMap { key, session -> String? in
            guard let proc = session.process else { return nil }
            return liveIdentities.contains(proc) ? nil : key
        }
        for key in exitedKeys {
            retireSession(key: key)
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
                    session.gitBranch = candidate.gitBranch
                    session.gitCheckoutRoot = candidate.gitCheckoutRoot
                } else {
                    if let branch = candidate.gitBranch { session.gitBranch = branch }
                    if let root = candidate.gitCheckoutRoot { session.gitCheckoutRoot = root }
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
                if let branch = candidate.gitBranch, session.gitBranch == nil { session.gitBranch = branch }
                if let root = candidate.gitCheckoutRoot, session.gitCheckoutRoot == nil { session.gitCheckoutRoot = root }
                sessionsById[existingKey] = session
                continue
            }

            // Third: bind an unlinked hook session sharing a unique (provider, normalizedWorkingDirectory)
            // so hooks whose stdin wasn't a TTY (e.g. Claude Code / Codex hooks via /bin/sh) attach to their
            // real OS process and disappear immediately when that terminal tab is closed.
            if let candCwd = normalizePath(candidate.workingDirectory) {
                let cwdMatches = sessionsById.filter {
                    $0.value.process == nil &&
                    $0.value.provider == candidate.agent &&
                    normalizePath($0.value.workingDirectory) == candCwd
                }
                let liveSameCwdCount = discovered.filter {
                    $0.agent == candidate.agent && normalizePath($0.workingDirectory) == candCwd
                }.count
                if cwdMatches.count == 1 && liveSameCwdCount == 1,
                   let existingKey = cwdMatches.keys.first,
                   var session = sessionsById[existingKey] {
                    session.process = candidate.process
                    session.terminal = candidate.terminal
                    if let app = candidate.terminalApp { session.terminalApp = app }
                    if let branch = candidate.gitBranch, session.gitBranch == nil { session.gitBranch = branch }
                    if let root = candidate.gitCheckoutRoot, session.gitCheckoutRoot == nil { session.gitCheckoutRoot = root }
                    sessionsById[existingKey] = session
                    continue
                }
            }

            // Fourth: create a discovered-only candidate character (preserves slot & merges later hooks)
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
                gitBranch: candidate.gitBranch,
                gitCheckoutRoot: candidate.gitCheckoutRoot,
                terminal: candidate.terminal,
                terminalApp: candidate.terminalApp,
                process: candidate.process,
                connectionState: .discoveredOnly,
                activityState: .idle,
                activityLabel: "Live — restart session once for hook updates",
                activeTools: [],
                editedToolIds: [],
                activeSubagents: [],
                pendingRequests: [],
                editedFilesInTurn: 0,
                hasEditedInSession: false,
                editedSinceLastVerification: false,
                consecutiveTestFailures: 0,
                consecutiveBuildFailures: 0,
                lastVerifiedOutcome: nil,
                milestones: [],
                revision: 1,
                lastSeenRevision: 1,
                customLabel: nil,
                stateEnteredAt: now,
                lastUpdatedAt: now
            )
            sessionsById[launchKey] = session
        }

        // 3. When backed by an authoritative OS process scan, retire orphaned unlinked sessions
        // whose terminal/CLI process no longer exists (or whose IDE host exited / went silent).
        if osProcessScanAuthoritative {
            let liveTerminalKeys = Set(discovered.map { "\($0.agent.rawValue)|\($0.terminal)" })
            let liveAgentCounts = Dictionary(grouping: discovered, by: \.agent).mapValues(\.count)

            let orphanedKeys = sessionsById.compactMap { key, session -> String? in
                guard session.process == nil else { return nil }
                let silence = max(0, now.timeIntervalSince(session.lastUpdatedAt))

                // If bound to a TTY that no longer hosts a live process of this provider -> closed!
                if let tty = session.terminal, !tty.isEmpty {
                    let ttyKey = "\(session.provider.rawValue)|\(tty)"
                    if !liveTerminalKeys.contains(ttyKey) && silence >= unlinkedCLIGraceSeconds {
                        return key
                    }
                }

                switch session.provider {
                case .claudeCode, .codex:
                    // Every live Claude Code or Codex CLI session has a real OS process.
                    // If it still has no live process after the brief startup grace window, it exited.
                    let hasLiveProviderProcess = (liveAgentCounts[session.provider] ?? 0) > 0
                    if !hasLiveProviderProcess && silence >= unlinkedCLIGraceSeconds {
                        return key
                    }
                    // Even if another session of the same provider is open in a different directory,
                    // an unlinked hook session whose cwd has no matching live candidate is closed.
                    if let sessionCwd = normalizePath(session.workingDirectory) {
                        let cwdStillLive = discovered.contains {
                            $0.agent == session.provider && normalizePath($0.workingDirectory) == sessionCwd
                        }
                        if !cwdStillLive && silence >= unlinkedCLIGraceSeconds {
                            return key
                        }
                    } else if silence >= unlinkedCLIGraceSeconds {
                        return key
                    }
                    return nil

                case .antigravity:
                    // Antigravity IDE chats run inside the IDE host without a standalone TTY CLI.
                    // Retire promptly if the Antigravity IDE app itself is no longer running,
                    // or after sustained inactivity once quiet/finished.
                    if !isAntigravityHostRunning && silence >= unlinkedCLIGraceSeconds {
                        return key
                    }
                    let state = effectiveState(for: session)
                    let isQuiet = (state == .idle || state == .readyForReview || state == .stale)
                    if isQuiet && silence >= unbackedIDEIdleTimeoutSeconds {
                        return key
                    }
                    return nil
                }
            }

            for key in orphanedKeys {
                retireSession(key: key)
            }
        }

        return retiredHookSessions
    }

    /// Manually dismisses a session (e.g. an IDE tab closed silently without emitting `SessionEnd`),
    /// returning a `.sessionEnded` tombstone event so the dismissal persists across restarts.
    @discardableResult
    public func dismiss(sessionId: String, at now: Date = Date()) -> SessionEvent? {
        guard let key = sessionsById[sessionId] != nil
            ? sessionId
            : sessionsById.first(where: { $0.value.launchId == sessionId || $0.value.sessionId == sessionId })?.key,
              let removed = sessionsById.removeValue(forKey: key)
        else {
            return nil
        }
        closedLaunchIds.insert(removed.launchId)
        if let proc = removed.process {
            closedProcesses.insert(proc)
        }
        return SessionEvent(
            eventId: "dismiss-\(UUID().uuidString)",
            provider: removed.provider,
            sessionId: removed.sessionId,
            launchId: removed.launchId,
            kind: .sessionEnded,
            timestamp: now,
            process: removed.process,
            terminal: removed.terminal,
            terminalApp: removed.terminalApp,
            workingDirectory: removed.workingDirectory,
            projectName: removed.projectName
        )
    }

    /// Marks active sessions (optionally filtered by provider) as stale after a disconnect.
    public func markDisconnected(provider: SessionCandidate.Agent? = nil, at now: Date = Date()) {
        for (key, var session) in sessionsById {
            if let provider, session.provider != provider { continue }
            session.connectionState = .stale
            session.activityState = .stale
            session.activityLabel = "Stale — disconnected"
            session.stateEnteredAt = now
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

    /// Sets or clears a user-pinned local task label for a live session.
    public func setCustomLabel(sessionId: String, label: String?) {
        let cleaned = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = (cleaned?.isEmpty == false) ? String(cleaned!.prefix(60)) : nil
        if var session = sessionsById[sessionId] {
            session.customLabel = finalLabel
            sessionsById[sessionId] = session
            return
        }
        if let key = sessionsById.first(where: { $0.value.launchId == sessionId || $0.value.sessionId == sessionId })?.key,
           var session = sessionsById[key] {
            session.customLabel = finalLabel
            sessionsById[key] = session
        }
    }

    /// Produces an immutable snapshot for the shelf UI, CLI, or status readers,
    /// including cross-agent checkout collision detection and stuck-loop escalation.
    public func snapshot(at now: Date = Date()) -> ShelfSnapshot {
        let collisionsBySession = detectCheckoutCollisions()

        let snapshots = sessionsById.values.map { session in
            makeSnapshot(session, collisionWarning: collisionsBySession[session.id])
        }
        let slotOrdered = snapshots.sorted { $0.characterSlot < $1.characterSlot }
        let priorityOrdered = snapshots.sorted { lhs, rhs in
            let lTier = Self.attentionTier(for: lhs)
            let rTier = Self.attentionTier(for: rhs)
            if lTier != rTier {
                return lTier > rTier
            }
            if lhs.pendingRequests.count != rhs.pendingRequests.count {
                return lhs.pendingRequests.count > rhs.pendingRequests.count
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
        let loopAlertCount = snapshots.filter { $0.loopAlert != nil }.count
        let collisionCount = snapshots.filter { $0.collisionWarning != nil }.count

        return ShelfSnapshot(
            generatedAt: now,
            sessions: slotOrdered,
            listOrder: priorityOrdered,
            pendingApprovalCount: pendingCount,
            unreadCount: unreadCount,
            loopAlertCount: loopAlertCount,
            collisionCount: collisionCount
        )
    }

    // MARK: - Private Helpers

    /// Explicit priority tier matching `perch next`:
    /// pending approval (3) -> stuck test/build loop (2) -> checkout collision (1) -> normal (0).
    private static func attentionTier(for snapshot: SessionSnapshot) -> Int {
        if !snapshot.pendingRequests.isEmpty { return 3 }
        if snapshot.loopAlert != nil { return 2 }
        if snapshot.collisionWarning != nil { return 1 }
        return 0
    }

    private func detectCheckoutCollisions() -> [String: CollisionWarning] {
        var groups: [String: [MutableSession]] = [:]
        for session in sessionsById.values {
            guard session.connectionState != .stale else { continue }
            guard let rawRoot = effectiveCheckoutKey(for: session), !rawRoot.isEmpty else { continue }
            let normalized = URL(fileURLWithPath: rawRoot, isDirectory: true).standardizedFileURL.path
            guard normalized != "/" else { continue }
            groups[normalized, default: []].append(session)
        }

        var result: [String: CollisionWarning] = [:]
        for (checkoutRoot, members) in groups where members.count >= 2 {
            // Trigger collision guard when at least one agent is actively working or has edited files in this shared tree.
            let anyMutatingOrWorking = members.contains {
                $0.hasEditedInSession || $0.editedFilesInTurn > 0 || $0.activityState == .working
            }
            guard anyMutatingOrWorking else { continue }

            let sortedMembers = members.sorted { $0.characterSlot < $1.characterSlot }
            let branch = sortedMembers.compactMap(\.gitBranch).first
            let projectName = sortedMembers.first?.projectName ?? URL(fileURLWithPath: checkoutRoot).lastPathComponent

            for member in sortedMembers {
                let others = sortedMembers.filter { $0.id != member.id }
                let otherIds = others.map(\.id)
                let otherChars = others.map { characterDisplayName($0.characterId) }
                let recommendation = HandoffBuilder.worktreeCommand(
                    projectName: projectName,
                    branch: branch,
                    suffix: "wt"
                )
                result[member.id] = CollisionWarning(
                    conflictingSessionIds: otherIds,
                    conflictingCharacters: otherChars,
                    checkoutRoot: checkoutRoot,
                    branch: branch,
                    recommendation: recommendation
                )
            }
        }
        return result
    }

    private func effectiveCheckoutKey(for session: MutableSession) -> String? {
        if let root = session.gitCheckoutRoot, !root.isEmpty {
            return root
        }
        if let cwd = session.workingDirectory, !cwd.isEmpty {
            if let resolved = GitContext.resolve(workingDirectory: cwd) {
                return resolved.checkoutRoot
            }
            return cwd
        }
        return nil
    }

    private func characterDisplayName(_ id: String) -> String {
        switch id.lowercased() {
        case "pip": return "Pip"
        case "moss": return "Moss"
        case "fig": return "Fig"
        case "sunny": return "Sunny"
        default: return id.capitalizedFirst
        }
    }

    private func findSessionId(for event: SessionEvent) -> String? {
        if sessionsById[event.launchId] != nil {
            return event.launchId
        }
        if let proc = event.process,
           let match = sessionsById.first(where: { $0.value.process == proc })?.key {
            return match
        }
        if !event.sessionId.isEmpty,
           let match = sessionsById.first(where: {
               $0.value.provider == event.provider && $0.value.sessionId == event.sessionId
           })?.key {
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
        // Merge hook event (or SessionEnd) into a unique discovered-only session sharing (provider, normalizedWorkingDirectory)
        if let eventCwd = normalizePath(event.workingDirectory) {
            let candidates = sessionsById.filter {
                $0.value.provider == event.provider &&
                normalizePath($0.value.workingDirectory) == eventCwd &&
                ($0.value.connectionState == .discoveredOnly || event.kind == .sessionEnded)
            }
            if candidates.count == 1, let match = candidates.keys.first {
                return match
            }
        }
        return nil
    }

    private func normalizePath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        return standardized.hasSuffix("/") && standardized.count > 1
            ? String(standardized.dropLast())
            : standardized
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

        let resolvedGit = GitContext.resolve(workingDirectory: event.workingDirectory)

        let session = MutableSession(
            id: key,
            characterSlot: slot,
            characterId: charId,
            provider: event.provider,
            sessionId: event.sessionId,
            launchId: event.launchId,
            workingDirectory: event.workingDirectory,
            projectName: fallbackName,
            gitBranch: event.gitBranch ?? resolvedGit?.branch,
            gitCheckoutRoot: event.gitCheckoutRoot ?? resolvedGit?.checkoutRoot,
            terminal: event.terminal,
            terminalApp: event.terminalApp,
            process: event.process,
            connectionState: .connected,
            activityState: .idle,
            activityLabel: "Connected",
            activeTools: [],
            editedToolIds: [],
            activeSubagents: [],
            pendingRequests: [],
            editedFilesInTurn: 0,
            hasEditedInSession: false,
            editedSinceLastVerification: false,
            consecutiveTestFailures: 0,
            consecutiveBuildFailures: 0,
            lastVerifiedOutcome: nil,
            milestones: [],
            revision: 0,
            lastSeenRevision: 0,
            customLabel: nil,
            stateEnteredAt: event.timestamp,
            lastUpdatedAt: event.timestamp
        )
        sessionsById[key] = session
        return key
    }

    private func effectiveState(for session: MutableSession) -> SessionState {
        if session.connectionState == .stale {
            return .stale
        }
        if !session.pendingRequests.isEmpty {
            return .awaitingApproval
        }
        return session.activityState
    }

    private func makeSnapshot(_ session: MutableSession, collisionWarning: CollisionWarning?) -> SessionSnapshot {
        let effectiveState = effectiveState(for: session)

        let loopAlert: LoopAlert?
        if session.consecutiveTestFailures >= Self.loopAlertThreshold {
            loopAlert = .testFailureLoop(count: session.consecutiveTestFailures)
        } else if session.consecutiveBuildFailures >= Self.loopAlertThreshold {
            loopAlert = .buildFailureLoop(count: session.consecutiveBuildFailures)
        } else {
            loopAlert = nil
        }

        let animation: CharacterAnimationState
        switch effectiveState {
        case .awaitingApproval:
            animation = .alert
        case .stale:
            animation = .sleeping
        case .working:
            animation = (loopAlert != nil || collisionWarning != nil) ? .alert : .typing
        case .readyForReview:
            if loopAlert != nil || collisionWarning != nil {
                animation = .alert
            } else {
                animation = (session.lastVerifiedOutcome == .testsPassed && !session.editedSinceLastVerification) ? .celebrate : .idle
            }
        case .idle:
            animation = (loopAlert != nil || collisionWarning != nil) ? .alert : .idle
        }

        let digest = buildDigestSummary(
            for: session,
            effectiveState: effectiveState,
            loopAlert: loopAlert,
            collisionWarning: collisionWarning
        )

        let focusAvailable: Bool
        if let app = session.terminalApp {
            if app.isIDE {
                let hasWorkspace = SessionCandidate.deriveProjectName(from: session.workingDirectory).map { $0 != "~" } ?? false
                focusAvailable = app.supportsVerifiedTabFocus && hasWorkspace
            } else if let terminal = session.terminal, SessionDiscovery.isValidTerminalPath(terminal) {
                focusAvailable = app.supportsVerifiedTabFocus
            } else {
                focusAvailable = false
            }
        } else {
            focusAvailable = false
        }

        let maxConsecutiveFailures = max(session.consecutiveTestFailures, session.consecutiveBuildFailures)

        return SessionSnapshot(
            id: session.id,
            characterSlot: session.characterSlot,
            characterId: session.characterId,
            provider: session.provider,
            sessionId: session.sessionId,
            launchId: session.launchId,
            projectName: session.projectName,
            workingDirectory: session.workingDirectory,
            gitBranch: session.gitBranch,
            gitCheckoutRoot: session.gitCheckoutRoot,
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
            consecutiveFailureCount: maxConsecutiveFailures,
            loopAlert: loopAlert,
            hasUnverifiedEdits: session.editedSinceLastVerification,
            collisionWarning: collisionWarning,
            customLabel: session.customLabel,
            stateEnteredAt: session.stateEnteredAt,
            lastUpdatedAt: session.lastUpdatedAt
        )
    }

    private func buildDigestSummary(
        for session: MutableSession,
        effectiveState: SessionState,
        loopAlert: LoopAlert?,
        collisionWarning: CollisionWarning?
    ) -> String {
        var parts: [String] = []

        if session.editedFilesInTurn > 0 {
            let n = session.editedFilesInTurn
            parts.append(n == 1 ? "Edited 1 file" : "Edited \(n) files")
        }
        if let outcome = session.lastVerifiedOutcome, let label = outcome.milestoneLabel {
            parts.append(label)
        }
        if effectiveState == .readyForReview && session.editedSinceLastVerification
            && session.lastVerifiedOutcome != .testsFailed && session.lastVerifiedOutcome != .buildFailed {
            parts.append("unverified edits")
        }
        if let loopAlert {
            parts.append(loopAlert.summary)
        }
        if let collisionWarning {
            parts.append("collision risk with \(collisionWarning.conflictingCharacters.joined(separator: ", "))")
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

    private func buildTurnMilestone(editedFiles: Int, outcome: VerifiedOutcome?, unverifiedEdits: Bool) -> String {
        var parts: [String] = []
        if editedFiles > 0 {
            parts.append(editedFiles == 1 ? "Edited 1 file" : "Edited \(editedFiles) files")
        }
        if let outcome, let label = outcome.milestoneLabel {
            parts.append(label)
        }
        if unverifiedEdits && outcome != .testsFailed && outcome != .buildFailed {
            parts.append("unverified edits")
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
