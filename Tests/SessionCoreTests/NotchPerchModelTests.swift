import Foundation
import SessionCore
import SessionDiscovery
import Testing

private func makeSession(
    id: String,
    slot: Int = 0,
    characterId: String = "pip",
    projectName: String = "payments",
    state: SessionState = .working,
    pendingRequests: [PendingRequest] = [],
    loopAlert: LoopAlert? = nil,
    collisionWarning: CollisionWarning? = nil,
    revision: UInt64 = 1,
    lastUpdatedAt: Date = Date(timeIntervalSince1970: 1_760_000_000)
) -> SessionSnapshot {
    SessionSnapshot(
        id: id,
        characterSlot: slot,
        characterId: characterId,
        provider: .claudeCode,
        sessionId: id,
        launchId: id,
        projectName: projectName,
        workingDirectory: "/Users/dev/work/\(projectName)",
        terminal: "/dev/ttys001",
        terminalApp: .appleTerminal,
        process: nil,
        connectionState: .connected,
        state: state,
        animationState: pendingRequests.isEmpty && loopAlert == nil && collisionWarning == nil ? .typing : .alert,
        activityLabel: "Working",
        digestSummary: "Working",
        pendingRequests: pendingRequests,
        activeSubagentCount: 0,
        milestones: [],
        revision: revision,
        lastSeenRevision: revision,
        focusAvailable: true,
        loopAlert: loopAlert,
        collisionWarning: collisionWarning,
        lastUpdatedAt: lastUpdatedAt
    )
}

private func makeShelf(
    sessions: [SessionSnapshot],
    listOrder: [SessionSnapshot]? = nil,
    generatedAt: Date = Date(timeIntervalSince1970: 1_760_000_000)
) -> ShelfSnapshot {
    let ordered = listOrder ?? sessions
    return ShelfSnapshot(
        generatedAt: generatedAt,
        sessions: sessions,
        listOrder: ordered,
        pendingApprovalCount: sessions.reduce(0) { $0 + $1.pendingRequests.count },
        unreadCount: sessions.filter(\.hasUnreadUpdates).count,
        loopAlertCount: sessions.filter { $0.loopAlert != nil }.count,
        collisionCount: sessions.filter { $0.collisionWarning != nil }.count
    )
}

@Test func perchDisplayModeDefaultsAndLabels() throws {
    #expect(PerchDisplayMode.defaultMode(hasHardwareNotch: true) == .notch)
    #expect(PerchDisplayMode.defaultMode(hasHardwareNotch: false) == .cornerIsland)

    #expect(PerchDisplayMode.notch.displayName == "Dynamic Notch")
    #expect(PerchDisplayMode.cornerIsland.displayName == "Corner Island")
    #expect(PerchDisplayMode.menuBarOnly.displayName == "Menu Bar Only")
    #expect(PerchDisplayMode.allCases == [.notch, .cornerIsland, .menuBarOnly])

    let encoded = try JSONEncoder().encode(PerchDisplayMode.notch)
    let decoded = try JSONDecoder().decode(PerchDisplayMode.self, from: encoded)
    #expect(decoded == .notch)
}

