import Foundation
import SessionDiscovery

/// Pure, opt-in, strictly zero-network local usage and quota headroom analyzer.
/// Reads ONLY structured `SessionEvent` metadata already stored in `LocalEventJournal`.
/// Never makes network requests, never reads credentials/env keys, never scrapes transcripts,
/// and never fabricates token or quota estimates when local hook fields are absent.

public enum UsageWindow: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case hours24 = "24h"
    case days7 = "7d"

    public var hours: Int {
        switch self {
        case .hours24: return 24
        case .days7: return 168
        }
    }

    public var durationSeconds: TimeInterval { Double(hours) * 3600.0 }
}

public enum QuotaWarningLevel: String, Codable, Equatable, Hashable, Sendable {
    case unavailable
    case ok
    case warning
    case critical

    internal var severityRank: Int {
        switch self {
        case .unavailable: return 0
        case .ok: return 1
        case .warning: return 2
        case .critical: return 3
        }
    }
}

public struct UsageQuotaConfig: Codable, Equatable, Hashable, Sendable {
    public let enabled: Bool
    public let warningRemainingPercent: Double
    public let criticalRemainingPercent: Double
    public let rateLimitWarningThreshold: Int
    public let rateLimitCriticalThreshold: Int
    public let maxActiveGapSeconds: TimeInterval
    public let maxWaitSegmentSeconds: TimeInterval

    public init(
        enabled: Bool = false,
        warningRemainingPercent: Double = 20.0,
        criticalRemainingPercent: Double = 5.0,
        rateLimitWarningThreshold: Int = 1,
        rateLimitCriticalThreshold: Int = 3,
        maxActiveGapSeconds: TimeInterval = 1800.0,
        maxWaitSegmentSeconds: TimeInterval = 14400.0
    ) {
        self.enabled = enabled
        self.warningRemainingPercent = warningRemainingPercent.isFinite
            ? min(max(warningRemainingPercent, 0.0), 100.0)
            : 20.0
        self.criticalRemainingPercent = criticalRemainingPercent.isFinite
            ? min(max(criticalRemainingPercent, 0.0), 100.0)
            : 5.0
        self.rateLimitWarningThreshold = max(1, rateLimitWarningThreshold)
        self.rateLimitCriticalThreshold = max(self.rateLimitWarningThreshold, rateLimitCriticalThreshold)
        self.maxActiveGapSeconds = (maxActiveGapSeconds.isFinite && maxActiveGapSeconds > 0)
            ? maxActiveGapSeconds
            : 1800.0
        self.maxWaitSegmentSeconds = (maxWaitSegmentSeconds.isFinite && maxWaitSegmentSeconds > 0)
            ? maxWaitSegmentSeconds
            : 14400.0
    }
}

public struct ProviderUsageRollup: Codable, Equatable, Hashable, Sendable {
    public let provider: SessionCandidate.Agent
    public let sessionCount: Int
    public let eventCount: Int
    public let activeBurnSeconds: Double
    public let approvalWaitSeconds: Double
    public let rateLimitWaitSeconds: Double
    public let totalWaitSeconds: Double
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cacheReadTokens: Int?
    public let totalReportedTokens: Int?
    public let rateLimitHits: Int
    public let lowestQuotaPercentRemaining: Double?
    public let latestQuotaPercentRemaining: Double?
    public let warningLevel: QuotaWarningLevel

    public init(
        provider: SessionCandidate.Agent,
        sessionCount: Int,
        eventCount: Int,
        activeBurnSeconds: Double,
        approvalWaitSeconds: Double,
        rateLimitWaitSeconds: Double,
        totalWaitSeconds: Double,
        inputTokens: Int?,
        outputTokens: Int?,
        cacheReadTokens: Int?,
        totalReportedTokens: Int?,
        rateLimitHits: Int,
        lowestQuotaPercentRemaining: Double?,
        latestQuotaPercentRemaining: Double?,
        warningLevel: QuotaWarningLevel
    ) {
        self.provider = provider
        self.sessionCount = sessionCount
        self.eventCount = eventCount
        self.activeBurnSeconds = activeBurnSeconds
        self.approvalWaitSeconds = approvalWaitSeconds
        self.rateLimitWaitSeconds = rateLimitWaitSeconds
        self.totalWaitSeconds = totalWaitSeconds
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.totalReportedTokens = totalReportedTokens
        self.rateLimitHits = rateLimitHits
        self.lowestQuotaPercentRemaining = lowestQuotaPercentRemaining
        self.latestQuotaPercentRemaining = latestQuotaPercentRemaining
        self.warningLevel = warningLevel
    }
}

