import Foundation
import SessionDiscovery

/// Shared, privacy-safe event and snapshot models for Pixel Perch's single-writer session core.
/// By design, raw prompts, shell commands, tool output, and transcripts are never represented here.

public enum ActivityHint: Codable, Equatable, Hashable, Sendable {
    case runningTests
    case building
    case editingFiles(count: Int?)
    case readingCode
    case searching
    case runningCommand
    case thinking
    case waitingForInput
    case compactingContext
    case label(String)

    public var displayLabel: String {
        switch self {
        case .runningTests:
            return "Running tests"
        case .building:
            return "Building"
        case let .editingFiles(count):
            if let count, count > 1 { return "Editing \(count) files" }
            if count == 1 { return "Editing 1 file" }
            return "Editing files"
        case .readingCode:
            return "Reading code"
        case .searching:
            return "Searching codebase"
        case .runningCommand:
            return "Running command"
        case .thinking:
            return "Working"
        case .waitingForInput:
            return "Awaiting input"
        case .compactingContext:
            return "Compacting context"
        case let .label(text):
            return text
        }
    }
}

public enum VerifiedOutcome: String, Codable, Equatable, Hashable, Sendable {
    case testsPassed = "tests-passed"
    case testsFailed = "tests-failed"
    case buildSucceeded = "build-succeeded"
    case buildFailed = "build-failed"
    case cancelled
    case completed

    public var milestoneLabel: String? {
        switch self {
        case .testsPassed: return "tests passed"
        case .testsFailed: return "tests failed"
        case .buildSucceeded: return "build succeeded"
        case .buildFailed: return "build failed"
        case .cancelled: return "cancelled"
        case .completed: return nil
        }
    }
}

public enum SessionEventKind: String, Codable, Equatable, Hashable, Sendable {
    case sessionStart = "session-start"
    case sessionResume = "session-resume"
    case activity
    case toolStarted = "tool-started"
    case toolFinished = "tool-finished"
    case approvalRequested = "approval-requested"
    case approvalResolved = "approval-resolved"
    case turnCompleted = "turn-completed"
    case subagentStarted = "subagent-started"
    case subagentFinished = "subagent-finished"
    case contextCompacted = "context-compacted"
    case sessionEnded = "session-ended"
    case connectionLost = "connection-lost"
}

/// Strictly numeric/boolean usage and rate-limit metadata reported by local hooks.
/// Never stores prompts, credentials, model responses, or billing/account identifiers.
public struct SessionUsageMetrics: Codable, Equatable, Hashable, Sendable {
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cacheReadTokens: Int?
    public let rateLimitHit: Bool?
    public let rateLimitWaitSeconds: Double?
    public let quotaPercentRemaining: Double?

    public init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cacheReadTokens: Int? = nil,
        rateLimitHit: Bool? = nil,
        rateLimitWaitSeconds: Double? = nil,
        quotaPercentRemaining: Double? = nil
    ) {
        self.inputTokens = inputTokens.flatMap { $0 >= 0 ? $0 : nil }
        self.outputTokens = outputTokens.flatMap { $0 >= 0 ? $0 : nil }
        self.cacheReadTokens = cacheReadTokens.flatMap { $0 >= 0 ? $0 : nil }
        self.rateLimitHit = rateLimitHit
        self.rateLimitWaitSeconds = rateLimitWaitSeconds.flatMap {
            ($0.isFinite && $0 >= 0) ? min($0, 3600.0 * 4) : nil
        }
        self.quotaPercentRemaining = quotaPercentRemaining.flatMap {
            ($0.isFinite && $0 >= 0.0 && $0 <= 100.0) ? $0 : nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case inputTokens, outputTokens, cacheReadTokens
        case rateLimitHit, rateLimitWaitSeconds, quotaPercentRemaining
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            inputTokens: try c.decodeIfPresent(Int.self, forKey: .inputTokens),
            outputTokens: try c.decodeIfPresent(Int.self, forKey: .outputTokens),
            cacheReadTokens: try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens),
            rateLimitHit: try c.decodeIfPresent(Bool.self, forKey: .rateLimitHit),
            rateLimitWaitSeconds: try c.decodeIfPresent(Double.self, forKey: .rateLimitWaitSeconds),
            quotaPercentRemaining: try c.decodeIfPresent(Double.self, forKey: .quotaPercentRemaining)
        )
    }

    public var hasTokenData: Bool {
        inputTokens != nil || outputTokens != nil || cacheReadTokens != nil
    }

    public var hasAnySignal: Bool {
        hasTokenData || rateLimitHit == true || rateLimitWaitSeconds != nil || quotaPercentRemaining != nil
    }
}

