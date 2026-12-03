import Foundation
import MutationModel
import SwiftFrontend

/// Why `BoolLiteralSchemataLowerer.lower(_:sources:)` refused to embed a
/// chunk, instead of silently producing a schema that does not match the
/// plan it was asked to build. `lower` is the last line of defense against a
/// chunk-planner bug (duplicate/overlapping assignment, a malformed chunk) —
/// it must fail closed on any of these, the same way a corrupt or hand-
/// edited plan already fails `MutationPlan.verify` rather than being
/// silently trusted.
public enum SchemataLoweringError: Error, Equatable, CustomStringConvertible {
    /// A point in the chunk belongs to an operator this lowerer does not
    /// handle — the chunk planner is responsible for only ever routing a
    /// chunk to a lowerer that can embed every point in it.
    case unsupportedOperator(operatorID: String)
    /// A point named a file that never appeared in `sources`.
    case missingSource(file: String)
    /// The point's anchor no longer matches the source it is about to be
    /// spliced into — the same discipline `SourceAnchorVerifier` already
    /// enforces for isolated-mode application, applied before any embedding
    /// commits to bytes.
    case anchorRejected(mutationID: MutationID, diagnosis: String)
    /// The chunk planner assigned the same `MutationID` to a chunk twice.
    case duplicateMutationID(MutationID)
    /// `sources` named the same file twice — which copy is authoritative is
    /// ambiguous, so neither is trusted.
    case duplicateSourcePath(String)
    /// Two points in the same file claim overlapping (or identical) byte
    /// ranges — splicing one would corrupt the other's anchor. Covers exact
    /// duplicates as a special case of overlap.
    case overlappingRewriteEnvelopes(file: String, first: MutationID, second: MutationID)
    /// A chunk with no points is not a build the chunk planner should ever
    /// have produced.
    case emptyChunk
    /// More points than a dense `UInt32` selector-token space (with `0`
    /// reserved) can address.
    case tooManyMutations(count: Int)
    /// Lowerers merged into one program do not share a runtime ABI.
    case mixedRuntimeABI([String])
    /// The lowerers merged into one program are not distinct (or two accept one operator).
    case duplicateLowerer([String])

    public var description: String {
        switch self {
        case let .unsupportedOperator(operatorID):
            "lowerer cannot embed operator \(operatorID)"
        case let .missingSource(file):
            "no source file supplied for \(file)"
        case let .anchorRejected(mutationID, diagnosis):
            "\(mutationID.rawValue): \(diagnosis)"
        case let .duplicateMutationID(mutationID):
            "mutation \(mutationID.rawValue) appears more than once in the chunk"
        case let .duplicateSourcePath(file):
            "source file \(file) was supplied more than once"
        case let .overlappingRewriteEnvelopes(file, first, second):
            "\(first.rawValue) and \(second.rawValue) claim overlapping byte ranges in \(file)"
        case .emptyChunk:
            "chunk has no points to embed"
        case let .tooManyMutations(count):
            "chunk has \(count) points, more than a UInt32 selector space (minus the reserved sentinel) can address"
        case let .mixedRuntimeABI(lowerers):
            "lowerers \(lowerers.joined(separator: ", ")) do not share a runtime ABI, so they cannot be lowered into one program"
        case let .duplicateLowerer(lowerers):
            "lowerers \(lowerers.joined(separator: ", ")) are not distinct, or two accept the same operator"
        }
    }
}

