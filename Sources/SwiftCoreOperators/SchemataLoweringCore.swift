import Foundation
import MutationModel
import SwiftFrontend
import SwiftSyntax

/// What one mutation point rewrites: the byte range replaced in the original
/// source, and the two expression texts the selector picks between. The
/// shared core renders `(isActive(...) ? mutated : original)`, so any
/// parenthesization of either branch is the lowerer's own decision.
struct SchemataPointRewrite {
    let range: ByteRange
    let mutated: String
    let original: String

    /// `lhs op' rhs` / `lhs op rhs` over the whole infix expression, operands
    /// applied verbatim on each branch with no intermediate binding. Swift's
    /// `?:` only evaluates its selected branch, so each operand is evaluated
    /// exactly once at runtime despite appearing twice in the source text, and
    /// the compiler's own overload resolution and contextual typing apply
    /// unmodified (a shared generic binding breaks heterogeneous comparisons
    /// such as `Int >= UInt32`). `resolved` is the infix re-resolved fresh at
    /// splice time, never trusted from `analyze`'s own earlier call.
    static func infix(
        _ point: MutationPoint,
        resolved: (infix: InfixOperatorExprSyntax, operatorNode: Syntax)?
    ) throws -> SchemataPointRewrite {
        guard let resolved else {
            throw SchemataLoweringError.anchorRejected(
                mutationID: point.id,
                diagnosis: "no InfixOperatorExprSyntax resolved at splice time"
            )
        }
        let lhsText = resolved.infix.leftOperand.trimmedDescription
        let rhsText = resolved.infix.rightOperand.trimmedDescription
        return SchemataPointRewrite(
            range: ByteRange(
                start: resolved.infix.positionAfterSkippingLeadingTrivia.utf8Offset,
                end: resolved.infix.endPositionBeforeTrailingTrivia.utf8Offset
            ),
            mutated: "(\(lhsText) \(point.replacementText) \(rhsText))",
            original: "(\(lhsText) \(point.originalText) \(rhsText))"
        )
    }

    /// `point.utf8Range` replaced by the point's own texts, each wrapped in
    /// parentheses so a lower-precedence expression cannot re-associate with
    /// the surrounding ternary.
    static func parenthesized(_ point: MutationPoint) -> SchemataPointRewrite {
        SchemataPointRewrite(
            range: point.utf8Range, mutated: "(\(point.replacementText))", original: "(\(point.originalText))"
        )
    }

    /// `point.utf8Range` replaced by the point's own texts verbatim (a
    /// literal or a single token, which cannot re-associate).
    static func verbatim(_ point: MutationPoint) -> SchemataPointRewrite {
        SchemataPointRewrite(range: point.utf8Range, mutated: point.replacementText, original: point.originalText)
    }
}

/// A schemata lowerer whose only operator-specific parts are its identity
/// and the per-point rewrite; everything else (chunk validation, selector
/// token assignment, anchor verification, splicing, plan entries, invariants,
/// the chunk-level source-embedding digest and the per-file preambles) is
/// `SchemataLoweringCore.lower`. A lowerer's `lower(_:sources:)` must be
/// exactly `try SchemataLoweringCore.lower(self, chunk, sources: sources)`.
protocol CoreSchemataLowerer: SchemataMergeableLowerer {
    static var lowererID: String { get }
    static var lowererVersion: Int { get }
    static var runtimeABIVersion: Int { get }
    /// The only operator ID this lowerer accepts in a chunk.
    static var loweredOperatorID: String { get }

    /// The rewrite for one point, against the file's original source.
    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite
}

/// What the shared core needs to know about one lowerer, with the lowerer itself erased: a chunk may embed the
/// points of several lowerers into one build (`SchemataMergedLowering`), so the core cannot be generic over a
/// single lowerer type.
public struct SchemataLowererBinding: Sendable {
    let lowererID: String
    let lowererVersion: Int
    let runtimeABIVersion: Int
    let operatorID: String
    let rewrite: @Sendable (MutationPoint, Data) throws -> SchemataPointRewrite
}

/// A lowerer whose points can share one lowered program with other mergeable lowerers' points: its whole
/// lowering is the shared core's, parameterised by this binding.
/// Effectively closed: a `SchemataLowererBinding` can only be made by this module's own `CoreSchemataLowerer`s.
public protocol SchemataMergeableLowerer: SchemataLowerer {
    var mergeBinding: SchemataLowererBinding { get }
}

