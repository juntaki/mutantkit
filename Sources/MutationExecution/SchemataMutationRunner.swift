import Foundation
import MutationModel
import SwiftFrontend

/// The schemata-backend orchestration loop — sibling to `MutationRunner`,
/// not a replacement for it. `MutationRunner` is never touched or called
/// from here; the two are combined by the CLI layer (`SchemataRunOrchestration`),
/// not by either engine type itself.
///
/// One sandbox and one build per chunk, one fresh test process per embedded
/// mutation — see the plan this was built from (the schemata production-integration contract's schemata
/// production-integration effort) for why: `swift test` leaves a
/// `swiftpm-testing-helper` descendant outside the launched process's own
/// group, so the harness can never know the real test process's PID in
/// advance. Every run therefore goes through the same nonce-primary
/// evidence protocol `SchemataEvidenceCollector` already provides for the
/// Xcode case — not Xcode-specific plumbing reused opportunistically, but
/// the one mechanism both backends need.
///
/// Chunks run concurrently, bounded by `workers` (mirrors isolated mode's
/// own `Configuration.execution.resolvedWorkerCount()` convention — see
/// that init parameter's own doc comment) — no checkpointing, no
/// cross-run cache participation. `workers: 1` (the default) reproduces
/// v1's original fully-sequential behaviour exactly, including entry
/// order, since a chunk is only ever launched once the previous one has
/// fully returned.
///
/// `public` (the re-enabled schemata scoring): schemata scoring is re-enabled, so
/// `SchemataRunOrchestration` (`CLI`) constructs and calls one directly
/// for whatever `SchemataChunkPlanner` embeds — everything else still
/// routes to isolated fallback.
public struct SchemataMutationRunner: Sendable {
    let planID: String
    /// A real per-shard identity — see `MutationRunner`'s own equivalent
    /// fix (the authoritative verdict pipeline): `planID` alone cannot distinguish two
    /// shards of the same plan.
    let workUnitID: String
    let programs: [SchemataProgram]
    let points: [MutationID: MutationPoint]
    /// Pristine, pre-lowering file content keyed by `MutationPoint.file` —
    /// the same `sources` map `SchemataChunkPlanner.plan(...)` was given.
    /// Needed to compute honest, non-fabricated source-level evidence
    /// (`MutationEvidence.sourceDiff` and friends) for each embedded
    /// mutation, since `SchemataProgram.loweredSources` only carries the
    /// final, already-rewritten chunk content.
    let originalSources: [String: Data]
    let build: any SchemataBuildable
    let test: any SchemataTestable
    /// `test`'s `TestSelecting` conformance, resolved once here rather than
    /// re-cast in `establishBaseline`'s per-test-coverage branch — `test`
    /// is a `let`, fixed for this runner's whole lifetime. This is the
    /// recommended-but-not-load-bearing half of row C (plan §6 Step 8):
    /// the site it replaces runs at most once per execution already, so
    /// this buys nothing functionally, but keeps this runner consistent
    /// with `MutationRunner`'s own equivalent migration rather than being
    /// the one inconsistent holdout. Wrapper-aware (`testAdapterCapability`),
    /// never a bare `as?`.
    let selectingTest: (any TestSelecting)?
    /// `test`'s `SchemataBatchTestable` conformance, resolved once here —
    /// same reasoning as `selectingTest` above, for row I
    /// (`prepareBatchedPrimaries`).
    let batchableTest: (any SchemataBatchTestable)?
    // `workspaces` migrated to `session.workspaces` — Step 8 of the
    // extraction plan; the same value, just read from the shared session.
    /// The whole `TimeoutSettings` block, not a single pre-resolved number
    /// — because schemata mode needs *two* structurally different limits and
    /// an earlier single-`timeoutSeconds` parameter silently collapsed them
    /// into one. `establishBaseline` runs the full, unmutated suite once and
    /// is bounded by `baselineLimitSeconds`; every per-entry
    /// `runSchemataToken` spawn runs one mutant and must be bounded by the
    /// same per-mutant limit isolated mode uses (`TimeoutController
    /// .mutantLimitSeconds`, resolved adaptively against this run's own
    /// measured baseline duration — see `run()`).
    ///
    /// Measured cost of the collapsed version, on a real 602-mutant corpus
    /// (`swift-async-algorithms`, 2026-08): every schemata mutant was given
    /// the 600 s *baseline* limit instead of the configured 186 s per-mutant
    /// one, and the 19 mutants that actually hit it burned 5.99 h of the
    /// 6.58 h total schemata wall time — ~4 h of a 21 h run. Isolated mode
    /// was correct throughout; only this backend was over-budgeted.
    let timeouts: TimeoutSettings
    /// The real toolchain/build-argument identity this run's plan was
    /// validated against (`ExecutableSchemataPlan.toolchainHash`/
    /// `buildArgumentsHash`) — hashed once into the `SHA256Digest` shape
    /// `SchemataBuildReceipt` requires. A genuine content hash of the
    /// plan's own already-validated identity strings, not a placeholder.
    let toolchainHash: SHA256Digest
    let buildArgumentsHash: SHA256Digest
    /// The same `VerdictVerificationPolicy` an isolated `MutationRunner`
    /// would be constructed with for this run — the one source of truth
    /// both backends ask `MutationVerdictVerifier.confirmationRequirement`
    /// against, so schemata mode gathers exactly the confirmations
    /// `retestKilledMutants`/`confirmCrashKills`/`confirmTimedOutMutants`
    /// promise, never a policy this runner invents on its own.
    /// Migrated to `session.policy` — Step 8 of the extraction plan (the
    /// same value: `session.policy` is built from this exact `policy`
    /// parameter, in `init`, below).
    /// `configuration.execution.selectCoveringTests`, mirrored the same way
    /// `MutationRunner` reads it: covering-test selection is opt-in, and
    /// `false` (the config schema's own default) must reproduce this
    /// runner's exact pre-existing behaviour — every embedded mutation's
    /// token run against the full configured test list, unrestricted.
    let selectCoveringTests: Bool
    /// Fail-closed timeout evidence's per-chunk hang budget: how many verifier-confirmed
    /// `.verifiedTimeout` entries one chunk may accumulate before its
    /// remaining not-yet-fully-finalized `MutationID`s are dropped from
    /// schemata scoring and routed to isolated-mode fallback instead (see
    /// `runEntries`). **Count-based, not wall-clock, and deliberately not a
    /// tuned production value** — the ADR itself leaves the exact budget
    /// composition open pending real-corpus data (§"Not Yet Decided"); this
    /// default exists only so every pre-the schemata timeout-isolation design call site keeps compiling,
    /// not as a considered choice. A future milestone's real-corpus
    /// validation should set the production default deliberately, not
    /// inherit this placeholder.
    let maxVerifiedTimeoutsPerChunk: Int
    /// How many `programs` chunks may run concurrently — the same
    /// `Configuration.execution.resolvedWorkerCount()` convention isolated
    /// mode's own `MutationRunner.evaluate` already resolves and bounds its
    /// worker pool by (`half the core count` when unset), mirrored here
    /// rather than reinvented. Defaults to `1`: every pre-existing call site
    /// that constructs a `SchemataMutationRunner` without this parameter
    /// keeps today's fully-sequential behaviour, unchanged.
    let workers: Int
    /// Fewest mutants that justify one more chunk build running at once (see `WorkerSplit`).
    let minMutantsPerChunk: Int
    /// The same cross-run per-test coverage cache isolated mode's own
    /// `MutationRunner` already consults, reused verbatim rather than
    /// reinvented for this backend: the attribution pass it skips is the
    /// single most expensive thing either backend's baseline does, and it
    /// depends on the source tree/tests/toolchain — not on which backend or
    /// which mutants are running — so both backends are entitled to the same
    /// entry under the same key. `nil` (the default) means "not configured",
    /// which reproduces this runner's exact pre-cache behaviour: measure on
    /// every run, consult nothing, store nothing.
    /// Migrated to `session.coverageCache` — Step 8 of the extraction plan.
    /// The digest identifying *which* measured attribution a cache entry is
    /// (`RunContextProbe.computeContextDigest`, computed in the CLI layer).
    /// `nil` means the CLI could not compute one — a best-effort degradation,
    /// never a failed run — and, exactly as in `MutationRunner`, that means
    /// coverage is measured fresh and nothing is stored.
    /// Migrated to `session.coverageCacheKey` — Step 8 of the extraction plan.
    /// When supplied, `establishBaseline()` uses this instead of building
    /// and testing the project itself — see `SharedBaselineEstablisher`'s
    /// own doc comment. `nil` for every existing caller (a plain schemata
    /// run with no isolated-fallback portion), which is unaffected by this
    /// parameter's existence.
    /// Migrated to `session.preEstablishedBaseline` — Step 8 of the
    /// extraction plan.
    /// The most primary token attempts `runEntries` will fold into one
    /// shared `runSchemataTokenBatch` call, mirroring isolated mode's own
    /// `execution.testBatchSize` (the identical setting `testOneBatch`/
    /// `testWaveChunk` already use) rather than inventing a separate
    /// schemata-specific knob. Defaults to `1`: every pre-existing call
    /// site that constructs a `SchemataMutationRunner` without this
    /// parameter keeps today's fully-unbatched, one-fresh-process-per-token
    /// behaviour, unchanged — the same opt-in-by-default-value convention
    /// `workers` already uses above. `<= 1` disables batching outright
    /// (see `prepareBatchedPrimaries`): a "batch" of one token has no
    /// containment benefit over the unbatched path.
    let schemataTokenBatchSize: Int
    /// Kill baseline controls already run against a built chunk.
    let baselineControls = BaselineControlMemo()
    /// The run's resolved timeout controller, for the token launches that are not handed one.
    let resolvedTimeouts = ResolvedTimeoutBox()
    /// Counts embedded *mutants*, one per entry, as each is finalized
    /// (`ChunkProgress`). A chunk is the unit of build work, but each of its
    /// mutants is its own test run, so counting chunks left a one-chunk run
    /// silent for as long as all its mutants took. The total is
    /// `SchemataMutationRunner.embeddedEntryCount(programs:)`.
    let progress: MutationModel.ProgressReporter?

