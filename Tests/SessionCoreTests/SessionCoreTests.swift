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

@Test func detectsStuckTestAndBuildLoopsAndClearsOnVerifiedPass() async throws {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    await store.apply(SessionEvent(
        eventId: "st1", provider: .claudeCode, sessionId: "s1", launchId: "loop-1",
        kind: .sessionStart, timestamp: t0, terminalApp: .antigravityIDE,
        workingDirectory: "/Users/dev/work/PixelPerch"
    ))
    await store.apply(SessionEvent(
        eventId: "ed1", provider: .claudeCode, sessionId: "s1", launchId: "loop-1",
        kind: .toolStarted, timestamp: t0.addingTimeInterval(1), toolId: "e1",
        activityHint: .editingFiles(count: 1), editedFileCount: 1
    ))

    for i in 1...3 {
        await store.apply(SessionEvent(
            eventId: "tf-\(i)", provider: .claudeCode, sessionId: "s1", launchId: "loop-1",
            kind: .toolFinished, timestamp: t0.addingTimeInterval(Double(i + 2)), toolId: "t-\(i)",
            verifiedOutcome: .testsFailed
        ))
    }

    let looping = try #require(await store.snapshot().sessions.first)
    #expect(looping.loopAlert == .testFailureLoop(count: 3))
    #expect(looping.needsAttention == true)
    #expect(looping.animationState == .alert)
    #expect(looping.hasUnverifiedEdits == true)
    #expect(looping.focusAvailable == true) // Antigravity IDE with valid workspace path is focusable even with terminal=nil!
    #expect(looping.digestSummary.contains("stuck in test loop (3x)"))

    // Verified test pass clears both the test loop AND unverified edits flag
    await store.apply(SessionEvent(
        eventId: "tp-1", provider: .claudeCode, sessionId: "s1", launchId: "loop-1",
        kind: .toolFinished, timestamp: t0.addingTimeInterval(10), toolId: "t-ok",
        verifiedOutcome: .testsPassed
    ))
    let recovered = try #require(await store.snapshot().sessions.first)
    #expect(recovered.loopAlert == nil)
    #expect(recovered.hasUnverifiedEdits == false)

    // 3 consecutive build failures trigger buildFailureLoop
    for i in 1...3 {
        await store.apply(SessionEvent(
            eventId: "bf-\(i)", provider: .claudeCode, sessionId: "s1", launchId: "loop-1",
            kind: .toolFinished, timestamp: t0.addingTimeInterval(Double(20 + i)), toolId: "b-\(i)",
            verifiedOutcome: .buildFailed
        ))
    }
    let buildLoop = try #require(await store.snapshot().sessions.first)
    #expect(buildLoop.loopAlert == .buildFailureLoop(count: 3))
}

