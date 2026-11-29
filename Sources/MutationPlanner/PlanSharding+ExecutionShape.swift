import MutationModel

extension PlanSharding {
    /// What a merged report records about how its shards were executed.
    struct MergedExecutionShape {
        let batch: BatchExecutionSummary?
        let strategy: ExecutionStrategyReport?
    }

    /// Carries each shard's `batchExecution` / `executionStrategy` into the
    /// merged report instead of dropping them. Shards of one configuration
    /// may legitimately record different shapes: under an execution profile
    /// each shard resolves its strategy from its own plan, so one shard can
    /// run hybrid (a strategy block, no batch block) while another runs
    /// isolated (a batch block, no strategy block). Absence is therefore not
    /// disagreement; each merged block aggregates only the shards that
    /// recorded it (a merged strategy's counts do not cover shards that ran
    /// plain isolated). A merged block missing from some shards carries a
    /// `ShardCoverage`, so it is never read as covering the whole run. What cannot be reconciled is two shards recording
    /// different *requested* strategies, which is refused. Counts, histograms
    /// and durations are per-shard facts and are summed; differing degradation
    /// reasons are joined, sorted, with "; ".
    static func mergedExecutionShape(of reports: [RunReport]) throws -> MergedExecutionShape {
        let recorded = reports.indices.filter { reports[$0].executionStrategy != nil }
        if let anchor = recorded.first {
            let requested = reports[anchor].executionStrategy?.requested
            let differing = recorded.dropFirst().filter { reports[$0].executionStrategy?.requested != requested }
            if !differing.isEmpty {
                throw ShardingError.executionShapeMismatch(field: "the requested execution strategy", reportIndexes: Array(differing))
            }
        }

        func coverage(_ recorded: Int) -> ShardCoverage? {
            recorded < reports.count ? ShardCoverage(recordedShards: recorded, totalShards: reports.count) : nil
        }

        let batches = reports.compactMap(\.batchExecution)
        let batch = batches.isEmpty ? nil : BatchExecutionSummary(
            batchCount: batches.reduce(0) { $0 + $1.batchCount },
            totalConfigurations: batches.reduce(0) { $0 + $1.totalConfigurations },
            batchDurations: batches.flatMap(\.batchDurations),
            shardCoverage: coverage(batches.count)
        )

        let strategies = reports.compactMap(\.executionStrategy)
        guard let requested = strategies.first?.requested else { return MergedExecutionShape(batch: batch, strategy: nil) }
        let reasons = Set(strategies.compactMap(\.degradationReason)).sorted()
        return MergedExecutionShape(
            batch: batch,
            strategy: ExecutionStrategyReport(
                requested: requested,
                effectiveCount: strategies.reduce(0) { $0 + $1.effectiveCount },
                fallbackCount: strategies.reduce(0) { $0 + $1.fallbackCount },
                degradationReason: reasons.isEmpty ? nil : reasons.joined(separator: "; "),
                fallbackReasonCounts: sumHistograms(strategies.map(\.fallbackReasonCounts)),
                plannerFallbackReasonCounts: sumHistograms(strategies.map(\.plannerFallbackReasonCounts)),
                shardCoverage: coverage(strategies.count)
            )
        )
    }

    /// `nil` only when no shard recorded a histogram, keeping "none ran"
    /// distinct from "ran, nothing fell back".
    private static func sumHistograms(_ histograms: [[String: Int]?]) -> [String: Int]? {
        let present = histograms.compactMap { $0 }
        guard !present.isEmpty else { return nil }
        return present.reduce(into: [:]) { total, next in total.merge(next, uniquingKeysWith: +) }
    }
}
