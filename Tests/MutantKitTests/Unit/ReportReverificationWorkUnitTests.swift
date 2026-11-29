@testable import CLI
import Foundation
@testable import MutationModel
import Reporting
import Testing

/// `planID` names only the parent plan, so a shard's report and the whole
/// plan's share it. `trust --plan` and `verify-run --plan` both re-verify
/// through `ReportReverifier`, which must also cross-check the work unit.
@Suite("ReportReverifier: work-unit binding of a supplied plan")
struct ReportReverificationWorkUnitTests {
    private func identity(_ checks: ReportReverification) -> [ReverificationCheck.Status] {
        checks.checks.filter { $0.name == "plan.identity" }.map(\.status)
    }

    private func fixture() throws -> (plan: MutationPlan, report: RunReport) {
        let point = try makeAnchoredPoint()
        let plan = makePlan(mutations: [point])
        let result = makeResult(point: point, outcome: .survived, evidence: nil)
        return (plan, makeReport(plan: plan, results: [result]))
    }

    private func withoutWorkUnit(_ report: RunReport) throws -> RunReport {
        try removing("workUnitID", from: report)
    }

    private func removing(_ key: String, from report: RunReport) throws -> RunReport {
        var json = try #require(JSONSerialization.jsonObject(with: report.encoded()) as? [String: Any])
        json.removeValue(forKey: key)
        return try RunReport.decode(from: JSONSerialization.data(withJSONObject: json))
    }

    @Test("The plan the report ran passes plan identity")
    func matchingPlanPasses() throws {
        let (plan, report) = try fixture()
        #expect(identity(ReportReverifier.reverify(report: report, plan: plan)) == [.pass])
    }

    @Test("A sibling plan with the same planID but another work unit fails plan identity")
    func otherWorkUnitFails() throws {
        let (plan, report) = try fixture()
        let sibling = makePlan(mutations: [])
        #expect(sibling.planID == plan.planID)
        #expect(sibling.workUnitID != plan.workUnitID)

        let result = ReportReverifier.reverify(report: report, plan: sibling)

        #expect(identity(result) == [.fail])
        #expect(result.checks.first { $0.name == "plan.identity" }?.detail.contains("work unit") == true)
        #expect(!result.passed)
    }

    @Test("A legacy report without workUnitID is notVerifiable against a supplied plan, never accepted")
    func legacyReportIsNotVerifiable() throws {
        let (plan, report) = try fixture()
        let legacy = try withoutWorkUnit(report)
        #expect(legacy.workUnitID == nil)

        let result = ReportReverifier.reverify(report: legacy, plan: plan)

        #expect(identity(result) == [.notVerifiable])
        #expect(result.unverifiedRequiredChecks.contains("plan.identity"))
        #expect(!TrustReport.build(from: legacy, verifyingAgainst: plan).trustworthy)
    }

    @Test("The same work unit planned under another configuration fails plan identity")
    func otherConfigurationFails() throws {
        let (plan, report) = try fixture()
        let other = MutationPlan(
            planID: plan.planID, createdAt: plan.createdAt, projectRoot: plan.projectRoot, toolchain: plan.toolchain,
            configurationHash: ContentHash.of("another-configuration"), sourceFileHashes: plan.sourceFileHashes,
            mutations: plan.mutations, skipped: plan.skipped, operators: plan.operators,
            planningHash: plan.planningHash
        )
        #expect(other.planID == plan.planID)
        #expect(other.workUnitID == plan.workUnitID)

        let result = ReportReverifier.reverify(report: report, plan: other)

        #expect(identity(result) == [.fail])
        #expect(result.checks.first { $0.name == "plan.identity" }?.detail.contains("configuration") == true)
        #expect(!TrustReport.build(from: report, verifyingAgainst: other).trustworthy)
        let verifyRun = VerifyRunCommand.evaluate(report: report, plan: other, root: FileManager.default.temporaryDirectory)
        #expect(verifyRun.checks.filter { $0.name == "plan.identity" }.map(\.status) == [.fail])
    }

    @Test("A legacy report without configurationHash is notVerifiable against a supplied plan")
    func legacyReportWithoutConfigurationHash() throws {
        let (plan, report) = try fixture()
        let legacy = try removing("configurationHash", from: report)
        #expect(legacy.configurationHash == nil)

        let result = ReportReverifier.reverify(report: legacy, plan: plan)

        #expect(identity(result) == [.notVerifiable])
        #expect(result.unverifiedRequiredChecks.contains("plan.identity"))
        #expect(!TrustReport.build(from: legacy, verifyingAgainst: plan).trustworthy)
    }

    @Test("A mismatch outranks a missing value, and verify-run sees a missing configurationHash")
    func mismatchOutranksMissing() throws {
        let (plan, report) = try fixture()
        let sibling = makePlan(mutations: [])
        // No recorded configurationHash, but the work unit differs: fail, not notVerifiable.
        let noConfiguration = try removing("configurationHash", from: report)
        #expect(identity(ReportReverifier.reverify(report: noConfiguration, plan: sibling)) == [.fail])
        // No recorded workUnitID, but the configuration differs: fail, not notVerifiable.
        let other = MutationPlan(
            planID: plan.planID, createdAt: plan.createdAt, projectRoot: plan.projectRoot, toolchain: plan.toolchain,
            configurationHash: ContentHash.of("another-configuration"), sourceFileHashes: plan.sourceFileHashes,
            mutations: plan.mutations, skipped: plan.skipped, operators: plan.operators,
            planningHash: plan.planningHash
        )
        #expect(identity(ReportReverifier.reverify(report: try withoutWorkUnit(report), plan: other)) == [.fail])
        let verifyRun = VerifyRunCommand.evaluate(
            report: noConfiguration, plan: plan, root: FileManager.default.temporaryDirectory
        )
        #expect(verifyRun.checks.filter { $0.name == "plan.identity" }.map(\.status) == [.notVerifiable])
    }

    @Test("trust reports a mismatching work unit as untrustworthy")
    func trustRefusesOtherWorkUnit() throws {
        let (_, report) = try fixture()
        let trust = TrustReport.build(from: report, verifyingAgainst: makePlan(mutations: []))
        #expect(!trust.trustworthy)
        #expect(trust.verification?.checks.first { $0.name == "plan.identity" }?.status == .fail)
    }

    @Test("verify-run --plan refuses another work unit and cannot verify a legacy report")
    func verifyRunBinding() throws {
        let (plan, report) = try fixture()
        let root = FileManager.default.temporaryDirectory
        func status(_ report: RunReport, _ plan: MutationPlan) -> [ReverificationCheck.Status] {
            VerifyRunCommand.evaluate(report: report, plan: plan, root: root).checks
                .filter { $0.name == "plan.identity" }.map(\.status)
        }
        #expect(status(report, plan) == [.pass])
        #expect(status(report, makePlan(mutations: [])) == [.fail])
        #expect(status(try withoutWorkUnit(report), plan) == [.notVerifiable])
    }
}
