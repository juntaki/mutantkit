import MutationModel
import SwiftFrontend

// Foundation is needed off Darwin only.
#if !canImport(Darwin)
    import Foundation
#endif

extension HybridExecutionEngine {
    /// Serves what an earlier run stored for this tree, once this run's baseline is green (as the isolated runner
    /// does), and returns the hits with the programs left to run: a hit's entries leave them, so a chunk whose
    /// entries all hit is never built. Entries stored by this run are discarded if it aborts.
    static func serveCachedResults(
        _ context: Context, classification: SchemataClassification,
        sharedBaseline: SharedBaselineEstablisher.Outcome, monitor: RunContainmentMonitor
    ) async -> (hits: [MutationResult], programs: [SchemataProgram]) {
        monitor.discardOnAbort(checkpoints: nil, resultCache: context.resultCache)
        guard case .established = sharedBaseline else { return ([], classification.programs) }
        let hits = await cachedSchemataResults(context, embeddedIDs: classification.embeddedIDs)
        let hitIDs = Set(hits.map(\.id))
        return (hits, classification.programs.compactMap { $0.withoutMutations(hitIDs) })
    }

    /// The embedded mutants whose verdicts an earlier run already stored for this exact tree, re-verified and
    /// re-anchored to this plan (`MutationResultCache.load`), each marked `crossRunCache`.
    static func cachedSchemataResults(_ context: Context, embeddedIDs: Set<MutationID>) async -> [MutationResult] {
        guard let cache = context.resultCache, let digest = context.resultCacheDigest else { return [] }
        var hits: [MutationResult] = []
        for point in context.plan.mutations where embeddedIDs.contains(point.id) {
            if let hit = await cache.load(
                MutationResultCache.Key(mutationID: point.id, contextDigest: digest),
                point: point, planID: context.plan.planID, workUnitID: context.plan.workUnitID
            ) {
                hits.append(hit)
            }
        }
        return hits
    }
}

extension SchemataProgram {
    /// This program without the entries of `mutationIDs`, or `nil` once it has nothing left to run. The lowered
    /// sources are unchanged: a dropped mutation stays in them, switched off like every mutation not selected.
    func withoutMutations(_ mutationIDs: Set<MutationID>) -> SchemataProgram? {
        guard !mutationIDs.isEmpty else { return self }
        let kept = entries.filter { !mutationIDs.contains($0.mutationID) }
        guard kept.contains(where: \.isEmbedded) else { return nil }
        let narrowed: (@Sendable () throws -> [SchemataProgram])?
        if let original = perLowererPrograms {
            narrowed = { @Sendable () throws -> [SchemataProgram] in
                try original().compactMap { $0.withoutMutations(mutationIDs) }
            }
        } else {
            narrowed = nil
        }
        return SchemataProgram(
            chunkID: chunkID, sourceEmbeddingID: sourceEmbeddingID, loweredSources: loweredSources, entries: kept,
            perLowererPrograms: narrowed
        )
    }
}
