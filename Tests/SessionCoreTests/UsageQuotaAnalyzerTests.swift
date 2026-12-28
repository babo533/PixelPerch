import Foundation
import SessionCore
import SessionDiscovery
import Testing

private func makeEvent(
    id: String,
    provider: SessionCandidate.Agent = .claudeCode,
    launchId: String = "launch-1",
    sessionId: String = "sess-1",
    project: String = "PixelPerch",
    kind: SessionEventKind,
    at timestamp: Date,
    requestId: String? = nil,
    toolId: String? = nil,
    usage: SessionUsageMetrics? = nil
) -> SessionEvent {
    SessionEvent(
        eventId: id,
        provider: provider,
        sessionId: sessionId,
        launchId: launchId,
        kind: kind,
        timestamp: timestamp,
        projectName: project,
        toolId: toolId,
        requestId: requestId,
        usage: usage
    )
}

@Test func usageQuotaOptOutDefaultAndDisabledReport() {
    let defaultConfig = UsageQuotaConfig()
    #expect(!defaultConfig.enabled)

    let now = Date(timeIntervalSince1970: 1_760_100_000)
    let events = [
        makeEvent(
            id: "e1",
            kind: .toolStarted,
            at: now.addingTimeInterval(-60),
            usage: SessionUsageMetrics(inputTokens: 500, outputTokens: 200, quotaPercentRemaining: 10.0)
        )
    ]

    let report = UsageQuotaAnalyzer.analyze(events: events, now: now)
    #expect(!report.isEnabled)
    #expect(report.overallWarningLevel == .unavailable)
    #expect(report.last24h.totalEvents == 0)
    #expect(report.last7d.totalEvents == 0)
    #expect(report.last24h.totalInputTokens == nil)
    #expect(report.statusMessage.contains("disabled"))
}

@Test func legacySessionEventAndWorkflowInsightsDecodeCleanlyWithoutUsage() throws {
    let legacyEventJSON = """
    {
      "schemaVersion": 1,
      "eventId": "legacy-1",
      "provider": "claude-code",
      "sessionId": "s1",
      "launchId": "l1",
      "kind": "turn-completed",
      "timestamp": "2026-12-28T10:00:00Z",
      "projectName": "App"
    }
    """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let decoded = try decoder.decode(SessionEvent.self, from: Data(legacyEventJSON.utf8))
    #expect(decoded.usage == nil)
    #expect(decoded.requestUnmatched == false)
    #expect(SessionEvent.currentSchemaVersion == 1)

    // withEventId preserves usage
    let usage = SessionUsageMetrics(inputTokens: 120, outputTokens: 45, rateLimitHit: true, rateLimitWaitSeconds: 12.5, quotaPercentRemaining: 42.0)
    let withUsage = makeEvent(id: "e-orig", kind: .turnCompleted, at: Date(), usage: usage)
    let reId = withUsage.withEventId("e-new")
    #expect(reId.eventId == "e-new")
    #expect(reId.usage == usage)

    // WorkflowInsightsReport without usage omits "usage" in JSON and decodes legacy JSON cleanly
    let baseReport = WorkflowInsightsAnalyzer.analyze(events: [])
    #expect(baseReport.usage == nil)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let rawData = try encoder.encode(baseReport)
    let rawStr = String(decoding: rawData, as: UTF8.self)
    #expect(!rawStr.contains("\"usage\""))
    let decodedInsights = try decoder.decode(WorkflowInsightsReport.self, from: rawData)
    #expect(decodedInsights.usage == nil)
}

@Test func sessionUsageMetricsSanitizesNegativeNaNAndOutOfRangeValues() throws {
    let sanitized = SessionUsageMetrics(
        inputTokens: -10,
        outputTokens: -1,
        cacheReadTokens: 0,
        rateLimitHit: false,
        rateLimitWaitSeconds: .nan,
        quotaPercentRemaining: 150.0
    )
    #expect(sanitized.inputTokens == nil)
    #expect(sanitized.outputTokens == nil)
    #expect(sanitized.cacheReadTokens == 0)
    #expect(sanitized.rateLimitWaitSeconds == nil)
    #expect(sanitized.quotaPercentRemaining == nil)
    #expect(sanitized.hasTokenData)
    #expect(sanitized.hasAnySignal)

    let cappedWait = SessionUsageMetrics(rateLimitWaitSeconds: 999_999.0, quotaPercentRemaining: -5.0)
    #expect(cappedWait.rateLimitWaitSeconds == 14400.0)
    #expect(cappedWait.quotaPercentRemaining == nil)

    // Corrupted JSON on disk is sanitized on decode too.
    let badJSON = #"{"inputTokens":-42,"rateLimitWaitSeconds":-3.0,"quotaPercentRemaining":101.5}"#
    let decoded = try JSONDecoder().decode(SessionUsageMetrics.self, from: Data(badJSON.utf8))
    #expect(decoded.inputTokens == nil)
    #expect(decoded.rateLimitWaitSeconds == nil)
    #expect(decoded.quotaPercentRemaining == nil)
    #expect(!decoded.hasAnySignal)
}

