import Foundation
import SessionCore
import SessionDiscovery
import Testing

private func makeQuickJumpSession(
    id: String,
    project: String,
    workingDirectory: String? = nil,
    gitCheckoutRoot: String? = nil,
    gitBranch: String? = nil,
    customLabel: String? = nil,
    provider: SessionCandidate.Agent = .claudeCode,
    slot: Int = 0
) -> SessionSnapshot {
    SessionSnapshot(
        id: id,
        characterSlot: slot,
        characterId: "pip",
        provider: provider,
        sessionId: id,
        launchId: id,
        projectName: project,
        workingDirectory: workingDirectory,
        gitBranch: gitBranch,
        gitCheckoutRoot: gitCheckoutRoot,
        terminal: "/dev/ttys001",
        terminalApp: .appleTerminal,
        process: nil,
        connectionState: .connected,
        state: .working,
        animationState: .typing,
        activityLabel: "Working",
        digestSummary: "Working",
        pendingRequests: [],
        activeSubagentCount: 0,
        milestones: [],
        revision: 1,
        lastSeenRevision: 1,
        focusAvailable: true,
        customLabel: customLabel,
        lastUpdatedAt: Date(timeIntervalSince1970: 1_760_000_000)
    )
}

@Test func stableSlotIndexFreezesVacatesWithoutReuseCapsAndDedupes() {
    var index = StableSlotIndex()
    #expect(!index.isFrozen)

    let ids = (1...12).map { "s\($0)" } + ["s1", "s2", ""]
    index.beginHold(order: ids)
    #expect(index.isFrozen)
    #expect(index.occupiedSlots.count == 9)
    #expect(index.sessionId(forSlot: 1) == "s1")
    #expect(index.sessionId(forSlot: 9) == "s9")
    #expect(index.sessionId(forSlot: 10) == nil)
    #expect(index.slot(forSessionId: "s3") == 3)
    #expect(index.slot(forSessionId: "s10") == nil)

    // Re-entrant beginHold is a no-op and never reshuffles.
    index.beginHold(order: ids.reversed())
    #expect(index.sessionId(forSlot: 1) == "s1")
    #expect(index.sessionId(forSlot: 2) == "s2")

    // Event burst reordering via sync leaves live slots frozen.
    index.sync(order: ["s9", "s5", "s1", "s2", "s3", "s4", "s6", "s7", "s8", "s10"])
    #expect(index.sessionId(forSlot: 1) == "s1")
    #expect(index.sessionId(forSlot: 9) == "s9")

    // Exiting session s2 vacates slot 2 (nil) and does NOT pull s10 into slot 2 mid-hold.
    index.sync(order: ["s9", "s1", "s3", "s4", "s5", "s6", "s7", "s8", "s10"])
    #expect(index.sessionId(forSlot: 2) == nil)
    #expect(index.slot(forSessionId: "s2") == nil)
    #expect(index.slot(forSessionId: "s10") == nil)
    #expect(index.occupiedSlots.count == 8)

    // endHold(refreshWith:) unfreezes and reassigns cleanly.
    index.endHold(refreshWith: ["s10", "s3"])
    #expect(!index.isFrozen)
    #expect(index.sessionId(forSlot: 1) == "s10")
    #expect(index.sessionId(forSlot: 2) == "s3")
    #expect(index.sessionId(forSlot: 3) == nil)

    // Unfrozen sync tracks live order directly.
    index.sync(order: ["s7", "s8"])
    #expect(index.sessionId(forSlot: 1) == "s7")
    #expect(index.sessionId(forSlot: 2) == "s8")

    // refresh(order:) also unfreezes and recomputes.
    index.beginHold(order: ["s7"])
    #expect(index.isFrozen)
    index.refresh(order: ["s9", "s4"])
    #expect(!index.isFrozen)
    #expect(index.sessionId(forSlot: 1) == "s9")
    #expect(index.sessionId(forSlot: 2) == "s4")
}

@Test func quickJumpFilterMatchesMultiTokenAndTicketIdsWithBoundaryGuard() {
    let s1 = makeQuickJumpSession(
        id: "s1",
        project: "PixelPerch",
        workingDirectory: "/tmp/repo/Sources",
        gitCheckoutRoot: "/tmp/repo",
        gitBranch: "feat/quick-jump",
        customLabel: "Keyboard UX",
        provider: .claudeCode,
        slot: 0
    )
    let s2 = makeQuickJumpSession(
        id: "s2",
        project: "OtherApp",
        workingDirectory: "/tmp/repo-other",
        gitCheckoutRoot: "/tmp/repo-other",
        gitBranch: "main",
        customLabel: "Billing fix",
        provider: .codex,
        slot: 1
    )
    let s3 = makeQuickJumpSession(
        id: "s3",
        project: "WebDash",
        workingDirectory: "/tmp/web/packages/ui",
        gitBranch: "chore/tokens",
        provider: .antigravity,
        slot: 2
    )
    let all = [s1, s2, s3]

    // Empty / whitespace query preserves all sessions in order.
    #expect(SessionQuickJumpFilter.filter(all, query: "") == all)
    #expect(SessionQuickJumpFilter.filter(all, query: "   \t\n ") == all)

    let badge = AgentTeamBadge(
        repoRoot: "/tmp/repo",
        project: "PixelPerch",
        activeTicketId: "TKT-020",
        activeTicketStatus: "in_progress",
        activeTicketTitle: nil,
        activeCount: 2,
        escalationTicketIds: ["TKT-019"],
        approvalTicketIds: ["TKT-021"]
    )
    let tickets = SessionQuickJumpFilter.ticketIdsBySessionId(sessions: all, badges: [badge])
    // /tmp/repo MUST match /tmp/repo (s1) and MUST NOT match /tmp/repo-other (s2).
    #expect(tickets["s1"] == ["TKT-020", "TKT-019", "TKT-021"])
    #expect(tickets["s2"] == nil)
    #expect(tickets["s3"] == nil)

    // Ticket IDs (active, escalation, approval).
    #expect(SessionQuickJumpFilter.filter(all, query: "tkt-020", ticketIdsBySessionId: tickets).map(\.id) == ["s1"])
    #expect(SessionQuickJumpFilter.filter(all, query: "TKT-019", ticketIdsBySessionId: tickets).map(\.id) == ["s1"])
    #expect(SessionQuickJumpFilter.filter(all, query: "021", ticketIdsBySessionId: tickets).map(\.id) == ["s1"])

    // Multi-token AND across project + branch + label + provider + cwd basename.
    #expect(SessionQuickJumpFilter.filter(all, query: "pixel quick keyboard claude", ticketIdsBySessionId: tickets).map(\.id) == ["s1"])
    #expect(SessionQuickJumpFilter.filter(all, query: "billing codex", ticketIdsBySessionId: tickets).map(\.id) == ["s2"])
    #expect(SessionQuickJumpFilter.filter(all, query: "ui antigravity", ticketIdsBySessionId: tickets).map(\.id) == ["s3"])
    #expect(SessionQuickJumpFilter.filter(all, query: "repo-other claude-code", ticketIdsBySessionId: tickets).isEmpty)
    #expect(SessionQuickJumpFilter.filter(all, query: "pixel non-existent", ticketIdsBySessionId: tickets).isEmpty)
}
