import Darwin
import Foundation

public struct ResultBundleFailure: Codable, Equatable, Error, Sendable {
    public let operation: String
    public let code: Int32?
    public let detail: String?

    public init(operation: String, code: Int32? = nil, detail: String? = nil) {
        self.operation = operation; self.code = code; self.detail = detail
    }
}

/// Counts are observations from xcresulttool, never inferred from selectors or
/// an Xcode exit code. The supported outcome requires actual executed tests.
public struct ExecutedTests: Codable, Equatable, Sendable {
    public static let results: Set<String> = ["Passed", "Failed", "Skipped", "Expected Failure", "Unknown"]

    public let result: String
    public let passed: Int64
    public let failed: Int64
    /// Tests that failed as they were marked to. They do not fail the run.
    public let expectedFailures: Int64
    public let skipped: Int64
    public let total: Int64
    public let executed: Int64

    /// Whether the counts add up, for a value read back from a report.
    public var isConsistent: Bool {
        guard [passed, failed, expectedFailures, skipped, total, executed].allSatisfy({ $0 >= 0 }) else { return false }
        let ended = passed.addingReportingOverflow(failed)
        let run = ended.partialValue.addingReportingOverflow(expectedFailures)
        let all = run.partialValue.addingReportingOverflow(skipped)
        return !ended.overflow && !run.overflow && !all.overflow && executed == run.partialValue && total == all.partialValue
    }

    public var provesPassingNonemptyRun: Bool {
        result == "Passed" && passed > 0 && failed == 0
    }

    /// Focused UI methods retain the Python contract: exactly one passing test
    /// and no skipped tests. Unit selector batches use the nonempty rule.
    public func satisfiesExpectedRun(focusedMethod: Bool) -> Bool {
        provesPassingNonemptyRun && (!focusedMethod || (passed == 1 && skipped == 0 && total == 1))
    }

    public static func parse(_ data: Data) throws -> Self {
        let limits = try StrictJSONLimits(maximumBytes: 1_024 * 1_024, maximumDepth: 32, maximumNodes: 65_536)
        let object = try StrictJSONDocument(data: data, limits: limits).root.requireObject()
        guard case .string(let result) = try object.requiredValue(forKey: "result"),
              results.contains(result) else {
            throw ResultBundleFailure(operation: "invalid xcresult status", code: EPROTO)
        }
        func count(_ name: String) throws -> Int64 {
            guard case .number(let number) = try object.requiredValue(forKey: name) else {
                throw ResultBundleFailure(operation: "invalid xcresult count", code: EPROTO, detail: name)
            }
            let value = try number.int64()
            guard value >= 0 else { throw ResultBundleFailure(operation: "negative xcresult count", code: EPROTO, detail: name) }
            return value
        }
        let passed = try count("passedTests")
        let failed = try count("failedTests")
        let expectedFailures = try count("expectedFailures")
        let skipped = try count("skippedTests")
        let total = try count("totalTestCount")
        // An overflow wraps here, and isConsistent then refuses it.
        let tests = Self(result: result, passed: passed, failed: failed, expectedFailures: expectedFailures,
                         skipped: skipped, total: total, executed: passed &+ failed &+ expectedFailures)
        guard tests.isConsistent else {
            throw ResultBundleFailure(operation: "inconsistent xcresult counts", code: EPROTO)
        }
        return tests
    }
}

extension ExecutedTests {
    /// Reports written before expected failures were counted do not have them.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(result: try values.decode(String.self, forKey: .result),
                  passed: try values.decode(Int64.self, forKey: .passed),
                  failed: try values.decode(Int64.self, forKey: .failed),
                  expectedFailures: try values.decodeIfPresent(Int64.self, forKey: .expectedFailures) ?? 0,
                  skipped: try values.decode(Int64.self, forKey: .skipped),
                  total: try values.decode(Int64.self, forKey: .total),
                  executed: try values.decode(Int64.self, forKey: .executed))
    }
}

