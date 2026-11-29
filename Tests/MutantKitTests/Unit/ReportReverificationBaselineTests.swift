@testable import CLI
import Foundation
@testable import MutationModel
import Reporting
import Testing

/// A report's baseline record decides whether any verdict may stand. Report-only
/// reverification (`trust`, `verify-run`, the quality gate) must refuse a report
/// whose baseline record contradicts its integrity, score or results.
@Suite("ReportReverifier: baseline record consistency")
struct ReportReverificationBaselineTests {
    private func fixture(baselinePassed: Bool, outcome: MutationOutcome) throws -> (plan: MutationPlan, report: RunReport) {
        let point = try makeAnchoredPoint()
        let plan = makePlan(mutations: [point])
        let result = makeResult(point: point, outcome: outcome)
        return (plan, makeReport(plan: plan, results: [result], baselinePassed: baselinePassed))
    }

    private func edited(_ report: RunReport, _ change: (inout [String: Any]) -> Void) throws -> RunReport {
        var json = try #require(JSONSerialization.jsonObject(with: report.encoded()) as? [String: Any])
        change(&json)
        return try RunReport.decode(from: JSONSerialization.data(withJSONObject: json))
    }

    private func setBaselinePassed(_ value: Bool, in json: inout [String: Any]) {
        var baseline = json["baseline"] as? [String: Any] ?? [:]
        baseline["passed"] = value
        json["baseline"] = baseline
    }

    private func consistency(_ report: RunReport, plan: MutationPlan? = nil) -> ReverificationCheck? {
        ReportReverifier.reverify(report: report, plan: plan).checks.first { $0.name == "baseline.consistency" }
    }

    @Test("An honest passing baseline is consistent")
    func passingBaselineConsistent() throws {
        let (plan, report) = try fixture(baselinePassed: true, outcome: .survived)
        #expect(consistency(report, plan: plan)?.status == .pass)
        #expect(ReportReverifier.reportOnlyChecks(report).first { $0.name == "baseline.consistency" }?.status == .pass)
    }

    @Test("An honest failed baseline with no verdicts is consistent")
    func failedBaselineWithoutVerdictsConsistent() throws {
        let (plan, report) = try fixture(baselinePassed: false, outcome: .baselineMismatch)
        #expect(!report.integrity.passed)
        #expect(consistency(report, plan: plan)?.status == .pass)
    }

    @Test("A failed baseline whose integrity fails and withholds the score is consistent even with verdicts (merged shards)")
    func failedBaselineWithVerdictsFromOtherShards() throws {
        let (plan, report) = try fixture(baselinePassed: false, outcome: .survived)
        #expect(report.score == nil)
        #expect(consistency(report, plan: plan)?.status == .pass)
    }

    @Test("A failed baseline next to a passing integrity and a score fails")
    func failedBaselineWithPassingIntegrityAndScore() throws {
        let (plan, passing) = try fixture(baselinePassed: true, outcome: .baselineMismatch)
        let forged = try edited(passing) { setBaselinePassed(false, in: &$0) }
        #expect(forged.integrity.passed)

        let check = try #require(consistency(forged, plan: plan))
        #expect(check.status == .fail)
        #expect(check.detail.contains("integrity passed"))
        #expect(check.detail.contains("no baseline mismatch"))
    }

    @Test("A failed baseline with a score stored fails")
    func failedBaselineWithScore() throws {
        let (plan, failed) = try fixture(baselinePassed: false, outcome: .baselineMismatch)
        let withScore = try edited(failed) { $0["score"] = ["killed": 0, "survived": 0, "noCoverage": 0, "excluded": [String: Int]()] }
        try #require(withScore.score != nil)
        let check = try #require(consistency(withScore, plan: plan))
        #expect(check.status == .fail)
        #expect(check.detail.contains("score"))
    }

    @Test("A passing baseline next to a recorded baseline mismatch fails")
    func passingBaselineWithMismatchViolation() throws {
        let (plan, failed) = try fixture(baselinePassed: false, outcome: .baselineMismatch)
        let forged = try edited(failed) { setBaselinePassed(true, in: &$0) }

        let check = try #require(consistency(forged, plan: plan))
        #expect(check.status == .fail)
        #expect(check.detail.contains("baseline mismatch"))
    }

    @Test("trust and verify-run refuse a contradicting report, with or without a plan")
    func trustRefuses() throws {
        let (plan, passing) = try fixture(baselinePassed: true, outcome: .baselineMismatch)
        let forged = try edited(passing) { setBaselinePassed(false, in: &$0) }

        #expect(!ReportReverifier.reverify(report: forged, plan: plan).passed)
        #expect(!TrustReport.build(from: forged, verifyingAgainst: plan).trustworthy)
        #expect(ReportReverifier.reportOnlyChecks(forged).contains { $0.name == "baseline.consistency" && $0.status == .fail })
    }
}