public struct SessionUsageRollup: Codable, Equatable, Hashable, Sendable {
    public let launchId: String
    public let sessionId: String
    public let provider: SessionCandidate.Agent
    public let projectName: String
    public let eventCount: Int
    public let activeBurnSeconds: Double
    public let approvalWaitSeconds: Double
    public let rateLimitWaitSeconds: Double
    public let totalWaitSeconds: Double
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cacheReadTokens: Int?
    public let rateLimitHits: Int
    public let latestQuotaPercentRemaining: Double?
    public let warningLevel: QuotaWarningLevel

    public init(
        launchId: String,
        sessionId: String,
        provider: SessionCandidate.Agent,
        projectName: String,
        eventCount: Int,
        activeBurnSeconds: Double,
        approvalWaitSeconds: Double,
        rateLimitWaitSeconds: Double,
        totalWaitSeconds: Double,
        inputTokens: Int?,
        outputTokens: Int?,
        cacheReadTokens: Int?,
        rateLimitHits: Int,
        latestQuotaPercentRemaining: Double?,
        warningLevel: QuotaWarningLevel
    ) {
        self.launchId = launchId
        self.sessionId = sessionId
        self.provider = provider
        self.projectName = projectName
        self.eventCount = eventCount
        self.activeBurnSeconds = activeBurnSeconds
        self.approvalWaitSeconds = approvalWaitSeconds
        self.rateLimitWaitSeconds = rateLimitWaitSeconds
        self.totalWaitSeconds = totalWaitSeconds
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.rateLimitHits = rateLimitHits
        self.latestQuotaPercentRemaining = latestQuotaPercentRemaining
        self.warningLevel = warningLevel
    }
}

public struct UsageWindowRollup: Codable, Equatable, Hashable, Sendable {
    public let window: UsageWindow
    public let windowHours: Int
    public let totalSessions: Int
    public let totalEvents: Int
    public let hasReportedTokenData: Bool
    public let hasReportedQuotaData: Bool
    public let activeBurnSeconds: Double
    public let approvalWaitSeconds: Double
    public let rateLimitWaitSeconds: Double
    public let totalWaitSeconds: Double
    public let totalInputTokens: Int?
    public let totalOutputTokens: Int?
    public let totalCacheReadTokens: Int?
    public let totalRateLimitHits: Int
    public let lowestQuotaPercentRemaining: Double?
    public let latestQuotaPercentRemaining: Double?
    public let warningLevel: QuotaWarningLevel
    public let byProvider: [ProviderUsageRollup]
    public let bySession: [SessionUsageRollup]

    public init(
        window: UsageWindow,
        windowHours: Int,
        totalSessions: Int,
        totalEvents: Int,
        hasReportedTokenData: Bool,
        hasReportedQuotaData: Bool,
        activeBurnSeconds: Double,
        approvalWaitSeconds: Double,
        rateLimitWaitSeconds: Double,
        totalWaitSeconds: Double,
        totalInputTokens: Int?,
        totalOutputTokens: Int?,
        totalCacheReadTokens: Int?,
        totalRateLimitHits: Int,
        lowestQuotaPercentRemaining: Double?,
        latestQuotaPercentRemaining: Double?,
        warningLevel: QuotaWarningLevel,
        byProvider: [ProviderUsageRollup],
        bySession: [SessionUsageRollup]
    ) {
        self.window = window
        self.windowHours = windowHours
        self.totalSessions = totalSessions
        self.totalEvents = totalEvents
        self.hasReportedTokenData = hasReportedTokenData
        self.hasReportedQuotaData = hasReportedQuotaData
        self.activeBurnSeconds = activeBurnSeconds
        self.approvalWaitSeconds = approvalWaitSeconds
        self.rateLimitWaitSeconds = rateLimitWaitSeconds
        self.totalWaitSeconds = totalWaitSeconds
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalCacheReadTokens = totalCacheReadTokens
        self.totalRateLimitHits = totalRateLimitHits
        self.lowestQuotaPercentRemaining = lowestQuotaPercentRemaining
        self.latestQuotaPercentRemaining = latestQuotaPercentRemaining
        self.warningLevel = warningLevel
        self.byProvider = byProvider
        self.bySession = bySession
    }

