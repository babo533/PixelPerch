import Foundation
import SessionCore
import SessionDiscovery
import Testing

@Test func tracksActivityAndPendingApprovalsIndependently() async throws {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    await store.apply(SessionEvent(
        eventId: "e1", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .sessionStart, timestamp: t0, terminal: "/dev/ttys001", terminalApp: .appleTerminal,
        workingDirectory: "/Users/dev/work/payments"
    ))
    await store.apply(SessionEvent(
        eventId: "e2", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .toolStarted, timestamp: t0.addingTimeInterval(1), toolId: "edit-1",
        activityHint: .editingFiles(count: 2)
    ))
    await store.apply(SessionEvent(
        eventId: "e3", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(2),
        requestId: "req-bash", requestLabel: "Awaiting command approval"
    ))
    // A background test finishing must leave the unrelated approval visible!
    await store.apply(SessionEvent(
        eventId: "e4", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .toolFinished, timestamp: t0.addingTimeInterval(3), toolId: "bg-test",
        verifiedOutcome: .testsFailed
    ))

    let snap = await store.snapshot(at: t0.addingTimeInterval(4))
    let session = try #require(snap.sessions.first)

    #expect(session.state == .awaitingApproval)
    #expect(session.pendingRequests.count == 1)
    #expect(session.digestSummary.contains("Edited 2 files"))
    #expect(session.digestSummary.contains("tests failed"))
    #expect(session.digestSummary.contains("awaiting approval"))
    #expect(snap.pendingApprovalCount == 1)
}

@Test func deduplicatesRetriesAndIgnoresLateEventsAfterSessionExit() async {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    let start = SessionEvent(
        eventId: "dup-1", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .sessionStart, timestamp: t0, workingDirectory: "/Users/dev/work/repo"
    )
    #expect(await store.apply(start) == true)
    #expect(await store.apply(start) == false)

    await store.apply(SessionEvent(
        eventId: "end-1", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .sessionEnded, timestamp: t0.addingTimeInterval(5)
    ))
    #expect(await store.snapshot().sessions.isEmpty)

    // Late event arriving after exit must be ignored and never resurrect the character!
    let lateApplied = await store.apply(SessionEvent(
        eventId: "late-1", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .toolFinished, timestamp: t0.addingTimeInterval(6), verifiedOutcome: .testsPassed
    ))
    #expect(lateApplied == false)
    #expect(await store.snapshot().sessions.isEmpty)
}

@Test func reservesTestsPassedForVerifiedResultsAndUsesReadyForReviewOtherwise() async {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    await store.apply(SessionEvent(eventId: "a1", provider: .claudeCode, sessionId: "s", launchId: "la", kind: .sessionStart, timestamp: t0))
    await store.apply(SessionEvent(eventId: "a2", provider: .claudeCode, sessionId: "s", launchId: "la", kind: .turnCompleted, timestamp: t0.addingTimeInterval(1)))

    let readySnap = await store.snapshot()
    #expect(readySnap.sessions.first?.activityLabel == "Ready for review")

    await store.apply(SessionEvent(eventId: "a3", provider: .claudeCode, sessionId: "s", launchId: "la", kind: .toolFinished, timestamp: t0.addingTimeInterval(2), toolId: "t1", verifiedOutcome: .testsPassed))
    await store.apply(SessionEvent(eventId: "a4", provider: .claudeCode, sessionId: "s", launchId: "la", kind: .turnCompleted, timestamp: t0.addingTimeInterval(3)))

    let passSnap = await store.snapshot()
    #expect(passSnap.sessions.first?.activityLabel == "Tests passed")
    #expect(passSnap.sessions.first?.animationState == .celebrate)
}

@Test func advancesLastSeenRevisionOnlyThroughDisplayedRevisionOnFocus() async throws {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    await store.apply(SessionEvent(eventId: "f1", provider: .claudeCode, sessionId: "s", launchId: "lf", kind: .sessionStart, timestamp: t0))
    await store.apply(SessionEvent(eventId: "f2", provider: .claudeCode, sessionId: "s", launchId: "lf", kind: .activity, timestamp: t0.addingTimeInterval(1), activityHint: .runningTests))
    let displayedRev = try #require(await store.snapshot().sessions.first?.revision)

    // New update arrives right while the user clicks!
    await store.apply(SessionEvent(eventId: "f3", provider: .claudeCode, sessionId: "s", launchId: "lf", kind: .turnCompleted, timestamp: t0.addingTimeInterval(2)))

    await store.markFocused(sessionId: "lf", displayedRevision: displayedRev)
    let afterClick = try #require(await store.snapshot().sessions.first)
    #expect(afterClick.hasUnreadUpdates == true)

    await store.markFocused(sessionId: "lf", displayedRevision: afterClick.revision)
    let fullyRead = try #require(await store.snapshot().sessions.first)
    #expect(fullyRead.hasUnreadUpdates == false)
}