@Test func notchMetricsDetectsHardwareNotchAndComputesLayoutFrames() {
    let metrics = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1512, height: 945),
        auxTopLeft: NotchRect(x: 0, y: 945, width: 650, height: 37),
        auxTopRight: NotchRect(x: 862, y: 945, width: 650, height: 37)
    )

    #expect(metrics.hasHardwareNotch == true)
    #expect(metrics.notchWidth == 212)
    #expect(metrics.notchHeight == 37)
    #expect(metrics.notchCenterX == 756)

    let collapsed0 = metrics.collapsedFrame(sessionCount: 0)
    let collapsed1 = metrics.collapsedFrame(sessionCount: 1)
    let collapsed2 = metrics.collapsedFrame(sessionCount: 2)
    let collapsed4 = metrics.collapsedFrame(sessionCount: 4)
    let collapsed5 = metrics.collapsedFrame(sessionCount: 5)
    let collapsed7 = metrics.collapsedFrame(sessionCount: 7)

    #expect(collapsed0.maxY == 982)
    #expect(collapsed0.height == 37)
    #expect(collapsed0.midX == 756)
    #expect(metrics.collapsedFlankWidth(sessionCount: 0) == 28)
    #expect(metrics.collapsedFlankWidth(sessionCount: 2) == 40)
    #expect(metrics.collapsedFlankWidth(sessionCount: 4) == 64)
    #expect(metrics.collapsedFlankWidth(sessionCount: 5) == 76)
    #expect(collapsed0.width > metrics.notchWidth)
    #expect(collapsed1.width > collapsed0.width)
    #expect(collapsed2.width >= collapsed1.width)
    #expect(collapsed4.width > collapsed2.width)
    #expect(collapsed5.width > collapsed4.width)
    #expect(collapsed7 == collapsed5)
    #expect(metrics.collapsedFrame(sessionCount: -3) == collapsed0)

    let peeking = metrics.peekingFrame()
    #expect(peeking.width == 352) // max(212 + 140, 320)
    #expect(peeking.height == 79) // 37 + 42
    #expect(peeking.maxY == 982)
    #expect(peeking.y == 903)
    #expect(peeking.midX == 756)

    let expanded = metrics.expandedFrame(hasOverflow: false)
    #expect(expanded.width == 408)
    #expect(expanded.height == 315) // 37 + 278
    #expect(expanded.maxY == 982)
    #expect(expanded.y == 667)
    #expect(expanded.midX == 756)

    let expandedOverflow = metrics.expandedFrame(hasOverflow: true)
    #expect(expandedOverflow.width == 408)
    #expect(expandedOverflow.height == 361) // 37 + 278 + 46
    #expect(expandedOverflow.maxY == 982)

    #expect(metrics.frame(for: .collapsed, sessionCount: 2, hasOverflow: false) == collapsed2)
    #expect(metrics.frame(for: .peeking, sessionCount: 2, hasOverflow: false) == peeking)
    #expect(metrics.frame(for: .expanded, sessionCount: 2, hasOverflow: true) == expandedOverflow)
}

@Test func notchMetricsFallbacksHeightClampingAndOffsetMonitors() {
    // Non-notch secondary monitor with offset origin and hidden menu bar.
    let hiddenMenuBar = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 1512, y: -120, width: 2560, height: 1440),
        visibleFrame: NotchRect(x: 1512, y: -120, width: 2560, height: 1440),
        auxTopLeft: nil,
        auxTopRight: nil
    )
    #expect(hiddenMenuBar.hasHardwareNotch == false)
    #expect(hiddenMenuBar.notchWidth == 180)
    #expect(hiddenMenuBar.notchHeight == 32)
    #expect(hiddenMenuBar.peekingFrame().width == 320)
    #expect(hiddenMenuBar.peekingFrame().maxY == 1320)
    #expect(hiddenMenuBar.expandedFrame(hasOverflow: false).midX == 2792)

    // Standard non-notch 24pt macOS menu bar matches exact 24pt (zero overhang into browser tabs).
    let shortMenuBar = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1920, height: 1056)
    )
    #expect(shortMenuBar.notchHeight == 24)

    // Very short non-notch top inset (18pt) clamps up to 22pt.
    let tinyMenuBar = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1920, height: 1062)
    )
    #expect(tinyMenuBar.notchHeight == 22)

    // Hardware-notched screen still clamps short inset up to 28pt.
    let shortHardwareNotch = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1512, height: 958),
        auxTopLeft: NotchRect(x: 0, y: 958, width: 650, height: 24),
        auxTopRight: NotchRect(x: 862, y: 958, width: 650, height: 24)
    )
    #expect(shortHardwareNotch.notchHeight == 28)

    // Oversized 64pt top inset clamps down to 48pt.
    let tallMenuBar = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1920, height: 1016)
    )
    #expect(tallMenuBar.notchHeight == 48)

    // Touching/overlapping aux areas leave no positive center gap -> not a hardware notch.
    let noGap = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1440, height: 868),
        auxTopLeft: NotchRect(x: 0, y: 868, width: 720, height: 32),
        auxTopRight: NotchRect(x: 720, y: 868, width: 720, height: 32)
    )
    #expect(noGap.hasHardwareNotch == false)
    #expect(noGap.notchWidth == 180)
}

