import MutationModel

/// Public result and event types of `SchemataMutationRunner`, plus the small
/// value types its chunk scheduler passes around.
extension SchemataMutationRunner {
    /// What one full run produced. Raw pieces, not a `RunReport` — the CLI
    /// layer combines this with isolated-fallback results before building
    /// one report.
    public struct Outcome: Sendable {
        public let baseline: BaselineRecord
        /// One aggregate `MutationResult` per mutation, for display and
        /// for feeding a `RunReport` the same way isolated mode's results
        /// do. For a mutation embedded into more than one target, this is
        /// `multiTargetVerdicts`'s own aggregation policy's winner (kill
        /// in any target wins) — never a value computed separately from
        /// it, so `results` and `multiTargetVerdicts` can never disagree
        /// about which outcome won.
        public let results: [MutationResult]
        /// Every target's own verdict for every mutation, preserved in
        /// full (the authoritative verdict pipeline) — nothing about a losing target's
        /// evidence is discarded here, unlike multi-target embedding's
        /// `mergeMultiTargetResults`, which this replaces.
        public let multiTargetVerdicts: [MultiTargetVerdict]
        /// Every mutation this run attempted through schemata but could not
        /// score, for either of two structurally different reasons (see
        /// `SchemataFallbackReason`) — excluded entirely from
        /// `results`/`multiTargetVerdicts`: no schemata `TargetRecord` for
        /// this `MutationID`, for *any* of its target placements, was kept
        /// (`PlacementLedger.settlement`'s all-or-nothing rule).
        /// `SchemataRunOrchestration` re-runs each of these through
        /// isolated `MutationRunner` instead; this runner never scores
        /// them itself.
        public let isolatedFallbacks: [DynamicFallback]
        /// One aggregate event per chunk whose shared build genuinely
        /// failed to compile (shared chunk build-failure attribution's fan-out/observability
        /// requirement) — never one event per affected `MutationID`. Every
        /// `MutationID` a failed chunk's build covered still appears,
        /// individually, in `isolatedFallbacks` above with reason
        /// `.sharedChunkBuildFailure`; this array exists only so a
        /// systemic problem (one bad chunk taking down many `MutationID`s
        /// at once) is visible as the single widescale event it actually
        /// is, not diluted into what would otherwise look like many
        /// unremarkable individual fallbacks with no visible shared cause.
        public let sharedChunkBuildFailureEvents: [SharedChunkBuildFailureEvent]
        /// The identical fan-out/observability shape as
        /// `sharedChunkBuildFailureEvents`, for `SchemataInfrastructureFallbackEvent`
        /// instead — currently, a chunk whose own build succeeded but whose
        /// build receipt could not be resolved (`.buildReceiptUnavailable`).
        /// Every `MutationID` such a chunk covered still appears,
        /// individually, in `isolatedFallbacks` above.
        public let infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent]
        /// The run was cancelled: `results` holds only the mutations that settled before the cancel (every one of
        /// their placements), and every other mutation was not executed. `isolatedFallbacks` are then the
        /// fallbacks decided by those settled placements; no fallback portion runs after a cancel.
        public let interrupted: Bool

