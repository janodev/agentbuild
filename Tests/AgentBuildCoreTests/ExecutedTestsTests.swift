import AgentBuildCore
import Foundation
import Testing

@Suite("Executed tests")
struct ExecutedTestsTests {
    @Test func expectedFailuresRunWithoutFailingTheRun() throws {
        let passed = try ExecutedTests.parse(summary(passed: 332, expectedFailures: 5, skipped: 19, total: 356))
        #expect(passed.expectedFailures == 5)
        #expect(passed.executed == 337)
        #expect(passed.failed == 0)
        #expect(passed.provesPassingNonemptyRun)

        let failed = try ExecutedTests.parse(summary("Failed", passed: 640, failed: 1, expectedFailures: 6, skipped: 18, total: 665))
        #expect(failed.executed == 647)
        #expect(failed.failed == 1)
        #expect(!failed.provesPassingNonemptyRun)
    }

    @Test func expectedFailuresAloneDoNotProveAPassingRun() throws {
        let tests = try ExecutedTests.parse(summary("Expected Failure", expectedFailures: 2, total: 2))
        #expect(tests.executed == 2)
        #expect(!tests.provesPassingNonemptyRun)
    }

    @Test func refusesCountsThatDoNotAddUp() {
        let inconsistent = ResultBundleFailure(operation: "inconsistent xcresult counts", code: EPROTO)
        #expect(throws: inconsistent) { try ExecutedTests.parse(summary(passed: 3, expectedFailures: 1, total: 3)) }
        #expect(throws: inconsistent) { try ExecutedTests.parse(summary(passed: 3, expectedFailures: 1, total: 5)) }
        #expect(throws: inconsistent) { try ExecutedTests.parse(summary(passed: .max, expectedFailures: 1, total: 1)) }
        #expect(throws: (any Error).self) {
            try ExecutedTests.parse(Data(#"{"result":"Passed","passedTests":1,"failedTests":0,"skippedTests":0,"totalTestCount":1}"#.utf8))
        }
    }

    @Test func readsReportsWithAndWithoutExpectedFailures() throws {
        let tests = try ExecutedTests.parse(summary(passed: 3, expectedFailures: 1, skipped: 1, total: 5))
        #expect(try JSONDecoder().decode(ExecutedTests.self, from: JSONEncoder().encode(tests)) == tests)

        let earlier = Data(#"{"result":"Passed","passed":3,"failed":0,"skipped":1,"total":4,"executed":3}"#.utf8)
        let decoded = try JSONDecoder().decode(ExecutedTests.self, from: earlier)
        #expect(decoded.expectedFailures == 0)
        #expect(decoded.isConsistent)

        let forged = Data(#"{"result":"Passed","passed":3,"failed":0,"expectedFailures":1,"skipped":1,"total":4,"executed":3}"#.utf8)
        #expect(try !JSONDecoder().decode(ExecutedTests.self, from: forged).isConsistent)
    }
}

private func summary(_ result: String = "Passed", passed: Int64 = 0, failed: Int64 = 0, expectedFailures: Int64 = 0,
                     skipped: Int64 = 0, total: Int64) -> Data {
    Data("""
    {"result":"\(result)","passedTests":\(passed),"failedTests":\(failed),"expectedFailures":\(expectedFailures),\
    "skippedTests":\(skipped),"totalTestCount":\(total)}
    """.utf8)
}
