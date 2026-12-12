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
        editedFileCount: Int? = nil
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
            editedFileCount: editedFileCount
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
        lastUpdatedAt: Date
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

    public init(
        generatedAt: Date,
        sessions: [SessionSnapshot],
        listOrder: [SessionSnapshot],
        pendingApprovalCount: Int,
        unreadCount: Int,
        loopAlertCount: Int = 0,
        collisionCount: Int = 0
    ) {
        self.generatedAt = generatedAt
        self.sessions = sessions
        self.listOrder = listOrder
        self.pendingApprovalCount = pendingApprovalCount
        self.unreadCount = unreadCount
        self.loopAlertCount = loopAlertCount
        self.collisionCount = collisionCount
    }
}
