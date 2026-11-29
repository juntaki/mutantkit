@testable import CLI
import Foundation
@testable import MutationModel
import MutationPlanner
import Reporting
import Testing

/// `result.identity` must check each result's `mutationRef.workUnitID` against
/// the work units the report records, with or without an evidence archive.
@Suite("ReportReverifier: result work-unit membership")
struct ReportReverificationResultWorkUnitTests {
    private func identity(_ checks: ReportReverification) -> [ReverificationCheck.Status] {
        checks.checks.filter { $0.name == "result.identity" }.map(\.status)
    }

    private func result(_ point: MutationPoint, plan: MutationPlan, workUnitID: String) -> MutationResult {
        makeResult(point: point, outcome: .survived, evidence: nil, planID: plan.planID, workUnitID: workUnitID)
    }

    private func removing(_ key: String, from report: RunReport) throws -> RunReport {
        var json = try #require(JSONSerialization.jsonObject(with: report.encoded()) as? [String: Any])
        json.removeValue(forKey: key)
        return try RunReport.decode(from: JSONSerialization.data(withJSONObject: json))
    }

    private func shardablePlan() throws -> MutationPlan {
        try makePlan(mutations: (0 ..< 6).map { try makeAnchoredPoint(file: "Sources/File\($0).swift") })
    }

    private static func shardReport(plan: MutationPlan, results: [MutationResult]) -> RunReport {
        makeReport(plan: plan, results: results)
    }

    private func wholePlan() throws -> (plan: MutationPlan, point: MutationPoint) {
        let point = try makeAnchoredPoint()
        return (makePlan(mutations: [point]), point)
    }

    @Test("A result stamped with the report's own work unit passes")
    func ownWorkUnitPasses() throws {
        let (plan, point) = try wholePlan()
        let report = makeReport(plan: plan, results: [result(point, plan: plan, workUnitID: plan.workUnitID)])
        #expect(report.resultWorkUnitIDs == [plan.workUnitID])
        #expect(identity(ReportReverifier.reverify(report: report, plan: plan)) == [.pass])
    }

    @Test("A result stamped with a foreign work unit fails, with no evidence archive")
    func foreignWorkUnitFails() throws {
        let (plan, point) = try wholePlan()
        let foreign = result(point, plan: plan, workUnitID: "foreign-unit")
        let report = makeReport(plan: plan, results: [foreign], resultWorkUnitIDs: [plan.workUnitID])
        let checks = ReportReverifier.reverify(report: report, plan: plan)
        #expect(report.evidenceArchive == nil)
        #expect(identity(checks) == [.fail])
        #expect(!checks.passed)
        let verifyRun = VerifyRunCommand.evaluate(report: report, plan: plan, root: FileManager.default.temporaryDirectory)
        #expect(verifyRun.checks.filter { $0.name == "result.identity" }.map(\.status) == [.fail])
    }

    @Test("A report that records no admissible work units is notVerifiable, never accepted")
    func legacyReportIsNotVerifiable() throws {
        let (plan, point) = try wholePlan()
        let foreign = result(point, plan: plan, workUnitID: "foreign-unit")
        let report = makeReport(plan: plan, results: [foreign], resultWorkUnitIDs: [plan.workUnitID])
        let legacy = try removing("resultWorkUnitIDs", from: report)
        #expect(legacy.resultWorkUnitIDs == nil)
        #expect(identity(ReportReverifier.reverify(report: legacy, plan: plan)) == [.notVerifiable])
    }

    @Test("A merged report admits exactly its shards' work units")
    func mergedReportAdmitsShardWorkUnits() throws {
        let plan = try shardablePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 3)
        let reports = shards.map { shard in
            Self.shardReport(
                plan: shard,
                results: shard.mutations.map { result($0, plan: shard, workUnitID: shard.workUnitID) }
            )
        }
        let merged = try PlanSharding.merge(reports: reports, plan: plan)
        #expect(merged.workUnitID == plan.workUnitID)
        #expect(merged.resultWorkUnitIDs == shards.map(\.workUnitID).sorted())
        #expect(identity(ReportReverifier.reverify(report: merged, plan: plan)).allSatisfy { $0 == .pass })

        // The same merged report with one result re-stamped by a foreign unit.
        var json = try #require(JSONSerialization.jsonObject(with: merged.encoded()) as? [String: Any])
        var results = try #require(json["results"] as? [[String: Any]])
        var ref = try #require(results[0]["mutationRef"] as? [String: Any])
        ref["workUnitID"] = "foreign-unit"
        results[0]["mutationRef"] = ref
        json["results"] = results
        let tampered = try RunReport.decode(from: JSONSerialization.data(withJSONObject: json))
        #expect(identity(ReportReverifier.reverify(report: tampered, plan: plan)).contains(.fail))
    }

    @Test("A merge including a shard that records no work units records none")
    func mergeWithLegacyShardRecordsNone() throws {
        let plan = try shardablePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let reports = try shards.enumerated().map { index, shard in
            let report = Self.shardReport(
                plan: shard, results: shard.mutations.map { result($0, plan: shard, workUnitID: shard.workUnitID) }
            )
            return index == 0 ? try removing("resultWorkUnitIDs", from: report) : report
        }
        #expect(try PlanSharding.merge(reports: reports, plan: plan).resultWorkUnitIDs == nil)
    }

    @Test("The recorded set is sorted and de-duplicated")
    func recordedSetIsCanonical() throws {
        let (plan, _) = try wholePlan()
        let report = makeReport(plan: plan, results: [], resultWorkUnitIDs: ["b", "a", "b"])
        #expect(report.resultWorkUnitIDs == ["a", "b"])
    }
}