/// Versioned, allowlisted event sent by a hook helper or agent adapter into `SessionStore`.
public struct SessionEvent: Codable, Equatable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let eventId: String?
    public let provider: SessionCandidate.Agent
    public let sessionId: String
    public let launchId: String
    public let kind: SessionEventKind
    public let timestamp: Date
    public let process: SessionCandidate.ProcessIdentity?
    public let terminal: String?
    public let terminalApp: SessionCandidate.TerminalApp?
    public let workingDirectory: String?
    public let projectName: String?
    public let gitBranch: String?
    public let gitCheckoutRoot: String?
    public let turnId: String?
    public let toolId: String?
    public let subagentId: String?
    public let activityHint: ActivityHint?
    public let requestId: String?
    public let requestLabel: String?
    public let requestUnmatched: Bool
    public let verifiedOutcome: VerifiedOutcome?
    public let editedFileCount: Int?
    public let usage: SessionUsageMetrics?

    public init(
        schemaVersion: Int = SessionEvent.currentSchemaVersion,
        eventId: String? = nil,
        provider: SessionCandidate.Agent,
        sessionId: String,
        launchId: String,
        kind: SessionEventKind,
        timestamp: Date = Date(),
        process: SessionCandidate.ProcessIdentity? = nil,
        terminal: String? = nil,
        terminalApp: SessionCandidate.TerminalApp? = nil,
        workingDirectory: String? = nil,
        projectName: String? = nil,
        gitBranch: String? = nil,
        gitCheckoutRoot: String? = nil,
        turnId: String? = nil,
        toolId: String? = nil,
        subagentId: String? = nil,
        activityHint: ActivityHint? = nil,
        requestId: String? = nil,
        requestLabel: String? = nil,
        requestUnmatched: Bool = false,
        verifiedOutcome: VerifiedOutcome? = nil,
        editedFileCount: Int? = nil,
        usage: SessionUsageMetrics? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.eventId = eventId
        self.provider = provider
        self.sessionId = sessionId
        self.launchId = launchId
        self.kind = kind
        self.timestamp = timestamp
        self.process = process
        self.terminal = terminal
        self.terminalApp = terminalApp
        self.workingDirectory = workingDirectory
        self.projectName = projectName ?? SessionCandidate.deriveProjectName(from: workingDirectory)
        self.gitBranch = gitBranch
        self.gitCheckoutRoot = gitCheckoutRoot
        self.turnId = turnId
        self.toolId = toolId
        self.subagentId = subagentId
        self.activityHint = activityHint
        self.requestId = requestId
        self.requestLabel = requestLabel
        self.requestUnmatched = requestUnmatched
        self.verifiedOutcome = verifiedOutcome
        self.editedFileCount = editedFileCount
        self.usage = usage
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, eventId, provider, sessionId, launchId, kind, timestamp
        case process, terminal, terminalApp, workingDirectory, projectName
        case gitBranch, gitCheckoutRoot, turnId, toolId, subagentId
        case activityHint, requestId, requestLabel, requestUnmatched
        case verifiedOutcome, editedFileCount, usage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        eventId = try c.decodeIfPresent(String.self, forKey: .eventId)
        provider = try c.decode(SessionCandidate.Agent.self, forKey: .provider)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        launchId = try c.decode(String.self, forKey: .launchId)
        kind = try c.decode(SessionEventKind.self, forKey: .kind)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        process = try c.decodeIfPresent(SessionCandidate.ProcessIdentity.self, forKey: .process)
        terminal = try c.decodeIfPresent(String.self, forKey: .terminal)
        terminalApp = try c.decodeIfPresent(SessionCandidate.TerminalApp.self, forKey: .terminalApp)
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        projectName = try c.decodeIfPresent(String.self, forKey: .projectName)
        gitBranch = try c.decodeIfPresent(String.self, forKey: .gitBranch)
        gitCheckoutRoot = try c.decodeIfPresent(String.self, forKey: .gitCheckoutRoot)
        turnId = try c.decodeIfPresent(String.self, forKey: .turnId)
        toolId = try c.decodeIfPresent(String.self, forKey: .toolId)
        subagentId = try c.decodeIfPresent(String.self, forKey: .subagentId)
        activityHint = try c.decodeIfPresent(ActivityHint.self, forKey: .activityHint)
        requestId = try c.decodeIfPresent(String.self, forKey: .requestId)
        requestLabel = try c.decodeIfPresent(String.self, forKey: .requestLabel)
        requestUnmatched = try c.decodeIfPresent(Bool.self, forKey: .requestUnmatched) ?? false
        verifiedOutcome = try c.decodeIfPresent(VerifiedOutcome.self, forKey: .verifiedOutcome)
        editedFileCount = try c.decodeIfPresent(Int.self, forKey: .editedFileCount)
        usage = try c.decodeIfPresent(SessionUsageMetrics.self, forKey: .usage)
    }

    public func withEventId(_ newEventId: String) -> SessionEvent {
        SessionEvent(
            schemaVersion: schemaVersion,
            eventId: newEventId,
            provider: provider,
            sessionId: sessionId,
            launchId: launchId,
            kind: kind,
            timestamp: timestamp,
            process: process,
            terminal: terminal,
            terminalApp: terminalApp,
            workingDirectory: workingDirectory,
            projectName: projectName,
            gitBranch: gitBranch,
            gitCheckoutRoot: gitCheckoutRoot,
            turnId: turnId,
            toolId: toolId,
            subagentId: subagentId,
            activityHint: activityHint,
            requestId: requestId,
            requestLabel: requestLabel,
            requestUnmatched: requestUnmatched,
            verifiedOutcome: verifiedOutcome,
            editedFileCount: editedFileCount,
            usage: usage
        )
    }
}