@Test func notchStateControllerTransitionsAndDismissalPersistence() throws {
    let controller = NotchStateController()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    // Empty shelf with showWelcomePeek=true peeks once on first run, expands on hover, collapses once dismissed.
    let emptyShelf = makeShelf(sessions: [], generatedAt: t0)
    #expect(controller.targetState(snapshot: emptyShelf, isHovered: false, isPinnedOpen: false, dismissedEscalationSignature: nil, showWelcomePeek: false) == .collapsed)
    #expect(controller.targetState(snapshot: emptyShelf, isHovered: false, isPinnedOpen: false, dismissedEscalationSignature: nil, showWelcomePeek: true) == .peeking)
    #expect(controller.targetState(snapshot: emptyShelf, isHovered: true, isPinnedOpen: false, dismissedEscalationSignature: nil, showWelcomePeek: true) == .expanded)

    let calmSession = makeSession(id: "s1", slot: 0, lastUpdatedAt: t0)
    let calmShelf = makeShelf(sessions: [calmSession], generatedAt: t0)

    #expect(controller.escalationSignature(for: calmShelf) == nil)
    #expect(controller.primaryEscalation(for: calmShelf) == nil)
    #expect(controller.targetState(snapshot: calmShelf, isHovered: false, isPinnedOpen: false, dismissedEscalationSignature: nil) == .collapsed)
    // Welcome peek does not stay open once a real session is live.
    #expect(controller.targetState(snapshot: calmShelf, isHovered: false, isPinnedOpen: false, dismissedEscalationSignature: nil, showWelcomePeek: true) == .collapsed)
    #expect(controller.targetState(snapshot: calmShelf, isHovered: true, isPinnedOpen: false, dismissedEscalationSignature: nil) == .expanded)
    #expect(controller.targetState(snapshot: calmShelf, isHovered: false, isPinnedOpen: true, dismissedEscalationSignature: nil) == .expanded)

    // Escalation arrives: pending approval triggers peeking.
    let pending = PendingRequest(id: "req-1", label: "Approve bash", createdAt: t0)
    let alertSession = makeSession(id: "s1", slot: 0, state: .awaitingApproval, pendingRequests: [pending], revision: 2, lastUpdatedAt: t0)
    let alertShelf = makeShelf(sessions: [alertSession], generatedAt: t0)

    let sig1 = try #require(controller.escalationSignature(for: alertShelf))
    #expect(controller.primaryEscalation(for: alertShelf)?.id == "s1")
    #expect(controller.targetState(snapshot: alertShelf, isHovered: false, isPinnedOpen: false, dismissedEscalationSignature: nil) == .peeking)

    // Dismissing that exact signature collapses the notch and stays collapsed across later ticks & calm sibling updates.
    let laterCalm = makeSession(id: "s2", slot: 1, projectName: "web", revision: 5, lastUpdatedAt: t0.addingTimeInterval(30))
    let laterSameAlert = makeSession(id: "s1", slot: 0, state: .awaitingApproval, pendingRequests: [pending], revision: 4, lastUpdatedAt: t0.addingTimeInterval(30))
    let laterShelf = makeShelf(sessions: [laterSameAlert, laterCalm], generatedAt: t0.addingTimeInterval(30))

    #expect(controller.escalationSignature(for: laterShelf) == sig1)
    #expect(controller.targetState(snapshot: laterShelf, isHovered: false, isPinnedOpen: false, dismissedEscalationSignature: sig1) == .collapsed)
    // Hovering or pinning still expands even when the peek was dismissed.
    #expect(controller.targetState(snapshot: laterShelf, isHovered: true, isPinnedOpen: false, dismissedEscalationSignature: sig1) == .expanded)

    // A NEW escalation arrives (e.g., sibling hits a test loop) -> signature changes -> peeks again!
    let loopingSibling = makeSession(id: "s2", slot: 1, projectName: "web", loopAlert: .testFailureLoop(count: 3), revision: 6, lastUpdatedAt: t0.addingTimeInterval(45))
    let newEscalationShelf = makeShelf(sessions: [laterSameAlert, loopingSibling], generatedAt: t0.addingTimeInterval(45))
    let sig2 = try #require(controller.escalationSignature(for: newEscalationShelf))
    #expect(sig2 != sig1)
    #expect(controller.targetState(snapshot: newEscalationShelf, isHovered: false, isPinnedOpen: false, dismissedEscalationSignature: sig1) == .peeking)
}