@Test func usageQuotaAnalyzer24hAnd7dWindowingExcludesOldAndFutureEvents() {
    let now = Date(timeIntervalSince1970: 1_760_500_000)
    let events = [
        // 2h ago -> in 24h AND 7d
        makeEvent(
            id: "e-2h",
            provider: .claudeCode,
            launchId: "l-recent",
            kind: .turnCompleted,
            at: now.addingTimeInterval(-2 * 3600),
            usage: SessionUsageMetrics(inputTokens: 100, outputTokens: 50, quotaPercentRemaining: 80.0)
        ),
        // 48h ago -> ONLY in 7d
        makeEvent(
            id: "e-48h",
            provider: .codex,
            launchId: "l-mid",
            kind: .turnCompleted,
            at: now.addingTimeInterval(-48 * 3600),
            usage: SessionUsageMetrics(inputTokens: 300, outputTokens: 100, quotaPercentRemaining: 40.0)
        ),
        // 10d ago -> excluded from both
        makeEvent(
            id: "e-10d",
            provider: .antigravity,
            launchId: "l-old",
            kind: .turnCompleted,
            at: now.addingTimeInterval(-10 * 86400),
            usage: SessionUsageMetrics(inputTokens: 9999, outputTokens: 9999, quotaPercentRemaining: 1.0)
        ),
        // Far future corrupt timestamp -> excluded from both
        makeEvent(
            id: "e-future",
            provider: .claudeCode,
            launchId: "l-future",
            kind: .turnCompleted,
            at: now.addingTimeInterval(3600),
            usage: SessionUsageMetrics(inputTokens: 8888, quotaPercentRemaining: 0.0)
        )
    ]

    let report = UsageQuotaAnalyzer.analyze(
        events: events,
        now: now,
        config: UsageQuotaConfig(enabled: true)
    )
    #expect(report.isEnabled)
    #expect(report.last24h.totalEvents == 1)
    #expect(report.last24h.totalSessions == 1)
    #expect(report.last24h.totalInputTokens == 100)
    #expect(report.last24h.totalOutputTokens == 50)
    #expect(report.last24h.totalCacheReadTokens == nil)

    #expect(report.last7d.totalEvents == 2)
    #expect(report.last7d.totalSessions == 2)
    #expect(report.last7d.totalInputTokens == 400)
    #expect(report.last7d.totalOutputTokens == 150)
    #expect(report.last7d.byProvider.map(\.provider) == [.claudeCode, .codex])
}

@Test func usageQuotaAnalyzerBurnVsWaitMathHibernationCapAndRateLimitWait() {
    let base = Date(timeIntervalSince1970: 1_760_600_000)
    let now = base.addingTimeInterval(8000)

    // Sequence from ADR-008 §5:
    // toolStarted (t=0) -> approvalRequested (t=30) -> approvalResolved (t=90) -> toolFinished (t=120) -> turnCompleted (t=130)
    // Expect activeBurnSeconds == 70.0, approvalWaitSeconds == 60.0.
    let seqA = [
        makeEvent(id: "a1", launchId: "l-a", kind: .toolStarted, at: base.addingTimeInterval(0), toolId: "t1"),
        makeEvent(id: "a2", launchId: "l-a", kind: .approvalRequested, at: base.addingTimeInterval(30), requestId: "r1"),
        makeEvent(id: "a3", launchId: "l-a", kind: .approvalResolved, at: base.addingTimeInterval(90), requestId: "r1"),
        makeEvent(id: "a4", launchId: "l-a", kind: .toolFinished, at: base.addingTimeInterval(120), toolId: "t1"),
        makeEvent(
            id: "a5",
            launchId: "l-a",
            kind: .turnCompleted,
            at: base.addingTimeInterval(130),
            usage: SessionUsageMetrics(rateLimitHit: true, rateLimitWaitSeconds: 25.0)
        )
    ]

    let reportA = UsageQuotaAnalyzer.analyze(events: seqA, now: now, config: UsageQuotaConfig(enabled: true))
    #expect(reportA.last24h.activeBurnSeconds == 70.0)
    #expect(reportA.last24h.approvalWaitSeconds == 60.0)
    #expect(reportA.last24h.rateLimitWaitSeconds == 25.0)
    #expect(reportA.last24h.totalWaitSeconds == 85.0)
    #expect(reportA.last24h.totalRateLimitHits == 1)
    #expect(reportA.overallWarningLevel == .warning)

    // Hibernation gap: toolStarted (t=0) -> toolFinished (t=7200) caps active burn at 1800.0s (30m).
    let seqB = [
        makeEvent(id: "b1", launchId: "l-b", kind: .toolStarted, at: base.addingTimeInterval(0)),
        makeEvent(id: "b2", launchId: "l-b", kind: .toolFinished, at: base.addingTimeInterval(7200))
    ]
    let reportB = UsageQuotaAnalyzer.analyze(events: seqB, now: now, config: UsageQuotaConfig(enabled: true))
    #expect(reportB.last24h.activeBurnSeconds == 1800.0)
    #expect(reportB.last24h.approvalWaitSeconds == 0.0)
}