@Test func reconcilesLateStartupDiscoveryMergesHooksAndRemovesExitedProcesses() async {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    let procA = SessionCandidate(
        agent: .claudeCode,
        process: .init(pid: 500, startSeconds: 1000, startMicroseconds: 0),
        terminal: "/dev/ttys001",
        workingDirectory: "/Users/dev/work/app",
        terminalApp: .appleTerminal
    )
    let procB = SessionCandidate(
        agent: .claudeCode,
        process: .init(pid: 501, startSeconds: 1005, startMicroseconds: 0),
        terminal: "/dev/ttys002",
        workingDirectory: "/Users/dev/work/app",
        terminalApp: .appleTerminal
    )

    // Two distinct live sessions in the same repo get distinct slots and identities.
    await store.reconcile(discovered: [procA, procB], at: t0)
    let initial = await store.snapshot()
    #expect(initial.sessions.count == 2)
    #expect(initial.sessions[0].characterSlot != initial.sessions[1].characterSlot)
    #expect(initial.sessions[0].connectionState == .discoveredOnly)

    // Hook event arrives for procA on /dev/ttys001 -> merges into same character slot!
    let slotBefore = initial.sessions[0].characterSlot
    await store.apply(SessionEvent(
        eventId: "merge-1", provider: .claudeCode, sessionId: "hook-a", launchId: "hook-launch-a",
        kind: .activity, timestamp: t0.addingTimeInterval(2),
        process: procA.process, terminal: "/dev/ttys001", terminalApp: .appleTerminal,
        activityHint: .runningTests
    ))
    let merged = await store.snapshot()
    #expect(merged.sessions.count == 2)
    #expect(merged.sessions[0].characterSlot == slotBefore)
    #expect(merged.sessions[0].connectionState == .connected)

    // procB exits abruptly (no SessionEnd hook) -> reconciliation removes it!
    await store.reconcile(discovered: [procA], at: t0.addingTimeInterval(5))
    let afterExit = await store.snapshot()
    #expect(afterExit.sessions.count == 1)
    #expect(afterExit.sessions[0].process == procA.process)
}

@Test func handlesDisconnectStaleStateSubagentGroupingAnd50SessionBurst() async {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    for i in 0..<50 {
        let launch = "burst-\(i)"
        await store.apply(SessionEvent(
            eventId: "s-\(i)", provider: i % 2 == 0 ? .claudeCode : .codex,
            sessionId: "sess-\(i)", launchId: launch,
            kind: .sessionStart, timestamp: t0.addingTimeInterval(Double(i)),
            terminal: "/dev/ttys\(String(format: "%03d", i))",
            terminalApp: .appleTerminal,
            workingDirectory: "/Users/dev/work/proj-\(i % 5)"
        ))
        if i == 10 {
            await store.apply(SessionEvent(eventId: "sub1", provider: .claudeCode, sessionId: "sess-10", launchId: launch, kind: .subagentStarted, timestamp: t0.addingTimeInterval(60), subagentId: "child-1"))
            await store.apply(SessionEvent(eventId: "sub2", provider: .claudeCode, sessionId: "sess-10", launchId: launch, kind: .subagentStarted, timestamp: t0.addingTimeInterval(61), subagentId: "child-2"))
            await store.apply(SessionEvent(eventId: "app1", provider: .claudeCode, sessionId: "sess-10", launchId: launch, kind: .approvalRequested, timestamp: t0.addingTimeInterval(62), requestId: "r-10"))
        }
    }

    let snap = await store.snapshot(at: t0.addingTimeInterval(70))
    #expect(snap.sessions.count == 50)
    // Session 10 has pending approval -> pinned to the very top of listOrder!
    #expect(snap.listOrder.first?.launchId == "burst-10")
    #expect(snap.listOrder.first?.activeSubagentCount == 2)

    await store.markDisconnected(provider: .codex, at: t0.addingTimeInterval(80))
    let afterDisconnect = await store.snapshot(at: t0.addingTimeInterval(81))
    let codexSessions = afterDisconnect.sessions.filter { $0.provider == .codex }
    #expect(codexSessions.allSatisfy { $0.connectionState == .stale && $0.state == .stale })
}

@Test func localEventJournalPersistsWithPrivatePermissionsAndReplaysCleanly() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("perch-journal-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let journal = LocalEventJournal(directoryURL: tmp)
    let event = SessionEvent(
        eventId: "j1", provider: .antigravity, sessionId: "conv-1", launchId: "agy-1",
        kind: .toolStarted, terminalApp: .antigravityIDE,
        workingDirectory: "/Users/dev/work/PixelPerch", activityHint: .runningTests
    )
    try journal.append(event)

    let attrs = try FileManager.default.attributesOfItem(atPath: journal.eventsFileURL.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
    #expect(perms == 0o600)

    let store = SessionStore()
    let replayed = await journal.replay(into: store)
    #expect(replayed == 1)
    let snap = await store.snapshot()
    #expect(snap.sessions.first?.provider == .antigravity)
    #expect(snap.sessions.first?.activityLabel == "Running tests")
}

@Test func singleEditToolEventCountsExactlyOneFile() async throws {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    await store.apply(SessionEvent(
        eventId: "se1", provider: .claudeCode, sessionId: "s1", launchId: "l-edit",
        kind: .toolStarted, timestamp: t0, toolId: "t1",
        activityHint: .editingFiles(count: 1), editedFileCount: 1
    ))

    let session = try #require(await store.snapshot().sessions.first)
    #expect(session.digestSummary == "Edited 1 file")
}