@Test func notchStateControllerPrioritizesEscalationsCorrectly() {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let collision = CollisionWarning(
        conflictingSessionIds: ["s1", "s2"],
        conflictingCharacters: ["Pip", "Moss"],
        checkoutRoot: "/Users/dev/work/api",
        branch: "main",
        recommendation: "git worktree add ../api-wt"
    )
    let collisionSession = makeSession(id: "s-col", slot: 0, collisionWarning: collision, lastUpdatedAt: t0)
    let loopSession = makeSession(id: "s-loop", slot: 1, loopAlert: .buildFailureLoop(count: 3), lastUpdatedAt: t0)
    let approvalSession = makeSession(
        id: "s-req",
        slot: 2,
        state: .awaitingApproval,
        pendingRequests: [PendingRequest(id: "r1", label: "Approve", createdAt: t0)],
        lastUpdatedAt: t0
    )

    let shelfAll = makeShelf(sessions: [collisionSession, loopSession, approvalSession])
    #expect(NotchStateController.primaryEscalation(for: shelfAll)?.id == "s-req")

    let shelfLoopAndCollision = makeShelf(sessions: [collisionSession, loopSession])
    #expect(NotchStateController.primaryEscalation(for: shelfLoopAndCollision)?.id == "s-loop")

    let shelfCollisionOnly = makeShelf(sessions: [collisionSession])
    #expect(NotchStateController.primaryEscalation(for: shelfCollisionOnly)?.id == "s-col")
}

@Test func jumpBackTrackerRecordsIgnoresSelfAndExpiresStaleRecords() throws {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    var tracker = JumpBackTracker()

    #expect(tracker.peek(now: t0) == nil)
    #expect(tracker.pop(now: t0) == nil)

    // Recording Pixel Perch's own bundle ID (any casing) must be ignored.
    let selfApp = JumpBackRecord(
        bundleIdentifier: "dev.pixelperch.app",
        processIdentifier: 100,
        localizedName: "Pixel Perch",
        recordedAt: t0
    )
    #expect(tracker.record(app: selfApp) == false)
    #expect(tracker.peek(now: t0) == nil)

    // Recording a real frontmost app stores it.
    let safari = JumpBackRecord(
        bundleIdentifier: "com.apple.Safari",
        processIdentifier: 4242,
        localizedName: "Safari",
        recordedAt: t0
    )
    #expect(tracker.record(app: safari) == true)
    #expect(tracker.peek(now: t0.addingTimeInterval(60)) == safari)

    // Subsequent self-app focus or empty bundle ID must NOT overwrite the valid record.
    let selfAppUpper = JumpBackRecord(
        bundleIdentifier: "DEV.PIXELPERCH.APP",
        processIdentifier: 100,
        localizedName: "Pixel Perch",
        recordedAt: t0.addingTimeInterval(10)
    )
    let emptyApp = JumpBackRecord(
        bundleIdentifier: "   ",
        processIdentifier: 101,
        localizedName: "Unknown",
        recordedAt: t0.addingTimeInterval(12)
    )
    #expect(tracker.record(app: selfAppUpper) == false)
    #expect(tracker.record(app: emptyApp) == false)
    #expect(tracker.peek(now: t0.addingTimeInterval(15)) == safari)

    // Still valid at exactly 30 minutes (1800s), consumed on pop.
    let popped = tracker.pop(now: t0.addingTimeInterval(1800))
    #expect(popped == safari)
    #expect(tracker.peek(now: t0.addingTimeInterval(1800)) == nil)
    #expect(tracker.pop(now: t0.addingTimeInterval(1800)) == nil)

    // Records older than 30 minutes expire cleanly.
    let xcode = JumpBackRecord(
        bundleIdentifier: "com.apple.dt.Xcode",
        processIdentifier: 5555,
        localizedName: "Xcode",
        recordedAt: t0
    )
    #expect(tracker.record(app: xcode) == true)
    #expect(tracker.peek(now: t0.addingTimeInterval(1801)) == nil)
    #expect(tracker.pop(now: t0.addingTimeInterval(1801)) == nil)

    // clear() removes active record.
    #expect(tracker.record(app: xcode) == true)
    tracker.clear()
    #expect(tracker.peek(now: t0.addingTimeInterval(5)) == nil)

    // Codable round-trip for JumpBackRecord.
    let data = try JSONEncoder().encode(xcode)
    let decoded = try JSONDecoder().decode(JumpBackRecord.self, from: data)
    #expect(decoded == xcode)
}