    /// Where each finalized mutant's raw observations are written when the run
    /// asked for an evidence archive. The same writer isolated mode records
    /// into; without it a schemata result could never be re-verified offline.
    let evidenceArchive: EvidenceArchiveWriter?

    /// Where a settled mutant's observations are stored for later runs, under `resultCacheDigest`. The caller
    /// has already served the hits from it; this runner only stores. `nil` for either: nothing is stored.
    let resultCache: MutationResultCache?
    let resultCacheDigest: String?

    /// The shared, immutable execution-session type `MutationRunner` also
    /// constructs internally — see `RunSession`'s own doc comment. Built
    /// once, at the end of `init`, from the subset of this initializer's
    /// parameters `RunSession`
    /// can actually represent (`workspaces`, `policy`, `coverageCache`,
    /// `coverageCacheKey`, `preEstablishedBaseline`) — `projectRoot`/
    /// `toolchain` are `nil` for this runner, since it never receives either
    /// (see `RunSession`'s doc comment; `configuration` isn't a `RunSession`
    /// field at all, for the same reason). This
    /// runner's own former `workspaces`/`policy`/`coverageCache`/
    /// `coverageCacheKey`/`preEstablishedBaseline` stored properties were
    /// removed in Step 8 in favor of reading these same values from
    /// `session` — a rename, not a re-derivation: every one of these fields
    /// is still set, once, straight from the identical `init` parameter it
    /// always came from.
    let session: RunSession

