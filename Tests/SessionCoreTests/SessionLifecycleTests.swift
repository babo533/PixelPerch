import Foundation
import SessionCore
import SessionDiscovery
import Testing

#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
#endif

private func posixMode(of path: String) -> Int? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    return Int(st.st_mode & 0o777)
}

private func makeLifecycleEvent(
    id: String,
    launchId: String,
    kind: SessionEventKind = .sessionStart,
    at timestamp: Date,
    project: String = "proj",
    cwd: String? = nil,
    toolId: String? = nil,
    requestId: String? = nil,
    subagentId: String? = nil,
    outcome: VerifiedOutcome? = nil,
    activityHint: ActivityHint? = nil
) -> SessionEvent {
    SessionEvent(
        eventId: id,
        provider: .claudeCode,
        sessionId: launchId,
        launchId: launchId,
        kind: kind,
        timestamp: timestamp,
        terminal: "/dev/ttys001",
        terminalApp: .appleTerminal,
        workingDirectory: cwd ?? "/tmp/work/\(launchId)",
        projectName: project,
        toolId: toolId,
        subagentId: subagentId,
        activityHint: activityHint,
        requestId: requestId,
        verifiedOutcome: outcome
    )
}

private func makeBareSnapshot(
    id: String,
    state: SessionState = .idle,
    pendingRequests: [PendingRequest] = [],
    loopAlert: LoopAlert? = nil,
    collisionWarning: CollisionWarning? = nil,
    activeSubagentCount: Int = 0,
    lastUpdatedAt: Date
) -> SessionSnapshot {
    SessionSnapshot(
        id: id,
        characterSlot: 0,
        characterId: "pip",
        provider: .claudeCode,
        sessionId: id,
        launchId: id,
        projectName: "proj",
        workingDirectory: "/tmp/\(id)",
        terminal: "/dev/ttys001",
        terminalApp: .appleTerminal,
        process: nil,
        connectionState: .connected,
        state: state,
        animationState: .idle,
        activityLabel: "Idle",
        digestSummary: "Idle",
        pendingRequests: pendingRequests,
        activeSubagentCount: activeSubagentCount,
        milestones: [],
        revision: 1,
        lastSeenRevision: 1,
        focusAvailable: true,
        loopAlert: loopAlert,
        collisionWarning: collisionWarning,
        lastUpdatedAt: lastUpdatedAt
    )
}

@Test func lifecycleJournalPermissionsISO8601DefaultOmissionCorruptAndClear() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-lifecycle-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let journal = LocalEventJournal(directoryURL: dir)
    // Legacy directory without session-lifecycle.json returns empty map.
    #expect(journal.loadSessionLifecycles().isEmpty)

    // Default state does not create an unnecessary file.
    journal.recordSessionLifecycle(sessionId: "s-default", state: .default)
    #expect(!FileManager.default.fileExists(atPath: journal.sessionLifecycleFileURL.path))

    let t0 = Date(timeIntervalSince1970: 1_760_000_000.25)
    let state = SessionLifecycleState(
        pinned: true,
        snoozedUntil: t0.addingTimeInterval(1800),
        settledAt: nil,
        autoSettleExempt: true,
        updatedAt: t0
    )
    journal.recordSessionLifecycle(sessionId: "s1", state: state)

    #expect(posixMode(of: dir.path) == 0o700)
    #expect(posixMode(of: journal.sessionLifecycleFileURL.path) == 0o600)

    let raw = try String(contentsOf: journal.sessionLifecycleFileURL, encoding: .utf8)
    #expect(raw.contains("2025-"))
    #expect(raw.contains("Z"))

    let loaded = journal.loadSessionLifecycles()
    #expect(loaded["s1"] == state)

    // Writing default removes the entry.
    journal.recordSessionLifecycle(sessionId: "s1", state: .default)
    #expect(journal.loadSessionLifecycles().isEmpty)

    // Corrupt JSON falls back cleanly to [:].
    try Data("{ not json".utf8).write(to: journal.sessionLifecycleFileURL)
    #expect(journal.loadSessionLifecycles().isEmpty)

    // clear() removes session-lifecycle.json cleanly.
    try journal.clear()
    #expect(!FileManager.default.fileExists(atPath: journal.sessionLifecycleFileURL.path))
}