extension CoreSchemataLowerer {
    public var mergeBinding: SchemataLowererBinding {
        SchemataLowererBinding(
            lowererID: Self.lowererID, lowererVersion: Self.lowererVersion, runtimeABIVersion: Self.runtimeABIVersion,
            operatorID: Self.loweredOperatorID, rewrite: { point, source in try Self.rewrite(point, in: source) }
        )
    }
}

/// Lowers one chunk whose points belong to several mergeable lowerers into a single program: one build instead of
/// one per lowerer. Every point is rewritten by its own lowerer and keeps that lowerer's identity in its plan
/// entry and in its compilation unit; only the build, the selector namespace and the embedding ID are shared.
public enum SchemataMergedLowering {
    /// `lowerers` must be distinct, share one runtime ABI, and between them accept every operator in `chunk`.
    public static func lower(
        _ chunk: SchemataChunk, lowerers: [any SchemataMergeableLowerer], sources: [SchemataSourceFile]
    ) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(bindings: lowerers.map(\.mergeBinding), chunk, sources: sources)
    }
}

enum SchemataLoweringCore {
    /// Names the shape of the generated descriptor declarations; part of `sourceEmbeddingID` so a build made from an
    /// older shape is never taken for one of this shape. Bump it when the generated text around a call site changes.
    /// The set of declared units is deliberately not part of the ID: a unit with an empty literal is never
    /// referenced, so two builds that differ only in those declarations behave identically.
    private static let descriptorShape = "descriptor.fixed-decl.v1"

    /// One file's identity for one lowerer's points — computed upfront, before
    /// any splicing, since (unlike the chunk-level `sourceEmbeddingID`)
    /// `CompilationUnitID.derive` depends only on project/target/module/path/
    /// lowerer identity, never on generated content. A file holding the points
    /// of several lowerers has one unit per lowerer: the unit is the grain the
    /// build receipt and the runtime transcript identify, and it is derived per
    /// plan entry from that entry's own lowerer.
    private struct FileUnit {
        let path: String
        let compilationUnitID: CompilationUnitID
        var suffix: String { String(compilationUnitID.rawValue.prefix(12)) }
    }

    /// One file's pass-1 splice result — its own descriptor identities
    /// alongside the spliced (preamble-free) content and entries, so pass 2
    /// never recomputes a unit (and risks it drifting from what the call
    /// sites in `content` reference).
    private struct SplicedFile {
        let content: String
        let entries: [SchemataPlanEntry]
        let units: [FileUnit]
    }

    static func lower(
        _ lowerer: some CoreSchemataLowerer, _ chunk: SchemataChunk, sources: [SchemataSourceFile]
    ) throws -> SchemataProgram {
        try lower(bindings: [lowerer.mergeBinding], chunk, sources: sources)
    }

