@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// A report that cannot be read must block any claim that everything passed, but not a recorded failure.
@Suite("Regression: a corrupt or empty xunit report never becomes a pass")
struct XUnitCorruptReportClassificationTests {
    private static let passing = """
    <testsuites><testsuite name="S" tests="1" failures="0"><testcase classname="A" name="x"/></testsuite></testsuites>
    """
    private static let failing = """
    <testsuites><testsuite name="S" tests="1" failures="1">
    <testcase classname="A" name="y"><failure message="m"/></testcase></testsuite></testsuites>
    """
    private static let truncated = "<testsuites><testsuite name=\"x\" tests=\"3\""

    private func classify(exit: Int32, _ reports: [String: String]) throws -> TestRunResult {
        let directory = TestTemp.root.appendingPathComponent("xunit-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, xml) in reports {
            try Data(xml.utf8).write(to: directory.appendingPathComponent(name))
        }
        return SwiftPackageMacOSAdapter.classify(
            result: ProcessResult(
                exitCode: exit, standardOutput: Data(), standardError: Data(),
                durationSeconds: 0.01, timedOut: false, terminatingSignal: nil, outputComplete: true
            ),
            command: CommandRecording.record(
                executable: "/usr/bin/xcrun", arguments: ["swift", "test"],
                workingDirectory: URL(fileURLWithPath: "/tmp"), result: nil
            ),
            xunitOutput: directory.appendingPathComponent("report.xml"),
            xctestReportRequested: true
        )
    }

    @Test("exit 0 with a valid report and a truncated sibling is not a pass")
    func exitZeroWithTruncatedSibling() throws {
        let outcome = try classify(exit: 0, ["report.xml": Self.passing, "report-swift-testing.xml": Self.truncated])
        #expect(outcome.status == .infrastructureFailure)
    }

    @Test("exit 0 with no report, or reports recording no executed test, is not a pass")
    func exitZeroWithNothingExecuted() throws {
        #expect(try classify(exit: 0, [:]).status == .infrastructureFailure)
        let skippedOnly = """
        <testsuites><testsuite name="TestResults" tests="0" failures="0" skipped="1">
        <testcase classname="A" name="off()"><skipped/></testcase></testsuite></testsuites>
        """
        #expect(try classify(exit: 0, ["report-swift-testing.xml": skippedOnly]).status == .infrastructureFailure)
    }

    @Test("exit 1 keeps the kill a readable report records beside a truncated one")
    func recordedFailureSurvivesACorruptSibling() throws {
        let outcome = try classify(exit: 1, ["report.xml": Self.failing, "report-swift-testing.xml": Self.truncated])
        #expect(outcome.status == .failed)
        #expect(outcome.summary?.failingTests == ["A/y"])
    }

    @Test("exit 1 with a corrupt report and no recorded failure is not a kill")
    func corruptReportAloneIsNotAKill() throws {
        let outcome = try classify(exit: 1, ["report.xml": Self.passing, "report-swift-testing.xml": Self.truncated])
        #expect(outcome.status == .infrastructureFailure)
    }

    /// A test process that ends early leaves its report unfinished (macOS) or without any suite (Linux).
    @Test("exit 1 with only an unfinished report says no test is named, and which report was unreadable", arguments: [
        "<testsuites><testsuite name=\"x\" tests=\"3\"", "<testsuites></testsuites>"
    ])
    func unfinishedReportAloneNamesNoTest(report: String) throws {
        let outcome = try classify(exit: 1, ["report-swift-testing.xml": report])
        #expect(outcome.status == .infrastructureFailure)
        #expect(outcome.diagnosis.contains("names any test"), "\(outcome.diagnosis)")
        #expect(outcome.diagnosis.contains("malformed xunit report report-swift-testing.xml"), "\(outcome.diagnosis)")
        #expect(outcome.resultArtifactPath != nil)
    }

    @Test("Control characters in a Swift Testing failure message do not lose the kill")
    func controlCharactersInFailureMessage() throws {
        // The shape Swift Testing writes: a raw control byte and a reference to another.
        let report = """
        <testsuites><testsuite name="TestResults" errors="0" tests="1" failures="1" skipped="0">
        <testcase classname="T.O" name="ctl()"><failure message="msg \u{1} &#11; &#x1F; &#10;" /></testcase>
        </testsuite></testsuites>
        """
        let outcome = try classify(exit: 1, ["report-swift-testing.xml": report])
        #expect(outcome.status == .failed)
        #expect(outcome.summary?.failingTests == ["T.O/ctl()"])
    }
}
