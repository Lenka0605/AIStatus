import Foundation
import XCTest
@testable import AIStatus

@MainActor
final class GeminiUsageTests: XCTestCase {
    func testStandaloneUsageParsesQuotaAndSkipsUnusedPartnerBuckets() async throws {
        let agy = try makeFakeAgy(usage: """
        printf '%s\n' 'unrelated warning' >&2
        cat <<'JSON'
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {"buckets": [
                  {"id": "3p-weekly", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"},
                  {"id": "3p-5h", "remaining_fraction": 0.5, "reset_time": "2030-01-02T03:04:05Z"}
                ]},
                {"buckets": [
                  {"id": "gemini-5h", "remaining_fraction": 1},
                  {"id": "gemini-weekly", "remaining_fraction": 0.75, "reset_time": "2030-01-03T04:05:06Z"}
                ]}
              ]
            }
          }
        }
        JSON
        """)
        defer { try? FileManager.default.removeItem(at: agy.deletingLastPathComponent()) }

        let quota = try await GeminiUsageClient.fetch(agy: agy)
        XCTAssertEqual(quota.windows.map(\.id), ["gemini_weekly", "gemini_5h", "partner_5h"])
        XCTAssertEqual(quota.windows.map(\.usedPercent), [25, 0, 50])
        XCTAssertEqual(quota.windows.filter(\.weekly).map(\.id), ["gemini_weekly"])
        XCTAssertEqual(quota.windows.first?.resetsAt, DateParsing.iso8601("2030-01-03T04:05:06Z"))
        XCTAssertNil(quota.plan)
        XCTAssertNil(quota.credits)
        try assertInvocations(agy, ["--version", "--log-file /dev/null usage --json"])
    }

    func testSignInFailureDoesNotTryAnyOtherCommand() async throws {
        let agy = try makeFakeAgy(usage: """
        printf '%s\n' 'Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.' >&2
        exit 1
        """)
        defer { try? FileManager.default.removeItem(at: agy.deletingLastPathComponent()) }

        do {
            _ = try await GeminiUsageClient.fetch(agy: agy)
            XCTFail("Expected a sign-in error")
        } catch FetchError.noCredentials {
        }
        try assertInvocations(agy, ["--version", "--log-file /dev/null usage --json"])
    }

    func testOlderCLIIsNeverAskedToQueryUsage() async throws {
        let agy = try makeFakeAgy(version: "1.5.9", usage: "exit 99")
        defer { try? FileManager.default.removeItem(at: agy.deletingLastPathComponent()) }

        do {
            _ = try await GeminiUsageClient.fetch(agy: agy)
            XCTFail("Expected a version error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("1.5.22"))
        }
        try assertInvocations(agy, ["--version"])
    }

    private func makeFakeAgy(version: String = "1.5.22", usage: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let agy = dir.appendingPathComponent("agy")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try """
        #!/bin/sh
        printf '%s\n' "$*" >> "$0.calls"
        if [ "$#" -eq 1 ] && [ "$1" = "--version" ]; then
            printf '%s\n' '\(version)'
            exit 0
        fi
        if [ "$#" -ne 4 ] || [ "$1" != "--log-file" ] || [ "$2" != "/dev/null" ] || [ "$3" != "usage" ] || [ "$4" != "--json" ]; then
            exit 98
        fi
        \(usage)
        """.write(to: agy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agy.path)
        return agy
    }

    private func assertInvocations(_ agy: URL, _ expected: [String]) throws {
        let log = try String(contentsOf: agy.appendingPathExtension("calls"), encoding: .utf8)
        XCTAssertEqual(log.split(whereSeparator: \.isNewline).map(String.init), expected)
    }
}
