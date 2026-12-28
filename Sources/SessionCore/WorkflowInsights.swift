import Foundation
import SessionDiscovery

/// Privacy-safe local workflow bottleneck analytics derived strictly from allowlisted `SessionEvent` logs.
/// Never reads or stores prompts, shell commands, tool outputs, or transcripts.

public struct ProviderInsight: Codable, Equatable, Sendable {
    public let provider: SessionCandidate.Agent
    public let sessionCount: Int
    public let turnsCompleted: Int
    public let verifiedTestPasses: Int
    public let verifiedTestFailures: Int
    public let approvalRequests: Int

    public init(
        provider: SessionCandidate.Agent,
        sessionCount: Int,
        turnsCompleted: Int,
        verifiedTestPasses: Int,
        verifiedTestFailures: Int,
        approvalRequests: Int
    ) {
        self.provider = provider
        self.sessionCount = sessionCount
        self.turnsCompleted = turnsCompleted
        self.verifiedTestPasses = verifiedTestPasses
        self.verifiedTestFailures = verifiedTestFailures
        self.approvalRequests = approvalRequests
    }
}

public struct ProjectInsight: Codable, Equatable, Sendable {
    public let projectName: String
    public let sessionCount: Int
    public let turnsCompleted: Int
    public let approvalRequests: Int
    public let thrashLoops: Int
    public let unverifiedTurns: Int

    public init(
        projectName: String,
        sessionCount: Int,
        turnsCompleted: Int,
        approvalRequests: Int,
        thrashLoops: Int,
        unverifiedTurns: Int
    ) {
        self.projectName = projectName
        self.sessionCount = sessionCount
        self.turnsCompleted = turnsCompleted
        self.approvalRequests = approvalRequests
        self.thrashLoops = thrashLoops
        self.unverifiedTurns = unverifiedTurns
    }
}

public struct WorkflowInsightsReport: Codable, Equatable, Sendable {
    public let windowDays: Int?
    public let totalSessions: Int
    public let totalEvents: Int
    public let totalTurnsCompleted: Int
    public let verifiedTestPasses: Int
    public let verifiedTestFailures: Int
    public let verifiedBuildPasses: Int
    public let verifiedBuildFailures: Int
    public let unverifiedTurnsCompleted: Int
    public let approvalRequestsCount: Int
    public let resolvedApprovalsCount: Int
    public let totalApprovalWaitSeconds: Double
    public let averageApprovalWaitSeconds: Double
    public let maxApprovalWaitSeconds: Double
    public let detectedThrashLoops: Int
    public let peakConcurrentSessions: Int
    public let byProvider: [ProviderInsight]
    public let byProject: [ProjectInsight]
    public let recommendations: [String]
    public let usage: UsageQuotaReport?

    public init(
        windowDays: Int?,
        totalSessions: Int,
        totalEvents: Int,
        totalTurnsCompleted: Int,
        verifiedTestPasses: Int,
        verifiedTestFailures: Int,
        verifiedBuildPasses: Int,
        verifiedBuildFailures: Int,
        unverifiedTurnsCompleted: Int,
        approvalRequestsCount: Int,
        resolvedApprovalsCount: Int,
        totalApprovalWaitSeconds: Double,
        averageApprovalWaitSeconds: Double,
        maxApprovalWaitSeconds: Double,
        detectedThrashLoops: Int,
        peakConcurrentSessions: Int,
        byProvider: [ProviderInsight],
        byProject: [ProjectInsight],
        recommendations: [String],
        usage: UsageQuotaReport? = nil
    ) {
        self.windowDays = windowDays
        self.totalSessions = totalSessions
        self.totalEvents = totalEvents
        self.totalTurnsCompleted = totalTurnsCompleted
        self.verifiedTestPasses = verifiedTestPasses
        self.verifiedTestFailures = verifiedTestFailures
        self.verifiedBuildPasses = verifiedBuildPasses
        self.verifiedBuildFailures = verifiedBuildFailures
        self.unverifiedTurnsCompleted = unverifiedTurnsCompleted
        self.approvalRequestsCount = approvalRequestsCount
        self.resolvedApprovalsCount = resolvedApprovalsCount
        self.totalApprovalWaitSeconds = totalApprovalWaitSeconds
        self.averageApprovalWaitSeconds = averageApprovalWaitSeconds
        self.maxApprovalWaitSeconds = maxApprovalWaitSeconds
        self.detectedThrashLoops = detectedThrashLoops
        self.peakConcurrentSessions = peakConcurrentSessions
        self.byProvider = byProvider
        self.byProject = byProject
        self.recommendations = recommendations
        self.usage = usage
    }