    public init(
        planID: String,
        workUnitID: String,
        programs: [SchemataProgram],
        points: [MutationID: MutationPoint],
        originalSources: [String: Data],
        build: any SchemataBuildable,
        test: any SchemataTestable,
        workspaces: WorkspaceManager,
        timeouts: TimeoutSettings,
        toolchainHash: String,
        buildArgumentsHash: String,
        policy: MutationVerdictVerifier.VerdictVerificationPolicy,
        maxVerifiedTimeoutsPerChunk: Int = 3,
        selectCoveringTests: Bool = false,
        workers: Int = 1,
        minMutantsPerChunk: Int? = nil,
        coverageCache: CoverageProfileCache? = nil,
        coverageCacheKey: CoverageProfileCache.Key? = nil,
        preEstablishedBaseline: SharedBaselineEstablisher.Outcome? = nil,
        schemataTokenBatchSize: Int = 1,
        progress: MutationModel.ProgressReporter? = nil,
        evidenceArchive: EvidenceArchiveWriter? = nil,
        resultCache: MutationResultCache? = nil,
        resultCacheDigest: String? = nil
    ) {
        self.evidenceArchive = evidenceArchive
        self.resultCache = resultCache
        self.resultCacheDigest = resultCacheDigest
        self.planID = planID
        self.workUnitID = workUnitID
        self.programs = programs
        self.points = points
        self.originalSources = originalSources
        self.build = build
        self.test = test
        selectingTest = testAdapterCapability((any TestSelecting).self, for: test)
        batchableTest = testAdapterCapability((any SchemataBatchTestable).self, for: test)
        self.timeouts = timeouts
        self.toolchainHash = SHA256Digest.of(Data(toolchainHash.utf8))
        self.buildArgumentsHash = SHA256Digest.of(Data(buildArgumentsHash.utf8))
        self.maxVerifiedTimeoutsPerChunk = maxVerifiedTimeoutsPerChunk
        self.selectCoveringTests = selectCoveringTests
        self.workers = workers
        self.minMutantsPerChunk = minMutantsPerChunk ?? WorkerSplit.minMutantsPerChunk
        self.schemataTokenBatchSize = schemataTokenBatchSize
        self.progress = progress
        self.session = RunSession(
            projectRoot: nil,
            toolchain: nil,
            workspaces: workspaces,
            policy: policy,
            coverageCache: coverageCache,
            coverageCacheKey: coverageCacheKey,
            preEstablishedBaseline: preEstablishedBaseline
        )
    }