    public static func empty(window: UsageWindow) -> UsageWindowRollup {
        UsageWindowRollup(
            window: window,
            windowHours: window.hours,
            totalSessions: 0,
            totalEvents: 0,
            hasReportedTokenData: false,
            hasReportedQuotaData: false,
            activeBurnSeconds: 0.0,
            approvalWaitSeconds: 0.0,
            rateLimitWaitSeconds: 0.0,
            totalWaitSeconds: 0.0,
            totalInputTokens: nil,
            totalOutputTokens: nil,
            totalCacheReadTokens: nil,
            totalRateLimitHits: 0,
            lowestQuotaPercentRemaining: nil,
            latestQuotaPercentRemaining: nil,
            warningLevel: .unavailable,
            byProvider: [],
            bySession: []
        )
    }
}

public struct UsageQuotaReport: Codable, Equatable, Hashable, Sendable {
    public let isEnabled: Bool
    public let generatedAt: Date
    public let last24h: UsageWindowRollup
    public let last7d: UsageWindowRollup
    public let overallWarningLevel: QuotaWarningLevel
    public let statusMessage: String

    public init(
        isEnabled: Bool,
        generatedAt: Date,
        last24h: UsageWindowRollup,
        last7d: UsageWindowRollup,
        overallWarningLevel: QuotaWarningLevel,
        statusMessage: String
    ) {
        self.isEnabled = isEnabled
        self.generatedAt = generatedAt
        self.last24h = last24h
        self.last7d = last7d
        self.overallWarningLevel = overallWarningLevel
        self.statusMessage = statusMessage
    }

    public func rollup(for window: UsageWindow) -> UsageWindowRollup {
        switch window {
        case .hours24: return last24h
        case .days7: return last7d
        }
    }
}

public struct UsageQuotaAnalyzer: Sendable {
    public static func disabledReport(now: Date = Date()) -> UsageQuotaReport {
        UsageQuotaReport(
            isEnabled: false,
            generatedAt: now,
            last24h: .empty(window: .hours24),
            last7d: .empty(window: .days7),
            overallWarningLevel: .unavailable,
            statusMessage: "Local usage & quota readout is disabled (opt-in)."
        )
    }