public struct PendingRequest: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let createdAt: Date
    public let needsChecking: Bool

    public init(id: String, label: String, createdAt: Date, needsChecking: Bool = false) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
        self.needsChecking = needsChecking
    }
}

public enum LoopAlert: Codable, Equatable, Hashable, Sendable {
    case testFailureLoop(count: Int)
    case buildFailureLoop(count: Int)

    public var count: Int {
        switch self {
        case let .testFailureLoop(count), let .buildFailureLoop(count):
            return count
        }
    }

    public var summary: String {
        switch self {
        case let .testFailureLoop(count):
            return "stuck in test loop (\(count)x)"
        case let .buildFailureLoop(count):
            return "stuck in build loop (\(count)x)"
        }
    }
}

public struct CollisionWarning: Codable, Equatable, Hashable, Sendable {
    public let conflictingSessionIds: [String]
    public let conflictingCharacters: [String]
    public let checkoutRoot: String
    public let branch: String?
    public let recommendation: String

    public init(
        conflictingSessionIds: [String],
        conflictingCharacters: [String],
        checkoutRoot: String,
        branch: String?,
        recommendation: String
    ) {
        self.conflictingSessionIds = conflictingSessionIds
        self.conflictingCharacters = conflictingCharacters
        self.checkoutRoot = checkoutRoot
        self.branch = branch
        self.recommendation = recommendation
    }
}

public struct SessionMilestone: Codable, Equatable, Hashable, Sendable {
    public let revision: UInt64
    public let summary: String
    public let timestamp: Date

    public init(revision: UInt64, summary: String, timestamp: Date) {
        self.revision = revision
        self.summary = summary
        self.timestamp = timestamp
    }
}

public enum ConnectionState: String, Codable, Equatable, Hashable, Sendable {
    case connected
    case discoveredOnly = "discovered-only"
    case stale
}

public enum SessionState: String, Codable, Equatable, Hashable, Sendable {
    case working
    case awaitingApproval = "awaiting-approval"
    case readyForReview = "ready-for-review"
    case idle
    case stale
}

public enum CharacterAnimationState: String, Codable, Equatable, Hashable, Sendable {
    case idle
    case typing
    case alert
    case celebrate
    case sleeping
}