    /// Runs inside a `RunContainmentMonitor` scope (reusing the hybrid
    /// engine's when there is one) and throws `RunAbortedError`, never an
    /// `Outcome`, once any process's post-SIGKILL cleanup could not be
    /// verified.
    public func run() async throws -> Outcome {
        try await RunContainmentMonitor.withRunScope { monitor in
            try await runWithinContainmentScope(monitor)
        }
    }

    private func throwIfStopped(_ monitor: RunContainmentMonitor) throws {
        try monitor.throwIfAborted()
        try Task.checkCancellation()
    }

    private func runWithinContainmentScope(_ monitor: RunContainmentMonitor) async throws -> Outcome {
        try monitor.throwIfAborted() // a trip before the engine started builds nothing
        let established: BaselineEstablishment
        do {
            established = try await establishBaseline()
        } catch {
            // An unverified cleanup outranks the baseline's own failure, and a cancel outranks both.
            try throwIfStopped(monitor)
            throw error
        }
        // A cancelled baseline (the user's signal) ends the run here, not as a baseline diagnosis.
        try throwIfStopped(monitor)
        let baseline = established.record
        let perTestCoverage = established.perTestCoverage
        let coverage = established.coverage
        // Both paths in `establishBaseline` already throw on a baseline that
        // did not pass, each with its own observed diagnosis. What is left
        // here is the one case neither covers: a caller-supplied
        // `.established(_)` whose `record` nevertheless says it failed —
        // `SharedBaselineEstablisher` never produces one, but the type
        // permits it, and proceeding would score mutants against a suite
        // that was never green. Only here is a sentence reconstructed from
        // the counts, because here there is no observation left to quote.
        guard baseline.passed else {
            let summary = baseline.testSummary.map { "\($0.failed) of \($0.total) tests failed" }
            throw RunError.baselineDidNotPass(
                record: baseline, diagnosis: summary ?? "the baseline test run did not pass"
            )
        }

        // The post-hang recovery semantics(b): a `MutationID` embedded into more than one target lands in a
        // different chunk per target, so whether it is finalized is a question for the run-wide ledger.
        let ledger = try SharedPlacementLedger(programs: programs)

        // The per-mutant limit, resolved exactly the way isolated mode
        // resolves its own (`MutationRunner.establishBaseline` ->
        // `TimeoutController.recordingBaseline`): adaptively, from the
        // measured duration of *this* run's own baseline test execution,
        // falling back to the configured ceiling when the baseline reported
        // no test duration at all. Never the baseline's own limit — a
        // baseline runs the whole unmutated suite once, one token run runs
        // one mutant, and conflating the two is what made a hanging schemata
        // mutant cost 600 s where isolated mode spent 186 s (see `timeouts`).
        //
        // The controller itself — not a single pre-resolved `Double` — is
        // threaded down to every chunk/entry from here on: each embedded
        // entry has its own `selectedTests` (resolved in `runPrimary`, the
        // same call site isolated mode's own `prepare` resolves it at), and
        // `TimeoutController.mutantLimitSeconds(selectedTests:)` needs the
        // live controller so an entry without a usable selection still falls
        // back to this whole-suite-scaled value, while an entry with a
        // known, non-empty selection whose tests all have a baseline duration
        // is bounded from those durations instead — see that method's own doc comment.

        let resolvedTimeoutController = resolveTimeouts(established, baselineSeconds: baseline.testDurationSeconds)

        // Bounded fan-out (mirrors `MutationRunner.evaluate`'s own "one in,
        // one out" `TaskGroup` pattern): at most `split.chunks` chunks in flight
        // at once (`workers` for a plan big enough to use them). `workers: 1` launches the next chunk only once
        // `group.next()` yields the previous one's result, which is exactly
        // today's sequential order — same chunk-start snapshot point, same
        // ledger record point, same `buildFailureEvents`
        // accumulation order as the old `for program in programs` loop.
        let embeddedMutants = programs.reduce(0) { $0 + $1.entries.filter(\.isEmbedded).count }
        let split = WorkerSplit(
            workers: workers, chunks: programs.count, mutants: embeddedMutants, minMutantsPerChunk: minMutantsPerChunk
        )
        let buildSandboxes = SchemataBuildSandboxPool(namePrefix: "slot-" + ContentHash.shortDigest(of: planID + workUnitID, length: 12))
        let chunkContext = ChunkRunContext(
            timeoutController: resolvedTimeoutController, perTestCoverage: perTestCoverage, coverage: coverage,
            ledger: ledger, split: split,
            buildSandboxes: buildSandboxes
        )
        var buildFailureEvents: [SharedChunkBuildFailureEvent] = []
        var infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent] = []