@Test func lifecycleJournalCapsAt256EvictingOldestNonPinnedBeforePinned() {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-lifecycle-cap-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let journal = LocalEventJournal(directoryURL: dir)
    let base = Date(timeIntervalSince1970: 1_760_000_000)

    // Oldest entry is pinned — must survive eviction!
    journal.recordSessionLifecycle(
        sessionId: "pinned-old",
        state: SessionLifecycleState(pinned: true, updatedAt: base)
    )
    for i in 1...256 {
        journal.recordSessionLifecycle(
            sessionId: String(format: "s-%03d", i),
            state: SessionLifecycleState(
                settledAt: base.addingTimeInterval(Double(i)),
                updatedAt: base.addingTimeInterval(Double(i))
            )
        )
    }

    let loaded = journal.loadSessionLifecycles()
    #expect(loaded.count == 256)
    #expect(loaded["pinned-old"]?.pinned == true)
    #expect(loaded["s-001"] == nil) // oldest non-pinned evicted
    #expect(loaded["s-256"] != nil)
}

@Test func lifecycleStateAndSnapshotBackwardCompatibleDecoding() throws {
    let partialLifecycle = try JSONDecoder().decode(SessionLifecycleState.self, from: Data("{}".utf8))
    #expect(partialLifecycle == .default)
    #expect(partialLifecycle.isDefault)

    // Encode a full ShelfSnapshot, strip the new keys, and confirm legacy decode succeeds.
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let snap = makeBareSnapshot(id: "s1", lastUpdatedAt: t0)
    let shelf = ShelfSnapshot(generatedAt: t0, sessions: [snap], listOrder: [snap], pendingApprovalCount: 0, unreadCount: 0)
    let encoded = try JSONEncoder().encode(shelf)
    var obj = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    obj.removeValue(forKey: "pinnedCount")
    obj.removeValue(forKey: "snoozedCount")
    obj.removeValue(forKey: "settledCount")
    obj.removeValue(forKey: "loopAlertCount")
    obj.removeValue(forKey: "collisionCount")
    if var sessions = obj["sessions"] as? [[String: Any]] {
        sessions[0].removeValue(forKey: "lifecycle")
        sessions[0].removeValue(forKey: "lifecycleBucket")
        sessions[0].removeValue(forKey: "stateEnteredAt")
        obj["sessions"] = sessions
    }
    if var list = obj["listOrder"] as? [[String: Any]] {
        list[0].removeValue(forKey: "lifecycle")
        list[0].removeValue(forKey: "lifecycleBucket")
        obj["listOrder"] = list
    }
    let legacyData = try JSONSerialization.data(withJSONObject: obj)
    let decoded = try JSONDecoder().decode(ShelfSnapshot.self, from: legacyData)
    #expect(decoded.pinnedCount == 0)
    #expect(decoded.snoozedCount == 0)
    #expect(decoded.settledCount == 0)
    #expect(decoded.collapsedCount == 0)
    #expect(decoded.sessions.first?.lifecycle == .default)
    #expect(decoded.sessions.first?.lifecycleBucket == .active)
    #expect(decoded.sessions.first?.isCollapsed == false)
}