@Test func jumpBackTrackerPreservesOriginalAppAcrossRapidAgentCycling() {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    var tracker = JumpBackTracker()

    let safari = JumpBackRecord(
        bundleIdentifier: "com.apple.Safari",
        processIdentifier: 400,
        localizedName: "Safari",
        recordedAt: t0
    )
    let iterm = JumpBackRecord(
        bundleIdentifier: "com.googlecode.iterm2",
        processIdentifier: 700,
        localizedName: "iTerm2",
        recordedAt: t0.addingTimeInterval(3)
    )
    let wezterm = JumpBackRecord(
        bundleIdentifier: "com.github.wez.wezterm",
        processIdentifier: 701,
        localizedName: "WezTerm",
        recordedAt: t0.addingTimeInterval(6)
    )
    let xcode = JumpBackRecord(
        bundleIdentifier: "com.apple.dt.Xcode",
        processIdentifier: 800,
        localizedName: "Xcode",
        recordedAt: t0.addingTimeInterval(20)
    )

    // First jump: Safari -> iTerm2.
    #expect(tracker.record(app: safari) == true)
    tracker.noteAgentFocus(bundleIdentifier: iterm.bundleIdentifier, processIdentifier: iterm.processIdentifier)

    // Second rapid jump while in iTerm2 -> WezTerm must preserve Safari!
    #expect(tracker.record(app: iterm) == false)
    tracker.noteAgentFocus(bundleIdentifier: wezterm.bundleIdentifier, processIdentifier: wezterm.processIdentifier)
    #expect(tracker.peek(now: t0.addingTimeInterval(8)) == safari)

    // Third rapid jump while in WezTerm -> still preserves Safari!
    #expect(tracker.record(app: wezterm) == false)
    #expect(tracker.pop(now: t0.addingTimeInterval(10)) == safari)

    // After manual app switch to Xcode, a new jump records Xcode.
    #expect(tracker.record(app: safari) == true)
    tracker.noteAgentFocus(bundleIdentifier: iterm.bundleIdentifier, processIdentifier: iterm.processIdentifier)
    #expect(tracker.record(app: xcode) == true)
    #expect(tracker.pop(now: t0.addingTimeInterval(25)) == xcode)
}

@Test func notchMetricsHandlesStacked4KAndNegativeOriginMonitors() {
    // External 4K monitor stacked above a 14" MacBook Pro.
    let stacked4K = NotchDisplayMetrics(
        screenFrame: NotchRect(x: -1164, y: 982, width: 3840, height: 2160),
        visibleFrame: NotchRect(x: -1164, y: 982, width: 3840, height: 2135)
    )
    #expect(stacked4K.hasHardwareNotch == false)
    #expect(stacked4K.notchCenterX == 756)
    #expect(stacked4K.notchHeight == 25)
    let expanded4K = stacked4K.expandedFrame(hasOverflow: false)
    #expect(expanded4K.maxY == 3142)
    #expect(expanded4K.midX == 756)
    #expect(expanded4K.width == 408)

    // Negative-origin left display with hardware notch geometry.
    let negativeNotch = NotchDisplayMetrics(
        screenFrame: NotchRect(x: -1512, y: -200, width: 1512, height: 982),
        visibleFrame: NotchRect(x: -1512, y: -200, width: 1512, height: 945),
        auxTopLeft: NotchRect(x: -1512, y: 745, width: 650, height: 37),
        auxTopRight: NotchRect(x: -650, y: 745, width: 650, height: 37)
    )
    #expect(negativeNotch.hasHardwareNotch == true)
    #expect(negativeNotch.notchWidth == 212)
    #expect(negativeNotch.notchCenterX == -756)
    #expect(negativeNotch.collapsedFrame(sessionCount: 2).maxY == 782)
    #expect(negativeNotch.collapsedFrame(sessionCount: 2).midX == -756)
}

