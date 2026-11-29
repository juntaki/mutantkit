import Foundation
import MutationModel
import MutationPlanner
import Reporting
import Testing

/// What a shard merge does with how the shards were executed.
@Suite("Plan sharding: execution shape")
struct PlanShardingExecutionShapeTests {
    @Test("Merge carries the shards' batch execution and strategy, summed, instead of dropping them")
    func mergePreservesExecutionShape() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let a = PlanShardingTests.report(
            plan: shards[0], results: [],
            batchExecution: BatchExecutionSummary(batchCount: 2, totalConfigurations: 5, batchDurations: [1, 2]),
            executionStrategy: ExecutionStrategyReport(
                requested: .schemata, effectiveCount: 3, fallbackCount: 1, degradationReason: "x",
                fallbackReasonCounts: ["a": 1], plannerFallbackReasonCounts: ["p": 1]
            )
        )
        let b = PlanShardingTests.report(
            plan: shards[1], results: [],
            batchExecution: BatchExecutionSummary(batchCount: 1, totalConfigurations: 2, batchDurations: [4]),
            executionStrategy: ExecutionStrategyReport(
                requested: .schemata, effectiveCount: 2, fallbackCount: 0,
                fallbackReasonCounts: ["a": 2, "b": 1], plannerFallbackReasonCounts: nil
            )
        )
        let merged = try PlanSharding.merge(reports: [a, b], plan: plan)
        let batch = try #require(merged.batchExecution)
        #expect(batch.batchCount == 3)
        #expect(batch.totalConfigurations == 7)
        #expect(batch.batchDurations == [1, 2, 4])
        #expect(batch.averageConfigurationsPerBatch == 7.0 / 3.0)
        let strategy = try #require(merged.executionStrategy)
        #expect(strategy.requested == .schemata)
        #expect(strategy.effectiveCount == 5)
        #expect(strategy.fallbackCount == 1)
        #expect(strategy.degradationReason == "x")
        #expect(strategy.fallbackReasonCounts == ["a": 3, "b": 1])
        #expect(strategy.plannerFallbackReasonCounts == ["p": 1])
    }

    @Test("Merge of shards that recorded neither block records neither")
    func mergeWithoutExecutionShapeStaysNil() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let merged = try PlanSharding.merge(
            reports: shards.map { PlanShardingTests.report(plan: $0, results: []) }, plan: plan
        )
        #expect(merged.batchExecution == nil)
        #expect(merged.executionStrategy == nil)
    }

    @Test("Shards that requested different strategies are refused, naming the differing reports")
    func mergeRefusesRequestedStrategyMismatch() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 3)
        let schemata = ExecutionStrategyReport(requested: .schemata, effectiveCount: 1, fallbackCount: 0)
        let isolated = ExecutionStrategyReport(requested: .isolated, effectiveCount: 1, fallbackCount: 0)
        let a = PlanShardingTests.report(plan: shards[0], results: [], executionStrategy: schemata)
        let b = PlanShardingTests.report(plan: shards[1], results: [], executionStrategy: isolated)
        let c = PlanShardingTests.report(plan: shards[2], results: [], executionStrategy: isolated)
        #expect(throws: ShardingError.executionShapeMismatch(field: "the requested execution strategy", reportIndexes: [1, 2])) {
            _ = try PlanSharding.merge(reports: [a, b, c], plan: plan)
        }
    }

    @Test("Profile-resolved shards (hybrid next to plain isolated) merge, each block aggregating the shards that recorded it")
    func mergeAllowsProfileResolvedShapes() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let hybrid = PlanShardingTests.report(
            plan: shards[0], results: [],
            executionStrategy: ExecutionStrategyReport(requested: .schemata, effectiveCount: 4, fallbackCount: 1)
        )
        let isolated = PlanShardingTests.report(
            plan: shards[1], results: [], batchExecution: BatchExecutionSummary(batchCount: 2, totalConfigurations: 6)
        )
        let merged = try PlanSharding.merge(reports: [hybrid, isolated], plan: plan)
        #expect(merged.executionStrategy?.effectiveCount == 4)
        #expect(merged.batchExecution?.batchCount == 2)
    }

    @Test("A shard that failed its baseline or was interrupted records no blocks and does not disturb the merged ones")
    func mergeIgnoresShardsWithoutBlocks() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 3)
        let batch = BatchExecutionSummary(batchCount: 1, totalConfigurations: 2, batchDurations: [1])
        let good = PlanShardingTests.report(plan: shards[0], results: [], batchExecution: batch)
        let failedBaseline = PlanShardingTests.report(plan: shards[1], results: [], baselinePassed: false)
        let interrupted = PlanShardingTests.report(
            plan: shards[2], results: [], interruption: RunInterruption(signal: "INT", completedMutants: 0, plannedMutants: 1)
        )
        let merged = try PlanSharding.merge(reports: [good, failedBaseline, interrupted], plan: plan)
        #expect(merged.batchExecution?.batchCount == 1)
        #expect(!merged.integrity.violations.isEmpty)
    }

    @Test("Differing degradation reasons are all kept")
    func mergeJoinsDegradationReasons() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        func strategy(_ reason: String?) -> ExecutionStrategyReport {
            ExecutionStrategyReport(requested: .schemata, effectiveCount: 0, fallbackCount: 1, degradationReason: reason)
        }
        let a = PlanShardingTests.report(plan: shards[0], results: [], executionStrategy: strategy("b-reason"))
        let b = PlanShardingTests.report(plan: shards[1], results: [], executionStrategy: strategy("a-reason"))
        let merged = try PlanSharding.merge(reports: [a, b], plan: plan)
        #expect(merged.executionStrategy?.degradationReason == "a-reason; b-reason")
    }

    @Test("Stamping the run-time identity keeps batch execution, strategy and interruption")
    func runSiteStampingKeepsExecutionShape() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let interruption = RunInterruption(signal: "INT", completedMutants: 1, plannedMutants: 2)
        let source = PlanShardingTests.report(
            plan: plan, results: [],
            batchExecution: BatchExecutionSummary(batchCount: 1, totalConfigurations: 3, batchDurations: [2]),
            executionStrategy: ExecutionStrategyReport(requested: .schemata, effectiveCount: 2, fallbackCount: 1),
            interruption: interruption
        )
        let stamped = source.recordingRuntimeConfigurationHash("h")
        #expect(stamped.runtimeConfigurationHash == "h")
        #expect(stamped.batchExecution?.totalConfigurations == 3)
        #expect(stamped.executionStrategy == source.executionStrategy)
        #expect(stamped.interruption != nil)
        let archived = source.attachingEvidenceArchive(nil)
        #expect(archived.batchExecution?.batchCount == 1)
        #expect(archived.executionStrategy == source.executionStrategy)
    }

    @Test("An interrupted shard makes the merged report interrupted, naming the shard, and withholds the score")
    func mergeCarriesInterruption() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 3)
        let interruption = RunInterruption(signal: "INT", completedMutants: 0, plannedMutants: shards[1].mutations.count)
        let reports = [
            PlanShardingTests.report(plan: shards[0], results: []),
            PlanShardingTests.report(plan: shards[1], results: [], interruption: interruption),
            PlanShardingTests.report(plan: shards[2], results: [])
        ]
        let merged = try PlanSharding.merge(reports: reports, plan: plan)
        let mergedInterruption = try #require(merged.interruption)
        #expect(mergedInterruption.shardReportIndexes == [1])
        #expect(mergedInterruption.signal == "INT")
        #expect(mergedInterruption.plannedMutants == plan.mutations.count)
        #expect(mergedInterruption.cause == "INT in shard report index 1 (0-based, merge input order)")
        let restored = try JSONDecoder().decode(RunReport.self, from: JSONEncoder().encode(merged))
        #expect(restored.interruption == mergedInterruption)
    }

    @Test("A merged block recorded by only some shards says so; one recorded by all does not")
    func mergeMarksPartialExecutionCoverage() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let strategy = ExecutionStrategyReport(requested: .schemata, effectiveCount: 4, fallbackCount: 1)
        let batch = BatchExecutionSummary(batchCount: 1, totalConfigurations: 2)
        let partial = try PlanSharding.merge(reports: [
            PlanShardingTests.report(plan: shards[0], results: [], executionStrategy: strategy),
            PlanShardingTests.report(plan: shards[1], results: [], batchExecution: batch)
        ], plan: plan)
        #expect(partial.executionStrategy?.shardCoverage == ShardCoverage(recordedShards: 1, totalShards: 2))
        #expect(partial.batchExecution?.shardCoverage == ShardCoverage(recordedShards: 1, totalShards: 2))
        let full = try PlanSharding.merge(reports: [
            PlanShardingTests.report(plan: shards[0], results: [], executionStrategy: strategy),
            PlanShardingTests.report(plan: shards[1], results: [], executionStrategy: strategy)
        ], plan: plan)
        #expect(full.executionStrategy?.shardCoverage == nil)
    }

    @Test("A merged report with an interrupted shard still passes integrity recompute, and partial coverage fails qualification")
    func mergedReportConsumers() throws {
        let plan = PlanShardingMergeTests.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let interruption = RunInterruption(signal: "INT", completedMutants: 0, plannedMutants: shards[1].mutations.count)
        let strategy = ExecutionStrategyReport(requested: .schemata, effectiveCount: 4, fallbackCount: 0)
        let merged = try PlanSharding.merge(reports: [
            PlanShardingTests.report(plan: shards[0], results: [], executionStrategy: strategy),
            PlanShardingTests.report(plan: shards[1], results: [], interruption: interruption)
        ], plan: plan)
        let recompute = ReportReverifier.reverify(report: merged, plan: plan).checks.first { $0.name == "integrity.recompute" }
        #expect(recompute?.status == .pass)
        let problems = SchemataQualification().violations(in: merged)
        #expect(problems.contains { $0.contains("only 1 of 2 merged shards") })
        let summary = PerformanceSummary(
            report: PlanShardingTests.report(
                plan: plan, results: [],
                batchExecution: BatchExecutionSummary(
                    batchCount: 1, totalConfigurations: 2, batchDurations: [1],
                    shardCoverage: ShardCoverage(recordedShards: 1, totalShards: 2)
                )
            )
        )
        #expect(summary.mutantTestSeconds == nil)
        #expect(summary.batchCount == nil)
    }
}
