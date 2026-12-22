import Foundation
import MutationExecution
import MutationModel
@testable import Reporting
import Testing

/// A red baseline is one fact: say it once, and name the failing tests.
@Suite("A red baseline is reported once, naming the failing tests")
struct RedBaselineMessageTests {
    private static let diagnosis = "The unmutated suite did not pass. Failing test(s): FooTests.testBar."

    private func plan() throws -> MutationPlan {
        makePlan(mutations: [
            try makeAnchoredPoint(file: "Sources/A.swift"), try makeAnchoredPoint(file: "Sources/B.swift")
        ])
    }

    @Test("A red baseline with no results is exactly one baselineMismatch carrying the diagnosis")
    func noPerMutantNoise() throws {
        let integrity = IntegrityChecker.check(
            plan: try plan(), ledger: makeLedger([]), baselinePassed: false, baselineDiagnosis: Self.diagnosis
        )
        #expect(integrity.violations.map(\.kind) == [.baselineMismatch])
        #expect(integrity.violations.first?.detail == Self.diagnosis)
    }

    @Test("A green baseline still reports every planned mutation without a result")
    func greenUnchanged() throws {
        let integrity = IntegrityChecker.check(plan: try plan(), ledger: makeLedger([]), baselinePassed: true)
        #expect(integrity.violations.count == 2)
        #expect(integrity.violations.allSatisfy { $0.kind == .plannedMutationWithoutResult })
    }

    @Test("The shared diagnosis names the failing tests")
    func diagnosisNamesTests() {
        let run = TestRunResult(
            status: .failed,
            summary: TestOutcomeSummary(total: 3, passed: 2, failed: 1, failingTests: ["FooTests.testBar"], durationSeconds: 0.1),
            command: CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t"),
            resultArtifactPath: nil, diagnosis: "1 test failed."
        )
        #expect(SharedBaselineEstablisher.suiteDidNotPassDiagnosis(run).contains("FooTests.testBar"))
    }

    @Test("The console baseline section names the failing tests")
    func consoleNamesTests() throws {
        let report = makeReport(plan: try plan(), results: [], baselinePassed: false)
        #expect(try ConsoleReporter().render(report).contains("ExampleTests/testSomething()"))
    }

    @Test("Reverification accepts a red-baseline report whose violation quotes the run's diagnosis")
    func reverificationAcceptsDiagnosis() throws {
        let plan = try plan()
        var report = makeReport(plan: plan, results: [], baselinePassed: false)
        report = RunReport(
            planID: report.planID, workUnitID: report.workUnitID, resultWorkUnitIDs: report.resultWorkUnitIDs,
            configurationHash: report.configurationHash, executionImplementationVersion: report.executionImplementationVersion,
            startedAt: report.startedAt, finishedAt: report.finishedAt, projectRoot: report.projectRoot,
            toolchain: report.toolchain, baseline: report.baseline, ledger: makeLedger([]),
            integrity: IntegrityChecker.check(
                plan: plan, ledger: makeLedger([]), baselinePassed: false, baselineDiagnosis: Self.diagnosis
            )
        )
        let check = ReportReverifier.reverify(report: report, plan: plan).checks.first { $0.name == "integrity.recompute" }
        #expect(check?.status == .pass)
    }
}
