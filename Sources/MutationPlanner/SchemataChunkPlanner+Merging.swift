import Foundation
import MutationModel
import SwiftCoreOperators
import SwiftFrontend

/// One lowerer's share of a merged batch, lowered on its own.
struct PerLowererResult {
    let points: [MutationPoint]
    let program: SchemataProgram?
    let error: (any Error)?
}

/// Lowering several lowerers' points into one program, and the per-lowerer shape it falls back to.
extension SchemataChunkPlanner {
    /// The group key of every lowerer that can share a program with the others of its runtime ABI.
    static let mergedGroupPrefix = "merged.abi"

    static func mergedGroupID(of lowerer: any SchemataLowerer) -> String {
        lowerer is any SchemataMergeableLowerer
            ? "\(mergedGroupPrefix)\(lowerer.descriptor.runtimeABIVersion)" : lowerer.descriptor.lowererID
    }

    /// One chunk's program. A group of one lowerer is lowered by that lowerer, exactly as ever. A merged group's
    /// batch that holds the points of a single lowerer is that lowerer's own chunk (same ID, same program); one
    /// that holds several is lowered into one program, which can fall back to the per-lowerer programs.
    static func lowerBatch(
        _ batch: [MutationPoint], key: GroupKey, classified: Classification,
        filesByTarget: [SchemataTargetInfo: [String]], sources: [String: Data]
    ) throws -> [SchemataProgram] {
        guard key.lowererID.hasPrefix(mergedGroupPrefix) else {
            return [try lower(
                batch: batch, key: key, declaredUnits: classified.declaredUnits(for: key),
                lowerer: classified.lowererByID[key.lowererID]!,
                filesByTarget: filesByTarget, sources: sources
            )]
        }
        let lowerers = distinctLowerers(of: batch, classified: classified)
        guard lowerers.count > 1 else {
            return try perLowererPrograms(batch, key: key, classified: classified, filesByTarget: filesByTarget, sources: sources)
        }
        let mergeable = lowerers.compactMap { $0 as? any SchemataMergeableLowerer }
        guard mergeable.count == lowerers.count else {
            return try perLowererPrograms(batch, key: key, classified: classified, filesByTarget: filesByTarget, sources: sources)
        }
        let chunk = SchemataChunk(
            chunkID: deriveChunkID(key: key, points: batch), points: batch, projectIdentity: key.projectIdentity,
            target: key.target, module: key.module, product: key.product,
            declaredUnits: classified.declaredUnits(for: key)
        )
        let program = try SchemataMergedLowering.lower(
            chunk, lowerers: mergeable, sources: try chunkSources(key: key, filesByTarget: filesByTarget, sources: sources)
        )
        return [SchemataProgram(
            chunkID: program.chunkID, sourceEmbeddingID: program.sourceEmbeddingID, loweredSources: program.loweredSources,
            entries: program.entries,
            perLowererPrograms: {
                try perLowererPrograms(batch, key: key, classified: classified, filesByTarget: filesByTarget, sources: sources)
            }
        )]
    }

    static func distinctLowerers(of batch: [MutationPoint], classified: Classification) -> [any SchemataLowerer] {
        var byID: [String: any SchemataLowerer] = [:]
        for point in batch {
            if let lowerer = classified.lowererByOperatorID[point.operatorID] { byID[lowerer.descriptor.lowererID] = lowerer }
        }
        return byID.keys.sorted().map { byID[$0]! }
    }

    /// The batch lowered one lowerer to a program, each with the chunk ID and program it has always had; a lowerer
    /// that cannot lower its own points has no program and says why.
    static func perLowererResults(
        _ batch: [MutationPoint], key: GroupKey, classified: Classification,
        filesByTarget: [SchemataTargetInfo: [String]], sources: [String: Data]
    ) -> [PerLowererResult] {
        distinctLowerers(of: batch, classified: classified).map { lowerer in
            let lowererID = lowerer.descriptor.lowererID
            let points = batch.filter { classified.lowererByOperatorID[$0.operatorID]?.descriptor.lowererID == lowererID }
            let ownKey = GroupKey(
                lowererID: lowererID, projectIdentity: key.projectIdentity, target: key.target, module: key.module,
                product: key.product
            )
            do {
                let program = try lower(
                    batch: points, key: ownKey, declaredUnits: classified.declaredUnits(for: key), lowerer: lowerer,
                    filesByTarget: filesByTarget, sources: sources
                )
                return PerLowererResult(points: points, program: program, error: nil)
            } catch {
                return PerLowererResult(points: points, program: nil, error: error)
            }
        }
    }

    /// `perLowererResults`, all or nothing: what a merged program falls back to at run time, where a lowerer
    /// without a program would leave its mutations with no outcome.
    static func perLowererPrograms(
        _ batch: [MutationPoint], key: GroupKey, classified: Classification,
        filesByTarget: [SchemataTargetInfo: [String]], sources: [String: Data]
    ) throws -> [SchemataProgram] {
        try perLowererResults(batch, key: key, classified: classified, filesByTarget: filesByTarget, sources: sources).map {
            guard let program = $0.program else { throw $0.error ?? SchemataChunkPlanningError.invalidMaxChunkSize(0) }
            return program
        }
    }

    static func chunkSources(
        key: GroupKey, filesByTarget: [SchemataTargetInfo: [String]], sources: [String: Data]
    ) throws -> [SchemataSourceFile] {
        let targetKey = SchemataTargetInfo(
            projectIdentity: key.projectIdentity, target: key.target, module: key.module, product: key.product
        )
        return try (filesByTarget[targetKey] ?? []).map { file in
            guard let data = sources[file] else { throw SchemataChunkPlanningError.missingSource(file: file) }
            return SchemataSourceFile(relativePath: file, contents: String(decoding: data, as: UTF8.self))
        }
    }

    /// One batch's programs, or the isolated-fallback entries of the points that could not be lowered.
    ///
    /// `analyze()` cleared every point in `batch` individually, but `lower()` can still fail for the batch as a
    /// whole — a genuine structural conflict `analyze()` cannot see in isolation (an unexpected overlap after
    /// wave-splitting, a namespace derivation failure, or any other lowerer-internal error). That is recorded as an
    /// isolated-fallback violation scoped to *this batch's* points only: every other batch, wave and group still
    /// gets its real chance at schemata embedding. A merged batch that cannot be lowered as one falls back to what
    /// each lowerer can lower alone, so only a lowerer that cannot lower its own points loses them.
    static func lowerWithFallbacks(
        _ batch: [MutationPoint], key: GroupKey, classified: Classification,
        filesByTarget: [SchemataTargetInfo: [String]], sources: [String: Data], info: SchemataTargetInfo
    ) -> (programs: [SchemataProgram], fallbackEntries: [SchemataPlanEntry]) {
        func fallbacks(_ points: [MutationPoint], _ error: any Error) -> [SchemataPlanEntry] {
            points.map {
                fallbackEntry(point: $0, info: info, reason: .structuralConflict(reason: "batch failed to lower: \(error)"))
            }
        }
        do {
            return (try lowerBatch(batch, key: key, classified: classified, filesByTarget: filesByTarget, sources: sources), [])
        } catch where key.lowererID.hasPrefix(mergedGroupPrefix) {
            let results = perLowererResults(batch, key: key, classified: classified, filesByTarget: filesByTarget, sources: sources)
            return (
                results.compactMap(\.program),
                results.filter { $0.program == nil }.flatMap { fallbacks($0.points, $0.error ?? SchemataLoweringError.emptyChunk) }
            )
        } catch {
            return ([], fallbacks(batch, error))
        }
    }
}