/// Embeds `swift.core.bool-literal-inversion` points into a schema binary.
///
/// A boolean literal has the simplest possible lowering shape
/// (`.literalSelection`, see `SchemataLoweringKind`): the replacement is
/// another literal of the exact same type as the original, so wrapping it in
/// a ternary selector introduces no *type*-position constraint and no
/// bidirectional-inference hazard — unlike `.expressionTernary` sites, both
/// arms here are trivially and identically typed regardless of which arm the
/// runtime selects. This is why bool-literal-inversion is the first operator
/// lowered: it proves the embed → verify → activate pipeline without the
/// operator itself introducing a second source of risk.
///
/// **Correction (shared chunk build-failure attribution):** the claim above is about *type*,
/// not *syntactic*, position — a real-corpus run found a genuine syntactic
/// constraint this operator's literals can sit in: a `switch`/`if case`/
/// `guard case`/`for case` pattern position expects a literal pattern the
/// compiler can reason about for exhaustiveness; this lowering's runtime-
/// selector rewrite changes that compiler-visible pattern shape and can
/// invalidate exhaustiveness analysis, regardless of both arms sharing the
/// same `Bool` type. `analyze(_:source:)` excludes this position via
/// `OperatorExclusions.isInPatternPosition` (see
/// `SchemataUnsupportedReason.patternPosition`); every other position is
/// still true to the claim above.
///
/// **Second correction (real-corpus, 2026-08):** a `while`/`repeat`-`while`
/// *condition* is a second such syntactic position — there the literal is a
/// compile-time reachability fact (`while true` needs no trailing `return`),
/// which a runtime selector is not, so lowering it can break the enclosing
/// function's compilation and with it the whole shared chunk's build.
/// `analyze(_:source:)` excludes it via
/// `OperatorExclusions.isControlFlowConstantCondition` (see
/// `SchemataUnsupportedReason.controlFlowConstant`).
///
/// Source-generation and compilation only, per the roadmap's S1 scope — no
/// runtime selection exists yet. `__mutantkitIsActiveV3` resolves to
/// whatever declaration is linked against the lowered source; S2 provides
/// the real, C-backed one (`mutantkit_protocol_v3.c`).
public struct BoolLiteralSchemataLowerer: SchemataLowerer {
    public static let lowererID = "swift.core.bool-literal-inversion.schemata"
    public static let lowererVersion = 1
    /// Bumped from `1` to `2` for the v3 runtime protocol (the schemata proof chain
    /// ): the generated call site's shape changed entirely (a per-
    /// compilation-unit descriptor registered once, passed into every call,
    /// versus v2's bare `(namespace, localIndex)` pair with no descriptor
    /// at all) — folded into `sourceEmbeddingID` so a cached embedding
    /// built under the old ABI is never reused as if it were built under
    /// this one, the same way `lowererVersion` invalidates one built under
    /// an older lowering.
    public static let runtimeABIVersion = 2
    /// The self-contained declarations that make `mutantkit_register_unit_v3`/
    /// `mutantkit_is_active_v3` visible to the Swift compiler —
    /// `@_silgen_name`, not `import MutantKitSchemataRuntimeC`. This is
    /// deliberate: it decouples "the Swift compiler can see a declaration"
    /// from "a linker can find the symbol," which `import` conflates.
    /// SwiftPM (S2) can still satisfy the second half through its own
    /// dependency graph — a target depending on the
    /// `MutantKitSchemataRuntime` product links its object code in
    /// regardless of whether any Swift file literally imports it. Xcode
    /// (S3) has no equivalent module graph at all; the same declaration
    /// there is satisfied by linking a prebuilt static library via
    /// `OTHER_LDFLAGS`/`LIBRARY_SEARCH_PATHS` build-setting overrides alone,
    /// with no `.pbxproj` edit and no header/module map needed either. One
    /// lowering, portable to both backends.
    ///
    /// Prepended to exactly one *existing* file per chunk — never written
    /// into a newly-created file. An earlier draft generated a dedicated
    /// `.generated.swift` file for this declaration; that works for SwiftPM
    /// (any file under a target's source directory is compiled automatically)
    /// and for an xcodegen-generated Xcode project using directory-based
    /// `sources:` inclusion, but not for a real, pre-existing Xcode project,
    /// whose `.pbxproj` lists specific files in its Compile Sources build
    /// phase — writing a new file to disk does not add it there, and S3's
    /// entire premise is "no `.pbxproj` edit". Prepending into a file that is
    /// already part of `sources` (and therefore already registered in
    /// whatever build system owns the target) has no such dependency.
    ///
    /// A top-level Swift declaration is visible to every file in the same
    /// module without an import, so this only needs to happen once per
    /// chunk — an earlier, even older draft prepended it to every touched
    /// file, which broke as soon as a chunk spanned more than one file
    /// ("invalid redeclaration"). The chosen file is the lexicographically
    /// least `relativePath` in `sources` — deterministic, and stable across
    /// every chunk of the same target, since `SchemataChunkPlanner` always
    /// passes the *full* target file set to `lower(_:sources:)`, not just
    /// the subset a given chunk happens to touch.
    ///
    /// `nonisolated` on both functions: a target built with
    /// `swiftSettings: [.defaultIsolation(MainActor.self)]` (Swift 6.2+)
    /// makes every unannotated top-level declaration in it main-actor
    /// isolated — these two included, since they are prepended into that
    /// target's own sources. Both are then unreachable from exactly the
    /// places they must be called from: `descriptorPreamble`'s
    /// `nonisolated(unsafe)` initializer ("main actor-isolated default value
    /// in a nonisolated(unsafe) context") and any mutated call site inside a
    /// `nonisolated` function, an actor, or other code off the main actor
    /// ("call to main actor-isolated global function in a synchronous
    /// nonisolated context"). Either error fails the whole chunk's build, so
    /// every mutant in it falls back to isolated mode — the run's verdicts
    /// stay correct, but schemata never activates for that target at all.
    /// Neither function touches any Swift state (each is a direct call into
    /// the C runtime, which is already safe to call from any thread through
    /// `pthread_once` and atomics — see `mutantkit_protocol_v3.c`), so
    /// declaring them `nonisolated` states what is already true rather than
    /// hiding a real race. Where default isolation is `nonisolated` (every
    /// target that does not opt in) the modifier changes nothing. Swift 6.2
    /// (SE-0466), the oldest toolchain this project supports
    /// (`docs/apple-support-matrix.md`, Xcode 26.6), accepts `nonisolated` on
    /// a global function, so it needs no version gate.
    public static let sharedDeclarationPreamble = """
    @_silgen_name("mutantkit_register_unit_v3")
    @usableFromInline
    nonisolated func __mutantkitRegisterUnitV3(
        _ sourceEmbeddingHex: UnsafePointer<CChar>,
        _ compilationUnitHex: UnsafePointer<CChar>
    ) -> OpaquePointer?

    @_silgen_name("mutantkit_is_active_v3")
    @usableFromInline
    nonisolated func __mutantkitIsActiveV3(
        _ descriptor: OpaquePointer?,
        _ namespaceValue: UInt64,
        _ localIndex: UInt32
    ) -> Bool

    """

