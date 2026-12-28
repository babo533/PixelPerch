import Foundation
import XCTest
@testable import SessionCore

final class BoardStatusAggregatorTests: XCTestCase {
    private var tempRoots: [URL] = []

    override func tearDown() {
        for url in tempRoots {
            try? FileManager.default.removeItem(at: url)
        }
        tempRoots = []
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BoardStatusAggregatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempRoots.append(dir)
        // Canonicalize (e.g. /var -> /private/var on macOS) so path comparisons are stable.
        return URL(fileURLWithPath: AgentTeamRootResolver.canonicalize(dir.path), isDirectory: true)
    }

    private func ticketJSON(
        _ id: String,
        status: String = "in_progress",
        priority: String = "P1",
        escalation: Bool = false,
        updatedAt: String = "2026-12-26T00:00:00Z",
        extra: String = ""
    ) -> String {
        """
        {"id":"\(id)","title":"Title \(id)","status":"\(status)","priority":"\(priority)","type":"feature",\
        "escalation_required":\(escalation),"updated_at":"\(updatedAt)"\(extra.isEmpty ? "" : "," + extra)}
        """
    }

    private func boardJSON(project: String = "Proj", tickets: [String], config: String = "{}") -> String {
        """
        {"schema_version":"1.1","project":"\(project)","updated_at":"2026-12-26T00:00:00Z",\
        "config":\(config),"tickets":[\(tickets.joined(separator: ","))]}
        """
    }

    @discardableResult
    private func writeBoard(at root: URL, json: String) throws -> URL {
        let agentTeam = root.appendingPathComponent(".agent-team", isDirectory: true)
        try FileManager.default.createDirectory(at: agentTeam, withIntermediateDirectories: true)
        let file = agentTeam.appendingPathComponent("board.json")
        try Data(json.utf8).write(to: file)
        return file
    }

    private func makeRepo(project: String = "Proj", tickets: [String]? = nil) throws -> URL {
        let root = try makeTempDir()
        try writeBoard(at: root, json: boardJSON(project: project, tickets: tickets ?? [ticketJSON("TKT-001")]))
        return root
    }

