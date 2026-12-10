@testable import AppleBuildAdapters
import Foundation
@testable import MutationExecution
import MutationModel
@testable import SwiftPMToolchain
import Testing

/// `swift test list` and the xunit report spell a nested suite and a suite-less function differently; a
/// test's baseline duration has to be found under the report's spelling.
@Suite("Baseline durations of listed tests")
struct BaselineDurationKeyTests {
    /// As `swift test list` printed them for a real package.
    private let listed = """
    T.Legacy/testOld
    T.Outer/Inner/Deeper/deepest()
    T.Outer/Inner/deep()
    T.Outer/param(value:)
    T.topLevel()
    """

    /// The `testcase` names SwiftPM's reports carried for the same tests, with chosen times.
    private let report = """
    <testsuites><testsuite tests="5" failures="0" time="100">
    <testcase classname="T.Legacy" name="testOld" time="1" />
    <testcase classname="T.Outer.Inner.Deeper" name="deepest()" time="2" />
    <testcase classname="T.Outer.Inner" name="deep()" time="3" />
    <testcase classname="T.Outer" name="param(value:)" time="4" />
    <testcase classname="T" name="topLevel()" time="5" />
    </testsuite></testsuites>
    """

    private func inputs() throws -> (tests: [TestIdentifier], durations: [String: Double]) {
        let tests = try #require(SwiftPackageMacOSAdapter.parseTestIdentifiers(listed).tests)
            .sorted { $0.qualifiedName < $1.qualifiedName }
        return (tests, try XUnitParser.parse(Data(report.utf8)).get().testDurations)
    }

    @Test("Every listed test narrows the mutant limit from its own duration")
    func narrowedLimit() throws {
        let (tests, durations) = try inputs()
        let settings = TimeoutSettings()
        let controller = TimeoutController(settings: settings)
            .recordingBaseline(durationSeconds: 1000, testDurations: durations)
        let expected = ["testOld": 1.0, "deepest()": 2, "deep()": 3, "param(value:)": 4, "topLevel()": 5]

        #expect(tests.count == expected.count)
        for test in tests {
            let method = String(test.qualifiedName.split(separator: "/").last ?? "")
            let seconds = try #require(expected[method])
            #expect(controller.mutantLimitSeconds(selectedTests: [test]) == settings.mutant.resolve(baselineDuration: seconds), "\(method)")
        }
    }

    @Test("Nested and suite-less tests are ranked for dispatch")
    func ranked() throws {
        let (tests, durations) = try inputs()
        let order = PerTestCoverageAttribution.dispatchOrder(tests.map { [$0] }, baselineTestDurations: durations)

        #expect(order.flatMap { $0 }.map(\.qualifiedName) == [
            "Legacy/testOld", "topLevel()", "Outer/param(value:)", "Outer/Inner/deep()", "Outer/Inner/Deeper/deepest()"
        ])
    }
}