    static func lower(
        bindings: [SchemataLowererBinding], _ chunk: SchemataChunk, sources: [SchemataSourceFile]
    ) throws -> SchemataProgram {
        let bindingByOperator = try validatedBindings(bindings)
        let indexedPointsByFile = try validateAndAssignTokens(bindingByOperator, chunk, sources: sources)
        // Deterministic across every sibling chunk of the same target, since
        // `sources` is always that target's *full* file set — see
        // `BoolLiteralSchemataLowerer.sharedDeclarationPreamble`.
        guard let declarationFilePath = sources.map(\.relativePath).min() else {
            throw SchemataLoweringError.emptyChunk
        }

        // Pass 1: splice every file's mutations with no preamble text yet —
        // call sites reference their own unit's descriptor variable by name
        // (via `FileUnit.suffix`, known upfront), and the chunk-level
        // `sourceEmbeddingID` computed right after must describe the mutation
        // content itself, never a hash that would include its own literal.
        var splicedByFile: [String: SplicedFile] = [:]
        for source in sources {
            guard let filePoints = indexedPointsByFile[source.relativePath], !filePoints.isEmpty else { continue }
            var unitByLowerer: [String: FileUnit] = [:]
            for (point, _) in filePoints {
                let binding = bindingByOperator[point.operatorID]!
                if unitByLowerer[binding.lowererID] == nil {
                    unitByLowerer[binding.lowererID] = FileUnit(
                        path: source.relativePath,
                        compilationUnitID: CompilationUnitID.derive(
                            projectIdentity: chunk.projectIdentity, target: chunk.target, module: chunk.module,
                            sourcePath: source.relativePath, lowererID: binding.lowererID, lowererVersion: binding.lowererVersion
                        )
                    )
                }
            }
            let (content, entries) = try splice(
                bindingByOperator, source, filePoints: filePoints, chunk: chunk, unitByLowerer: unitByLowerer
            )
            splicedByFile[source.relativePath] = SplicedFile(
                content: content, entries: entries, units: unitByLowerer.values.sorted { $0.suffix < $1.suffix }
            )
        }

        let allEntries = splicedByFile.values.flatMap(\.entries)
        assertInvariants(entries: allEntries, chunk: chunk)

        let sourceEmbeddingID = deriveSourceEmbeddingID(
            bindings, chunk: chunk,
            splicedContents: sources.map { ($0.relativePath, splicedByFile[$0.relativePath]?.content ?? $0.contents) },
            entries: allEntries
        )

        // Pass 2: assemble each file's final content — shared declarations
        // (exactly one file), then one descriptor declaration for every unit
        // of the target's plan-wide set (declared units plus this chunk's
        // own), then the spliced body. A unit this chunk embeds no point of
        // gets an empty embedding literal: nothing references its descriptor,
        // and registering it would fail closed anyway. Everything but that
        // literal is the same text in every sibling chunk.
        let declaredUnitsByFile = try declaredUnits(chunk, splicedByFile: splicedByFile, sources: sources)
        var loweredSources: [SchemataSourceFile] = []
        var finalEntries: [SchemataPlanEntry] = []
        for source in sources {
            let spliced = splicedByFile[source.relativePath]
            var preamble = ""
            if source.relativePath == declarationFilePath {
                preamble += BoolLiteralSchemataLowerer.sharedDeclarationPreamble
            }
            let embeddedSuffixes = Set((spliced?.units ?? []).map(\.suffix))
            for unit in declaredUnitsByFile[source.relativePath] ?? [] {
                preamble += BoolLiteralSchemataLowerer.descriptorPreamble(
                    suffix: unit.suffix, sourceEmbeddingID: embeddedSuffixes.contains(unit.suffix) ? sourceEmbeddingID : "",
                    compilationUnitID: unit.compilationUnitID.rawValue
                )
            }
            let body = spliced?.content ?? source.contents
            let content = preamble.isEmpty ? body : preamble + body
            loweredSources.append(
                SchemataSourceFile(
                    relativePath: source.relativePath, contents: content,
                    prependedLineCount: preamble.count { $0 == "\n" }
                )
            )
            if let spliced {
                finalEntries.append(contentsOf: spliced.entries.map { $0.withSourceEmbeddingID(sourceEmbeddingID) })
            }
        }

        return SchemataProgram(
            chunkID: chunk.chunkID, sourceEmbeddingID: sourceEmbeddingID, loweredSources: loweredSources, entries: finalEntries
        )
    }

    /// Every unit to declare, by file: the chunk's plan-wide `declaredUnits` and the units its own points were
    /// spliced against, sorted by suffix so the text is the same whichever chunk it is lowered for.
    private static func declaredUnits(
        _ chunk: SchemataChunk, splicedByFile: [String: SplicedFile], sources: [SchemataSourceFile]
    ) throws -> [String: [FileUnit]] {
        let sourcePaths = Set(sources.map(\.relativePath))
        var bySuffixByFile: [String: [String: FileUnit]] = [:]
        for declared in chunk.declaredUnits {
            guard sourcePaths.contains(declared.path) else { throw SchemataLoweringError.missingSource(file: declared.path) }
            let unit = FileUnit(
                path: declared.path,
                compilationUnitID: CompilationUnitID.derive(
                    projectIdentity: chunk.projectIdentity, target: chunk.target, module: chunk.module,
                    sourcePath: declared.path, lowererID: declared.lowererID, lowererVersion: declared.lowererVersion
                )
            )
            bySuffixByFile[declared.path, default: [:]][unit.suffix] = unit
        }
        for (path, spliced) in splicedByFile {
            for unit in spliced.units { bySuffixByFile[path, default: [:]][unit.suffix] = unit }
        }
        return bySuffixByFile.mapValues { $0.values.sorted { $0.suffix < $1.suffix } }
    }

    /// The operator each binding accepts, refusing a chunk that cannot be lowered as one program: no lowerer, two
    /// lowerers claiming one operator or one lowerer ID, or lowerers that do not share a runtime ABI.
    private static func validatedBindings(_ bindings: [SchemataLowererBinding]) throws -> [String: SchemataLowererBinding] {
        guard !bindings.isEmpty else { throw SchemataLoweringError.emptyChunk }
        guard Set(bindings.map(\.runtimeABIVersion)).count == 1 else {
            throw SchemataLoweringError.mixedRuntimeABI(bindings.map(\.lowererID))
        }
        guard Set(bindings.map(\.lowererID)).count == bindings.count else {
            throw SchemataLoweringError.duplicateLowerer(bindings.map(\.lowererID))
        }
        var byOperator: [String: SchemataLowererBinding] = [:]
        for binding in bindings {
            guard byOperator.updateValue(binding, forKey: binding.operatorID) == nil else {
                throw SchemataLoweringError.duplicateLowerer(bindings.map(\.lowererID))
            }
        }
        return byOperator
    }