        init(
            baseline: BaselineRecord, results: [MutationResult], multiTargetVerdicts: [MultiTargetVerdict],
            isolatedFallbacks: [DynamicFallback], sharedChunkBuildFailureEvents: [SharedChunkBuildFailureEvent],
            infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent], interrupted: Bool = false
        ) {
            self.baseline = baseline
            self.results = results
            self.multiTargetVerdicts = multiTargetVerdicts
            self.isolatedFallbacks = isolatedFallbacks
            self.sharedChunkBuildFailureEvents = sharedChunkBuildFailureEvents
            self.infrastructureFallbackEvents = infrastructureFallbackEvents
            self.interrupted = interrupted
        }
    }

    /// One shared schemata chunk build (initial or mid-chunk recovery
    /// rebuild) that genuinely failed to compile — shared chunk build-failure attribution's
    /// required aggregate event, emitted once per failed build attempt,
    /// never once per affected `MutationID`. `diagnosticReference` is the
    /// build adapter's own already-computed `BuildFailure.diagnosis` (a
    /// stable, deterministic summary — not the full, much longer raw
    /// compiler `output`), the same field every other build-failure
    /// diagnosis in this codebase already surfaces as its explanation.
    public struct SharedChunkBuildFailureEvent: Sendable, Hashable {
        public let chunkID: String
        public let affectedMutationCount: Int
        public let diagnosticReference: String

        public init(chunkID: String, affectedMutationCount: Int, diagnosticReference: String) {
            self.chunkID = chunkID
            self.affectedMutationCount = affectedMutationCount
            self.diagnosticReference = diagnosticReference
        }
    }

    /// One shared-chunk-level infrastructure condition (currently: the
    /// chunk's own build succeeded, but the compilation-unit-to-built-image
    /// receipt could not be resolved for it) that sent every `MutationID`
    /// it covers to isolated fallback — the same "one aggregate event per
    /// occurrence, never one per affected `MutationID`" shape
    /// `SharedChunkBuildFailureEvent` already uses, kept as a distinct type
    /// (not folded into that one) because the *meaning* is different: this
    /// is not a compile failure at all, the chunk built and is otherwise
    /// usable, only its receipt could not be established. `reason` is
    /// carried explicitly (rather than being implied by which event type
    /// this is, the way `SharedChunkBuildFailureEvent` implies "compile
    /// failure") so this type can grow further infrastructure-only fallback
    /// causes later without becoming a second flavor of `SharedChunkBuildFailureEvent`.
    public struct SchemataInfrastructureFallbackEvent: Sendable, Hashable {
        public let chunkID: String
        public let reason: SchemataFallbackReason
        public let affectedMutationCount: Int
        public let diagnosis: String

        public init(chunkID: String, reason: SchemataFallbackReason, affectedMutationCount: Int, diagnosis: String) {
            self.chunkID = chunkID
            self.reason = reason
            self.affectedMutationCount = affectedMutationCount
            self.diagnosis = diagnosis
        }
    }

    /// Why a mutation could not be scored from schemata evidence, kept as
    /// structurally distinct cases rather than one flat enumeration
    /// (the schemata timeout-isolation design): `.activation` wraps `MutationVerdictVerifier
    /// .SchemataIsolatedFallbackReason` verbatim — the verifier remains the
    /// sole authority on *what that reason means*, this type only tags
    /// *where* the reason came from. `.hangBudgetExceeded` and
    /// `.sharedChunkBuildFailure` are never verdicts at all — both are this
    /// runner's own scheduling decisions, made without consulting, and
    /// without weakening, any verifier classification: `.hangBudgetExceeded`
    /// (fail-closed timeout evidence) that a `MutationID` could not be safely finished
    /// under schemata within one chunk's hang budget;
    /// `.sharedChunkBuildFailure` (shared chunk build-failure attribution) that a typed
    /// `BuildFailure` from the chunk's own shared build is chunk-level
    /// evidence only, never per-mutant compile evidence, so it cannot by
    /// itself establish any individual `MutationID`'s verdict — only a
    /// subsequent isolated-mode build/test may.
    public enum SchemataFallbackReason: Sendable, Hashable {
        case activation(MutationVerdictVerifier.SchemataIsolatedFallbackReason)
        case hangBudgetExceeded
        case sharedChunkBuildFailure
        /// The shared baseline's own aggregate coverage map already proves
        /// this line was never executed (`CoverageMap.isKnownUncovered`) —
        /// routed to isolated mode *before* any token was ever attempted,
        /// never after. Isolated mode's own `MutationRunner.prepare(...)`
        /// takes the identical fast path for the identical reason —
        /// confirmed empirically: without it, a full token attempt would be
        /// spent on a mutation this same shared coverage data already knew
        /// was unreachable.
        case knownUncovered
        /// The chunk's own shared build succeeded, but the compilation-
        /// unit-to-built-image receipt required to prove which built image
        /// this chunk's mutations actually reached could not be resolved
        /// (`SchemataBuildable.resolveSchemataBuildReceipt` threw, or
        /// resolved ambiguously). Never scored as if the receipt were
        /// simply absent (`receipt: nil` silently proceeding) — a build
        /// whose own image identity cannot be proven is schemata-unusable
        /// for every `MutationID` it covers, the same all-or-nothing
        /// discipline `.sharedChunkBuildFailure` already applies to a
        /// genuine compile failure, applied here to a different
        /// infrastructure failure with the identical consequence.
        case buildReceiptUnavailable
        /// Every placement of a multi-target MutationID verified, none killed, and at least one is not
        /// scorable (`MultiTargetVerdict.requiresIsolatedFallback`). Decided after every chunk has returned,
        /// from the verified per-placement verdicts themselves: a survived placement must not stand in for a
        /// sibling whose own verdict cannot be trusted, so the whole MutationID is re-run once in isolated
        /// mode instead.
        case multiTargetUnscorablePlacement
        /// The mutant timed out under a limit narrowed from its selection's baseline durations, and the unmutated
        /// selection could not meet that limit either (or no control could be made): the timeout says nothing
        /// about the mutant. The selection is retired from narrowing and the mutant is re-run in isolated mode.
        case narrowedLimitRetired
    }

    /// One mutation this run could not prove activation for from schemata
    /// evidence alone, and therefore never scored — see `Outcome
    /// .isolatedFallbacks`'s own doc comment.
    public struct DynamicFallback: Sendable, Hashable {
        public let mutationID: MutationID
        public let reason: SchemataFallbackReason

        public init(mutationID: MutationID, reason: SchemataFallbackReason) {
            self.mutationID = mutationID
            self.reason = reason
        }
    }

    public enum RunError: Error, CustomStringConvertible {
        /// `record` is the failed baseline itself, carried rather than left
        /// to be re-synthesized by whoever catches this: everything a reader
        /// needs to tell a build failure from a suite that ran and failed
        /// (the commands, the durations, the test summary) lives on it, and
        /// a caller that only has `diagnosis` has no way to put any of it
        /// back. `SchemataRunOrchestration.merge` attaches exactly this
        /// record to the degraded report, which is what that function's own
        /// doc comment already promises a reader will see.
        case baselineDidNotPass(record: BaselineRecord, diagnosis: String)

        public var description: String {
            switch self {
            case let .baselineDidNotPass(_, diagnosis):
                "the schemata baseline did not pass, so no mutant can be scored against it: \(diagnosis)"
            }
        }
    }

    /// What one embedded entry's own attempt produced — either a fully
    /// verified schemata result, or a signal that this `MutationID` (every
    /// target placement, not just this one) needs to be re-run through
    /// isolated mode instead (see `Outcome.isolatedFallbacks`'s own doc
    /// comment).
    enum EntryRunOutcome {
        case verified(TargetRecord)
        case isolatedFallback(mutationID: MutationID, reason: SchemataFallbackReason)

        var mutationID: MutationID {
            switch self {
            case let .verified(record): record.record.mutationRef.mutationID
            case let .isolatedFallback(mutationID, _): mutationID
            }
        }
    }

    /// The worker budget split: `chunks` chunks run at once, each with `lanes` entry lanes, so `chunks * lanes` never
    /// exceeds `workers`. Fewer chunks than workers leave the rest of the budget to the lanes of the chunks that run.
    ///
    /// Each concurrently running chunk is a cold build of the module graph (a build slot is only reused by a chunk
    /// that starts after another finished), which dwarfs the test time of a handful of mutants. So no more chunks run
    /// at once than `mutants` can keep busy at `minMutantsPerChunk` each; the rest queue and reuse the first chunk's
    /// build slot. Scheduling only: the chunks, their mutants and their verdicts are unchanged.
    struct WorkerSplit: Sendable {
        static let minMutantsPerChunk = 8

        let workers: Int
        let chunks: Int
        let lanes: Int

        init(workers: Int, chunks: Int, mutants: Int, minMutantsPerChunk: Int = Self.minMutantsPerChunk) {
            self.workers = max(1, workers)
            let per = max(1, minMutantsPerChunk)
            let wanted = max(1, (mutants + per - 1) / per)
            self.chunks = max(1, min(self.workers, chunks, wanted))
            lanes = self.workers / self.chunks
        }
    }

    /// The run-wide values every chunk needs besides its own program: the
    /// resolved per-mutant timeout controller, the baseline coverage, and the
    /// cross-chunk placement ledger (a live reference, never a snapshot).
    struct ChunkRunContext: Sendable {
        let timeoutController: TimeoutController
        let perTestCoverage: PerTestCoverageMap?
        let coverage: CoverageMap?
        let ledger: SharedPlacementLedger
        /// Chunks in flight at once, and how many entry lanes each may use.
        let split: WorkerSplit
        /// The run's reusable build sandboxes; a chunk leases one for its whole life.
        let buildSandboxes: SchemataBuildSandboxPool
        /// This chunk's own progress counter; `nil` until `runChunkTracked` attaches one.
        var chunkProgress: ChunkProgress?
    }

    /// The chunk's one settle sink: each entry is finalized here exactly once, by either scheduler. It reports the
    /// mutant to the run's progress counter, so a single chunk holding hundreds of mutants (one hour of per-mutant
    /// test runs) is not silent until it ends, and keeps the outcome when the run was not cancelled yet. Swift sets
    /// the cancel flag before the cancellation handlers terminate child processes, so an observation a termination
    /// could have touched completes after the flag is set and is never kept. A chunk that stops early (build
    /// failure, hang budget, containment) never reaches its remaining entries; `topUp()` counts them so the counter
    /// always ends at its total instead of stalling short, which reads like a hung run.
    actor ChunkProgress {
        private let reporter: MutationModel.ProgressReporter?
        private let expected: Int
        private var reported = 0
        private var settledBeforeCancel: [EntryRunOutcome] = []

        init(reporter: MutationModel.ProgressReporter?, expected: Int) {
            self.reporter = reporter
            self.expected = expected
        }

        /// Counts one entry; a `.verified` result's outcome feeds the
        /// killed/survived tally, an isolated fallback has none yet.
        func entrySettled(_ result: EntryRunOutcome?) async {
            if let result, !Task.isCancelled { settledBeforeCancel.append(result) }
            guard reported < expected else { return }
            reported += 1
            // A completion after the cancel may be a termination artifact: counted, never tallied as an outcome.
            if case let .verified(settled)? = result, !Task.isCancelled {
                await reporter?.recordCompletion(outcome: settled.record.outcome)
            } else {
                await reporter?.recordCompletion()
            }
        }

        /// What settled before the run was cancelled.
        var retained: [EntryRunOutcome] { settledBeforeCancel }

        /// Counts the entries this chunk never reached, after `runChunk` returns.
        func topUp() async {
            while reported < expected {
                reported += 1
                await reporter?.recordCompletion()
            }
        }
    }

    /// One chunk task's contribution to the `TaskGroup` in `run()` — the
    /// events `ChunkRunResult` already carries, just `Sendable` and
    /// named for its role as a task-group element rather than as
    /// `runChunk`'s own return value (kept distinct from `ChunkRunResult`
    /// itself only because renaming that type's own long-established call
    /// sites is out of scope here).
    struct ChunkTaskOutcome: Sendable {
        let buildFailureEvents: [SharedChunkBuildFailureEvent]
        let infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent]
    }

    /// A scored mutation with no record carrying its aggregate outcome, or no `MutationPoint`.
    struct ProjectionError: Error, CustomStringConvertible {
        let mutationID: MutationID
        var description: String { "schemata cannot project a result for \(mutationID.rawValue)" }
    }

    /// One target's own verified record, paired with which target
    /// produced it — the raw material `group` folds
    /// into one `MultiTargetVerdict` per mutation.
    struct TargetRecord {
        let targetIdentity: TargetExecutionIdentity
        let record: VerifiedMutationRecord
        let durationSeconds: Double
        let testDurationSeconds: Double?
        /// The raw observations `record` was verified from; `nil` for a record no cache may store (a chunk-level
        /// or launch failure).
        var observations: MutationObservations?
    }

    /// One mutation's `MultiTargetVerdict`, paired with the raw
    /// `TargetRecord`s it was built from — kept alongside so
    /// `projectAggregate` can recover the winning target's own timing,
    /// which `TargetVerdict` itself does not carry.
    struct GroupedMutation {
        let verdict: MultiTargetVerdict
        let perTarget: [TargetRecord]
    }
}