    /// Declares this file's own compilation-unit descriptor — emitted for *every* unit of the target's plan-wide
    /// mutated set, in every chunk, with the same text: only `sourceEmbeddingID` differs, and it is a literal
    /// inside `__mutantkitRegisterThisUnit_<suffix>`, a non-inlined function body, so a build directory that
    /// compiled a sibling chunk recompiles function bodies, not top-level declarations. A unit the chunk embeds
    /// no point in passes an empty `sourceEmbeddingID`: the runtime's hex decode fails closed (NULL descriptor)
    /// and no call site references that descriptor anyway. The registration must be called from within this
    /// file for `dladdr` on its own caller's return address to resolve to this file's compiled image.
    /// `suffix` disambiguates the generated names across files in the same module and keeps a generated symbol
    /// traceable to the compilation unit that declared it.
    ///
    /// `nonisolated(unsafe)`: an executable target's top-level code can default to main-actor isolation — a
    /// plain top-level `let` would then only be referenceable from main-actor context, but every mutated call
    /// site (inside an arbitrary function, possibly on a background thread/actor) reads it directly. Safe because
    /// the value is written exactly once, by its initializer (Swift initializes a global lazily and thread-safely
    /// on first access), and never mutated afterward.
    static func descriptorPreamble(suffix: String, sourceEmbeddingID: String, compilationUnitID: String) -> String {
        """
        @usableFromInline
        nonisolated(unsafe) let __mutantkitUnitDescriptor_\(suffix): OpaquePointer? = __mutantkitRegisterThisUnit_\(suffix)()

        @inline(never)
        nonisolated func __mutantkitRegisterThisUnit_\(suffix)() -> OpaquePointer? {
            "\(sourceEmbeddingID)".withCString { source in
                "\(compilationUnitID)".withCString { unit in
                    __mutantkitRegisterUnitV3(source, unit)
                }
            }
        }

        """
    }