@Test func detectsCheckoutCollisionAcrossAgentsAndExcludesSeparateWorktrees() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("perch-col-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let repoDir = tmp.appendingPathComponent("billing-api", isDirectory: true)
    let subDir = repoDir.appendingPathComponent("Sources", isDirectory: true)
    let dotGit = repoDir.appendingPathComponent(".git", isDirectory: true)
    let wtDir = tmp.appendingPathComponent("billing-api-wt", isDirectory: true)
    let wtGitDir = dotGit.appendingPathComponent("worktrees/wt1", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: wtGitDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: wtDir, withIntermediateDirectories: true)
    try Data("ref: refs/heads/main\n".utf8).write(to: dotGit.appendingPathComponent("HEAD"))
    try Data("ref: refs/heads/codex-wt\n".utf8).write(to: wtGitDir.appendingPathComponent("HEAD"))
    try Data("gitdir: \(wtGitDir.path)\n".utf8).write(to: wtDir.appendingPathComponent(".git"))

    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    // Claude at repo root editing a file + Antigravity in repo subdirectory -> SAME checkoutRoot -> COLLISION!
    await store.apply(SessionEvent(
        eventId: "c1", provider: .claudeCode, sessionId: "s-c", launchId: "l-claude",
        kind: .toolStarted, timestamp: t0, workingDirectory: repoDir.path,
        activityHint: .editingFiles(count: 1), editedFileCount: 1
    ))
    await store.apply(SessionEvent(
        eventId: "c2", provider: .antigravity, sessionId: "s-a", launchId: "l-agy",
        kind: .sessionStart, timestamp: t0.addingTimeInterval(1), workingDirectory: subDir.path
    ))
    // Codex in a separate git worktree -> DIFFERENT checkoutRoot -> NO COLLISION!
    await store.apply(SessionEvent(
        eventId: "c3", provider: .codex, sessionId: "s-x", launchId: "l-codex",
        kind: .toolStarted, timestamp: t0.addingTimeInterval(2), workingDirectory: wtDir.path,
        activityHint: .editingFiles(count: 1), editedFileCount: 1
    ))

    let snap = await store.snapshot(at: t0.addingTimeInterval(3))
    let claudeSnap = try #require(snap.sessions.first { $0.launchId == "l-claude" })
    let agySnap = try #require(snap.sessions.first { $0.launchId == "l-agy" })
    let codexSnap = try #require(snap.sessions.first { $0.launchId == "l-codex" })

    #expect(claudeSnap.collisionWarning != nil)
    #expect(agySnap.collisionWarning != nil)
    #expect(claudeSnap.collisionWarning?.recommendation.contains("git worktree add") == true)
    #expect(codexSnap.collisionWarning == nil)
    #expect(snap.collisionCount == 2)
}

@Test func workflowInsightsHandlesEmptyAndRichMultiAgentHistoryWithoutNaN() throws {
    // 1. Empty history -> zero NaNs, clean JSON encoding
    let empty = WorkflowInsightsAnalyzer.analyze(events: [])
    #expect(empty.totalSessions == 0)
    #expect(empty.averageApprovalWaitSeconds == 0.0)
    let emptyJSON = try JSONEncoder().encode(empty)
    #expect(!emptyJSON.isEmpty)

    // 2. Populated history across providers
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    let events: [SessionEvent] = [
        SessionEvent(eventId: "i1", provider: .claudeCode, sessionId: "s1", launchId: "l1", kind: .sessionStart, timestamp: t0, workingDirectory: "/work/api"),
        SessionEvent(eventId: "i2", provider: .claudeCode, sessionId: "s1", launchId: "l1", kind: .toolStarted, timestamp: t0.addingTimeInterval(1), toolId: "e1", activityHint: .editingFiles(count: 1), editedFileCount: 1),
        SessionEvent(eventId: "i3", provider: .claudeCode, sessionId: "s1", launchId: "l1", kind: .approvalRequested, timestamp: t0.addingTimeInterval(2), requestId: "r1"),
        SessionEvent(eventId: "i4", provider: .claudeCode, sessionId: "s1", launchId: "l1", kind: .approvalResolved, timestamp: t0.addingTimeInterval(32), requestId: "r1"),
        SessionEvent(eventId: "i5", provider: .claudeCode, sessionId: "s1", launchId: "l1", kind: .turnCompleted, timestamp: t0.addingTimeInterval(35)),
        SessionEvent(eventId: "i6", provider: .codex, sessionId: "s2", launchId: "l2", kind: .sessionStart, timestamp: t0.addingTimeInterval(10), workingDirectory: "/work/web"),
        SessionEvent(eventId: "i7", provider: .codex, sessionId: "s2", launchId: "l2", kind: .toolFinished, timestamp: t0.addingTimeInterval(12), toolId: "t1", verifiedOutcome: .testsFailed),
        SessionEvent(eventId: "i8", provider: .codex, sessionId: "s2", launchId: "l2", kind: .toolFinished, timestamp: t0.addingTimeInterval(13), toolId: "t2", verifiedOutcome: .testsFailed),
        SessionEvent(eventId: "i9", provider: .codex, sessionId: "s2", launchId: "l2", kind: .toolFinished, timestamp: t0.addingTimeInterval(14), toolId: "t3", verifiedOutcome: .testsFailed)
    ]

    let report = WorkflowInsightsAnalyzer.analyze(events: events)
    #expect(report.totalSessions == 2)
    #expect(report.peakConcurrentSessions == 2)
    #expect(report.totalApprovalWaitSeconds == 30.0)
    #expect(report.averageApprovalWaitSeconds == 30.0)
    #expect(report.unverifiedTurnsCompleted == 1)
    #expect(report.detectedThrashLoops == 1)
    #expect(report.byProvider.count == 2)
    #expect(!report.recommendations.isEmpty)
}