    private func nested(_ root: URL, depth: Int) throws -> URL {
        var url = root
        for i in 0..<depth {
            url = url.appendingPathComponent("d\(i)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func snapshot(_ tickets: [BoardStatusSnapshot.TicketSummary], policy: ApprovalGatePolicy = .default) -> BoardStatusSnapshot {
        BoardStatusSnapshot(schemaVersion: "1.1", project: "Proj", updatedAt: "", maxCycles: 3, tickets: tickets, approvalGates: policy)
    }

    // MARK: - 1. Resolution

    func testResolvesNestedDirectoryWithinBound() throws {
        let root = try makeRepo()
        let resolver = AgentTeamRootResolver()
        let sub = try nested(root, depth: 3)
        XCTAssertEqual(resolver.boardRoot(forDirectory: sub.path), root.path)
        XCTAssertEqual(resolver.boardRoot(forDirectory: root.path), root.path)

        let deep = try nested(root, depth: 17)
        XCTAssertNil(resolver.boardRoot(forDirectory: deep.path))
    }

    func testBoardJSONDirectoryIsNotARoot() throws {
        let root = try makeTempDir()
        let fake = root.appendingPathComponent(".agent-team/board.json", isDirectory: true)
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        XCTAssertNil(AgentTeamRootResolver().boardRoot(forDirectory: root.path))
    }

    func testWorktreeResolvesToMainCheckoutRoot() throws {
        let main = try makeRepo()
        let worktreeGitDir = main.appendingPathComponent(".git/worktrees/wt", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeGitDir, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: worktreeGitDir.appendingPathComponent("commondir"))

        let worktree = try makeTempDir()
        try Data("gitdir: \(worktreeGitDir.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        let sub = try nested(worktree, depth: 2)

        let resolver = AgentTeamRootResolver()
        XCTAssertEqual(resolver.boardRoot(forDirectory: worktree.path), main.path)
        XCTAssertEqual(resolver.boardRoot(forDirectory: sub.path), main.path)
    }

    func testWorktreeWithoutCommondirDefaultsToParentParent() throws {
        let main = try makeRepo()
        let worktreeGitDir = main.appendingPathComponent(".git/worktrees/wt", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeGitDir, withIntermediateDirectories: true)
        let worktree = try makeTempDir()
        // Relative gitdir pointer, resolved against the checkout directory.
        let relative = "../\(main.lastPathComponent)/.git/worktrees/wt"
        try Data("gitdir: \(relative)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        XCTAssertEqual(AgentTeamRootResolver().boardRoot(forDirectory: worktree.path), main.path)
    }

    func testSymlinkedWorkingDirectoryDedupesWithRealPath() throws {
        let root = try makeRepo()
        let linkParent = try makeTempDir()
        let link = linkParent.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)

        let resolver = AgentTeamRootResolver()
        XCTAssertEqual(resolver.boardRoot(forDirectory: link.path), root.path)
        let unique = resolver.uniqueBoardRoots(forDirectories: [link.path, root.path], cap: 4)
        XCTAssertEqual(unique.roots, [root.path])
        XCTAssertEqual(unique.dropped, 0)
    }

    func testProbeInjectionWalkStopsAtRoot() {
        let probe = AgentTeamRootResolver.Probe(
            isRegularFile: { $0 == "/a/.agent-team/board.json" },
            readSmallFile: { _ in nil }
        )
        let resolver = AgentTeamRootResolver(probe: probe)
        XCTAssertEqual(resolver.boardRoot(forDirectory: "/a/b/c"), "/a")
        XCTAssertNil(resolver.boardRoot(forDirectory: "/z/y"))
        XCTAssertNil(resolver.boardRoot(forDirectory: ""))
    }

    func testNestedGitRepoDoesNotInheritParentBoard() throws {
        let parent = try makeRepo()
        let nestedRepo = parent.appendingPathComponent("child-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedRepo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        let sub = try nested(nestedRepo, depth: 2)

        let resolver = AgentTeamRootResolver()
        XCTAssertEqual(resolver.boardRoot(forDirectory: parent.path), parent.path)
        XCTAssertNil(resolver.boardRoot(forDirectory: nestedRepo.path))
        XCTAssertNil(resolver.boardRoot(forDirectory: sub.path))
    }

    func testWorktreeInsideParentWithBoardResolvesToMainRepo() throws {
        let parent = try makeRepo(project: "Parent")
        let mainRepo = try makeRepo(project: "Main")
        let worktreeGitDir = mainRepo.appendingPathComponent(".git/worktrees/wt", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeGitDir, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: worktreeGitDir.appendingPathComponent("commondir"))

        let worktree = parent.appendingPathComponent("wt", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("gitdir: \(worktreeGitDir.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
        let sub = try nested(worktree, depth: 1)

        let resolver = AgentTeamRootResolver()
        XCTAssertEqual(resolver.boardRoot(forDirectory: worktree.path), mainRepo.path)
        XCTAssertEqual(resolver.boardRoot(forDirectory: sub.path), mainRepo.path)

        // Worktree whose main repo has no board must also return nil instead of parent.
        let bareMain = try makeTempDir()
        let bareWtGitDir = bareMain.appendingPathComponent(".git/worktrees/wt2", isDirectory: true)
        try FileManager.default.createDirectory(at: bareWtGitDir, withIntermediateDirectories: true)
        try Data("../..\n".utf8).write(to: bareWtGitDir.appendingPathComponent("commondir"))
        let orphanWt = parent.appendingPathComponent("wt2", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanWt, withIntermediateDirectories: true)
        try Data("gitdir: \(bareWtGitDir.path)\n".utf8).write(to: orphanWt.appendingPathComponent(".git"))
        XCTAssertNil(resolver.boardRoot(forDirectory: orphanWt.path))
    }

    // MARK: - 2. Dedupe & cap

    func testThreeSessionsInOneRepoYieldOneBadge() async throws {
        let root = try makeRepo()
        let a = try nested(root, depth: 1)
        let b = try nested(root, depth: 2)
        let sut = BoardStatusAggregator()
        let agg = await sut.refresh(directories: [root.path, a.path, b.path, ""])
        XCTAssertEqual(agg.badges.count, 1)
        XCTAssertEqual(agg.badges.first?.repoRoot, root.path)
        XCTAssertEqual(agg.droppedRootCount, 0)
    }

    func testCapAtFourKeepsFirstAppearanceOrder() async throws {
        var roots: [URL] = []
        for i in 0..<6 {
            roots.append(try makeRepo(project: "P\(i)"))
        }
        let sut = BoardStatusAggregator()
        let agg = await sut.refresh(directories: roots.map(\.path))
        XCTAssertEqual(agg.badges.count, 4)
        XCTAssertEqual(agg.droppedRootCount, 2)
        XCTAssertEqual(agg.badges.map(\.project), ["P0", "P1", "P2", "P3"])
    }

    func testNonBoardDirectoriesProduceEmptyAggregate() async throws {
        let plain = try makeTempDir()
        let sut = BoardStatusAggregator()
        let agg = await sut.refresh(directories: [plain.path])
        XCTAssertEqual(agg, .empty)
    }

    // MARK: - 3. Mapping

    func testActiveTicketRanking() {
        typealias T = BoardStatusSnapshot.TicketSummary
        // Escalation beats in_progress.
        var badge = AgentTeamBadge.make(repoRoot: "/r", snapshot: snapshot([
            T(id: "TKT-001", status: "in_progress", priority: "P0", type: "feature"),
            T(id: "TKT-002", status: "ready", priority: "P3", type: "feature", escalationRequired: true),
        ]))
        XCTAssertEqual(badge.activeTicketId, "TKT-002")

        // Approval pending beats working statuses.
        badge = AgentTeamBadge.make(repoRoot: "/r", snapshot: snapshot([
            T(id: "TKT-001", status: "in_progress", priority: "P0", type: "feature"),
            T(id: "TKT-002", status: "ready", priority: "P3", type: "feature", gates: ["schema_migration"]),
        ]))
        XCTAssertEqual(badge.activeTicketId, "TKT-002")

        // Working status beats ready.
        badge = AgentTeamBadge.make(repoRoot: "/r", snapshot: snapshot([
            T(id: "TKT-001", status: "ready", priority: "P0", type: "feature"),
            T(id: "TKT-002", status: "in_review", priority: "P3", type: "feature"),
        ]))
        XCTAssertEqual(badge.activeTicketId, "TKT-002")

        // P0 beats P1.
        badge = AgentTeamBadge.make(repoRoot: "/r", snapshot: snapshot([
            T(id: "TKT-001", status: "in_progress", priority: "P1", type: "feature"),
            T(id: "TKT-002", status: "in_progress", priority: "P0", type: "feature"),
        ]))
        XCTAssertEqual(badge.activeTicketId, "TKT-002")

        // Newer updatedAt wins.
        badge = AgentTeamBadge.make(repoRoot: "/r", snapshot: snapshot([
            T(id: "TKT-001", status: "in_progress", priority: "P1", type: "feature", updatedAt: "2026-12-25T00:00:00Z"),
            T(id: "TKT-002", status: "in_progress", priority: "P1", type: "feature", updatedAt: "2026-12-26T00:00:00Z"),
        ]))
        XCTAssertEqual(badge.activeTicketId, "TKT-002")

        // Id tiebreak.
        badge = AgentTeamBadge.make(repoRoot: "/r", snapshot: snapshot([
            T(id: "TKT-009", status: "in_progress", priority: "P1", type: "feature"),
            T(id: "TKT-003", status: "in_progress", priority: "P1", type: "feature"),
        ]))
        XCTAssertEqual(badge.activeTicketId, "TKT-003")
        XCTAssertEqual(badge.activeTicketStatus, "in_progress")
    }

    func testDoneTicketsExcludedAndIdListsCapped() {
        typealias T = BoardStatusSnapshot.TicketSummary
        var tickets: [T] = [
            T(id: "TKT-100", status: "done", priority: "P0", type: "feature", escalationRequired: true, gates: ["schema_migration"]),
            T(id: "TKT-101", status: "wont_fix", priority: "P0", type: "feature", escalationRequired: true),
        ]
        for i in 0..<10 {
            tickets.append(T(id: String(format: "TKT-%03d", i), status: "in_progress", priority: "P1", type: "feature",
                             escalationRequired: true, gates: ["release_tag"]))
        }
        let badge = AgentTeamBadge.make(repoRoot: "/r", snapshot: snapshot(tickets))
        XCTAssertEqual(badge.activeCount, 10)
        XCTAssertEqual(badge.escalationTicketIds.count, 8)
        XCTAssertEqual(badge.approvalTicketIds.count, 8)
        XCTAssertEqual(badge.escalationTicketIds.first, "TKT-000")
        XCTAssertFalse(badge.escalationTicketIds.contains("TKT-100"))
        XCTAssertFalse(badge.approvalTicketIds.contains("TKT-100"))
        XCTAssertTrue(badge.needsAttention)
        XCTAssertNil(badge.activeTicketTitle)
    }

    func testBoardWithOnlyDoneTicketsProducesNoBadge() async throws {
        let root = try makeRepo(tickets: [ticketJSON("TKT-001", status: "done"), ticketJSON("TKT-002", status: "wont_fix")])
        let sut = BoardStatusAggregator()
        let agg = await sut.refresh(directories: [root.path])
        XCTAssertTrue(agg.badges.isEmpty)
        XCTAssertEqual(agg.droppedRootCount, 0)
    }

    func testTitlesOffByDefaultAndOptIn() async throws {
        let root = try makeRepo()
        let off = BoardStatusAggregator()
        let offAgg = await off.refresh(directories: [root.path])
        XCTAssertNil(offAgg.badges.first?.activeTicketTitle)

        let on = BoardStatusAggregator(includeTitles: true)
        let onAgg = await on.refresh(directories: [root.path])
        XCTAssertEqual(onAgg.badges.first?.activeTicketTitle, "Title TKT-001")
    }

    func testGatesFlowIntoBadge() async throws {
        let root = try makeRepo(tickets: [
            ticketJSON("TKT-001", extra: "\"gates\":[\"schema_migration\"]"),
            ticketJSON("TKT-002", escalation: true),
        ])
        let sut = BoardStatusAggregator()
        let agg = await sut.refresh(directories: [root.path])
        XCTAssertEqual(agg.badges.count, 1)
        let badge = try XCTUnwrap(agg.badges.first)
        XCTAssertEqual(badge.approvalTicketIds, ["TKT-001"])
        XCTAssertEqual(badge.escalationTicketIds, ["TKT-002"])
        XCTAssertTrue(badge.humanApprovalNeeded)
        XCTAssertEqual(badge.escalationCount, 1)
    }

    // MARK: - 5. Tracker

    private func badge(root: String = "/r", escalations: [String] = [], approvals: [String] = []) -> AgentTeamBadge {
        AgentTeamBadge(repoRoot: root, project: "Proj", activeTicketId: nil, activeTicketStatus: nil,
                       activeTicketTitle: nil, activeCount: 1, escalationTicketIds: escalations, approvalTicketIds: approvals)
    }

    func testTrackerEdgeTriggering() {
        var tracker = AgentTeamAlertTracker()
        XCTAssertFalse(tracker.isPrimed)

        // First update primes silently, even with active escalations.
        XCTAssertEqual(tracker.update(with: [badge(escalations: ["TKT-001"])]), [])
        XCTAssertTrue(tracker.isPrimed)

        // New escalation -> exactly one alert with the documented key.
        let alerts = tracker.update(with: [badge(escalations: ["TKT-001", "TKT-002"])])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.key, "board:/r:TKT-002:escalation")
        XCTAssertEqual(alerts.first?.kind, .escalation)
        XCTAssertEqual(alerts.first?.project, "Proj")

        // Identical update -> nothing.
        XCTAssertEqual(tracker.update(with: [badge(escalations: ["TKT-001", "TKT-002"])]), [])

        // Cleared then re-entered -> alerts again.
        XCTAssertEqual(tracker.update(with: [badge(escalations: ["TKT-001"])]), [])
        let again = tracker.update(with: [badge(escalations: ["TKT-001", "TKT-002"])])
        XCTAssertEqual(again.map(\.key), ["board:/r:TKT-002:escalation"])
    }

    func testTrackerApprovalAndEscalationDistinctKeys() {
        var tracker = AgentTeamAlertTracker()
        // Prime /r cleanly with no active alerts first (per-root priming).
        XCTAssertEqual(tracker.update(with: [badge()]), [])
        let alerts = tracker.update(with: [badge(escalations: ["TKT-005"], approvals: ["TKT-005"])])
        XCTAssertEqual(alerts.count, 2)
        XCTAssertEqual(Set(alerts.map(\.key)), ["board:/r:TKT-005:escalation", "board:/r:TKT-005:approval"])
        XCTAssertEqual(tracker.activeKeys.count, 2)
    }

    func testTrackerPerRootPrimingInitialEmptyStaysSilent() {
        var tracker = AgentTeamAlertTracker()
        // Initial empty poll does not prime future roots.
        XCTAssertEqual(tracker.update(with: []), [])
        XCTAssertFalse(tracker.isPrimed)

        // First arrival of /a primes silently even with active escalation & approval.
        let first = tracker.update(with: [badge(root: "/a", escalations: ["TKT-001"], approvals: ["TKT-002"])])
        XCTAssertEqual(first, [])
        XCTAssertTrue(tracker.isPrimed)
        XCTAssertEqual(tracker.activeKeys, ["board:/a:TKT-001:escalation", "board:/a:TKT-002:approval"])

        // First arrival of /b also primes silently even though /a is already primed.
        let second = tracker.update(with: [
            badge(root: "/a", escalations: ["TKT-001"], approvals: ["TKT-002"]),
            badge(root: "/b", escalations: ["TKT-009"]),
        ])
        XCTAssertEqual(second, [])
    }

    func testTrackerAbsentRootDoesNotRenotifyOnReturn() {
        var tracker = AgentTeamAlertTracker()
        XCTAssertEqual(tracker.update(with: [badge(root: "/a", escalations: ["TKT-001"])]), [])

        // /a temporarily disappears (e.g. session closed or dropped by top-4 cap).
        XCTAssertEqual(tracker.update(with: [badge(root: "/b", escalations: ["TKT-010"])]), [])
        XCTAssertTrue(tracker.activeKeys.contains("board:/a:TKT-001:escalation"))

        // /a returns with the same escalation -> must NOT re-notify.
        XCTAssertEqual(tracker.update(with: [badge(root: "/a", escalations: ["TKT-001"])]), [])

        // /a returns with an additional new escalation -> emits only the new one.
        let newOnly = tracker.update(with: [badge(root: "/a", escalations: ["TKT-001", "TKT-002"])])
        XCTAssertEqual(newOnly.map(\.key), ["board:/a:TKT-002:escalation"])
    }

    func testTrackerClearedWhilePresentRealertsOnReentry() {
        var tracker = AgentTeamAlertTracker()
        XCTAssertEqual(tracker.update(with: [badge(root: "/a", escalations: ["TKT-001"])]), [])

        // Cleared while /a is present -> stored keys for /a update to empty.
        XCTAssertEqual(tracker.update(with: [badge(root: "/a", escalations: [])]), [])
        XCTAssertTrue(tracker.activeKeys.isEmpty)

        // Re-entering the alert state emits again.
        let reentered = tracker.update(with: [badge(root: "/a", escalations: ["TKT-001"])])
        XCTAssertEqual(reentered.map(\.key), ["board:/a:TKT-001:escalation"])
    }

    // MARK: - 6. Caching

    func testSecondRefreshUsesStatCacheUntilFileChanges() async throws {
        let root = try makeRepo(tickets: [ticketJSON("TKT-001")])
        let file = root.appendingPathComponent(".agent-team/board.json")
        let sut = BoardStatusAggregator()
        let first = await sut.refresh(directories: [root.path])
        XCTAssertEqual(first.badges.first?.activeTicketId, "TKT-001")

        // Same-size content change with the original mtime restored: the stat fingerprint is
        // unchanged (dev/ino/mtime/size), so the cached snapshot is served without decoding.
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let originalDate = try XCTUnwrap(attrs[.modificationDate] as? Date)
        let original = try String(contentsOf: file, encoding: .utf8)
        let swapped = original.replacingOccurrences(of: "TKT-001", with: "TKT-777")
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(swapped.utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: file.path)
        let attrsAfter = try FileManager.default.attributesOfItem(atPath: file.path)
        let restoredDate = try XCTUnwrap(attrsAfter[.modificationDate] as? Date)
        if restoredDate == originalDate {
            let cached = await sut.refresh(directories: [root.path])
            XCTAssertEqual(cached.badges.first?.activeTicketId, "TKT-001")
        }

        // Touch mtime -> new data observed.
        try FileManager.default.setAttributes([.modificationDate: originalDate.addingTimeInterval(5)], ofItemAtPath: file.path)
        let updated = await sut.refresh(directories: [root.path])
        XCTAssertEqual(updated.badges.first?.activeTicketId, "TKT-777")
    }

    func testRemovedBoardDropsBadgeAndReappears() async throws {
        let root = try makeRepo()
        let file = root.appendingPathComponent(".agent-team/board.json")
        let sut = BoardStatusAggregator()
        let first = await sut.refresh(directories: [root.path])
        XCTAssertEqual(first.badges.count, 1)

        let contents = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        let gone = await sut.refresh(directories: [root.path])
        XCTAssertTrue(gone.badges.isEmpty)

        try contents.write(to: file)
        let back = await sut.refresh(directories: [root.path])
        XCTAssertEqual(back.badges.count, 1)
    }

    func testMalformedBoardOmittedSilently() async throws {
        let good = try makeRepo(project: "Good")
        let bad = try makeTempDir()
        try writeBoard(at: bad, json: "{not json")
        let sut = BoardStatusAggregator()
        let agg = await sut.refresh(directories: [bad.path, good.path])
        XCTAssertEqual(agg.badges.map(\.project), ["Good"])
    }

    // MARK: - 7. Zero-write

    private func listing(_ dir: URL) throws -> [String: Date] {
        var result: [String: Date] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path)
            result[name] = attrs[.modificationDate] as? Date
        }
        return result
    }

    func testRefreshPerformsZeroWritesAndNeverCreatesLock() async throws {
        let root = try makeRepo(tickets: [ticketJSON("TKT-001", escalation: true)])
        let agentTeam = root.appendingPathComponent(".agent-team", isDirectory: true)
        let before = try listing(agentTeam)
        let rootBefore = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()

        let sut = BoardStatusAggregator()
        for _ in 0..<3 {
            let agg = await sut.refresh(directories: [root.path])
            XCTAssertEqual(agg.badges.count, 1)
        }

        let after = try listing(agentTeam)
        XCTAssertEqual(before, after)
        XCTAssertFalse(FileManager.default.fileExists(atPath: agentTeam.appendingPathComponent(".lock").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), rootBefore)
    }

    // MARK: - Root memo TTL

    func testRootMemoHonorsTTL() async throws {
        let plain = try makeTempDir()
        let clock = TestClock()
        let sut = BoardStatusAggregator(rootCacheTTL: 60, now: { clock.now })
        let first = await sut.refresh(directories: [plain.path])
        XCTAssertTrue(first.badges.isEmpty)

        // Board appears; negative memo still valid -> not yet seen.
        try writeBoard(at: plain, json: boardJSON(tickets: [ticketJSON("TKT-001")]))
        let cached = await sut.refresh(directories: [plain.path])
        XCTAssertTrue(cached.badges.isEmpty)

        clock.advance(61)
        let expired = await sut.refresh(directories: [plain.path])
        XCTAssertEqual(expired.badges.count, 1)
    }
}

/// Thread-safe manual clock for TTL tests.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}