        // Fewer chunks than workers leave the idle workers' cores to the builds that do run.
        await JobBudget.withConcurrency(split.chunks) {
            await withTaskGroup(of: ChunkTaskOutcome.self) { group in
                var remainingPrograms = programs.makeIterator()

                for _ in 0 ..< split.chunks {
                    guard let program = remainingPrograms.next() else { break }
                    group.addTask {
                        await self.runChunkTracked(program, context: chunkContext)
                    }
                }

                while let result = await group.next() {
                    buildFailureEvents.append(contentsOf: result.buildFailureEvents)
                    infrastructureFallbackEvents.append(contentsOf: result.infrastructureFallbackEvents)
                    if !Task.isCancelled, let program = remainingPrograms.next() {
                        group.addTask {
                            await self.runChunkTracked(program, context: chunkContext)
                        }
                    }
                }
            }
        }

        await buildSandboxes.drain(workspaces: session.workspaces)

        // An abort outranks everything. A cancel is not an error: it returns what settled before it.
        try monitor.throwIfAborted()
        let interrupted = Task.isCancelled

        // All-or-nothing per MutationID, never per placement (see `PlacementLedger.settlement`): never merge a
        // schemata result for one target with an isolated-fallback result for another. A cancelled run settles
        // only the MutationIDs every placement of which settled (`partialSettlement`).
        let snapshot = await ledger.snapshot()
        let settlement = try interrupted ? snapshot.partialSettlement() : snapshot.settlement()
        var dynamicFallbackReasons = settlement.fallbacks
        let grouped = try Self.divertUnscorableMultiTarget(
            settlement.scored.map(Self.group), into: &dynamicFallbackReasons
        )
        if interrupted {
            // The archive must describe the report: nothing is archived for a mutation without a result.
            let scored = Set(grouped.map { $0.verdict.mutationRef.mutationID })
            let embedded = programs.flatMap { $0.entries.filter(\.isEmbedded).map(\.mutationID) }
            withdrawArchived(Set(embedded).subtracting(scored).sorted { $0.rawValue < $1.rawValue })
        } else {
            withdrawArchived(dynamicFallbackReasons.keys.sorted { $0.rawValue < $1.rawValue })
        }
        let verdicts = grouped.map { $0.verdict }
        let results = try grouped.map {
            try Self.projectAggregate($0, points: points, planID: planID, workUnitID: workUnitID)
        }
        if !interrupted { await storeInResultCache(grouped, results: results, fallbacks: dynamicFallbackReasons) }
        // Deterministic order (sorted, not orchestration/completion order),
        // the same discipline `SchemataChunkPlanner`'s own chunk IDs use.
        let isolatedFallbacks = dynamicFallbackReasons.map { DynamicFallback(mutationID: $0.key, reason: $0.value) }
            .sorted { $0.mutationID.rawValue < $1.mutationID.rawValue }
        return Outcome(
            baseline: baseline, results: results, multiTargetVerdicts: verdicts, isolatedFallbacks: isolatedFallbacks,
            sharedChunkBuildFailureEvents: buildFailureEvents,
            infrastructureFallbackEvents: infrastructureFallbackEvents, interrupted: interrupted
        )
    }
}
