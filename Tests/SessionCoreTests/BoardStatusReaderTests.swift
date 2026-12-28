import Foundation
import XCTest
@testable import SessionCore

final class BoardStatusReaderTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BoardStatusReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testParseSchemaVersion() {
        XCTAssertEqual(BoardStatusReader.parseSchemaVersion("1.0")?.major, 1)
        XCTAssertEqual(BoardStatusReader.parseSchemaVersion("1.0")?.minor, 0)
        XCTAssertEqual(BoardStatusReader.parseSchemaVersion("1.2")?.minor, 2)
        XCTAssertEqual(BoardStatusReader.parseSchemaVersion("1.2.3")?.major, 1)
        XCTAssertNil(BoardStatusReader.parseSchemaVersion("01.0"))
        XCTAssertNil(BoardStatusReader.parseSchemaVersion("v1.0"))
        XCTAssertNil(BoardStatusReader.parseSchemaVersion("1.0-alpha"))
        XCTAssertNil(BoardStatusReader.parseSchemaVersion("1"))
        XCTAssertNil(BoardStatusReader.parseSchemaVersion(""))
    }

    func testReadAbsentAndZeroWriteGuarantee() async throws {
        let repo = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: repo) }

        let reader = BoardStatusReader()
        let result = await reader.read(fromRepositoryRoot: repo)
        XCTAssertEqual(result, .absent)
        // Strictly zero writes: .agent-team/ must never be created.
        let agentTeamDir = repo.appendingPathComponent(".agent-team", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: agentTeamDir.path))
    }

    func testReadAllowlistAndStatCacheUnchanged() async throws {
        let repo = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: repo) }

        let agentTeam = repo.appendingPathComponent(".agent-team", isDirectory: true)
        try FileManager.default.createDirectory(at: agentTeam, withIntermediateDirectories: true)
        let boardFile = agentTeam.appendingPathComponent("board.json")

        let json = """
        {
          "schema_version": "1.2",
          "project": "Pixel\\nPerch\\tTeam",
          "updated_at": "2026-12-26T00:00:00Z",
          "config": { "max_cycles": 4 },
          "tickets": [
            {
              "id": "TKT-001",
              "title": "Build reader\\nwith newline",
              "status": "in_review",
              "priority": "P1",
              "type": "feature",
              "owner": "code-reviewer",
              "escalation_required": true,
              "blocked_by": ["TKT-000"],
              "code_revision": 2,
              "review_cycles": 1,
              "qa_cycles": 0,
              "updated_at": "2026-12-26T00:00:00Z",
              "description": "SECRET PROMPT SHOULD NOT BE DECODED"
            }
          ],
          "messages": [{ "summary": "SHOULD BE IGNORED" }]
        }
        """
        try Data(json.utf8).write(to: boardFile)

        let reader = BoardStatusReader(includeTitles: true)
        guard case .loaded(let snap) = await reader.read(fromRepositoryRoot: repo) else {
            return XCTFail("Expected .loaded snapshot")
        }
        XCTAssertEqual(snap.schemaVersion, "1.2")
        XCTAssertEqual(snap.project, "Pixel Perch Team")
        XCTAssertEqual(snap.maxCycles, 4)
        XCTAssertEqual(snap.activeTickets.count, 1)
        XCTAssertEqual(snap.escalationCount, 1)
        XCTAssertEqual(snap.tickets[0].id, "TKT-001")
        XCTAssertEqual(snap.tickets[0].title, "Build reader with newline")

        // Second read without file change hits stat cache.
        guard case .unchanged(let cached) = await reader.read(fromRepositoryRoot: repo) else {
            return XCTFail("Expected .unchanged result on stat cache hit")
        }
        XCTAssertEqual(cached, snap)
    }

    func testIncompatibleSchemaAndMalformedAndTooLarge() async throws {
        let repo = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: repo) }

        let agentTeam = repo.appendingPathComponent(".agent-team", isDirectory: true)
        try FileManager.default.createDirectory(at: agentTeam, withIntermediateDirectories: true)
        let boardFile = agentTeam.appendingPathComponent("board.json")

        let reader = BoardStatusReader(maxFileBytes: 128)

        try Data("{\"schema_version\":\"2.0\"}".utf8).write(to: boardFile)
        let incompatible = await reader.read(fromRepositoryRoot: repo)
        XCTAssertEqual(incompatible, .incompatibleSchema(found: "2.0"))

        try Data("{broken json".utf8).write(to: boardFile)
        let malformed = await reader.read(fromRepositoryRoot: repo)
        XCTAssertEqual(malformed, .malformed)

        let oversized = Data(repeating: UInt8(ascii: "x"), count: 256)
        try oversized.write(to: boardFile)
        let tooLarge = await reader.read(fromRepositoryRoot: repo)
        XCTAssertEqual(tooLarge, .tooLarge(bytes: 256))
    }

    func testSymlinkRefused() async throws {
        let repo = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: repo) }

        let agentTeam = repo.appendingPathComponent(".agent-team", isDirectory: true)
        try FileManager.default.createDirectory(at: agentTeam, withIntermediateDirectories: true)

        let outside = repo.appendingPathComponent("outside.json")
        try Data("{\"schema_version\":\"1.0\",\"project\":\"X\",\"updated_at\":\"\",\"config\":{},\"tickets\":[]}".utf8).write(to: outside)
        let boardLink = agentTeam.appendingPathComponent("board.json")
        try FileManager.default.createSymbolicLink(at: boardLink, withDestinationURL: outside)

        let reader = BoardStatusReader()
        let symlinkResult = await reader.read(fromRepositoryRoot: repo)
        XCTAssertEqual(symlinkResult, .unreadable)
    }

    // MARK: - Schema 1.1 gate decode (ADR-004 §2.1)

    private func decodeBoard(tickets: [String], config: String = "{}", version: String = "1.1") -> BoardStatusResult {
        let json = """
        {"schema_version":"\(version)","project":"P","updated_at":"","config":\(config),\
        "tickets":[\(tickets.joined(separator: ","))]}
        """
        return BoardStatusReader.decodeAllowlist(data: Data(json.utf8), includeTitles: false)
    }

    private func gateTicket(_ id: String, _ extra: String) -> String {
        "{\"id\":\"\(id)\",\"status\":\"in_progress\",\"priority\":\"P1\",\"type\":\"feature\"\(extra.isEmpty ? "" : "," + extra)}"
    }

    func testGateClassification() {
        let result = decodeBoard(tickets: [
            gateTicket("T-PAUSE", "\"gates\":[\"schema_migration\"]"),
            gateTicket("T-USER", "\"gates\":[\"schema_migration\"],\"gate_approvals\":[{\"gate\":\"schema_migration\",\"at\":\"x\",\"actor\":\"user\"}]"),
            gateTicket("T-COORD", "\"gates\":[\"schema_migration\"],\"gate_approvals\":[{\"gate\":\"schema_migration\",\"at\":\"x\",\"actor\":\"coordinator\"}]"),
            gateTicket("T-AUTO", "\"gates\":[\"unit_tests\",\"docs\"]"),
            gateTicket("T-UNKNOWN", "\"gates\":[\"mystery_gate\"]"),
            gateTicket("T-NONE", ""),
        ])
        guard case .loaded(let snap) = result else { return XCTFail("Expected .loaded, got \(result)") }
        XCTAssertEqual(snap.approvalGates, .default)
        XCTAssertEqual(snap.humanApprovalTicketIds, ["T-PAUSE", "T-COORD", "T-UNKNOWN"])
        XCTAssertTrue(snap.humanApprovalNeeded)
        let user = snap.tickets[1]
        XCTAssertEqual(user.gates, ["schema_migration"])
        XCTAssertEqual(user.userApprovedGates, ["schema_migration"])
        XCTAssertEqual(user.pendingPauseGates(policy: snap.approvalGates), [])
        XCTAssertEqual(snap.tickets[2].userApprovedGates, [])
        XCTAssertEqual(snap.tickets[4].pendingPauseGates(policy: snap.approvalGates), ["mystery_gate"])
    }

    func testDoneTicketWithPendingGateDoesNotNeedApproval() {
        let done = "{\"id\":\"T-1\",\"status\":\"done\",\"priority\":\"P1\",\"type\":\"feature\",\"gates\":[\"release_tag\"]}"
        guard case .loaded(let snap) = decodeBoard(tickets: [done]) else { return XCTFail("Expected .loaded") }
        XCTAssertFalse(snap.humanApprovalNeeded)
    }

    func testLegacyBoardHasNoApprovalNeeded() {
        guard case .loaded(let snap) = decodeBoard(tickets: [gateTicket("T-1", "")], version: "1.0") else {
            return XCTFail("Expected .loaded")
        }
        XCTAssertFalse(snap.humanApprovalNeeded)
        XCTAssertEqual(snap.tickets[0].gates, [])
        XCTAssertEqual(snap.approvalGates, .default)
    }

    func testWrongTypedGateFieldsAreLenient() {
        let result = decodeBoard(
            tickets: [
                gateTicket("T-STR", "\"gates\":\"x\""),
                gateTicket("T-NUM", "\"gates\":[\"release_tag\"],\"gate_approvals\":5"),
                gateTicket("T-MIX", "\"gates\":[\"release_tag\",\"breaking_api\"],\"gate_approvals\":[5,\"x\",null,{\"gate\":7,\"actor\":\"user\"},{\"gate\":\"release_tag\",\"actor\":\"user\"},[1]]"),
                gateTicket("T-MIXGATES", "\"gates\":[\"release_tag\", 3]"),
            ],
            config: "{\"approval_gates\":\"nope\",\"routing\":{\"pm\":\"pro\"}}"
        )
        guard case .loaded(let snap) = result else { return XCTFail("Expected .loaded, got \(result)") }
        XCTAssertEqual(snap.approvalGates, .default)
        XCTAssertEqual(snap.tickets[0].gates, [])
        XCTAssertEqual(snap.tickets[1].gates, ["release_tag"])
        XCTAssertEqual(snap.tickets[1].userApprovedGates, [])
        XCTAssertEqual(snap.tickets[2].userApprovedGates, ["release_tag"])
        XCTAssertEqual(snap.tickets[2].pendingPauseGates(policy: snap.approvalGates), ["breaking_api"])
        // Mixed-type gates array is wrong-typed as a whole -> [].
        XCTAssertEqual(snap.tickets[3].gates, [])
        XCTAssertEqual(snap.humanApprovalTicketIds, ["T-NUM", "T-MIX"])
    }

    func testCustomApprovalGatesPolicyPerKeyFallback() {
        let result = decodeBoard(
            tickets: [gateTicket("T-1", "\"gates\":[\"custom_auto\"]"), gateTicket("T-2", "\"gates\":[\"docs\"]")],
            config: "{\"approval_gates\":{\"auto\":[\"custom_auto\"],\"pause\":42}}"
        )
        guard case .loaded(let snap) = result else { return XCTFail("Expected .loaded, got \(result)") }
        XCTAssertEqual(snap.approvalGates.auto, ["custom_auto"])
        XCTAssertEqual(snap.approvalGates.pause, ApprovalGatePolicy.defaultPause)
        // custom_auto is auto under the custom policy; docs is no longer auto -> fail-closed pause.
        XCTAssertEqual(snap.humanApprovalTicketIds, ["T-2"])
    }

    func testIsValidGateNameMatchesASCIIRule() {
        XCTAssertTrue(BoardStatusReader.isValidGateName("a"))
        XCTAssertTrue(BoardStatusReader.isValidGateName("schema_migration"))
        XCTAssertTrue(BoardStatusReader.isValidGateName(String(repeating: "a", count: 40)))
        XCTAssertFalse(BoardStatusReader.isValidGateName(""))
        XCTAssertFalse(BoardStatusReader.isValidGateName(String(repeating: "a", count: 41)))
        XCTAssertFalse(BoardStatusReader.isValidGateName("Bad Name"))
        XCTAssertFalse(BoardStatusReader.isValidGateName("Upper"))
        XCTAssertFalse(BoardStatusReader.isValidGateName("_leading_underscore"))
        XCTAssertFalse(BoardStatusReader.isValidGateName("0leading_digit"))
        XCTAssertFalse(BoardStatusReader.isValidGateName("café"))
        XCTAssertFalse(BoardStatusReader.isValidGateName("a\u{0301}"))
        XCTAssertFalse(BoardStatusReader.isValidGateName("line\nbreak"))
    }

    func testInvalidAutoGateNameAndOverlapFailClosed() {
        // Invalid element in auto falls back to defaultAuto, so schema_migration stays pending.
        let invalidAuto = decodeBoard(
            tickets: [
                gateTicket("T-1", "\"gates\":[\"schema_migration\"]"),
                gateTicket("T-2", "\"gates\":[\"docs\"]"),
            ],
            config: "{\"approval_gates\":{\"auto\":[\"schema_migration\",\"Bad Name\"]}}"
        )
        guard case .loaded(let invalidSnap) = invalidAuto else { return XCTFail("Expected .loaded, got \(invalidAuto)") }
        XCTAssertEqual(invalidSnap.approvalGates.auto, ApprovalGatePolicy.defaultAuto)
        XCTAssertEqual(invalidSnap.humanApprovalTicketIds, ["T-1"])

        // Explicit pause/auto overlap fails closed by removing overlapping gates from auto.
        let explicitOverlap = decodeBoard(
            tickets: [
                gateTicket("T-1", "\"gates\":[\"custom_gate\"]"),
                gateTicket("T-2", "\"gates\":[\"docs\"]"),
            ],
            config: "{\"approval_gates\":{\"pause\":[\"custom_gate\"],\"auto\":[\"custom_gate\",\"docs\"]}}"
        )
        guard case .loaded(let overlapSnap) = explicitOverlap else { return XCTFail("Expected .loaded, got \(explicitOverlap)") }
        XCTAssertEqual(overlapSnap.approvalGates.pause, ["custom_gate"])
        XCTAssertEqual(overlapSnap.approvalGates.auto, ["docs"])
        XCTAssertEqual(overlapSnap.humanApprovalTicketIds, ["T-1"])

        // Fallback pause overlapping with custom auto also fails closed.
        let fallbackOverlap = decodeBoard(
            tickets: [gateTicket("T-1", "\"gates\":[\"schema_migration\"]")],
            config: "{\"approval_gates\":{\"auto\":[\"schema_migration\"],\"pause\":42}}"
        )
        guard case .loaded(let fallbackSnap) = fallbackOverlap else { return XCTFail("Expected .loaded, got \(fallbackOverlap)") }
        XCTAssertEqual(fallbackSnap.approvalGates.pause, ApprovalGatePolicy.defaultPause)
        XCTAssertEqual(fallbackSnap.approvalGates.auto, [])
        XCTAssertEqual(fallbackSnap.humanApprovalTicketIds, ["T-1"])
    }

    func testGateNamesSanitizedDedupedAndCapped() {
        let names = (0..<40).map { "\"g\($0)\"" } + ["\"g0\"", "\"\"", "\"line\\nbreak\""]
        let long = String(repeating: "a", count: 60)
        let result = decodeBoard(tickets: [
            gateTicket("T-1", "\"gates\":[\(names.joined(separator: ","))]"),
            gateTicket("T-2", "\"gates\":[\"line\\nbreak\",\"\",\"\(long)\"]"),
        ])
        guard case .loaded(let snap) = result else { return XCTFail("Expected .loaded, got \(result)") }
        XCTAssertEqual(snap.tickets[0].gates.count, 32)
        XCTAssertEqual(snap.tickets[0].gates.first, "g0")
        XCTAssertEqual(snap.tickets[1].gates, ["line break", String(repeating: "a", count: 40)])
    }

    func testFailedAttemptsNeverExposed() {
        let secret = "FAILED ATTEMPT SECRET SUMMARY"
        let result = decodeBoard(tickets: [
            gateTicket("T-1", "\"failed_attempts\":[{\"at\":\"x\",\"actor\":\"qa\",\"revision\":1,\"summary\":\"\(secret)\"}],\"gate_approvals\":[{\"gate\":\"release_tag\",\"at\":\"AT-SECRET\",\"actor\":\"user\"}]"),
        ])
        guard case .loaded(let snap) = result else { return XCTFail("Expected .loaded, got \(result)") }
        let dump = String(describing: snap)
        XCTAssertFalse(dump.contains(secret))
        XCTAssertFalse(dump.contains("AT-SECRET"))
    }
}