@Test func handoffBuilderCreatesPrivacySafeMarkdownAndJSONBrief() async throws {
    struct MockGitInspector: GitDiffInspecting {
        func inspect(directory: String) -> (statusShort: [String], diffStat: [String]) {
            ([" M Sources/Core.swift"], [" Sources/Core.swift | 14 +++++++++-----"])
        }
    }

    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    await store.apply(SessionEvent(
        eventId: "h1", provider: .claudeCode, sessionId: "s1", launchId: "lh",
        kind: .sessionStart, timestamp: t0, terminal: "/dev/ttys001", terminalApp: .tmux,
        workingDirectory: "/work/shop", gitBranch: "feat/checkout"
    ))
    await store.apply(SessionEvent(
        eventId: "h2", provider: .claudeCode, sessionId: "s1", launchId: "lh",
        kind: .toolStarted, timestamp: t0.addingTimeInterval(1), toolId: "e1",
        activityHint: .editingFiles(count: 1), editedFileCount: 1
    ))
    await store.apply(SessionEvent(
        eventId: "h3", provider: .claudeCode, sessionId: "s1", launchId: "lh",
        kind: .turnCompleted, timestamp: t0.addingTimeInterval(2)
    ))

    let snap = try #require(await store.snapshot().sessions.first)
    let brief = HandoffBuilder(gitInspector: MockGitInspector()).build(from: snap, targetProvider: .codex)

    #expect(brief.targetProvider == .codex)
    #expect(brief.hasUnverifiedEdits == true)
    #expect(brief.suggestedLaunchCommand == "cd /work/shop && codex")
    #expect(brief.markdownBrief.contains("@feat/checkout"))
    #expect(brief.markdownBrief.contains("M Sources/Core.swift"))
    #expect(brief.markdownBrief.contains("Unverified edits"))
}

@Test func approvalClearedByMatchingPostToolUseAndTurnCompletedWhilePreservingUnrelated() async throws {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    await store.apply(SessionEvent(
        eventId: "a1", provider: .claudeCode, sessionId: "s1", launchId: "l-claude",
        kind: .sessionStart, timestamp: t0, terminal: "/dev/ttys001", terminalApp: .appleTerminal,
        workingDirectory: "/work/api"
    ))
    await store.apply(SessionEvent(
        eventId: "a2", provider: .claudeCode, sessionId: "s1", launchId: "l-claude",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(1),
        requestId: "tool-bash-1", requestLabel: "Awaiting Bash approval"
    ))
    // Unrelated PostToolUse keeps tool-bash-1 pending
    await store.apply(SessionEvent(
        eventId: "a3", provider: .claudeCode, sessionId: "s1", launchId: "l-claude",
        kind: .toolFinished, timestamp: t0.addingTimeInterval(2), toolId: "tool-other"
    ))
    let stillPending = try #require(await store.snapshot().sessions.first)
    #expect(stillPending.pendingRequests.count == 1)
    #expect(stillPending.state == .awaitingApproval)

    // Matching PostToolUse clears tool-bash-1 cleanly
    await store.apply(SessionEvent(
        eventId: "a4", provider: .claudeCode, sessionId: "s1", launchId: "l-claude",
        kind: .toolFinished, timestamp: t0.addingTimeInterval(3), toolId: "tool-bash-1"
    ))
    let resolvedByTool = try #require(await store.snapshot().sessions.first)
    #expect(resolvedByTool.pendingRequests.isEmpty)

    // A second approval cleared by turnCompleted (Stop) without explicit ApprovalResolved hook
    await store.apply(SessionEvent(
        eventId: "a5", provider: .claudeCode, sessionId: "s1", launchId: "l-claude",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(4),
        requestId: "req-turn", requestLabel: "Awaiting approval"
    ))
    await store.apply(SessionEvent(
        eventId: "a6", provider: .claudeCode, sessionId: "s1", launchId: "l-claude",
        kind: .turnCompleted, timestamp: t0.addingTimeInterval(5)
    ))
    let resolvedByStop = try #require(await store.snapshot().sessions.first)
    #expect(resolvedByStop.pendingRequests.isEmpty)
    #expect(resolvedByStop.state == .readyForReview)
}