    public static func analyze(
        events: [SessionEvent],
        now: Date = Date(),
        config: UsageQuotaConfig = UsageQuotaConfig()
    ) -> UsageQuotaReport {
        guard config.enabled else {
            return disabledReport(now: now)
        }

        let upperBound = now.addingTimeInterval(60.0)
        let start7d = now.addingTimeInterval(-UsageWindow.days7.durationSeconds)
        let start24h = now.addingTimeInterval(-UsageWindow.hours24.durationSeconds)

        // Preserve relative order on equal timestamps using enumerated index.
        let sorted7d: [SessionEvent] = events
            .enumerated()
            .filter { _, event in
                event.schemaVersion == SessionEvent.currentSchemaVersion
                    && event.timestamp >= start7d
                    && event.timestamp <= upperBound
            }
            .sorted { lhs, rhs in
                if lhs.element.timestamp != rhs.element.timestamp {
                    return lhs.element.timestamp < rhs.element.timestamp
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let sorted24h = sorted7d.filter { $0.timestamp >= start24h }

        let rollup24h = computeWindowRollup(window: .hours24, sortedEvents: sorted24h, config: config)
        let rollup7d = computeWindowRollup(window: .days7, sortedEvents: sorted7d, config: config)
        let overallWarning = rollup24h.warningLevel

        let statusMessage: String
        if rollup24h.totalEvents == 0 && rollup7d.totalEvents == 0 {
            statusMessage = "No local hook events recorded in the last 7 days."
        } else if !rollup24h.hasReportedTokenData && !rollup24h.hasReportedQuotaData
            && !rollup7d.hasReportedTokenData && !rollup7d.hasReportedQuotaData {
            statusMessage = "No usage or quota metadata reported in local hook events yet."
        } else {
            switch overallWarning {
            case .critical:
                statusMessage = "Quota headroom is critical or repeated rate limits occurred in the last 24h."
            case .warning:
                statusMessage = "Quota headroom is getting low or a rate limit occurred in the last 24h."
            case .ok:
                statusMessage = "Local usage & quota headroom looks healthy (24h)."
            case .unavailable:
                statusMessage = "No usage or quota metadata reported in local hook events yet."
            }
        }

        return UsageQuotaReport(
            isEnabled: true,
            generatedAt: now,
            last24h: rollup24h,
            last7d: rollup7d,
            overallWarningLevel: overallWarning,
            statusMessage: statusMessage
        )
    }

    // MARK: - Window Computation

    private enum Phase {
        case idle
        case working
        case awaitingApproval
    }

    private struct LaunchAccum {
        let launchId: String
        var sessionId: String
        let provider: SessionCandidate.Agent
        var projectName: String
        var phase: Phase = .idle
        var prevTimestamp: Date? = nil
        var openApprovalKeys: [String] = []
        var unmatchedSeq: Int = 0
        var eventCount: Int = 0
        var activeBurnSeconds: Double = 0.0
        var approvalWaitSeconds: Double = 0.0
        var rateLimitWaitSeconds: Double = 0.0
        var inputTokens: Int? = nil
        var outputTokens: Int? = nil
        var cacheReadTokens: Int? = nil
        var rateLimitHits: Int = 0
        var lowestQuota: Double? = nil
        var latestQuota: Double? = nil
    }

    private struct ProviderAccum {
        var sessionIds: Set<String> = []
        var eventCount: Int = 0
        var activeBurnSeconds: Double = 0.0
        var approvalWaitSeconds: Double = 0.0
        var rateLimitWaitSeconds: Double = 0.0
        var inputTokens: Int? = nil
        var outputTokens: Int? = nil
        var cacheReadTokens: Int? = nil
        var rateLimitHits: Int = 0
        var lowestQuota: Double? = nil
        var latestQuota: Double? = nil
    }

    private static func computeWindowRollup(
        window: UsageWindow,
        sortedEvents: [SessionEvent],
        config: UsageQuotaConfig
    ) -> UsageWindowRollup {
        guard !sortedEvents.isEmpty else {
            return .empty(window: window)
        }

        var launches: [String: LaunchAccum] = [:]
        var providerQuotaTrack: [SessionCandidate.Agent: (lowest: Double?, latest: Double?)] = [:]
        var windowLowestQuota: Double? = nil
        var windowLatestQuota: Double? = nil

        for event in sortedEvents {
            let project = (event.projectName?.isEmpty == false)
                ? event.projectName!
                : (SessionCandidate.deriveProjectName(from: event.workingDirectory) ?? event.provider.displayName)

            var acc = launches[event.launchId] ?? LaunchAccum(
                launchId: event.launchId,
                sessionId: event.sessionId,
                provider: event.provider,
                projectName: project
            )

            if event.projectName != nil || event.workingDirectory != nil {
                acc.projectName = project
            }
            acc.sessionId = event.sessionId
            acc.eventCount += 1

            // Account elapsed time from previous event in this launch.
            if let prev = acc.prevTimestamp {
                let dt = max(0.0, event.timestamp.timeIntervalSince(prev))
                switch acc.phase {
                case .working:
                    acc.activeBurnSeconds += min(dt, config.maxActiveGapSeconds)
                case .awaitingApproval:
                    acc.approvalWaitSeconds += min(dt, config.maxWaitSegmentSeconds)
                case .idle:
                    break
                }
            }
            acc.prevTimestamp = event.timestamp

            // Phase transitions.
            switch event.kind {
            case .toolStarted, .activity, .subagentStarted, .contextCompacted:
                acc.phase = .working

            case .approvalRequested:
                acc.unmatchedSeq += 1
                let key = event.requestId ?? event.toolId ?? "__unmatched_\(acc.unmatchedSeq)"
                if !acc.openApprovalKeys.contains(key) {
                    acc.openApprovalKeys.append(key)
                }
                acc.phase = .awaitingApproval

            case .approvalResolved:
                if let reqId = event.requestId, let idx = acc.openApprovalKeys.firstIndex(of: reqId) {
                    acc.openApprovalKeys.remove(at: idx)
                } else if let toolId = event.toolId, let idx = acc.openApprovalKeys.firstIndex(of: toolId) {
                    acc.openApprovalKeys.remove(at: idx)
                } else if !acc.openApprovalKeys.isEmpty {
                    acc.openApprovalKeys.removeFirst()
                }
                acc.phase = .working

            case .toolFinished:
                var matchedOpenApproval = false
                if let toolId = event.toolId, let idx = acc.openApprovalKeys.firstIndex(of: toolId) {
                    acc.openApprovalKeys.remove(at: idx)
                    matchedOpenApproval = true
                } else if let reqId = event.requestId, let idx = acc.openApprovalKeys.firstIndex(of: reqId) {
                    acc.openApprovalKeys.remove(at: idx)
                    matchedOpenApproval = true
                }
                if matchedOpenApproval && acc.openApprovalKeys.isEmpty {
                    acc.phase = .working
                } else if acc.phase == .awaitingApproval && acc.openApprovalKeys.isEmpty {
                    acc.phase = .working
                }

            case .turnCompleted, .sessionEnded, .connectionLost:
                acc.openApprovalKeys.removeAll()
                acc.phase = .idle

            case .sessionStart, .sessionResume, .subagentFinished:
                break
            }

            // Optional usage metadata aggregation (strictly non-fabricating).
            if let usage = event.usage {
                if let input = usage.inputTokens {
                    acc.inputTokens = saturatingAdd(acc.inputTokens, input)
                }
                if let output = usage.outputTokens {
                    acc.outputTokens = saturatingAdd(acc.outputTokens, output)
                }
                if let cacheRead = usage.cacheReadTokens {
                    acc.cacheReadTokens = saturatingAdd(acc.cacheReadTokens, cacheRead)
                }
                if usage.rateLimitHit == true {
                    acc.rateLimitHits += 1
                }
                if let wait = usage.rateLimitWaitSeconds, wait.isFinite, wait >= 0 {
                    acc.rateLimitWaitSeconds += min(wait, config.maxWaitSegmentSeconds)
                }
                if let quota = usage.quotaPercentRemaining, quota.isFinite, quota >= 0.0, quota <= 100.0 {
                    acc.lowestQuota = acc.lowestQuota.map { min($0, quota) } ?? quota
                    acc.latestQuota = quota

                    var provTrack = providerQuotaTrack[event.provider] ?? (nil, nil)
                    provTrack.lowest = provTrack.lowest.map { min($0, quota) } ?? quota
                    provTrack.latest = quota
                    providerQuotaTrack[event.provider] = provTrack

                    windowLowestQuota = windowLowestQuota.map { min($0, quota) } ?? quota
                    windowLatestQuota = quota
                }
            }

            launches[event.launchId] = acc
        }

        // Build per-session rollups and aggregate per-provider.
        var providers: [SessionCandidate.Agent: ProviderAccum] = [:]
        var sessionRollups: [SessionUsageRollup] = []
        sessionRollups.reserveCapacity(launches.count)

        for acc in launches.values {
            let burn = roundTenth(acc.activeBurnSeconds)
            let approvalWait = roundTenth(acc.approvalWaitSeconds)
            let rateWait = roundTenth(acc.rateLimitWaitSeconds)
            let totalWait = roundTenth(acc.approvalWaitSeconds + acc.rateLimitWaitSeconds)

            let sessionHasTokens = acc.inputTokens != nil || acc.outputTokens != nil || acc.cacheReadTokens != nil
            let sessionHasQuota = acc.latestQuota != nil || acc.rateLimitHits > 0 || acc.rateLimitWaitSeconds > 0
            let sessionWarning = evaluateWarningLevel(
                latestQuotaPercentRemaining: acc.latestQuota,
                rateLimitHits: acc.rateLimitHits,
                hasAnyUsageData: sessionHasTokens || sessionHasQuota,
                config: config
            )

            sessionRollups.append(SessionUsageRollup(
                launchId: acc.launchId,
                sessionId: acc.sessionId,
                provider: acc.provider,
                projectName: acc.projectName,
                eventCount: acc.eventCount,
                activeBurnSeconds: burn,
                approvalWaitSeconds: approvalWait,
                rateLimitWaitSeconds: rateWait,
                totalWaitSeconds: totalWait,
                inputTokens: acc.inputTokens,
                outputTokens: acc.outputTokens,
                cacheReadTokens: acc.cacheReadTokens,
                rateLimitHits: acc.rateLimitHits,
                latestQuotaPercentRemaining: acc.latestQuota,
                warningLevel: sessionWarning
            ))

            var p = providers[acc.provider] ?? ProviderAccum()
            p.sessionIds.insert(acc.launchId)
            p.eventCount += acc.eventCount
            p.activeBurnSeconds += acc.activeBurnSeconds
            p.approvalWaitSeconds += acc.approvalWaitSeconds
            p.rateLimitWaitSeconds += acc.rateLimitWaitSeconds
            if let v = acc.inputTokens { p.inputTokens = saturatingAdd(p.inputTokens, v) }
            if let v = acc.outputTokens { p.outputTokens = saturatingAdd(p.outputTokens, v) }
            if let v = acc.cacheReadTokens { p.cacheReadTokens = saturatingAdd(p.cacheReadTokens, v) }
            p.rateLimitHits += acc.rateLimitHits
            providers[acc.provider] = p
        }

        sessionRollups.sort { lhs, rhs in
            if lhs.activeBurnSeconds != rhs.activeBurnSeconds {
                return lhs.activeBurnSeconds > rhs.activeBurnSeconds
            }
            return lhs.launchId < rhs.launchId
        }

        var providerRollups: [ProviderUsageRollup] = []
        providerRollups.reserveCapacity(providers.count)

        var windowBurn = 0.0
        var windowApprovalWait = 0.0
        var windowRateLimitWait = 0.0
        var windowInputTokens: Int? = nil
        var windowOutputTokens: Int? = nil
        var windowCacheReadTokens: Int? = nil
        var windowRateLimitHits = 0
        var worstProviderWarning: QuotaWarningLevel = .unavailable

        for (agent, p) in providers {
            let quotaTrack = providerQuotaTrack[agent]
            let lowestQuota = quotaTrack?.lowest
            let latestQuota = quotaTrack?.latest

            let totalReportedTokens: Int?
            if p.inputTokens == nil && p.outputTokens == nil {
                totalReportedTokens = nil
            } else {
                totalReportedTokens = saturatingAdd(p.inputTokens ?? 0, p.outputTokens ?? 0)
            }

            let provHasTokens = p.inputTokens != nil || p.outputTokens != nil || p.cacheReadTokens != nil
            let provHasQuota = latestQuota != nil || p.rateLimitHits > 0 || p.rateLimitWaitSeconds > 0
            let provWarning = evaluateWarningLevel(
                latestQuotaPercentRemaining: latestQuota,
                rateLimitHits: p.rateLimitHits,
                hasAnyUsageData: provHasTokens || provHasQuota,
                config: config
            )
            if provWarning.severityRank > worstProviderWarning.severityRank {
                worstProviderWarning = provWarning
            }

            providerRollups.append(ProviderUsageRollup(
                provider: agent,
                sessionCount: p.sessionIds.count,
                eventCount: p.eventCount,
                activeBurnSeconds: roundTenth(p.activeBurnSeconds),
                approvalWaitSeconds: roundTenth(p.approvalWaitSeconds),
                rateLimitWaitSeconds: roundTenth(p.rateLimitWaitSeconds),
                totalWaitSeconds: roundTenth(p.approvalWaitSeconds + p.rateLimitWaitSeconds),
                inputTokens: p.inputTokens,
                outputTokens: p.outputTokens,
                cacheReadTokens: p.cacheReadTokens,
                totalReportedTokens: totalReportedTokens,
                rateLimitHits: p.rateLimitHits,
                lowestQuotaPercentRemaining: lowestQuota,
                latestQuotaPercentRemaining: latestQuota,
                warningLevel: provWarning
            ))

            windowBurn += p.activeBurnSeconds
            windowApprovalWait += p.approvalWaitSeconds
            windowRateLimitWait += p.rateLimitWaitSeconds
            if let v = p.inputTokens { windowInputTokens = saturatingAdd(windowInputTokens, v) }
            if let v = p.outputTokens { windowOutputTokens = saturatingAdd(windowOutputTokens, v) }
            if let v = p.cacheReadTokens { windowCacheReadTokens = saturatingAdd(windowCacheReadTokens, v) }
            windowRateLimitHits += p.rateLimitHits
        }

        providerRollups.sort { $0.provider.rawValue < $1.provider.rawValue }

        let hasReportedTokenData = windowInputTokens != nil || windowOutputTokens != nil || windowCacheReadTokens != nil
        let hasReportedQuotaData = windowLowestQuota != nil || windowRateLimitHits > 0 || windowRateLimitWait > 0

        let aggregateWarning = evaluateWarningLevel(
            latestQuotaPercentRemaining: windowLatestQuota,
            rateLimitHits: windowRateLimitHits,
            hasAnyUsageData: hasReportedTokenData || hasReportedQuotaData || worstProviderWarning != .unavailable,
            config: config
        )
        let windowWarning = aggregateWarning.severityRank >= worstProviderWarning.severityRank
            ? aggregateWarning
            : worstProviderWarning

        return UsageWindowRollup(
            window: window,
            windowHours: window.hours,
            totalSessions: launches.count,
            totalEvents: sortedEvents.count,
            hasReportedTokenData: hasReportedTokenData,
            hasReportedQuotaData: hasReportedQuotaData,
            activeBurnSeconds: roundTenth(windowBurn),
            approvalWaitSeconds: roundTenth(windowApprovalWait),
            rateLimitWaitSeconds: roundTenth(windowRateLimitWait),
            totalWaitSeconds: roundTenth(windowApprovalWait + windowRateLimitWait),
            totalInputTokens: windowInputTokens,
            totalOutputTokens: windowOutputTokens,
            totalCacheReadTokens: windowCacheReadTokens,
            totalRateLimitHits: windowRateLimitHits,
            lowestQuotaPercentRemaining: windowLowestQuota,
            latestQuotaPercentRemaining: windowLatestQuota,
            warningLevel: windowWarning,
            byProvider: providerRollups,
            bySession: sessionRollups
        )
    }

    private static func evaluateWarningLevel(
        latestQuotaPercentRemaining: Double?,
        rateLimitHits: Int,
        hasAnyUsageData: Bool,
        config: UsageQuotaConfig
    ) -> QuotaWarningLevel {
        if let quota = latestQuotaPercentRemaining, quota <= config.criticalRemainingPercent {
            return .critical
        }
        if rateLimitHits >= config.rateLimitCriticalThreshold {
            return .critical
        }
        if let quota = latestQuotaPercentRemaining, quota <= config.warningRemainingPercent {
            return .warning
        }
        if rateLimitHits >= config.rateLimitWarningThreshold {
            return .warning
        }
        if hasAnyUsageData {
            return .ok
        }
        return .unavailable
    }

    private static func saturatingAdd(_ lhs: Int?, _ rhs: Int) -> Int {
        guard let lhs else { return max(0, rhs) }
        return saturatingAdd(lhs, rhs)
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(max(0, rhs))
        return overflow ? Int.max : sum
    }

    private static func roundTenth(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }
}