    public let descriptor = SchemataLowererDescriptor(
        lowererID: lowererID,
        lowererVersion: lowererVersion,
        runtimeABIVersion: runtimeABIVersion,
        supportedOperatorIDs: [BoolLiteralInversionOperator.descriptor.id]
    )

    public init() {}

    public func analyze(_ point: MutationPoint, source: Data) -> SchemataEligibility {
        guard point.operatorID == BoolLiteralInversionOperator.descriptor.id else {
            return .isolatedOnly(reason: .operatorNotYetLowered(operatorID: point.operatorID))
        }

        let verification = SourceAnchorVerifier.verify(point, against: source, depth: .full)
        guard verification.isValid else {
            return .isolatedOnly(reason: .structuralConflict(reason: verification.diagnosis))
        }
        guard let node = SourceAnchorVerifier.matchedNode(for: point, in: source) else {
            return .isolatedOnly(reason: .structuralConflict(reason: "no syntax node resolved at the anchor"))
        }
        // A result builder rewrites every statement in its body through
        // builder methods invisible to the parser — wrapping a literal in a
        // runtime selector there is exactly the kind of rewrite a builder
        // does not expect, the same hazard `ElseClauseDeletionOperator`
        // already excludes for its own, differently-shaped rewrite.
        guard !OperatorExclusions.isInsideResultBuilderBody(node) else {
            return .isolatedOnly(reason: .resultBuilderBody)
        }
        // Shared chunk build-failure attribution: a literal sitting in a switch/if-case/
        // guard-case/for-case *pattern* position must stay a compile-time
        // constant — a runtime-selector rewrite there is not one. See
        // `OperatorExclusions.isInPatternPosition`'s own doc comment for
        // why this is a precise structural test (only the pattern itself,
        // never a `where` clause or case body), not a "somewhere inside a
        // switch" heuristic.
        guard !OperatorExclusions.isInPatternPosition(node) else {
            return .isolatedOnly(reason: .patternPosition)
        }
        // A literal that *is* a `while`/`repeat`-`while` condition is read
        // by the compiler as a reachability fact (`while true` needs no
        // trailing `return`), which a runtime selector is not — see
        // `OperatorExclusions.isControlFlowConstantCondition`. Same shape as
        // the pattern-position guard above and for the same class of reason:
        // the site's *syntactic* role, not its type, is what makes the
        // lowering unsound there. Excluded at eligibility-classification
        // time, before chunking, so the candidate simply runs in isolated
        // mode — where a plain byte splice has none of this hazard — instead
        // of taking a whole shared chunk's build down with it.
        guard !OperatorExclusions.isControlFlowConstantCondition(node) else {
            return .isolatedOnly(reason: .controlFlowConstant)
        }
        // A `static`/module-scope `let` initializer's memoization was
        // reasoned about here in an earlier draft (S6) as a hazard — but
        // that reasoning assumed a many-mutants-per-process execution model
        // this codebase never actually adopted (see the schemata evidence contract's correction
        // addendum). Under the real model — one requested token, fixed for
        // an entire fresh process's lifetime, set before the process even
        // launches — a memoized-once value is computed exactly once *with
        // that process's single token already active*, indistinguishable
        // from how isolated mode's own one-mutation-per-binary model already
        // works. There is nothing left to exclude here.

        return .eligible(loweringKind: .literalSelection, rewriteEnvelope: point.utf8Range, conflictKeys: [])
    }
}

// MARK: - Lowering

extension BoolLiteralSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = BoolLiteralInversionOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        .verbatim(point)
    }
}