/// Reversible, local-only inbox lifecycle metadata for a session.
/// Stored in `session-lifecycle.json` (`0600`) — never modifies `events.jsonl`.
public struct SessionLifecycleState: Codable, Equatable, Hashable, Sendable {
    public static let `default` = SessionLifecycleState()
    public static let defaultAutoSettleAfterSeconds: TimeInterval = 3 * 24 * 3600 // 72 hours

    public var pinned: Bool
    public var snoozedUntil: Date?
    public var settledAt: Date?
    public var autoSettleExempt: Bool
    /// Timestamp of the last explicit user lifecycle mutation (used to distinguish
    /// pre-existing historical events on replay from new activity after a snooze/settle).
    public var updatedAt: Date?

    public init(
        pinned: Bool = false,
        snoozedUntil: Date? = nil,
        settledAt: Date? = nil,
        autoSettleExempt: Bool = false,
        updatedAt: Date? = nil
    ) {
        self.pinned = pinned
        self.snoozedUntil = snoozedUntil
        self.settledAt = settledAt
        self.autoSettleExempt = autoSettleExempt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case pinned, snoozedUntil, settledAt, autoSettleExempt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        snoozedUntil = try c.decodeIfPresent(Date.self, forKey: .snoozedUntil)
        settledAt = try c.decodeIfPresent(Date.self, forKey: .settledAt)
        autoSettleExempt = try c.decodeIfPresent(Bool.self, forKey: .autoSettleExempt) ?? false
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }

    public func isSnoozed(now: Date = Date()) -> Bool {
        guard let snoozedUntil else { return false }
        return snoozedUntil > now
    }

    public var isSettled: Bool { settledAt != nil }

    /// Default records carry no user preference and may be omitted from disk.
    public var isDefault: Bool {
        !pinned && snoozedUntil == nil && settledAt == nil && !autoSettleExempt
    }
}

public enum SessionLifecycleBucket: String, Codable, Equatable, Hashable, Sendable {
    case needsAttention = "needs-attention" // Tier 4 (highest): NEVER hidden by snooze/settle
    case pinned         = "pinned"          // Tier 3: explicitly pinned by user
    case active         = "active"          // Tier 2: visible live session
    case snoozed        = "snoozed"         // Tier 1: collapsed until snoozedUntil <= now
    case settled        = "settled"         // Tier 0: collapsed (manual or auto-settled; never deleted)

    var sortRank: Int {
        switch self {
        case .needsAttention: return 4
        case .pinned: return 3
        case .active: return 2
        case .snoozed: return 1
        case .settled: return 0
        }
    }
}

public enum SessionLifecyclePolicy: Sendable {
    /// Returns true iff `snapshot` may be auto-settled at `now`.
    /// Never settles pending approvals, loops, collisions, active work, active subagents,
    /// pinned sessions, snoozed sessions, or `autoSettleExempt == true`.
    public static func isEligibleForAutoSettle(
        snapshot: SessionSnapshot,
        lifecycle: SessionLifecycleState,
        inactivityThreshold: TimeInterval = SessionLifecycleState.defaultAutoSettleAfterSeconds,
        now: Date
    ) -> Bool {
        guard inactivityThreshold.isFinite,
              inactivityThreshold > 0,
              !lifecycle.pinned,
              !lifecycle.autoSettleExempt,
              !snapshot.needsAttention,
              snapshot.activeSubagentCount == 0,
              snapshot.state == .idle || snapshot.state == .readyForReview || snapshot.state == .stale,
              !lifecycle.isSnoozed(now: now)
        else { return false }
        return now.timeIntervalSince(snapshot.lastUpdatedAt) >= inactivityThreshold
    }

    /// Deterministic bucket precedence:
    /// `needsAttention` > `pinned` > `snoozed` > `settled` (manual or auto) > `active`.
    public static func classify(
        snapshot: SessionSnapshot,
        lifecycle: SessionLifecycleState,
        inactivityThreshold: TimeInterval = SessionLifecycleState.defaultAutoSettleAfterSeconds,
        now: Date
    ) -> SessionLifecycleBucket {
        if snapshot.needsAttention {
            return .needsAttention
        }
        if lifecycle.pinned {
            return .pinned
        }
        if lifecycle.isSnoozed(now: now) {
            return .snoozed
        }
        if lifecycle.isSettled || isEligibleForAutoSettle(
            snapshot: snapshot,
            lifecycle: lifecycle,
            inactivityThreshold: inactivityThreshold,
            now: now
        ) {
            return .settled
        }
        return .active
    }