    private enum CodingKeys: String, CodingKey {
        case windowDays, totalSessions, totalEvents, totalTurnsCompleted
        case verifiedTestPasses, verifiedTestFailures, verifiedBuildPasses, verifiedBuildFailures
        case unverifiedTurnsCompleted, approvalRequestsCount, resolvedApprovalsCount
        case totalApprovalWaitSeconds, averageApprovalWaitSeconds, maxApprovalWaitSeconds
        case detectedThrashLoops, peakConcurrentSessions
        case byProvider, byProject, recommendations, usage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowDays = try c.decodeIfPresent(Int.self, forKey: .windowDays)
        totalSessions = try c.decode(Int.self, forKey: .totalSessions)
        totalEvents = try c.decode(Int.self, forKey: .totalEvents)
        totalTurnsCompleted = try c.decode(Int.self, forKey: .totalTurnsCompleted)
        verifiedTestPasses = try c.decode(Int.self, forKey: .verifiedTestPasses)
        verifiedTestFailures = try c.decode(Int.self, forKey: .verifiedTestFailures)
        verifiedBuildPasses = try c.decode(Int.self, forKey: .verifiedBuildPasses)
        verifiedBuildFailures = try c.decode(Int.self, forKey: .verifiedBuildFailures)
        unverifiedTurnsCompleted = try c.decode(Int.self, forKey: .unverifiedTurnsCompleted)
        approvalRequestsCount = try c.decode(Int.self, forKey: .approvalRequestsCount)
        resolvedApprovalsCount = try c.decode(Int.self, forKey: .resolvedApprovalsCount)
        totalApprovalWaitSeconds = try c.decode(Double.self, forKey: .totalApprovalWaitSeconds)
        averageApprovalWaitSeconds = try c.decode(Double.self, forKey: .averageApprovalWaitSeconds)
        maxApprovalWaitSeconds = try c.decode(Double.self, forKey: .maxApprovalWaitSeconds)
        detectedThrashLoops = try c.decode(Int.self, forKey: .detectedThrashLoops)
        peakConcurrentSessions = try c.decode(Int.self, forKey: .peakConcurrentSessions)
        byProvider = try c.decode([ProviderInsight].self, forKey: .byProvider)
        byProject = try c.decode([ProjectInsight].self, forKey: .byProject)
        recommendations = try c.decode([String].self, forKey: .recommendations)
        usage = try c.decodeIfPresent(UsageQuotaReport.self, forKey: .usage)
    }

    public func withUsage(_ usage: UsageQuotaReport?) -> WorkflowInsightsReport {
        WorkflowInsightsReport(
            windowDays: windowDays,
            totalSessions: totalSessions,
            totalEvents: totalEvents,
            totalTurnsCompleted: totalTurnsCompleted,
            verifiedTestPasses: verifiedTestPasses,
            verifiedTestFailures: verifiedTestFailures,
            verifiedBuildPasses: verifiedBuildPasses,
            verifiedBuildFailures: verifiedBuildFailures,
            unverifiedTurnsCompleted: unverifiedTurnsCompleted,
            approvalRequestsCount: approvalRequestsCount,
            resolvedApprovalsCount: resolvedApprovalsCount,
            totalApprovalWaitSeconds: totalApprovalWaitSeconds,
            averageApprovalWaitSeconds: averageApprovalWaitSeconds,
            maxApprovalWaitSeconds: maxApprovalWaitSeconds,
            detectedThrashLoops: detectedThrashLoops,
            peakConcurrentSessions: peakConcurrentSessions,
            byProvider: byProvider,
            byProject: byProject,
            recommendations: recommendations,
            usage: usage
        )
    }
}

