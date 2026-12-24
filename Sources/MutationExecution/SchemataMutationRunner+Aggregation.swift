import MutationModel
import SwiftFrontend

/// Cross-chunk bookkeeping and per-target aggregation for `SchemataMutationRunner`.
extension SchemataMutationRunner {
    /// One task-group child's whole lifecycle: run the chunk with a live
    /// reference to the ledger (never a value snapshotted up front), record
    /// what it returned once it fully has, return. Never called for more than one chunk
    /// concurrently from the same `Task` — `run()`'s `TaskGroup` is what
    /// bounds how many of these run at once (`workers`).
    func runChunkTracked(
        _ program: SchemataProgram, context: ChunkRunContext
    ) async -> ChunkTaskOutcome {
        var chunkContext = context
        let chunkProgress = ChunkProgress(reporter: progress, expected: program.entries.filter(\.isEmbedded).count)
        chunkContext.chunkProgress = chunkProgress
        let chunkResult = await runChunk(
            program, context: chunkContext
        )
        await chunkProgress.topUp()
        // A cancelled chunk's own return is termination artifacts and need not have reported every placement: only
        // what settled before the cancel is kept, and the chunk-level events are not.
        if Task.isCancelled {
            await context.ledger.recordRetained(await chunkProgress.retained, from: program)
            return ChunkTaskOutcome(buildFailureEvents: [], infrastructureFallbackEvents: [])
        }
        await context.ledger.record(chunkResult.outcomes, from: program)
        return ChunkTaskOutcome(
            buildFailureEvents: chunkResult.buildFailureEvents,
            infrastructureFallbackEvents: chunkResult.infrastructureFallbackEvents
        )
    }

    /// The total `progress` counts toward: every embedded entry across `programs`.
    public static func embeddedEntryCount(programs: [SchemataProgram]) -> Int {
        programs.reduce(0) { $0 + $1.entries.filter(\.isEmbedded).count }
    }

    /// A mutation embedded into more than one target (see
    /// `SchemataChunkPlanner.classify`) runs — and is verified — once per
    /// target, independently, since each is a genuinely separate build.
    /// Folds one mutation's records into one `MultiTargetVerdict`,
    /// preserving every target's evidence.
    static func group(_ records: [TargetRecord]) throws -> GroupedMutation {
        guard let first = records.first else { throw MultiTargetVerdict.ValidationError.empty }
        let verdict = try MultiTargetVerdict(
            mutationRef: first.record.mutationRef,
            perTarget: records.map { TargetVerdict(targetIdentity: $0.targetIdentity, record: $0.record) }
        )
        return GroupedMutation(verdict: verdict, perTarget: records)
    }

    /// The multi-target aggregation policy's routing half (`MultiTargetVerdict.currentAggregationPolicyVersion`):
    /// a MutationID whose placements include no kill and at least one that cannot be scored is removed here and
    /// sent to isolated mode as a whole, with reason `.multiTargetUnscorablePlacement`, exactly like a
    /// placement-level fallback. Everything else is returned unchanged.
    static func divertUnscorableMultiTarget(
        _ grouped: [GroupedMutation], into fallbackReasons: inout [MutationID: SchemataFallbackReason]
    ) -> [GroupedMutation] {
        grouped.filter { mutation in
            guard mutation.verdict.requiresIsolatedFallback else { return true }
            fallbackReasons[mutation.verdict.mutationRef.mutationID] = .multiTargetUnscorablePlacement
            return false
        }
    }

    /// Projects a mutation's aggregate outcome into a single
    /// `MutationResult` for display, from the record of the lowest target
    /// identity whose own outcome is `aggregateOutcome`.
    static func projectAggregate(
        _ grouped: GroupedMutation, points: [MutationID: MutationPoint], planID: String, workUnitID: String
    ) throws -> MutationResult {
        let verdict = grouped.verdict
        // `perTarget` is in target-identity order (`PlacementLedger.settlement`).
        guard let winner = grouped.perTarget.first(where: { $0.record.outcome == verdict.aggregateOutcome }),
              let point = points[verdict.mutationRef.mutationID]
        else { throw ProjectionError(mutationID: verdict.mutationRef.mutationID) }
        return try MutationResult.projected(
            from: winner.record, point: point, planID: planID, workUnitID: workUnitID,
            durationSeconds: winner.durationSeconds, testDurationSeconds: winner.testDurationSeconds
        )
    }

    /// Stores each scored mutation that has one planned placement and its raw observations, the shape the
    /// isolated runner stores; `MutationResultCache.store` applies the same allow-list. A mutation embedded
    /// into several targets is not stored: its verdict aggregates placements no single observation set describes.
    ///
    /// A chunk that saw a verified timeout, or whose entries the hang budget routed to isolated mode, stores
    /// nothing. The budget counts verified timeouts per chunk, so a later run that served some of that chunk's
    /// entries from the cache would count fewer and could route the rest differently than a cold run does.
    /// Every chunk that is stored has none, so removing its hits changes no count and no routing.
    func storeInResultCache(
        _ grouped: [GroupedMutation], results: [MutationResult], fallbacks: [MutationID: SchemataFallbackReason]
    ) async {
        guard let resultCache, let resultCacheDigest else { return }
        var placements: [MutationID: Int] = [:]
        var chunkOf: [MutationID: String] = [:]
        for program in programs {
            for entry in program.entries where entry.isEmbedded {
                placements[entry.mutationID, default: 0] += 1
                chunkOf[entry.mutationID] = program.chunkID
            }
        }
        let timeoutIDs = grouped.filter { $0.perTarget.contains { $0.record.outcome == .verifiedTimeout } }
            .map { $0.verdict.mutationRef.mutationID }
        let overflowIDs = fallbacks.filter { $0.value == .hangBudgetExceeded }.map(\.key)
        let unstableChunks = Set((timeoutIDs + overflowIDs).compactMap { chunkOf[$0] })
        for (mutation, result) in zip(grouped, results) {
            let id = mutation.verdict.mutationRef.mutationID
            guard placements[id] == 1, mutation.perTarget.count == 1, let record = mutation.perTarget.first,
                  let observations = record.observations, let chunk = chunkOf[id], !unstableChunks.contains(chunk)
            else { continue }
            await resultCache.store(
                observations, durationSeconds: result.durationSeconds, buildDurationSeconds: result.buildDurationSeconds,
                testDurationSeconds: result.testDurationSeconds, confirmationDurationSeconds: result.confirmationDurationSeconds,
                for: MutationResultCache.Key(mutationID: id, contextDigest: resultCacheDigest)
            )
        }
    }
}