@Test func notchProximityHoverZoneExtendsBeyondCollapsedBezelWithoutOverlappingFarContent() {
    let mbp = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1512, height: 945),
        auxTopLeft: NotchRect(x: 0, y: 945, width: 656, height: 37),
        auxTopRight: NotchRect(x: 856, y: 945, width: 656, height: 37)
    )

    let collapsed = mbp.collapsedFrame(sessionCount: 2)
    let proximity = mbp.hoverProximityZone(sessionCount: 2)

    // Collapsed frame stays flush to the 37pt menu bar so clicks below it pass through.
    #expect(collapsed.height == 37)
    #expect(proximity.maxY == collapsed.maxY)
    #expect(proximity.width == collapsed.width + 40)
    #expect(proximity.height == collapsed.height + 16)

    // A pointer 10pt directly below the notch bezel is outside collapsedFrame but inside proximity.
    let justBelowNotchY = collapsed.minY - 10
    #expect(collapsed.contains(x: mbp.notchCenterX, y: justBelowNotchY) == false)
    #expect(proximity.contains(x: mbp.notchCenterX, y: justBelowNotchY) == true)

    // A pointer 12pt beside the collapsed flank is inside proximity.
    #expect(collapsed.contains(x: collapsed.maxX + 12, y: collapsed.midY) == false)
    #expect(proximity.contains(x: collapsed.maxX + 12, y: collapsed.midY) == true)

    // A pointer further down in the main window does NOT trigger proximity.
    #expect(proximity.contains(x: mbp.notchCenterX, y: collapsed.minY - 40) == false)

    // Expanded retention zone adds a 14pt grace cushion around the expanded tray.
    let expanded = mbp.expandedFrame(hasOverflow: false)
    let retention = mbp.expandedHoverRetentionZone(hasOverflow: false)
    #expect(retention.width == expanded.width + 28)
    #expect(retention.height == expanded.height + 14)
    #expect(retention.contains(x: expanded.midX, y: expanded.minY - 8) == true)
    #expect(retention.contains(x: expanded.midX, y: expanded.minY - 30) == false)
}

@Test func notchMetricsExpandedHeightAndRetentionIncludeAgentTeamRow() {
    let mbp = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1512, height: 945),
        auxTopLeft: NotchRect(x: 0, y: 945, width: 650, height: 37),
        auxTopRight: NotchRect(x: 862, y: 945, width: 650, height: 37)
    )

    #expect(NotchDisplayMetrics.expandedAgentTeamExtraHeight == 26)

    let base = mbp.expandedFrame(hasOverflow: false)
    #expect(base == mbp.expandedFrame(hasOverflow: false, hasAgentTeamRow: false))

    let withRow = mbp.expandedFrame(hasOverflow: false, hasAgentTeamRow: true)
    #expect(withRow.width == 408)
    #expect(withRow.height == 341) // 37 + 278 + 26
    #expect(withRow.maxY == 982)
    #expect(withRow.y == 641)
    #expect(withRow.midX == 756)

    let withOverflowAndRow = mbp.expandedFrame(hasOverflow: true, hasAgentTeamRow: true)
    #expect(withOverflowAndRow.width == 408)
    #expect(withOverflowAndRow.height == 387) // 37 + 278 + 46 + 26
    #expect(withOverflowAndRow.maxY == 982)
    #expect(withOverflowAndRow.y == 595)

    #expect(mbp.frame(for: .expanded, sessionCount: 2, hasOverflow: false, hasAgentTeamRow: true) == withRow)
    #expect(mbp.frame(for: .expanded, sessionCount: 5, hasOverflow: true, hasAgentTeamRow: true) == withOverflowAndRow)
    #expect(mbp.frame(for: .collapsed, sessionCount: 2, hasOverflow: false, hasAgentTeamRow: true) == mbp.collapsedFrame(sessionCount: 2))
    #expect(mbp.frame(for: .peeking, sessionCount: 2, hasOverflow: false, hasAgentTeamRow: true) == mbp.peekingFrame())

    let retentionWithRow = mbp.expandedHoverRetentionZone(hasOverflow: false, hasAgentTeamRow: true)
    #expect(retentionWithRow.width == withRow.width + 28)
    #expect(retentionWithRow.height == withRow.height + 14)
    #expect(retentionWithRow.contains(x: withRow.midX, y: withRow.minY - 8) == true)
    #expect(retentionWithRow.contains(x: withRow.midX, y: withRow.minY - 30) == false)

    let retentionWithOverflowAndRow = mbp.expandedHoverRetentionZone(hasOverflow: true, hasAgentTeamRow: true)
    #expect(retentionWithOverflowAndRow.width == withOverflowAndRow.width + 28)
    #expect(retentionWithOverflowAndRow.height == withOverflowAndRow.height + 14)
    #expect(retentionWithOverflowAndRow.contains(x: withOverflowAndRow.midX, y: withOverflowAndRow.minY - 8) == true)
    #expect(retentionWithOverflowAndRow.contains(x: withOverflowAndRow.midX, y: withOverflowAndRow.minY - 30) == false)
}

