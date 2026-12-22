@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// A passing run's diagnosis must not claim a skipped test passed.
@Suite("Passing-run wording with skipped tests")
struct TestOutcomeSkipWordingTests {
    private func summary(total: Int, passed: Int, failed: Int = 0) -> TestOutcomeSummary {
        TestOutcomeSummary(total: total, passed: passed, failed: failed, failingTests: [], durationSeconds: 1)
    }

    @Test("Skipped tests are the part of the total that neither passed nor failed")
    func notRunIsDerived() {
        #expect(summary(total: 5, passed: 5).notRun == 0)
        #expect(summary(total: 5, passed: 3).notRun == 2)
        #expect(summary(total: 5, passed: 2, failed: 1).notRun == 2)
    }

    @Test("No skips keeps the plain wording; skips name the passed count and the skips")
    func phrase() {
        #expect(summary(total: 4, passed: 4).passingPhrase == "all 4 tests passed")
        #expect(summary(total: 4, passed: 3).passingPhrase == "3 of 4 tests passed, 1 skipped")
    }

    @Test("The SwiftPM pass diagnosis does not count skips as passed")
    func classifyDiagnosis() throws {
        let directory = TestTemp.root.appendingPathComponent("mutantkit-xunit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // A Swift Testing report: `tests` leaves the skipped test out, `skipped` names it.
        let report = """
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
            <testsuite name="TestResults" errors="0" tests="1" failures="0" skipped="1" time="0.01">
                <testcase classname="A.B" name="ran()" time="0.01"/>
                <testcase classname="A.B" name="skipped()"><skipped>why</skipped></testcase>
            </testsuite>
        </testsuites>
        """
        let requested = directory.appendingPathComponent("run.xml")
        try report.write(to: directory.appendingPathComponent("run-swift-testing.xml"), atomically: true, encoding: .utf8)
        let outcome = SwiftPackageMacOSAdapter.classify(
            result: ProcessResult(
                exitCode: 0, standardOutput: Data(), standardError: Data(), durationSeconds: 1,
                timedOut: false, terminatingSignal: nil, outputComplete: true
            ),
            command: CommandRecording.record(
                executable: "/usr/bin/xcrun", arguments: ["swift", "test"],
                workingDirectory: URL(fileURLWithPath: "/tmp"), result: nil
            ),
            xunitOutput: requested
        )
        #expect(outcome.status == .passed)
        #expect(outcome.diagnosis.contains("1 of 2 tests passed, 1 skipped"))
        #expect(!outcome.diagnosis.contains("all 2"))
    }

    @Test("The xcresult pass diagnosis names skipped tests and keeps the plain wording without skips")
    func xcresultDiagnosis() {
        func diagnosis(passed: Int, skipped: Int) -> String {
            XCResultAdapter().classify(summary: TestSummaryJSON(
                result: "Passed", totalTestCount: passed + skipped, passedTests: passed, failedTests: 0,
                skippedTests: skipped, expectedFailures: 0, testFailures: [], startTime: nil, finishTime: nil
            )).diagnosis
        }
        #expect(diagnosis(passed: 3, skipped: 1).contains("3 of 4 tests passed, 1 skipped"))
        #expect(diagnosis(passed: 3, skipped: 0) == "All 3 of 3 tests passed.")
    }
}
