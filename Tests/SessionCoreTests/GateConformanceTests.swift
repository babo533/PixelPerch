import Foundation
import SessionCore
import Testing

@Test func sharedBoard11GateConformanceFixtureMatchesSwiftPolicy() throws {
    let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/board-1.1-gates.json")

    let fixtureData = try Data(contentsOf: fixtureURL)
    let rawRoot = try JSONSerialization.jsonObject(with: fixtureData)
    let root = try #require(rawRoot as? [String: Any], "Fixture root must be a JSON object")
    let fixtureVersion = try #require(root["fixture_version"] as? Int)
    #expect(fixtureVersion == 1)

    let cases = try #require(root["cases"] as? [[String: Any]])
    #expect(cases.count == 6)

    for (index, testCase) in cases.enumerated() {
        let name = try #require(testCase["name"] as? String, "Case \(index) missing name")
        let boardObj = try #require(testCase["board"] as? [String: Any], "Case '\(name)' missing board object")
        let expectedPending = try #require(
            testCase["expected_pending_by_ticket"] as? [String: [String]],
            "Case '\(name)' missing expected_pending_by_ticket"
        )
        let expectedHumanIds = try #require(
            testCase["expected_human_approval_ticket_ids"] as? [String],
            "Case '\(name)' missing expected_human_approval_ticket_ids"
        )

        let boardData = try JSONSerialization.data(withJSONObject: boardObj)
        let result = BoardStatusReader.decodeAllowlist(data: boardData)

        guard case .loaded(let snapshot) = result else {
            Issue.record("Case '\(name)' expected .loaded, got \(result)")
            continue
        }

        #expect(
            Set(snapshot.tickets.map(\.id)) == Set(expectedPending.keys),
            "Case '\(name)': ticket IDs in snapshot must match expected_pending_by_ticket keys"
        )

        for ticket in snapshot.tickets {
            let expectedGates = try #require(
                expectedPending[ticket.id],
                "Case '\(name)': missing expected pending gates for \(ticket.id)"
            )
            let actualGates = ticket.pendingPauseGates(policy: snapshot.approvalGates)
            #expect(
                actualGates == expectedGates,
                "Case '\(name)' ticket \(ticket.id): expected pending \(expectedGates), got \(actualGates)"
            )
        }

        #expect(
            snapshot.humanApprovalTicketIds == expectedHumanIds,
            "Case '\(name)': expected humanApprovalTicketIds \(expectedHumanIds), got \(snapshot.humanApprovalTicketIds)"
        )
    }
}
