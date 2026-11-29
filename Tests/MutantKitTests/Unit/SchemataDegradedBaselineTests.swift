@testable import CLI
import Foundation
@testable import MutationExecution
import MutationModel
import Testing

/// What the merged report says about the baseline when the schemata portion
/// could not run against one.
///
/// A wrong answer here is invisible rather than loud: the run still produces
/// a report, and the only sign that a baseline was never green is the record
/// attached to it. That record used to be synthesized — `passed: false` and
/// every other field `nil`, `durationSeconds: 0` — discarding the one the
/// runner had actually observed, so a reader could not tell a project that
/// failed to build from a suite that ran and was red.
@Suite("SchemataRunOrchestration: the degraded report carries the baseline that was observed")
struct SchemataDegradedBaselineTests {
    private static func record(passed: Bool, hash: String?) -> BaselineRecord {
        BaselineRecord(
            passed: passed,
            testSummary: TestOutcomeSummary(total: 4, passed: passed ? 4 : 3, failed: passed ? 0 : 1, failingTests: [], durationSeconds: 2),
            durationSeconds: 9, buildProductHash: hash,
            buildCommand: CommandRecord(executable: "xcodebuild", arguments: ["build-for-testing"], workingDirectory: "."),
            testCommand: nil
        )
    }

    @Test("A failed schemata baseline attaches the observed record, not a synthesized one")
    func baselineFailedKeepsTheObservedRecord() {
        let observed = Self.record(passed: false, hash: "product-hash")

        let resolved = HybridExecutionEngine.resolveBaseline(
            .baselineFailed(record: observed, diagnosis: "the suite did not pass (crashed)"),
            schemataBaseline: nil, fallbackBaseline: nil,
            sharedBaseline: Self.shared(.failed), embeddedCount: 0, fallbackCount: 0
        )

        #expect(resolved.passed == false)
        #expect(resolved.record.buildProductHash == "product-hash", "an all-nil stand-in cannot say whether the project built")
        #expect(resolved.record.buildCommand?.executable == "xcodebuild")
        #expect(resolved.record.durationSeconds == 9)
        #expect(resolved.degradationReason == "the schemata baseline did not pass: the suite did not pass (crashed)")
    }

    /// Nothing was embeddable, so the schemata portion never ran a baseline
    /// at all — the isolated fallback pass's own is the only one that exists.
    @Test("Nothing embeddable: the fallback pass's baseline is the report's, and only an all-fallback run is degraded")
    func notApplicableUsesTheFallbackBaseline() {
        let fallback = Self.record(passed: true, hash: "fallback-hash")

        let resolved = HybridExecutionEngine.resolveBaseline(
            .notApplicable, schemataBaseline: nil, fallbackBaseline: fallback,
            sharedBaseline: Self.shared(.green), embeddedCount: 0, fallbackCount: 3
        )
        #expect(resolved.passed)
        #expect(resolved.record.buildProductHash == "fallback-hash")
        #expect(resolved.degradationReason?.contains("no mutation in this plan was embeddable") == true)

        let partly = HybridExecutionEngine.resolveBaseline(
            .notApplicable, schemataBaseline: nil, fallbackBaseline: fallback,
            sharedBaseline: Self.shared(.green), embeddedCount: 2, fallbackCount: 3
        )
        #expect(partly.degradationReason == nil, "a run with real embedded mutants is not degraded by having fallbacks too")
    }

    /// Both portions ran. A failed baseline on either side must make the
    /// whole run fail closed, so `IntegrityChecker` raises its
    /// `baselineMismatch` rather than the report looking merely incomplete.
    @Test("Succeeded: either portion's failed baseline fails the run closed")
    func succeededRequiresBothBaselines() {
        let green = Self.record(passed: true, hash: "green")
        let red = Self.record(passed: false, hash: "red")
        // The payload is not what this decision reads — the two records
        // passed alongside it are — so any outcome value does here.
        let succeeded = HybridExecutionEngine.SchemataPortionResult.succeeded(
            SchemataMutationRunner.Outcome(
                baseline: green, results: [], multiTargetVerdicts: [], isolatedFallbacks: [],
                sharedChunkBuildFailureEvents: [], infrastructureFallbackEvents: []
            )
        )

        #expect(HybridExecutionEngine.resolveBaseline(
            succeeded, schemataBaseline: green, fallbackBaseline: green,
            sharedBaseline: Self.shared(.green), embeddedCount: 5, fallbackCount: 0
        ).passed)
        #expect(!HybridExecutionEngine.resolveBaseline(
            succeeded, schemataBaseline: red, fallbackBaseline: green,
            sharedBaseline: Self.shared(.green), embeddedCount: 5, fallbackCount: 1
        ).passed)
        #expect(!HybridExecutionEngine.resolveBaseline(
            succeeded, schemataBaseline: green, fallbackBaseline: red,
            sharedBaseline: Self.shared(.green), embeddedCount: 5, fallbackCount: 1
        ).passed)
    }

    /// An empty plan runs neither portion, so the shared baseline is the only
    /// one that exists. The report must carry it as measured and its verdict
    /// must be the record's own: a passing baseline stays passing (isolated
    /// mode already reports exactly this for an empty plan), a failed one
    /// fails closed so `IntegrityChecker` raises `baselineMismatch`.
    @Test("Empty plan: the shared baseline is the report's, and verdict and record agree")
    func emptyPlanReportsTheSharedBaseline() {
        let green = Self.record(passed: true, hash: "shared-green")
        let passing = HybridExecutionEngine.resolveBaseline(
            .notApplicable, schemataBaseline: nil, fallbackBaseline: nil,
            sharedBaseline: .established(EstablishedBaseline(record: green, testDurationSeconds: 2, perTestCoverage: nil, coverage: nil)),
            embeddedCount: 0, fallbackCount: 0
        )
        #expect(passing.passed)
        #expect(passing.record.passed)
        #expect(passing.record.buildProductHash == "shared-green")
        #expect(passing.degradationReason == nil)

        let red = Self.record(passed: false, hash: "shared-red")
        let failing = HybridExecutionEngine.resolveBaseline(
            .notApplicable, schemataBaseline: nil, fallbackBaseline: nil,
            sharedBaseline: .failed(record: red, diagnosis: "the suite did not pass"),
            embeddedCount: 0, fallbackCount: 0
        )
        #expect(!failing.passed, "a failed shared baseline must not pass integrity just because nothing ran")
        #expect(!failing.record.passed)
        #expect(failing.record.buildProductHash == "shared-red")
    }

    @Test("The resolved verdict never disagrees with the attached record")
    func verdictMatchesRecord() {
        for outcome in [Self.shared(.green), Self.shared(.failed)] {
            let resolved = HybridExecutionEngine.resolveBaseline(
                .notApplicable, schemataBaseline: nil, fallbackBaseline: nil, sharedBaseline: outcome,
                embeddedCount: 0, fallbackCount: 0
            )
            #expect(resolved.passed == resolved.record.passed)
        }
    }

    private enum Shared { case green, failed }

    private static func shared(_ kind: Shared) -> SharedBaselineEstablisher.Outcome {
        switch kind {
        case .green:
            .established(EstablishedBaseline(
                record: record(passed: true, hash: "shared"), testDurationSeconds: 2, perTestCoverage: nil, coverage: nil
            ))
        case .failed:
            .failed(record: record(passed: false, hash: "shared"), diagnosis: "failed")
        }
    }
}