@Test func autoSettleSafetyGuardsAndClockSkew() {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let threshold: TimeInterval = 3600

    let eligible = makeBareSnapshot(id: "ok", state: .readyForReview, lastUpdatedAt: t0)
    #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: .default, inactivityThreshold: threshold, now: t0.addingTimeInterval(3599)))
    #expect(SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: .default, inactivityThreshold: threshold, now: t0.addingTimeInterval(3600)))
    #expect(SessionLifecyclePolicy.classify(snapshot: eligible, lifecycle: .default, inactivityThreshold: threshold, now: t0.addingTimeInterval(3600)) == .settled)

    // Threshold <= 0 disables auto-settle.
    #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: .default, inactivityThreshold: 0, now: t0.addingTimeInterval(99_999)))
    #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: .default, inactivityThreshold: -10, now: t0.addingTimeInterval(99_999)))

    // Clock skew (lastUpdatedAt > now) refuses to auto-settle.
    #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: .default, inactivityThreshold: threshold, now: t0.addingTimeInterval(-60)))

    // Active / waiting / subagent / attention / pinned / snoozed / exempt NEVER auto-settle.
    let farFuture = t0.addingTimeInterval(99_999)
    let working = makeBareSnapshot(id: "w", state: .working, lastUpdatedAt: t0)
    let awaiting = makeBareSnapshot(id: "a", state: .awaitingApproval, lastUpdatedAt: t0)
    let pending = makeBareSnapshot(id: "p", state: .idle, pendingRequests: [PendingRequest(id: "r1", label: "x", createdAt: t0)], lastUpdatedAt: t0)
    let looping = makeBareSnapshot(id: "l", state: .idle, loopAlert: .testFailureLoop(count: 3), lastUpdatedAt: t0)
    let colliding = makeBareSnapshot(
        id: "c",
        state: .idle,
        collisionWarning: CollisionWarning(conflictingSessionIds: ["x"], conflictingCharacters: ["Moss"], checkoutRoot: "/r", branch: "main", recommendation: "git worktree add"),
        lastUpdatedAt: t0
    )
    let subagent = makeBareSnapshot(id: "sub", state: .idle, activeSubagentCount: 1, lastUpdatedAt: t0)

    for blocked in [working, awaiting, pending, looping, colliding, subagent] {
        #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: blocked, lifecycle: .default, inactivityThreshold: threshold, now: farFuture))
    }
    #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: SessionLifecycleState(pinned: true), inactivityThreshold: threshold, now: farFuture))
    #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: SessionLifecycleState(snoozedUntil: farFuture.addingTimeInterval(60)), inactivityThreshold: threshold, now: farFuture))
    #expect(!SessionLifecyclePolicy.isEligibleForAutoSettle(snapshot: eligible, lifecycle: SessionLifecycleState(autoSettleExempt: true), inactivityThreshold: threshold, now: farFuture))
}

@Test func sessionStoreSortsAllFiveBucketsAndNeverHidesAttention() async {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let store = SessionStore(autoSettleAfterSeconds: 3600)

    await store.apply(makeLifecycleEvent(id: "e1", launchId: "settled", kind: .turnCompleted, at: t0, project: "settled"))
    await store.apply(makeLifecycleEvent(id: "e2", launchId: "snoozed", kind: .turnCompleted, at: t0.addingTimeInterval(1), project: "snoozed"))
    await store.apply(makeLifecycleEvent(id: "e3", launchId: "active", kind: .turnCompleted, at: t0.addingTimeInterval(2), project: "active"))
    await store.apply(makeLifecycleEvent(id: "e4", launchId: "pinned", kind: .turnCompleted, at: t0.addingTimeInterval(3), project: "pinned"))
    await store.apply(makeLifecycleEvent(id: "e5", launchId: "attn", kind: .approvalRequested, at: t0.addingTimeInterval(4), project: "attn", requestId: "req-1"))

    await store.setLifecycle(sessionId: "settled", state: SessionLifecycleState(settledAt: t0.addingTimeInterval(5), updatedAt: t0.addingTimeInterval(5)))
    await store.setLifecycle(sessionId: "snoozed", state: SessionLifecycleState(snoozedUntil: t0.addingTimeInterval(7200), updatedAt: t0.addingTimeInterval(5)))
    await store.setLifecycle(sessionId: "pinned", state: SessionLifecycleState(pinned: true, updatedAt: t0.addingTimeInterval(5)))
    // Manually settle AND snooze an attention session -> MUST stay in needsAttention!
    await store.setLifecycle(sessionId: "attn", state: SessionLifecycleState(snoozedUntil: t0.addingTimeInterval(7200), settledAt: t0.addingTimeInterval(5), updatedAt: t0.addingTimeInterval(5)))

    let snap = await store.snapshot(at: t0.addingTimeInterval(60))
    #expect(snap.listOrder.map(\.id) == ["attn", "pinned", "active", "snoozed", "settled"])
    // sessions stays strictly ordered by characterSlot ascending.
    #expect(snap.sessions.map(\.id) == ["settled", "snoozed", "active", "pinned", "attn"])
    #expect(snap.pinnedCount == 1)
    #expect(snap.snoozedCount == 1)
    #expect(snap.settledCount == 1)
    #expect(snap.collapsedCount == 2)
    #expect(snap.listOrder.first?.lifecycleBucket == .needsAttention)
    #expect(snap.listOrder.first?.isCollapsed == false)

    // Expired snooze resurfaces automatically into active.
    let afterExpiry = await store.snapshot(at: t0.addingTimeInterval(7200))
    let snoozedAfter = afterExpiry.sessions.first { $0.id == "snoozed" }
    #expect(snoozedAfter?.lifecycleBucket == .settled) // 7200s >= 3600s idle -> auto-settled
    let beforeThreshold = await store.snapshot(at: t0.addingTimeInterval(7200))
    #expect(beforeThreshold.snoozedCount == 0)

    // Disable auto-settle -> expired snooze is active!
    await store.setAutoSettleAfterSeconds(0)
    let activeAgain = await store.snapshot(at: t0.addingTimeInterval(7200))
    #expect(activeAgain.sessions.first { $0.id == "snoozed" }?.lifecycleBucket == .active)
}