    private static func validateAndAssignTokens(
        _ bindingByOperator: [String: SchemataLowererBinding], _ chunk: SchemataChunk, sources: [SchemataSourceFile]
    ) throws -> [String: [(point: MutationPoint, token: SchemataSelectorToken)]] {
        guard !chunk.points.isEmpty else { throw SchemataLoweringError.emptyChunk }
        guard chunk.points.count < UInt32.max else {
            throw SchemataLoweringError.tooManyMutations(count: chunk.points.count)
        }
        for point in chunk.points where bindingByOperator[point.operatorID] == nil {
            throw SchemataLoweringError.unsupportedOperator(operatorID: point.operatorID)
        }

        var seenMutationIDs: Set<MutationID> = []
        for point in chunk.points {
            guard seenMutationIDs.insert(point.id).inserted else {
                throw SchemataLoweringError.duplicateMutationID(point.id)
            }
        }

        var seenSourcePaths: Set<String> = []
        for source in sources {
            guard seenSourcePaths.insert(source.relativePath).inserted else {
                throw SchemataLoweringError.duplicateSourcePath(source.relativePath)
            }
        }

        // Dense, deterministic per-chunk local indices — 1-based, `0` reserved
        // as `SchemataSelectorToken`'s inactive sentinel — sorted by
        // `MutationID` so two independently-produced lowerings of the same
        // chunk assign identical tokens regardless of discovery or chunking
        // order. Carried alongside each point from here on (never re-looked-up
        // by ID), so there is no dictionary-miss case to silently paper over.
        let indexedPoints = chunk.points.sorted { $0.id < $1.id }.enumerated()
            .map { (point: $1, token: SchemataSelectorToken(namespace: chunk.namespace, localIndex: UInt32($0 + 1))) }
        let indexedPointsByFile = Dictionary(grouping: indexedPoints, by: { $0.point.file })

        for (file, filePoints) in indexedPointsByFile {
            guard sources.contains(where: { $0.relativePath == file }) else {
                throw SchemataLoweringError.missingSource(file: file)
            }
            if let (first, second) = firstOverlap(among: filePoints.map(\.point.utf8Range), ids: filePoints.map(\.point.id)) {
                throw SchemataLoweringError.overlappingRewriteEnvelopes(file: file, first: first, second: second)
            }
        }

        return indexedPointsByFile
    }

    /// Splices one file's mutations. Each point's anchor is verified, then
    /// its own lowerer's `rewrite` is asked for the range actually rewritten
    /// (which may be wider than `point.utf8Range`, e.g. the whole infix
    /// expression) — the rewritten ranges, across every lowerer's points,
    /// must not overlap either.
    private static func splice(
        _ bindingByOperator: [String: SchemataLowererBinding], _ source: SchemataSourceFile,
        filePoints: [(point: MutationPoint, token: SchemataSelectorToken)],
        chunk: SchemataChunk, unitByLowerer: [String: FileUnit]
    ) throws -> (content: String, entries: [SchemataPlanEntry]) {
        let originalData = Data(source.contents.utf8)

        var rewriteByPoint: [MutationID: SchemataPointRewrite] = [:]
        for (point, _) in filePoints {
            let verification = SourceAnchorVerifier.verify(point, against: originalData, depth: .full)
            guard verification.isValid else {
                throw SchemataLoweringError.anchorRejected(mutationID: point.id, diagnosis: verification.diagnosis)
            }
            rewriteByPoint[point.id] = try bindingByOperator[point.operatorID]!.rewrite(point, originalData)
        }

        if let (first, second) = firstOverlap(
            among: filePoints.map { rewriteByPoint[$0.point.id]!.range }, ids: filePoints.map(\.point.id)
        ) {
            throw SchemataLoweringError.overlappingRewriteEnvelopes(file: source.relativePath, first: first, second: second)
        }

        var bytes = [UInt8](originalData)
        let descendingByStart = filePoints.sorted {
            rewriteByPoint[$0.point.id]!.range.start > rewriteByPoint[$1.point.id]!.range.start
        }
        for (point, token) in descendingByStart {
            let rewrite = rewriteByPoint[point.id]!
            let unit = unitByLowerer[bindingByOperator[point.operatorID]!.lowererID]!
            let replacement = "(__mutantkitIsActiveV3(__mutantkitUnitDescriptor_\(unit.suffix), " +
                "\(token.namespace), \(token.localIndex)) ? \(rewrite.mutated) : \(rewrite.original))"
            bytes.replaceSubrange(rewrite.range.range, with: Array(replacement.utf8))
        }

        let splicedContent = String(decoding: bytes, as: UTF8.self)
        // A lowerer only ever produces single-placement entries — one target
        // per `lower` call, since `chunk` describes one target's own build.
        // `SchemataChunkPlanner.plan` merges a mutation's several
        // single-placement entries into one multi-placement entry via
        // `SchemataPlanEntry.merged(_:)`. `sourceEmbeddingID` is a placeholder
        // here (not knowable until every file in the chunk is lowered);
        // `lower` replaces it via `withSourceEmbeddingID`.
        let entries = filePoints.map { point, token in
            let binding = bindingByOperator[point.operatorID]!
            return SchemataPlanEntry(
                mutationID: point.id,
                placement: .embedded(placements: [
                    SchemataEmbeddedPlacement(
                        chunkID: chunk.chunkID, selectorToken: token, sourceEmbeddingID: "",
                        lowererID: binding.lowererID, lowererVersion: binding.lowererVersion,
                        projectIdentity: chunk.projectIdentity, target: chunk.target,
                        module: chunk.module, product: chunk.product, expectedImages: []
                    )
                ]),
                conflictGroup: nil,
                projectIdentity: chunk.projectIdentity, target: chunk.target, module: chunk.module, product: chunk.product
            )
        }
        return (splicedContent, entries)
    }