@Test func notchMetricsExpandedHeightAndRetentionIncludeWorktreeConfirmStrip() {
    let mbp = NotchDisplayMetrics(
        screenFrame: NotchRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: NotchRect(x: 0, y: 0, width: 1512, height: 945),
        auxTopLeft: NotchRect(x: 0, y: 945, width: 650, height: 37),
        auxTopRight: NotchRect(x: 862, y: 945, width: 650, height: 37)
    )

    #expect(NotchDisplayMetrics.expandedWorktreeConfirmExtraHeight == 64)

    let base = mbp.expandedFrame(hasOverflow: false)
    #expect(base == mbp.expandedFrame(hasOverflow: false, hasAgentTeamRow: false, hasWorktreeConfirmStrip: false))

    let withConfirm = mbp.expandedFrame(hasOverflow: false, hasWorktreeConfirmStrip: true)
    #expect(withConfirm.width == 408)
    #expect(withConfirm.height == 379) // 37 + 278 + 64
    #expect(withConfirm.maxY == 982)
    #expect(withConfirm.y == 603)
    #expect(withConfirm.midX == 756)

    let withAllExtras = mbp.expandedFrame(
        hasOverflow: true,
        hasAgentTeamRow: true,
        hasWorktreeConfirmStrip: true
    )
    #expect(withAllExtras.width == 408)
    #expect(withAllExtras.height == 451) // 37 + 278 + 46 + 26 + 64
    #expect(withAllExtras.maxY == 982)
    #expect(withAllExtras.y == 531)

    #expect(mbp.frame(
        for: .expanded,
        sessionCount: 2,
        hasOverflow: false,
        hasAgentTeamRow: false,
        hasWorktreeConfirmStrip: true
    ) == withConfirm)
    #expect(mbp.frame(
        for: .expanded,
        sessionCount: 6,
        hasOverflow: true,
        hasAgentTeamRow: true,
        hasWorktreeConfirmStrip: true
    ) == withAllExtras)
    #expect(mbp.frame(
        for: .collapsed,
        sessionCount: 2,
        hasOverflow: false,
        hasAgentTeamRow: true,
        hasWorktreeConfirmStrip: true
    ) == mbp.collapsedFrame(sessionCount: 2))
    #expect(mbp.frame(
        for: .peeking,
        sessionCount: 2,
        hasOverflow: false,
        hasAgentTeamRow: true,
        hasWorktreeConfirmStrip: true
    ) == mbp.peekingFrame())

    let retentionConfirm = mbp.expandedHoverRetentionZone(
        hasOverflow: false,
        hasWorktreeConfirmStrip: true
    )
    #expect(retentionConfirm.width == withConfirm.width + 28)
    #expect(retentionConfirm.height == withConfirm.height + 14)
    #expect(retentionConfirm.contains(x: withConfirm.midX, y: withConfirm.minY - 8) == true)
    #expect(retentionConfirm.contains(x: withConfirm.midX, y: withConfirm.minY - 30) == false)

    let retentionAll = mbp.expandedHoverRetentionZone(
        hasOverflow: true,
        hasAgentTeamRow: true,
        hasWorktreeConfirmStrip: true
    )
    #expect(retentionAll.width == withAllExtras.width + 28)
    #expect(retentionAll.height == withAllExtras.height + 14)
    #expect(retentionAll.contains(x: withAllExtras.midX, y: withAllExtras.minY - 8) == true)
    #expect(retentionAll.contains(x: withAllExtras.midX, y: withAllExtras.minY - 30) == false)
}

