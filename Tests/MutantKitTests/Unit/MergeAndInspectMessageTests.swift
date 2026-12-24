@testable import CLI
import Foundation
import MutationModel
import MutationPlanner
import Testing

@Suite("Messages name files, not only internal ids")
struct MergeAndInspectMessageTests {
    @Test("merge: a foreign or duplicated shard is reported with its file name")
    func mergeNamesShardFiles() throws {
        let plan = PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 12))
        let reports = try PlanShardingMergeTests.shardReports(plan, count: 3)
        let paths = ["shard-0.json", "shard-1.json", "shard-2.json"]

        let duplicate = MergeSourceError(
            error: .duplicateWorkUnit(reports[1].workUnitID!), paths: paths, reports: reports
        )
        #expect(duplicate.description.contains("shard-1.json"))
        #expect(duplicate.description.contains(reports[1].workUnitID!))

        let missing = MergeSourceError(
            error: .missingProvenance(reportIndex: 2, field: "work unit"), paths: paths, reports: reports
        )
        #expect(missing.description.contains("shard-2.json"))

        let unrelated = MergeSourceError(error: .noReports, paths: [], reports: [])
        #expect(!unrelated.description.contains("Shard report(s)"))
    }

    @Test("inspect/reproduce: a missing id names the plan searched and how to fix it")
    func missingMutationMessage() {
        let plan = PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 3))
        let full = plan.mutations[0].id.rawValue
        let prefix = MutationID(rawValue: String(full.prefix(full.count - 2)))

        let withReport = MissingMutationMessage.text(id: prefix, plan: plan, planPath: "plan.json", reportPath: "r/report.json")
        #expect(withReport.contains("plan plan.json"))
        #expect(withReport.contains("matched in full"))
        #expect(withReport.contains(full))
        #expect(withReport.contains("--report r/report.json"))
        #expect(withReport.contains("--plan"))

        let plain = MissingMutationMessage.text(id: MutationID(rawValue: "mut_nope"), plan: plan, planPath: "p.json", reportPath: nil)
        #expect(!plain.contains("--report"))
        #expect(plain.contains("--plan <path>"))
    }
}