    private static func assertInvariants(entries: [SchemataPlanEntry], chunk: SchemataChunk) {
        guard entries.count == chunk.points.count else {
            preconditionFailure("lower() produced \(entries.count) entries for \(chunk.points.count) points")
        }
        guard Set(entries.map(\.mutationID)).count == entries.count else {
            preconditionFailure("lower() produced duplicate mutationIDs")
        }
        guard Set(entries.map(\.selectorToken)).count == entries.count else {
            preconditionFailure("lower() produced duplicate selector tokens")
        }
    }

    private static func firstOverlap(among ranges: [ByteRange], ids: [MutationID]) -> (MutationID, MutationID)? {
        let paired = zip(ranges, ids).sorted { $0.0.start < $1.0.start }
        guard var runningMaxEnd = paired.first?.0.end, var runningMaxID = paired.first?.1 else { return nil }
        for (range, id) in paired.dropFirst() {
            if range.start < runningMaxEnd {
                return (runningMaxID, id)
            }
            if range.end > runningMaxEnd {
                runningMaxEnd = range.end
                runningMaxID = id
            }
        }
        return nil
    }

    /// Pure 64-character hex (`SHA256Digest`), not `ContentHash.of`'s
    /// `"sha256:"`-prefixed display form: this value is embedded as a literal
    /// `mutantkit_register_unit_v3` argument (via `descriptorPreamble`), and
    /// the v3 runtime's `mutantkit_v3_decode_hex` requires exactly
    /// `MUTANTKIT_V3_DIGEST_SIZE * 2` (64) hex characters — a prefixed string
    /// fails that length check silently, making every registration on this
    /// chunk fail closed to "never active" with no visible error.
    ///
    /// One lowerer's header is exactly what it always was; several lowerers
    /// contribute their IDs and versions sorted, so the ID names the same
    /// merged build whatever order the lowerers were given in.
    private static func deriveSourceEmbeddingID(
        _ bindings: [SchemataLowererBinding], chunk: SchemataChunk, splicedContents: [(path: String, content: String)],
        entries: [SchemataPlanEntry]
    ) -> String {
        let separator = "\u{1F}"
        let lowererHeader = bindings.sorted { $0.lowererID < $1.lowererID }.flatMap { [$0.lowererID, String($0.lowererVersion)] }
        let header = [descriptorShape, String(bindings[0].runtimeABIVersion)] + lowererHeader + [chunk.target, chunk.module, chunk.product]
        let sourceComponents = splicedContents.sorted { $0.path < $1.path }.map { path, content in
            [path, ContentHash.of(Data(content.utf8))].joined(separator: separator)
        }
        let tokenComponents = entries.sorted { $0.mutationID < $1.mutationID }.map { entry in
            [entry.mutationID.rawValue, entry.selectorToken.map { "\($0.namespace):\($0.localIndex)" } ?? ""].joined(separator: separator)
        }
        return SHA256Digest.of((header + sourceComponents + tokenComponents).joined(separator: separator)).rawValue
    }
}