    /// Pure wake evaluation: clears `settledAt` / `snoozedUntil` when `lastSubstantiveActivityAt`
    /// is strictly newer than the lifecycle mark. Returns `(updatedState, didWake)`.
    public static func wakingIfNeeded(
        lifecycle: SessionLifecycleState,
        lastSubstantiveActivityAt: Date?
    ) -> (state: SessionLifecycleState, didWake: Bool) {
        guard let activityAt = lastSubstantiveActivityAt else {
            return (lifecycle, false)
        }
        var updated = lifecycle
        var didWake = false
        if let settledAt = updated.settledAt, activityAt > settledAt {
            updated.settledAt = nil
            updated.snoozedUntil = nil
            didWake = true
        }
        if updated.snoozedUntil != nil, let updatedAt = updated.updatedAt, activityAt > updatedAt {
            updated.snoozedUntil = nil
            didWake = true
        }
        return (updated, didWake)
    }
}

public struct SessionSnapshot: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let characterSlot: Int
    public let characterId: String
    public let provider: SessionCandidate.Agent
    public let sessionId: String
    public let launchId: String
    public let projectName: String
    public let workingDirectory: String?
    public let gitBranch: String?
    public let gitCheckoutRoot: String?
    public let terminal: String?
    public let terminalApp: SessionCandidate.TerminalApp?
    public let process: SessionCandidate.ProcessIdentity?
    public let connectionState: ConnectionState
    public let state: SessionState
    public let animationState: CharacterAnimationState
    public let activityLabel: String
    public let digestSummary: String
    public let pendingRequests: [PendingRequest]
    public let activeSubagentCount: Int
    public let milestones: [SessionMilestone]
    public let revision: UInt64
    public let lastSeenRevision: UInt64
    public let focusAvailable: Bool
    public let consecutiveFailureCount: Int
    public let loopAlert: LoopAlert?
    public let hasUnverifiedEdits: Bool
    public let collisionWarning: CollisionWarning?
    public let customLabel: String?
    public let stateEnteredAt: Date
    public let lastUpdatedAt: Date
    public let lifecycle: SessionLifecycleState
    public let lifecycleBucket: SessionLifecycleBucket

    public init(
        id: String,
        characterSlot: Int,
        characterId: String,
        provider: SessionCandidate.Agent,
        sessionId: String,
        launchId: String,
        projectName: String,
        workingDirectory: String?,
        gitBranch: String? = nil,
        gitCheckoutRoot: String? = nil,
        terminal: String?,
        terminalApp: SessionCandidate.TerminalApp?,
        process: SessionCandidate.ProcessIdentity?,
        connectionState: ConnectionState,
        state: SessionState,
        animationState: CharacterAnimationState,
        activityLabel: String,
        digestSummary: String,
        pendingRequests: [PendingRequest],
        activeSubagentCount: Int,
        milestones: [SessionMilestone],
        revision: UInt64,
        lastSeenRevision: UInt64,
        focusAvailable: Bool,
        consecutiveFailureCount: Int = 0,
        loopAlert: LoopAlert? = nil,
        hasUnverifiedEdits: Bool = false,
        collisionWarning: CollisionWarning? = nil,
        customLabel: String? = nil,
        stateEnteredAt: Date? = nil,
        lastUpdatedAt: Date,
        lifecycle: SessionLifecycleState = .default,
        lifecycleBucket: SessionLifecycleBucket = .active
    ) {
        self.id = id
        self.characterSlot = characterSlot
        self.characterId = characterId
        self.provider = provider
        self.sessionId = sessionId
        self.launchId = launchId
        self.projectName = projectName
        self.workingDirectory = workingDirectory
        self.gitBranch = gitBranch
        self.gitCheckoutRoot = gitCheckoutRoot
        self.terminal = terminal
        self.terminalApp = terminalApp
        self.process = process
        self.connectionState = connectionState
        self.state = state
        self.animationState = animationState
        self.activityLabel = activityLabel
        self.digestSummary = digestSummary
        self.pendingRequests = pendingRequests
        self.activeSubagentCount = activeSubagentCount
        self.milestones = milestones
        self.revision = revision
        self.lastSeenRevision = lastSeenRevision
        self.focusAvailable = focusAvailable
        self.consecutiveFailureCount = consecutiveFailureCount
        self.loopAlert = loopAlert
        self.hasUnverifiedEdits = hasUnverifiedEdits
        self.collisionWarning = collisionWarning
        self.customLabel = customLabel
        self.stateEnteredAt = stateEnteredAt ?? lastUpdatedAt
        self.lastUpdatedAt = lastUpdatedAt
        self.lifecycle = lifecycle
        self.lifecycleBucket = lifecycleBucket
    }

    private enum CodingKeys: String, CodingKey {
        case id, characterSlot, characterId, provider, sessionId, launchId, projectName
        case workingDirectory, gitBranch, gitCheckoutRoot, terminal, terminalApp, process
        case connectionState, state, animationState, activityLabel, digestSummary
        case pendingRequests, activeSubagentCount, milestones, revision, lastSeenRevision
        case focusAvailable, consecutiveFailureCount, loopAlert, hasUnverifiedEdits
        case collisionWarning, customLabel, stateEnteredAt, lastUpdatedAt
        case lifecycle, lifecycleBucket
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        characterSlot = try c.decode(Int.self, forKey: .characterSlot)
        characterId = try c.decode(String.self, forKey: .characterId)
        provider = try c.decode(SessionCandidate.Agent.self, forKey: .provider)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        launchId = try c.decode(String.self, forKey: .launchId)
        projectName = try c.decode(String.self, forKey: .projectName)
        workingDirectory = try c.decodeIfPresent(String.self, forKey: .workingDirectory)
        gitBranch = try c.decodeIfPresent(String.self, forKey: .gitBranch)
        gitCheckoutRoot = try c.decodeIfPresent(String.self, forKey: .gitCheckoutRoot)
        terminal = try c.decodeIfPresent(String.self, forKey: .terminal)
        terminalApp = try c.decodeIfPresent(SessionCandidate.TerminalApp.self, forKey: .terminalApp)
        process = try c.decodeIfPresent(SessionCandidate.ProcessIdentity.self, forKey: .process)
        connectionState = try c.decode(ConnectionState.self, forKey: .connectionState)
        state = try c.decode(SessionState.self, forKey: .state)
        animationState = try c.decode(CharacterAnimationState.self, forKey: .animationState)
        activityLabel = try c.decode(String.self, forKey: .activityLabel)
        digestSummary = try c.decode(String.self, forKey: .digestSummary)
        pendingRequests = try c.decode([PendingRequest].self, forKey: .pendingRequests)
        activeSubagentCount = try c.decode(Int.self, forKey: .activeSubagentCount)
        milestones = try c.decode([SessionMilestone].self, forKey: .milestones)
        revision = try c.decode(UInt64.self, forKey: .revision)
        lastSeenRevision = try c.decode(UInt64.self, forKey: .lastSeenRevision)
        focusAvailable = try c.decode(Bool.self, forKey: .focusAvailable)
        consecutiveFailureCount = try c.decodeIfPresent(Int.self, forKey: .consecutiveFailureCount) ?? 0
        loopAlert = try c.decodeIfPresent(LoopAlert.self, forKey: .loopAlert)
        hasUnverifiedEdits = try c.decodeIfPresent(Bool.self, forKey: .hasUnverifiedEdits) ?? false
        collisionWarning = try c.decodeIfPresent(CollisionWarning.self, forKey: .collisionWarning)
        customLabel = try c.decodeIfPresent(String.self, forKey: .customLabel)
        let decodedLastUpdated = try c.decode(Date.self, forKey: .lastUpdatedAt)
        lastUpdatedAt = decodedLastUpdated
        stateEnteredAt = try c.decodeIfPresent(Date.self, forKey: .stateEnteredAt) ?? decodedLastUpdated
        lifecycle = try c.decodeIfPresent(SessionLifecycleState.self, forKey: .lifecycle) ?? .default
        lifecycleBucket = try c.decodeIfPresent(SessionLifecycleBucket.self, forKey: .lifecycleBucket) ?? .active
    }

    public var isCollapsed: Bool {
        lifecycleBucket == .snoozed || lifecycleBucket == .settled
    }

    public var hasUnreadUpdates: Bool {
        revision > lastSeenRevision
    }

    public var needsAttention: Bool {
        !pendingRequests.isEmpty || loopAlert != nil || collisionWarning != nil
    }

    /// Compact human-readable duration spent in the current state (`14s`, `4m`, `1h 12m`).
    public func elapsedDurationString(at now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(stateEnteredAt)))
        if elapsed < 60 {
            return "\(elapsed)s"
        }
        let mins = elapsed / 60
        if mins < 60 {
            return "\(mins)m"
        }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins == 0 ? "\(hours)h" : "\(hours)h \(remMins)m"
    }

    public var accessibleStatusLabel: String {
        var badges: [String] = []
        if !pendingRequests.isEmpty {
            let count = pendingRequests.count
            badges.append(count == 1 ? "approval needed" : "\(count) approvals needed")
        }
        if let loopAlert {
            badges.append(loopAlert.summary)
        }
        if let collisionWarning {
            badges.append("checkout collision with \(collisionWarning.conflictingCharacters.joined(separator: ", "))")
        }
        let branchSuffix = gitBranch.map { " on \($0)" } ?? ""
        let labelPrefix = customLabel.map { "\($0) — " } ?? ""
        if !badges.isEmpty {
            return "\(projectName)\(branchSuffix) (\(provider.displayName)): \(labelPrefix)\(badges.joined(separator: ", ")) — \(digestSummary)"
        }
        return "\(projectName)\(branchSuffix) (\(provider.displayName)): \(labelPrefix)\(activityLabel)"
    }
}