@Test func wakeOnActivityIsReplaySafeAndCommutative() async throws {
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let markAt = t0.addingTimeInterval(10)
    let settledState = SessionLifecycleState(settledAt: markAt, updatedAt: markAt)
    let snoozedState = SessionLifecycleState(snoozedUntil: t0.addingTimeInterval(3600), updatedAt: markAt)

    // Order A: apply historical + new event, THEN setLifecycle.
    let storeA = SessionStore()
    await storeA.apply(makeLifecycleEvent(id: "h1", launchId: "s1", kind: .turnCompleted, at: t0))
    await storeA.setLifecycle(sessionId: "s1", state: settledState)
    let stillSettledA = await storeA.snapshot(at: markAt.addingTimeInterval(5))
    #expect(stillSettledA.sessions.first?.lifecycleBucket == .settled)

    // connectionLost does NOT wake a settled session.
    await storeA.apply(makeLifecycleEvent(id: "c1", launchId: "s1", kind: .connectionLost, at: markAt.addingTimeInterval(2)))
    let afterDisconnect = await storeA.snapshot(at: markAt.addingTimeInterval(5))
    #expect(afterDisconnect.sessions.first?.lifecycleBucket == .settled)

    // New substantive event strictly after settledAt wakes it.
    await storeA.apply(makeLifecycleEvent(id: "n1", launchId: "s1", kind: .activity, at: markAt.addingTimeInterval(3), activityHint: .runningTests))
    let wokenA = await storeA.snapshot(at: markAt.addingTimeInterval(5))
    #expect(wokenA.sessions.first?.lifecycle.settledAt == nil)
    #expect(wokenA.sessions.first?.lifecycleBucket == .active)

    // Order B: setLifecycle BEFORE apply -> identical end state (commutative!).
    let storeB = SessionStore()
    await storeB.setLifecycle(sessionId: "s1", state: settledState)
    await storeB.apply(makeLifecycleEvent(id: "h1", launchId: "s1", kind: .turnCompleted, at: t0))
    await storeB.apply(makeLifecycleEvent(id: "n1", launchId: "s1", kind: .activity, at: markAt.addingTimeInterval(3), activityHint: .runningTests))
    let wokenB = await storeB.snapshot(at: markAt.addingTimeInterval(5))
    #expect(wokenB.sessions.first?.lifecycle == wokenA.sessions.first?.lifecycle)

    // Snoozed session wakes on new substantive event > updatedAt.
    let storeC = SessionStore()
    await storeC.apply(makeLifecycleEvent(id: "s-h1", launchId: "s2", kind: .turnCompleted, at: t0))
    await storeC.setLifecycle(sessionId: "s2", state: snoozedState)
    await storeC.apply(makeLifecycleEvent(id: "s-n1", launchId: "s2", kind: .toolStarted, at: markAt.addingTimeInterval(1), toolId: "t1"))
    let wokenC = await storeC.snapshot(at: markAt.addingTimeInterval(2))
    #expect(wokenC.sessions.first?.lifecycle.snoozedUntil == nil)
    #expect(wokenC.sessions.first?.lifecycleBucket == .active)

    // Legacy snooze with updatedAt == nil does NOT spuriously wake on cold replay.
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("perch-replay-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = LocalEventJournal(directoryURL: dir)
    try journal.append(makeLifecycleEvent(id: "r1", launchId: "s3", kind: .turnCompleted, at: t0))
    let legacySnooze = SessionLifecycleState(snoozedUntil: t0.addingTimeInterval(3600), updatedAt: nil)
    let storeD = SessionStore()
    await storeD.setLifecycle(sessionId: "s3", state: legacySnooze)
    _ = await journal.replay(into: storeD)
    let afterReplay = await storeD.snapshot(at: t0.addingTimeInterval(60))
    #expect(afterReplay.sessions.first?.lifecycleBucket == .snoozed)
}