@Test func journalPreservesFractionalTimestampsAndDistinctEventIdsForRapidLoopDetection() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-frac-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = LocalEventJournal(directoryURL: dir)

    let base = Date(timeIntervalSince1970: 1_760_000_000.100)
    for idx in 0..<3 {
        let ev = SessionEvent(
            eventId: "rapid-\(idx)",
            provider: .claudeCode,
            sessionId: "s-fast",
            launchId: "l-fast",
            kind: .toolFinished,
            timestamp: base.addingTimeInterval(Double(idx) * 0.15),
            toolId: "t-\(idx)",
            verifiedOutcome: .testsFailed
        )
        try journal.append(ev)
    }

    let store = SessionStore()
    let applied = await journal.replay(into: store)
    #expect(applied == 3)
    let snap = try #require(await store.snapshot().sessions.first)
    #expect(snap.loopAlert == .testFailureLoop(count: 3))
    #expect(snap.consecutiveFailureCount == 3)
}

@Test func movingSessionOutOfGitRepoClearsStaleCheckoutRootAndSanitizesBranchWorktree() async throws {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    // Two sessions sharing a checkout on `feat/auth`
    await store.apply(SessionEvent(
        eventId: "m1", provider: .claudeCode, sessionId: "s1", launchId: "l1",
        kind: .toolStarted, timestamp: t0, workingDirectory: "/work/shop",
        gitBranch: "feat/auth", gitCheckoutRoot: "/work/shop",
        activityHint: .editingFiles(count: 1), editedFileCount: 1
    ))
    await store.apply(SessionEvent(
        eventId: "m2", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .sessionStart, timestamp: t0.addingTimeInterval(1),
        workingDirectory: "/work/shop", gitBranch: "feat/auth", gitCheckoutRoot: "/work/shop"
    ))

    let initialSnap = await store.snapshot()
    #expect(initialSnap.collisionCount == 2)
    let rec = try #require(initialSnap.sessions.first?.collisionWarning?.recommendation)
    #expect(rec == "git worktree add ../shop-feat-auth-wt -b feat-auth-wt")
    #expect(!rec.contains("feat/auth-wt"))

    // Reconcile s2 after moving to a non-git directory -> stale gitCheckoutRoot clears -> collision resolves
    let p2 = SessionCandidate.ProcessIdentity(pid: 8002, startSeconds: 10, startMicroseconds: 0)
    await store.apply(SessionEvent(
        eventId: "m3", provider: .codex, sessionId: "s2", launchId: "l2",
        kind: .sessionStart, timestamp: t0.addingTimeInterval(2),
        process: p2, terminal: "/dev/ttys002", workingDirectory: "/tmp/scratch",
        gitBranch: nil, gitCheckoutRoot: nil
    ))
    let cand2 = SessionCandidate(
        agent: .codex, process: p2, terminal: "/dev/ttys002",
        workingDirectory: "/tmp/scratch", gitBranch: nil, gitCheckoutRoot: nil, isGitWorktree: false
    )
    await store.reconcile(discovered: [cand2], at: t0.addingTimeInterval(3))
    let clearedSnap = await store.snapshot()
    #expect(clearedSnap.collisionCount == 0)
}