public struct ShelfSnapshot: Codable, Equatable, Sendable {
    public let generatedAt: Date
    /// Stable character-slot order for the floating perch so characters never jump slots.
    public let sessions: [SessionSnapshot]
    /// Priority order for the compact session list (pending approvals/alerts first, then unread, then most recent).
    public let listOrder: [SessionSnapshot]
    public let pendingApprovalCount: Int
    public let unreadCount: Int
    public let loopAlertCount: Int
    public let collisionCount: Int
    public let pinnedCount: Int
    public let snoozedCount: Int
    public let settledCount: Int

    public var collapsedCount: Int { snoozedCount + settledCount }

    public init(
        generatedAt: Date,
        sessions: [SessionSnapshot],
        listOrder: [SessionSnapshot],
        pendingApprovalCount: Int,
        unreadCount: Int,
        loopAlertCount: Int = 0,
        collisionCount: Int = 0,
        pinnedCount: Int = 0,
        snoozedCount: Int = 0,
        settledCount: Int = 0
    ) {
        self.generatedAt = generatedAt
        self.sessions = sessions
        self.listOrder = listOrder
        self.pendingApprovalCount = pendingApprovalCount
        self.unreadCount = unreadCount
        self.loopAlertCount = loopAlertCount
        self.collisionCount = collisionCount
        self.pinnedCount = pinnedCount
        self.snoozedCount = snoozedCount
        self.settledCount = settledCount
    }

    private enum CodingKeys: String, CodingKey {
        case generatedAt, sessions, listOrder, pendingApprovalCount, unreadCount
        case loopAlertCount, collisionCount, pinnedCount, snoozedCount, settledCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try c.decode(Date.self, forKey: .generatedAt)
        sessions = try c.decode([SessionSnapshot].self, forKey: .sessions)
        listOrder = try c.decode([SessionSnapshot].self, forKey: .listOrder)
        pendingApprovalCount = try c.decode(Int.self, forKey: .pendingApprovalCount)
        unreadCount = try c.decode(Int.self, forKey: .unreadCount)
        loopAlertCount = try c.decodeIfPresent(Int.self, forKey: .loopAlertCount) ?? 0
        collisionCount = try c.decodeIfPresent(Int.self, forKey: .collisionCount) ?? 0
        pinnedCount = try c.decodeIfPresent(Int.self, forKey: .pinnedCount) ?? 0
        snoozedCount = try c.decodeIfPresent(Int.self, forKey: .snoozedCount) ?? 0
        settledCount = try c.decodeIfPresent(Int.self, forKey: .settledCount) ?? 0
    }
}