@Test func usageQuotaAnalyzerWarningThresholdsAndGracefulNoDataDegradation() {
    let now = Date(timeIntervalSince1970: 1_760_700_000)
    let cfg = UsageQuotaConfig(enabled: true)

    // 1. Events with NO usage fields -> unavailable, nil token/quota fields (zero fabricated estimates)
    let noUsageEvents = [
        makeEvent(id: "n1", kind: .toolStarted, at: now.addingTimeInterval(-100)),
        makeEvent(id: "n2", kind: .turnCompleted, at: now.addingTimeInterval(-40))
    ]
    let noUsageReport = UsageQuotaAnalyzer.analyze(events: noUsageEvents, now: now, config: cfg)
    #expect(noUsageReport.last24h.activeBurnSeconds == 60.0)
    #expect(!noUsageReport.last24h.hasReportedTokenData)
    #expect(!noUsageReport.last24h.hasReportedQuotaData)
    #expect(noUsageReport.last24h.totalInputTokens == nil)
    #expect(noUsageReport.last24h.totalOutputTokens == nil)
    #expect(noUsageReport.last24h.latestQuotaPercentRemaining == nil)
    #expect(noUsageReport.overallWarningLevel == .unavailable)
    #expect(noUsageReport.statusMessage.contains("No usage or quota metadata"))

    // 2. OK state (50% remaining, 0 rate limit hits)
    let okReport = UsageQuotaAnalyzer.analyze(
        events: [makeEvent(id: "ok1", kind: .turnCompleted, at: now.addingTimeInterval(-10), usage: SessionUsageMetrics(quotaPercentRemaining: 50.0))],
        now: now,
        config: cfg
    )
    #expect(okReport.overallWarningLevel == .ok)

    // 3. Warning state (18% <= 20%)
    let warnQuota = UsageQuotaAnalyzer.analyze(
        events: [makeEvent(id: "w1", kind: .turnCompleted, at: now.addingTimeInterval(-10), usage: SessionUsageMetrics(quotaPercentRemaining: 18.0))],
        now: now,
        config: cfg
    )
    #expect(warnQuota.overallWarningLevel == .warning)

    // 4. Warning state (1 rate limit hit)
    let warnRL = UsageQuotaAnalyzer.analyze(
        events: [makeEvent(id: "w2", kind: .turnCompleted, at: now.addingTimeInterval(-10), usage: SessionUsageMetrics(rateLimitHit: true))],
        now: now,
        config: cfg
    )
    #expect(warnRL.overallWarningLevel == .warning)

    // 5. Critical state (4% <= 5%)
    let critQuota = UsageQuotaAnalyzer.analyze(
        events: [makeEvent(id: "c1", kind: .turnCompleted, at: now.addingTimeInterval(-10), usage: SessionUsageMetrics(quotaPercentRemaining: 4.0))],
        now: now,
        config: cfg
    )
    #expect(critQuota.overallWarningLevel == .critical)

    // 6. Critical state (3 rate limit hits)
    let critRL = UsageQuotaAnalyzer.analyze(
        events: [
            makeEvent(id: "c2a", kind: .activity, at: now.addingTimeInterval(-30), usage: SessionUsageMetrics(rateLimitHit: true)),
            makeEvent(id: "c2b", kind: .activity, at: now.addingTimeInterval(-20), usage: SessionUsageMetrics(rateLimitHit: true)),
            makeEvent(id: "c2c", kind: .activity, at: now.addingTimeInterval(-10), usage: SessionUsageMetrics(rateLimitHit: true))
        ],
        now: now,
        config: cfg
    )
    #expect(critRL.overallWarningLevel == .critical)
}

@Test func usageQuotaSourceCodeRespectsZeroNetworkAndZeroCredentialContract() throws {
    let sourceRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/SessionCore", isDirectory: true)

    let forbiddenTokens = [
        "URLSession",
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "GEMINI_API_KEY",
        ".credentials",
        "SecItemCopyMatching"
    ]

    for filename in ["UsageQuotaAnalyzer.swift", "SessionModels.swift"] {
        let content = try String(contentsOf: sourceRoot.appendingPathComponent(filename), encoding: .utf8)
        for token in forbiddenTokens {
            #expect(!content.contains(token), "Forbidden network/credential token '\(token)' found in \(filename)")
        }
    }
}
