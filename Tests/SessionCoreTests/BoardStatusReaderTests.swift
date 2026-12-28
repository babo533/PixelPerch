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
}