@Test func attentionOrderingPrioritizesPendingApprovalOverLoopOverCollision() async throws {
    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    // Slot 0: Collision only (lowest alert tier)
    await store.apply(SessionEvent(
        eventId: "o1", provider: .claudeCode, sessionId: "s-col", launchId: "l-col",
        kind: .toolStarted, timestamp: t0, workingDirectory: "/work/shared",
        gitBranch: "main", gitCheckoutRoot: "/work/shared", activityHint: .editingFiles(count: 1)
    ))
    await store.apply(SessionEvent(
        eventId: "o2", provider: .antigravity, sessionId: "s-col2", launchId: "l-col2",
        kind: .sessionStart, timestamp: t0.addingTimeInterval(1),
        workingDirectory: "/work/shared", gitBranch: "main", gitCheckoutRoot: "/work/shared"
    ))
    // Slot 2: Stuck test loop (middle alert tier)
    for idx in 1...3 {
        await store.apply(SessionEvent(
            eventId: "ol-\(idx)", provider: .codex, sessionId: "s-loop", launchId: "l-loop",
            kind: .toolFinished, timestamp: t0.addingTimeInterval(Double(idx) + 2),
            workingDirectory: "/work/other", toolId: "lt-\(idx)", verifiedOutcome: .testsFailed
        ))
    }
    // Slot 3: Pending approval (highest alert tier, even though oldest/newest)
    await store.apply(SessionEvent(
        eventId: "oa-1", provider: .claudeCode, sessionId: "s-app", launchId: "l-app",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(10),
        workingDirectory: "/work/app", requestId: "req-top", requestLabel: "Awaiting approval"
    ))

    let ordered = await store.snapshot().listOrder
    #expect(ordered.map(\.launchId) == ["l-app", "l-loop", "l-col2", "l-col"])
}

@Test func tracksStateElapsedDurationSessionLabelsAndChangedFilesSummary() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("perch-ux-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    // 1. State transition elapsed timers & 0600 custom label persistence
    let journal = LocalEventJournal(directoryURL: tempDir.appendingPathComponent("data", isDirectory: true))
    journal.recordSessionLabel(sessionId: "l-ux", label: "  Stripe rounding fix  ")
    let labels = journal.loadSessionLabels()
    #expect(labels["l-ux"] == "Stripe rounding fix")
    let attrs = try FileManager.default.attributesOfItem(atPath: journal.sessionLabelsFileURL.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    #expect((perms & 0o777) == 0o600)

    let store = SessionStore()
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)
    await store.apply(SessionEvent(
        eventId: "u1", provider: .claudeCode, sessionId: "s-ux", launchId: "l-ux",
        kind: .sessionStart, timestamp: t0, workingDirectory: tempDir.path
    ))
    await store.apply(SessionEvent(
        eventId: "u2", provider: .claudeCode, sessionId: "s-ux", launchId: "l-ux",
        kind: .approvalRequested, timestamp: t0.addingTimeInterval(30),
        requestId: "r-ux", requestLabel: "Allow migration?"
    ))
    await store.setCustomLabel(sessionId: "l-ux", label: labels["l-ux"])

    let snap = try #require(await store.snapshot(at: t0.addingTimeInterval(270)).sessions.first)
    #expect(snap.customLabel == "Stripe rounding fix")
    #expect(snap.stateEnteredAt == t0.addingTimeInterval(30))
    #expect(snap.elapsedDurationString(at: t0.addingTimeInterval(44)) == "14s")
    #expect(snap.elapsedDurationString(at: t0.addingTimeInterval(270)) == "4m")
    #expect(snap.elapsedDurationString(at: t0.addingTimeInterval(4350)) == "1h 12m")

    // Clearing label removes it cleanly
    journal.recordSessionLabel(sessionId: "l-ux", label: nil)
    #expect(journal.loadSessionLabels()["l-ux"] == nil)

    // 2. Real git changed-files preview (privacy-safe basenames only)
    let repoDir = tempDir.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
    let initProc = Process()
    initProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    initProc.arguments = ["git", "init", "-q", repoDir.path]
    try initProc.run()
    initProc.waitUntilExit()

    try Data("a".utf8).write(to: repoDir.appendingPathComponent("Auth.swift"))
    try Data("b".utf8).write(to: repoDir.appendingPathComponent("Tests.swift"))
    let summary = SystemGitInspector().shortChangedFilesSummary(directory: repoDir.path)
    #expect(summary == "2 changed: Auth.swift, Tests.swift")
}




