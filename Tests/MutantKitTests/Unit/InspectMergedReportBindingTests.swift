@testable import CLI
import Foundation
@testable import MutationModel
import MutationPlanner
import Testing

/// A merged (sharded) report records the whole plan's identity, so `inspect` binds it to the whole plan
/// and to nothing narrower; a shard's report binds only to that shard's plan.
@Suite("Inspect merged report binding")
struct InspectMergedReportBindingTests {
    private struct Merged {
        let plan: MutationPlan
        let shards: [MutationPlan]
        let merged: RunReport
        /// The interrupted shard's point that never got a result.
        let unfinished: MutationPoint?
    }

    /// A plan of several points sharded two ways (both shards non-empty, so their work units differ from
    /// the parent's and from each other), one result per point, merged the way `shard merge` does.
    private func mergedFixture(interruptedShard: Int? = nil) throws -> Merged {
        let points = try "ABCDEFGH".map { try makeAnchoredPoint(file: "Sources/\($0).swift") }
        let plan = makePlan(mutations: points)
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        // Both shards must hold points (empty shards share one work unit); the hash spread of these IDs is fixed.
        try #require(shards.allSatisfy { !$0.mutations.isEmpty })
        var unfinished: MutationPoint?
        let reports = shards.enumerated().map { index, shard in
            var results = shard.mutations.map { makeResult(point: $0, outcome: .survived, workUnitID: shard.workUnitID) }
            var report = makeReport(plan: shard, results: results)
            if index == interruptedShard {
                unfinished = shard.mutations.last
                results.removeLast()
                report = RunReport(
                    planID: report.planID, workUnitID: report.workUnitID, configurationHash: report.configurationHash,
                    runtimeConfigurationHash: report.runtimeConfigurationHash,
                    executionImplementationVersion: report.executionImplementationVersion,
                    startedAt: report.startedAt, finishedAt: report.finishedAt, projectRoot: report.projectRoot,
                    toolchain: report.toolchain, baseline: report.baseline, ledger: makeLedger(results),
                    integrity: IntegrityChecker.check(plan: shard, ledger: makeLedger(results), baselinePassed: true),
                    interruption: RunInterruption(signal: "SIGINT", completedMutants: results.count, plannedMutants: shard.mutations.count)
                )
            }
            return report
        }
        return Merged(plan: plan, shards: shards, merged: try PlanSharding.merge(reports: reports, plan: plan), unfinished: unfinished)
    }

    @Test("A merged (sharded) report binds to the whole plan and supplies every shard's result")
    func mergedReportIsBound() throws {
        let m = try mergedFixture()
        #expect(m.shards.allSatisfy { $0.workUnitID != m.plan.workUnitID })
        #expect(m.merged.workUnitID == m.plan.workUnitID)
        for point in m.plan.mutations {
            guard case let .bound(_, result) = try InspectReportBinding.bind(report: m.merged, plan: m.plan, point: point) else {
                Issue.record("the merged report was not bound for \(point.id)")
                continue
            }
            #expect(result?.id == point.id)
            #expect(result?.outcome == .survived)
        }
    }

    @Test("A merged report with an interrupted shard binds: finished points have results, the unfinished one none")
    func interruptedMergedReportIsBound() throws {
        let m = try mergedFixture(interruptedShard: 1)
        let unfinished = try #require(m.unfinished)
        #expect(m.merged.interruption?.shardReportIndexes == [1])
        for point in m.plan.mutations {
            guard case let .bound(_, result) = try InspectReportBinding.bind(report: m.merged, plan: m.plan, point: point) else {
                Issue.record("an interrupted merged report was not bound for \(point.id)")
                continue
            }
            #expect((result == nil) == (point.id == unfinished.id), "\(point.id)")
        }
    }

    @Test("A merged report is refused against a single shard's plan, and a shard's report against the whole plan")
    func mergedAndShardReportsBindOnlyTheirOwnPlan() throws {
        let m = try mergedFixture()
        let shard = m.shards[0]
        do {
            _ = try InspectReportBinding.bind(report: m.merged, plan: shard, point: shard.mutations[0])
            Issue.record("a merged report was accepted for a shard plan")
        } catch let InspectReportBinding.Failure.planMismatch(field, _, _) {
            #expect(field == "work unit")
        }
        let shardReport = makeReport(
            plan: shard, results: shard.mutations.map { makeResult(point: $0, outcome: .survived, workUnitID: shard.workUnitID) }
        )
        do {
            _ = try InspectReportBinding.bind(report: shardReport, plan: m.plan, point: shard.mutations[0])
            Issue.record("a shard report was accepted for the whole plan")
        } catch let InspectReportBinding.Failure.planMismatch(field, _, _) {
            #expect(field == "work unit")
        }
    }
}