public struct WorkflowInsightsAnalyzer: Sendable {
    public static func analyze(
        events: [SessionEvent],
        since: Date? = nil,
        windowDays: Int? = nil
    ) -> WorkflowInsightsReport {
        let filtered = events
            .filter { event in
                if let since, event.timestamp < since { return false }
                return event.schemaVersion == SessionEvent.currentSchemaVersion
            }
            .sorted { $0.timestamp < $1.timestamp }

        guard !filtered.isEmpty else {
            return WorkflowInsightsReport(
                windowDays: windowDays,
                totalSessions: 0,
                totalEvents: 0,
                totalTurnsCompleted: 0,
                verifiedTestPasses: 0,
                verifiedTestFailures: 0,
                verifiedBuildPasses: 0,
                verifiedBuildFailures: 0,
                unverifiedTurnsCompleted: 0,
                approvalRequestsCount: 0,
                resolvedApprovalsCount: 0,
                totalApprovalWaitSeconds: 0.0,
                averageApprovalWaitSeconds: 0.0,
                maxApprovalWaitSeconds: 0.0,
                detectedThrashLoops: 0,
                peakConcurrentSessions: 0,
                byProvider: [],
                byProject: [],
                recommendations: [
                    "No hook events recorded yet. Connect an agent (`perch connect`) and start coding to gather local bottleneck insights."
                ]
            )
        }

        struct LaunchTracker {
            let provider: SessionCandidate.Agent
            var projectName: String
            var firstTimestamp: Date
            var lastTimestamp: Date
            var endedAt: Date? = nil
            var hasOpenApproval: [String: Date] = [:]
            var editedSinceVerification: Bool = false
            var consecutiveTestFailures: Int = 0
            var consecutiveBuildFailures: Int = 0
            var loopFlaggedForCurrentStreak: Bool = false
        }

        struct ProviderAccum {
            var sessions: Set<String> = []
            var turns: Int = 0
            var testPasses: Int = 0
            var testFailures: Int = 0
            var approvals: Int = 0
        }

        struct ProjectAccum {
            var sessions: Set<String> = []
            var turns: Int = 0
            var approvals: Int = 0
            var thrashLoops: Int = 0
            var unverifiedTurns: Int = 0
        }

        var launches: [String: LaunchTracker] = [:]
        var providerMap: [SessionCandidate.Agent: ProviderAccum] = [:]
        var projectMap: [String: ProjectAccum] = [:]

        var totalTurnsCompleted = 0
        var verifiedTestPasses = 0
        var verifiedTestFailures = 0
        var verifiedBuildPasses = 0
        var verifiedBuildFailures = 0
        var unverifiedTurnsCompleted = 0
        var approvalRequestsCount = 0
        var resolvedApprovalsCount = 0
        var waitDurations: [Double] = []
        var detectedThrashLoops = 0

        for event in filtered {
            let launchKey = event.launchId
            let project = (event.projectName?.isEmpty == false)
                ? event.projectName!
                : (SessionCandidate.deriveProjectName(from: event.workingDirectory) ?? event.provider.displayName)

            var tracker = launches[launchKey] ?? LaunchTracker(
                provider: event.provider,
                projectName: project,
                firstTimestamp: event.timestamp,
                lastTimestamp: event.timestamp
            )
            tracker.firstTimestamp = min(tracker.firstTimestamp, event.timestamp)
            tracker.lastTimestamp = max(tracker.lastTimestamp, event.timestamp)
            if event.projectName != nil || event.workingDirectory != nil {
                tracker.projectName = project
            }

            providerMap[event.provider, default: ProviderAccum()].sessions.insert(launchKey)
            projectMap[tracker.projectName, default: ProjectAccum()].sessions.insert(launchKey)

            switch event.kind {
            case .activity, .toolStarted:
                tracker.endedAt = nil
                var edited = event.editedFileCount ?? 0
                if edited == 0, case let .editingFiles(count) = event.activityHint {
                    edited = max(1, count ?? 1)
                }
                if edited > 0 {
                    tracker.editedSinceVerification = true
                }

            case .approvalRequested:
                tracker.endedAt = nil
                approvalRequestsCount += 1
                providerMap[event.provider, default: ProviderAccum()].approvals += 1
                projectMap[tracker.projectName, default: ProjectAccum()].approvals += 1
                let reqKey = event.requestId ?? "__unmatched_\(approvalRequestsCount)"
                tracker.hasOpenApproval[reqKey] = event.timestamp

            case .approvalResolved:
                tracker.endedAt = nil
                let reqKey = event.requestId ?? tracker.hasOpenApproval.keys.sorted().first
                if let key = reqKey, let startedAt = tracker.hasOpenApproval.removeValue(forKey: key) {
                    let delta = max(0.0, min(event.timestamp.timeIntervalSince(startedAt), 3600.0 * 4))
                    waitDurations.append(delta)
                    resolvedApprovalsCount += 1
                }

            case .toolFinished:
                tracker.endedAt = nil
                // Match Claude Code PostToolUse (`toolId`) or explicit `requestId` against pending approval waits.
                if let toolId = event.toolId,
                   let startedAt = tracker.hasOpenApproval.removeValue(forKey: toolId) {
                    let delta = max(0.0, min(event.timestamp.timeIntervalSince(startedAt), 3600.0 * 4))
                    waitDurations.append(delta)
                    resolvedApprovalsCount += 1
                } else if let reqId = event.requestId,
                          let startedAt = tracker.hasOpenApproval.removeValue(forKey: reqId) {
                    let delta = max(0.0, min(event.timestamp.timeIntervalSince(startedAt), 3600.0 * 4))
                    waitDurations.append(delta)
                    resolvedApprovalsCount += 1
                }
                if let edited = event.editedFileCount, edited > 0 {
                    tracker.editedSinceVerification = true
                }
                if let outcome = event.verifiedOutcome {
                    switch outcome {
                    case .testsPassed:
                        verifiedTestPasses += 1
                        providerMap[event.provider, default: ProviderAccum()].testPasses += 1
                        tracker.consecutiveTestFailures = 0
                        tracker.editedSinceVerification = false
                        tracker.loopFlaggedForCurrentStreak = false
                    case .testsFailed:
                        verifiedTestFailures += 1
                        providerMap[event.provider, default: ProviderAccum()].testFailures += 1
                        tracker.consecutiveTestFailures += 1
                        if tracker.consecutiveTestFailures >= SessionStore.loopAlertThreshold && !tracker.loopFlaggedForCurrentStreak {
                            detectedThrashLoops += 1
                            projectMap[tracker.projectName, default: ProjectAccum()].thrashLoops += 1
                            tracker.loopFlaggedForCurrentStreak = true
                        }
                    case .buildSucceeded:
                        verifiedBuildPasses += 1
                        tracker.consecutiveBuildFailures = 0
                        tracker.editedSinceVerification = false
                        tracker.loopFlaggedForCurrentStreak = false
                    case .buildFailed:
                        verifiedBuildFailures += 1
                        tracker.consecutiveBuildFailures += 1
                        if tracker.consecutiveBuildFailures >= SessionStore.loopAlertThreshold && !tracker.loopFlaggedForCurrentStreak {
                            detectedThrashLoops += 1
                            projectMap[tracker.projectName, default: ProjectAccum()].thrashLoops += 1
                            tracker.loopFlaggedForCurrentStreak = true
                        }
                    case .cancelled, .completed:
                        break
                    }
                }

            case .turnCompleted:
                tracker.endedAt = nil
                totalTurnsCompleted += 1
                providerMap[event.provider, default: ProviderAccum()].turns += 1
                projectMap[tracker.projectName, default: ProjectAccum()].turns += 1
                if tracker.editedSinceVerification {
                    unverifiedTurnsCompleted += 1
                    projectMap[tracker.projectName, default: ProjectAccum()].unverifiedTurns += 1
                }
                // Any open approvals when a turn finishes were resolved by the user in the CLI
                for (_, startedAt) in tracker.hasOpenApproval {
                    let delta = max(0.0, min(event.timestamp.timeIntervalSince(startedAt), 3600.0 * 4))
                    waitDurations.append(delta)
                    resolvedApprovalsCount += 1
                }
                tracker.hasOpenApproval.removeAll()

            case .sessionStart, .sessionResume, .subagentStarted, .subagentFinished, .contextCompacted:
                tracker.endedAt = nil

            case .sessionEnded, .connectionLost:
                tracker.endedAt = event.timestamp
            }

            launches[launchKey] = tracker
        }

        // Sweep-line peak concurrent session count.
        // Live sessions without a `.sessionEnded`/`.connectionLost` event stay active through the
        // observed window (capped at 2h after their last event so old crashed launches don't skew history).
        struct Boundary {
            let time: Date
            let delta: Int
        }
        let latestTimestamp = filtered.last?.timestamp ?? Date()
        var boundaries: [Boundary] = []
        boundaries.reserveCapacity(launches.count * 2)
        for tracker in launches.values {
            boundaries.append(Boundary(time: tracker.firstTimestamp, delta: 1))
            let endTime: Date
            if let endedAt = tracker.endedAt {
                endTime = max(tracker.firstTimestamp.addingTimeInterval(0.001), endedAt)
            } else {
                let liveHorizon = min(latestTimestamp, tracker.lastTimestamp.addingTimeInterval(3600.0 * 2))
                endTime = max(tracker.firstTimestamp.addingTimeInterval(0.001), liveHorizon)
            }
            boundaries.append(Boundary(time: endTime, delta: -1))
        }
        boundaries.sort { lhs, rhs in
            if lhs.time != rhs.time { return lhs.time < rhs.time }
            return lhs.delta > rhs.delta
        }
        var currentActive = 0
        var peakConcurrent = 0
        for b in boundaries {
            currentActive += b.delta
            peakConcurrent = max(peakConcurrent, currentActive)
        }

        let totalWait = waitDurations.reduce(0.0, +)
        let avgWait = waitDurations.isEmpty ? 0.0 : (totalWait / Double(waitDurations.count))
        let maxWait = waitDurations.max() ?? 0.0

        let byProvider = providerMap.map { provider, acc in
            ProviderInsight(
                provider: provider,
                sessionCount: acc.sessions.count,
                turnsCompleted: acc.turns,
                verifiedTestPasses: acc.testPasses,
                verifiedTestFailures: acc.testFailures,
                approvalRequests: acc.approvals
            )
        }.sorted { $0.provider.rawValue < $1.provider.rawValue }

        let byProject = projectMap.map { name, acc in
            ProjectInsight(
                projectName: name,
                sessionCount: acc.sessions.count,
                turnsCompleted: acc.turns,
                approvalRequests: acc.approvals,
                thrashLoops: acc.thrashLoops,
                unverifiedTurns: acc.unverifiedTurns
            )
        }.sorted { lhs, rhs in
            if lhs.turnsCompleted != rhs.turnsCompleted { return lhs.turnsCompleted > rhs.turnsCompleted }
            return lhs.projectName < rhs.projectName
        }

        let openApprovalsCount = launches.values.reduce(0) { $0 + $1.hasOpenApproval.count }
        var recommendations: [String] = []
        if let topApprovalProject = byProject.max(by: { $0.approvalRequests < $1.approvalRequests }),
           topApprovalProject.approvalRequests >= 3 {
            let mins = Int((totalWait / 60.0).rounded())
            let waitNote = mins > 0 ? " (~\(mins)m total wait time)" : ""
            recommendations.append("Approval friction hotspot: '\(topApprovalProject.projectName)' fired \(topApprovalProject.approvalRequests) approval prompts\(waitNote). Consider safe read/test command allowlist rules in that repo.")
        }
        if detectedThrashLoops > 0 {
            let hotspot = byProject.first(where: { $0.thrashLoops > 0 })?.projectName ?? "your workspace"
            recommendations.append("Caught \(detectedThrashLoops) test/build thrash loop\(detectedThrashLoops == 1 ? "" : "s") (notably in '\(hotspot)'). Use `perch next` to jump straight to looping agents early.")
        }
        if unverifiedTurnsCompleted > 0 {
            recommendations.append("\(unverifiedTurnsCompleted) turn\(unverifiedTurnsCompleted == 1 ? "" : "s") ended with edits after the last verified test/build pass. Enable `perch connect --verify-before-stop` if you want an automatic verification reminder.")
        }
        if recommendations.isEmpty {
            if totalTurnsCompleted == 0 {
                if openApprovalsCount > 0 {
                    recommendations.append("Sessions are active (\(openApprovalsCount) approval\(openApprovalsCount == 1 ? "" : "s") pending) — complete a turn to gather verification and turnaround insights.")
                } else {
                    recommendations.append("Sessions are active with zero thrash loops so far — complete a turn to gather full verification insights.")
                }
            } else if openApprovalsCount > 0 {
                recommendations.append("Zero thrash loops and completed turns were verified (\(openApprovalsCount) approval\(openApprovalsCount == 1 ? "" : "s") still pending).")
            } else {
                recommendations.append("Workflow looks healthy — zero thrash loops and all edited turns were verified.")
            }
        }

        return WorkflowInsightsReport(
            windowDays: windowDays,
            totalSessions: launches.count,
            totalEvents: filtered.count,
            totalTurnsCompleted: totalTurnsCompleted,
            verifiedTestPasses: verifiedTestPasses,
            verifiedTestFailures: verifiedTestFailures,
            verifiedBuildPasses: verifiedBuildPasses,
            verifiedBuildFailures: verifiedBuildFailures,
            unverifiedTurnsCompleted: unverifiedTurnsCompleted,
            approvalRequestsCount: approvalRequestsCount,
            resolvedApprovalsCount: resolvedApprovalsCount,
            totalApprovalWaitSeconds: (totalWait * 10.0).rounded() / 10.0,
            averageApprovalWaitSeconds: (avgWait * 10.0).rounded() / 10.0,
            maxApprovalWaitSeconds: (maxWait * 10.0).rounded() / 10.0,
            detectedThrashLoops: detectedThrashLoops,
            peakConcurrentSessions: peakConcurrent,
            byProvider: byProvider,
            byProject: byProject,
            recommendations: recommendations
        )
    }
}
