import Foundation
import MutationModel
import SwiftFrontend

/// Per-chunk sandbox, build and finalization steps for `SchemataMutationRunner`.
extension SchemataMutationRunner {
    /// One chunk's contribution to the whole run: its entries' own
    /// outcomes, plus any shared chunk build-failure attribution aggregate build-failure
    /// events it generated (at most one in practice — a chunk stops as
    /// soon as any build attempt, initial or recovery, fails — but kept as
    /// an array rather than an `Optional` so accumulation at every call
    /// site is uniform, never a special case).
    struct ChunkRunResult {
        let outcomes: [EntryRunOutcome]
        let buildFailureEvents: [SharedChunkBuildFailureEvent]
        let infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent]

        static let empty = ChunkRunResult(outcomes: [], buildFailureEvents: [], infrastructureFallbackEvents: [])

        init(
            outcomes: [EntryRunOutcome], buildFailureEvents: [SharedChunkBuildFailureEvent],
            infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent]
        ) {
            self.outcomes = outcomes
            self.buildFailureEvents = buildFailureEvents
            self.infrastructureFallbackEvents = infrastructureFallbackEvents
        }

        /// Positional convenience for `runEntries`'s own several early-return
        /// sites, which repeatedly reconstruct this from the same three
        /// loop-local accumulators — the keyword form's three long labels
        /// made every one of those sites needlessly wide.
        init(
            _ outcomes: [EntryRunOutcome], _ buildFailureEvents: [SharedChunkBuildFailureEvent],
            _ infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent]
        ) {
            self.outcomes = outcomes
            self.buildFailureEvents = buildFailureEvents
            self.infrastructureFallbackEvents = infrastructureFallbackEvents
        }
    }

    func runChunk(
        _ program: SchemataProgram,
        context: ChunkRunContext
    ) async -> ChunkRunResult {
        let embeddedEntries = program.entries.filter(\.isEmbedded)
        guard !embeddedEntries.isEmpty, !Task.isCancelled else { return .empty }
        // A chunk that starts after the run began aborting on an unverified
        // cleanup builds and runs nothing. `run()` throws, so this is never
        // reported.
        guard RunContainmentMonitor.current?.isAborted != true else { return .empty }

        // A chunk whose every entry the baseline coverage proves never executed has nothing to build or run: each entry
        // settles as `prepareDispatch` settles it (the same `.knownUncovered` fallback, so isolated mode scores the
        // identical `noCoverage` verdict), and the chunk build, receipt and entry loop would only precede that.
        if embeddedEntries.allSatisfy({ isKnownUncovered($0, coverage: context.coverage) }) {
            return ChunkRunResult(
                outcomes: embeddedEntries.map { .isolatedFallback(mutationID: $0.mutationID, reason: .knownUncovered) },
                buildFailureEvents: [], infrastructureFallbackEvents: []
            )
        }

        let slot: SchemataBuildSlot
        let sandbox: Sandbox
        do {
            let sandboxCreateStart = GateTimingRecorder.shared.now()
            (slot, sandbox) = try await leaseBuildSandbox(context: context)
            await GateTimingRecorder.shared.record("chunk.sandboxCreate", chunkID: program.chunkID, start: sandboxCreateStart)
        } catch {
            let outcomes = embeddedEntries.compactMap {
                infrastructureFailureResult(for: $0, reason: "the chunk sandbox could not be created: \(error)")
            }.map(EntryRunOutcome.verified)
            return ChunkRunResult(outcomes: outcomes, buildFailureEvents: [], infrastructureFallbackEvents: [])
        }
        // Another chunk may have tripped the monitor while this one was
        // creating its sandbox.
        guard RunContainmentMonitor.current?.isAborted != true else {
            await release(slot, tainted: true)
            return .empty
        }

        let result = await runChunk(
            program, entries: embeddedEntries, in: sandbox, slot: slot, context: context
        )
        // A cancelled or aborting chunk may have left a process or a half-written product in the sandbox.
        await release(slot, tainted: Task.isCancelled || RunContainmentMonitor.current?.isAborted == true)
        return await rerunningPerLowererIfMergedBuildFailed(
            result, program: program, embeddedEntries: embeddedEntries, context: context
        )
    }

    /// A pool slot and its sandbox, materialized for a new chunk. A warm sandbox that cannot be refreshed (a test left
    /// a read-only directory in it, say) is destroyed and replaced by a cold one, once; a cold failure is final.
    private func leaseBuildSandbox(context: ChunkRunContext) async throws -> (SchemataBuildSlot, Sandbox) {
        let key = SchemataBuildSandboxPool.Key(
            toolchainHash: toolchainHash, buildArgumentsHash: buildArgumentsHash,
            inputClosureDigest: try await session.workspaces.inputClosureDigest()
        )
        while true {
            let lease = try await context.buildSandboxes.lease(key: key, workspaces: session.workspaces)
            let slot = SchemataBuildSlot(lease: lease, pool: context.buildSandboxes)
            do {
                let sandbox = try await session.workspaces.createSandbox(id: lease.id)
                if lease.isWarm {
                    // The pool only reuses a slot whose post-build state was recorded; without it nothing can be vouched for.
                    guard let recorded = lease.recordedBuildState else { throw SchemataBuildSlotError.warmSlotWithoutRecord }
                    try await session.workspaces.discardRunResidue(in: sandbox)
                    try await session.workspaces.pruneBuildState(in: sandbox, keeping: recorded)
                }
                return (slot, sandbox)
            } catch {
                await release(slot, tainted: true)
                if !lease.isWarm { throw error }
            }
        }
    }

    /// Hands the slot back to the pool; a tainted one is destroyed there, so the next chunk builds cold.
    private func release(_ slot: SchemataBuildSlot, tainted: Bool) async {
        if tainted { await slot.pool.taint(slot.lease) }
        await slot.pool.release(slot.lease, workspaces: session.workspaces)
    }

    /// A program that lowers several lowerers' points into one build and did not compile as a whole proves nothing
    /// about any one lowerer's own points (that is what a shared chunk build failure always meant), so the same
    /// mutations are run as the per-lowerer programs they were before programs were merged, each in a fresh sandbox
    /// with its own build. Only a failure of the whole chunk's first build qualifies: a chunk that built and ran, or
    /// failed for any other reason, is returned as it is. The per-lowerer programs are never merged again.
    private func rerunningPerLowererIfMergedBuildFailed(
        _ result: ChunkRunResult, program: SchemataProgram, embeddedEntries: [SchemataPlanEntry], context: ChunkRunContext
    ) async -> ChunkRunResult {
        guard let perLowerer = program.perLowererPrograms,
              result.buildFailureEvents.count == 1, result.outcomes.count == embeddedEntries.count,
              result.outcomes.allSatisfy({
                  if case .isolatedFallback(_, .sharedChunkBuildFailure) = $0 { return true }
                  return false
              }),
              !Task.isCancelled, RunContainmentMonitor.current?.isAborted != true,
              let programs = try? perLowerer()
        else { return result }
        StderrDiagnostics.note(
            "schemata: the merged chunk \(program.chunkID.prefix(12)) did not build; running its \(programs.count) per-lowerer chunks instead"
        )
        var outcomes: [EntryRunOutcome] = []
        var buildFailureEvents: [SharedChunkBuildFailureEvent] = []
        var infrastructureFallbackEvents: [SchemataInfrastructureFallbackEvent] = []
        for each in programs {
            if Task.isCancelled { break }
            let rerun = await runChunk(each, context: context)
            outcomes.append(contentsOf: rerun.outcomes)
            buildFailureEvents.append(contentsOf: rerun.buildFailureEvents)
            infrastructureFallbackEvents.append(contentsOf: rerun.infrastructureFallbackEvents)
        }
        return ChunkRunResult(
            outcomes: outcomes, buildFailureEvents: buildFailureEvents, infrastructureFallbackEvents: infrastructureFallbackEvents
        )
    }

    func runChunk(
        _ program: SchemataProgram, entries embeddedEntries: [SchemataPlanEntry], in sandbox: Sandbox,
        slot: SchemataBuildSlot, context: ChunkRunContext
    ) async -> ChunkRunResult {
        switch await prepareChunkState(program: program, entries: embeddedEntries, in: sandbox, slot: slot) {
        case let .failed(outcomes, buildFailureEvent, infrastructureFallbackEvent):
            return ChunkRunResult(
                outcomes: outcomes, buildFailureEvents: buildFailureEvent.map { [$0] } ?? [],
                infrastructureFallbackEvents: infrastructureFallbackEvent.map { [$0] } ?? []
            )
        case let .ready(state):
            let lanes = await laneCount(entryCount: embeddedEntries.count, context: context)
            if lanes > 1, let result = await runEntriesInLanes(
                embeddedEntries, program: program, pristine: state, laneCount: lanes, context: context
            ) {
                return result
            }
            return await runEntries(
                embeddedEntries, program: program, state: state, context: context
            )
        }
    }

    /// Bundles one chunk's build product and receipt with the sandbox they
    /// were built in — the unit `prepareChunkState`/`rebuildChunkState`
    /// (the schemata timeout-isolation design) produce and every per-entry spawn consumes. Kept as a
    /// value, never mutated in place: a rebuild produces an entirely new
    /// `ChunkExecutionState`, it never patches an existing one.
    struct ChunkExecutionState {
        /// Destroyed and recreated as a unit by a recovery rebuild.
        let container: Sandbox
        let artifact: BuildArtifact
        let receipt: SchemataBuildReceipt?
        /// The pool slot the chunk's build sandbox belongs to (a lane clone carries its chunk's).
        let buildSlot: SchemataBuildSlot
        /// The workspace the chunk is built and run in.
        var sandbox: URL {
            container.workspaceRoot
        }

        /// The container's directory name, which timing spans label a chunk by.
        var chunkLabel: String {
            container.containerRoot.lastPathComponent
        }
    }

    /// `prepareChunkState`'s result: either a usable `ChunkExecutionState`,
    /// or the already-final `EntryRunOutcome`s every entry this attempt
    /// covered must be reported as (never both — this is the same
    /// exhaustive four-way split `runChunk`'s own initial build already
    /// used, kept exhaustive rather than becoming a throwing `Error` so a
    /// non-`Error` payload like `[EntryRunOutcome]` can be carried directly).
    enum ChunkPreparationOutcome {
        case ready(ChunkExecutionState)
        /// `buildFailureEvent` is non-`nil` only for the typed-`BuildFailure`
        /// shape (shared chunk build-failure attribution); `infrastructureFallbackEvent` is
        /// non-`nil` only for the build-receipt-unavailable shape. Mutually
        /// exclusive in practice (each failure path populates at most one),
        /// kept as two separate optionals rather than one combined enum so
        /// each aggregation site downstream can accumulate the two kinds
        /// into their own separate arrays without an extra unwrap.
        case failed(
            [EntryRunOutcome], buildFailureEvent: SharedChunkBuildFailureEvent? = nil,
            infrastructureFallbackEvent: SchemataInfrastructureFallbackEvent? = nil
        )
    }

    /// The single entry point for turning a sandbox into a built,
    /// receipt-resolved chunk — used both for a chunk's initial build and
    /// (the schemata timeout-isolation design) for every mid-chunk recovery rebuild after a forced
    /// timeout-kill, so both paths route through the exact same failure
    /// handlers by construction, never by separately-maintained duplicate
    /// logic: typed `BuildFailure` -> whole-`MutationID` dynamic isolated
    /// fallback (shared chunk build-failure attribution — a shared chunk build's `BuildFailure`
    /// is chunk-level evidence, not per-mutant compile evidence, so it must
    /// not directly establish `.unviable` for entries it merely happened to
    /// contain), untyped error / nil product hash -> `infrastructureFailure`
    /// (unchanged), receipt-resolution failure -> whole-chunk
    /// `.buildReceiptUnavailable` isolated fallback — no schemata execution
    /// ever proceeds without a proven receipt.
    private func prepareChunkState(
        program: SchemataProgram, entries embeddedEntries: [SchemataPlanEntry], in container: Sandbox, slot: SchemataBuildSlot
    ) async -> ChunkPreparationOutcome {
        let outcome = await buildChunkState(program: program, entries: embeddedEntries, in: container, slot: slot)
        // Any build or receipt failure leaves a build state nothing vouches for: the slot starts cold next time.
        if case .failed = outcome { await slot.pool.taint(slot.lease) }
        return outcome
    }

    private func buildChunkState(
        program: SchemataProgram, entries embeddedEntries: [SchemataPlanEntry], in container: Sandbox, slot: SchemataBuildSlot
    ) async -> ChunkPreparationOutcome {
        let sandbox = container.workspaceRoot
        let artifact: BuildArtifact
        let chunkBuildStart = GateTimingRecorder.shared.now()
        do {
            artifact = try await build.buildSchemataChunk(loweredSources: program.loweredSources, in: sandbox)
            await GateTimingRecorder.shared.record(
                FixedCostTiming.chunkBuildSpan, chunkID: program.chunkID,
                target: embeddedEntries.first(where: \.isEmbedded)?.target, start: chunkBuildStart
            )
            // Receipt resolution launches resolver processes, so a chunk
            // build that tripped the run-level abort stops here as an
            // infrastructure failure.
            try RunContainmentMonitor.current?.throwIfAborted()
        } catch let failure as BuildFailure {
            // Chunk-level evidence only (shared chunk build-failure attribution): the shared
            // lowered program did not compile, which proves nothing about
            // any individual entry's own mutation. Every `MutationID` this
            // failed build/rebuild attempt covers falls back to isolated
            // mode as a whole — never per-placement — joining the same
            // all-or-nothing dynamic-fallback mechanism `run()` already
            // uses for activation/hang-budget fallback (see that function's
            // `PlacementLedger.settlement`). Only a subsequent
            // isolated-mode build/test, verified by `MutationVerdictVerifier`
            // exactly as it is today, may establish `.unviable` for one of
            // these `MutationID`s. `failure` itself is preserved (not
            // discarded) so the fan-out/observability event below can
            // reference its own diagnosis — one aggregate event per failed
            // chunk build, never one per affected `MutationID`.
            return .failed(
                embeddedEntries.map { .isolatedFallback(mutationID: $0.mutationID, reason: .sharedChunkBuildFailure) },
                buildFailureEvent: SharedChunkBuildFailureEvent(
                    chunkID: program.chunkID, affectedMutationCount: embeddedEntries.count, diagnosticReference: failure.diagnosis
                )
            )
        } catch {
            return .failed(embeddedEntries.compactMap {
                infrastructureFailureResult(for: $0, reason: "the chunk build could not be run: \(error)")
            }.map(EntryRunOutcome.verified))
        }

        guard artifact.productHash != nil else {
            return .failed(embeddedEntries.compactMap {
                infrastructureFailureResult(
                    for: $0, reason: "the chunk build produced no product hash, so its evidence cannot be trusted"
                )
            }.map(EntryRunOutcome.verified))
        }

        // Real per-compilation-unit, per-image LC_UUID identity (the build-time half of the image-identity proof and unit-to-image mapping)
        // — resolved through the build
        // system's own metadata (`SwiftPMCompilationUnitImageResolver`'s
        // dependency-graph reachability, or Xcode's per-target build
        // settings), never through a target-name substring match. A
        // request this stage cannot build (a malformed/missing
        // `sourceEmbeddingID` or lowerer identity on the entry itself) is
        // simply left unresolved for that one entry — `expectedImageUUIDs`
        // below falls back to the product-hash placeholder for it, the
        // same "not proven, not guessed" discipline the rest of this
        // pipeline already uses for an ambiguous mapping.
        var requestsByMutationID: [MutationID: SchemataCompilationUnitTargetRequest] = [:]
        for entry in embeddedEntries {
            guard
                let point = points[entry.mutationID],
                let sourceEmbeddingIDString = entry.sourceEmbeddingID,
                let sourceEmbeddingID = SHA256Digest(rawValue: sourceEmbeddingIDString),
                let lowererID = entry.lowererID,
                let lowererVersion = entry.lowererVersion
            else { continue }

            let compilationUnitID = CompilationUnitID.derive(
                projectIdentity: entry.projectIdentity, target: entry.target, module: entry.module,
                sourcePath: point.file, lowererID: lowererID, lowererVersion: lowererVersion
            )
            requestsByMutationID[entry.mutationID] = SchemataCompilationUnitTargetRequest(
                compilationUnitID: compilationUnitID,
                sourceEmbeddingID: sourceEmbeddingID,
                buildTarget: BuildTargetIdentity(projectIdentity: entry.projectIdentity, targetName: entry.target, moduleName: entry.module)
            )
        }

        // Two mutations in the same file (same target/module/lowerer) share
        // one compilation unit — `SchemataBuildReceipt` rightly refuses a
        // duplicate `CompilationUnitID`, so the request list passed to the
        // resolver is deduplicated by that ID before the call, not per
        // mutation.
        var uniqueRequestsByUnit: [CompilationUnitID: SchemataCompilationUnitTargetRequest] = [:]
        for request in requestsByMutationID.values {
            uniqueRequestsByUnit[request.compilationUnitID] = request
        }

        let receiptContext = SchemataBuildReceiptContext(
            planID: planID, workUnitID: workUnitID, chunkID: program.chunkID,
            toolchainHash: toolchainHash, buildArgumentsHash: buildArgumentsHash
        )
        // `SchemataBuildable.resolveSchemataBuildReceipt`'s own protocol
        // contract: fail closed (throw) when the built image cannot be
        // resolved to a provably unique identity — never resolve
        // ambiguously and never stand in a placeholder. A previous version
        // of this call absorbed that throw via a bare `try?`, letting the
        // chunk proceed with `receipt: nil` and every one of its
        // mutations scored (or not) with no proof of which built image
        // they actually reached. Receipt resolution failing is not a
        // per-mutant infrastructure failure — it means schemata itself
        // cannot vouch for this chunk at all, so every `MutationID` it
        // covers falls back to isolated mode as a whole, the identical
        // all-or-nothing shape `.sharedChunkBuildFailure` already uses for
        // a genuine compile failure.
        let receiptStart = GateTimingRecorder.shared.now()
        do {
            let receipt = try await build.resolveSchemataBuildReceipt(
                for: Array(uniqueRequestsByUnit.values), artifact: artifact, in: sandbox, context: receiptContext
            )
            await GateTimingRecorder.shared.record("chunk.receipt", chunkID: program.chunkID, start: receiptStart)
            // What the build state holds before any test ran in it: the next chunk's reuse prunes what is not here.
            do {
                await slot.pool.recordBuildState(slot.lease, try await session.workspaces.recordBuildState(in: container))
            } catch {
                await slot.pool.taint(slot.lease)
            }
            return .ready(ChunkExecutionState(container: container, artifact: artifact, receipt: receipt, buildSlot: slot))
        } catch {
            return .failed(
                embeddedEntries.map { .isolatedFallback(mutationID: $0.mutationID, reason: .buildReceiptUnavailable) },
                infrastructureFallbackEvent: SchemataInfrastructureFallbackEvent(
                    chunkID: program.chunkID, reason: .buildReceiptUnavailable,
                    affectedMutationCount: embeddedEntries.count,
                    diagnosis: "the chunk's own build receipt could not be resolved: \(error)"
                )
            )
        }
    }

    /// The timeout-isolation design's containment mechanism. Called
    /// whenever a forced timeout-kill (primary or confirmation run) is
    /// observed, for every not-yet-finalized entry the caller passes in
    /// `remainingEntries` — never a subset the caller forgot to include,
    /// since the caller (the `runEntries` scheduler) is the only place that
    /// knows which entries are still unresolved. Unconditional: the
    /// existing sandbox/build product is discarded and never reused,
    /// regardless of whether the timeout that triggered this call is later
    /// classified `.verifiedTimeout` or `.flaky` — that classification
    /// question belongs to `MutationVerdictVerifier` alone (fail-closed timeout evidence)
    /// and is never consulted here.
    ///
    /// Sandbox recreation reuses the chunk's pool slot id — `WorkspaceManager
    /// .createSandbox(id:)` is deterministic by `id`, so destroy-then-create
    /// under the same slot id always yields the same directory — freshly
    /// emptied only because the destroy is required to succeed first. The rebuild itself (once a fresh sandbox exists) routes
    /// through the exact same `prepareChunkState` every initial chunk build
    /// already uses, so a mid-chunk recovery rebuild failure is handled by
    /// the identical four-way split (the post-hang recovery semantics(d)), never a separately
    /// maintained duplicate.
    func rebuildChunkState(
        program: SchemataProgram, entries remainingEntries: [SchemataPlanEntry], state: ChunkExecutionState
    ) async -> ChunkPreparationOutcome {
        // An aborting run rebuilds nothing, so the chunk stops here; no
        // confirmation or later entry spawns either (`runSchemataToken`
        // refuses to launch). `run()` then throws, so none of these
        // placeholders is ever reported.
        if let abort = RunContainmentMonitor.current?.abortDiagnosis {
            return .failed(remainingEntries.compactMap {
                infrastructureFailureResult(for: $0, reason: "not rebuilt: the run is aborting (\(abort))")
            }.map(EntryRunOutcome.verified))
        }
        // `createSandbox` reuses this slot's directory without emptying it, so a failed destroy would leave
        // the timed-out process's residue under the "fresh" sandbox. Fail closed exactly like a recreation
        // failure: no rebuild, nothing further runs.
        do {
            try await session.workspaces.destroySandbox(state.container)
        } catch {
            await state.buildSlot.pool.taint(state.buildSlot.lease)
            return .failed(remainingEntries.compactMap {
                infrastructureFailureResult(for: $0, reason: "the timed-out chunk sandbox could not be destroyed: \(error)")
            }.map(EntryRunOutcome.verified))
        }
        let sandbox: Sandbox
        do {
            let sandboxCreateStart = GateTimingRecorder.shared.now()
            sandbox = try await session.workspaces.createSandbox(id: state.buildSlot.lease.id)
            await GateTimingRecorder.shared.record("chunk.sandboxCreate", chunkID: program.chunkID, start: sandboxCreateStart)
        } catch {
            await state.buildSlot.pool.taint(state.buildSlot.lease)
            return .failed(remainingEntries.compactMap {
                infrastructureFailureResult(for: $0, reason: "the recovery sandbox could not be recreated: \(error)")
            }.map(EntryRunOutcome.verified))
        }
        return await prepareChunkState(program: program, entries: remainingEntries, in: sandbox, slot: state.buildSlot)
    }

    /// The same derivation `runChunk`'s build-receipt resolution and the
    /// lowerer itself (`BoolLiteralSchemataLowerer.lower`) use — real
    /// compilation-unit identity, never a placeholder. Computed directly
    /// from `entry`/`point` (not read back from `runChunk`'s own per-entry
    /// request map) so this holds even for an entry that map left
    /// unresolved (a malformed `sourceEmbeddingID`, say): the chain check
    /// still has a real, derived unit to check the runtime's own report
    /// against, exactly mirroring `embeddingEvidence`'s existing
    /// `entry.lowererID ?? "unknown"` fallback discipline.
    static func compilationUnitID(for entry: SchemataPlanEntry, point: MutationPoint) -> CompilationUnitID {
        CompilationUnitID.derive(
            projectIdentity: entry.projectIdentity, target: entry.target, module: entry.module,
            sourcePath: point.file, lowererID: entry.lowererID ?? "unknown", lowererVersion: entry.lowererVersion ?? 0
        )
    }

    static func targetIdentity(for entry: SchemataPlanEntry) -> TargetExecutionIdentity {
        TargetExecutionIdentity(
            projectIdentity: entry.projectIdentity, target: entry.target, module: entry.module, product: entry.product
        )
    }

    /// Mirrors `MutationRunner.finalize` (the authoritative verdict pipeline): the schemata
    /// path's single choke point from raw observations to a verified
    /// record. Unlike `MutationRunner`, this returns the
    /// `VerifiedMutationRecord` itself rather than a projected
    /// `MutationResult` — `run()` needs every target's own record intact
    /// to build `MultiTargetVerdict`s before any one of them is picked for
    /// display.
    func finalize(
        point: MutationPoint,
        sourceApplication: SourceApplicationOutcome? = nil,
        build: BuildObservation? = nil,
        test: SingleTestObservation? = nil,
        confirmations: [ConfirmationObservation] = [],
        infrastructureFailureDiagnosis: String? = nil
    ) -> VerifiedMutationRecord {
        finalizeObserved(
            point: point, sourceApplication: sourceApplication, build: build, test: test, confirmations: confirmations,
            infrastructureFailureDiagnosis: infrastructureFailureDiagnosis
        ).record
    }

    /// `finalize`, also returning the observations the record was verified from, for the result cache.
    func finalizeObserved(
        point: MutationPoint,
        sourceApplication: SourceApplicationOutcome? = nil,
        build: BuildObservation? = nil,
        test: SingleTestObservation? = nil,
        confirmations: [ConfirmationObservation] = [],
        infrastructureFailureDiagnosis: String? = nil
    ) -> (record: VerifiedMutationRecord, observations: MutationObservations) {
        let ref = PlannedMutationRef.forPoint(point, planID: planID, workUnitID: workUnitID)
        let observations = MutationObservations(
            plannedMutation: ref,
            sourceApplication: sourceApplication,
            build: build,
            coverage: nil,
            test: test,
            confirmations: confirmations,
            infrastructureFailureDiagnosis: infrastructureFailureDiagnosis
        )
        // The verifier makes such a record `.infrastructureFailure`; this
        // makes sure the run aborts too.
        if let unverified = observations.firstUnverifiedCleanupRun {
            RunContainmentMonitor.current?.observe(unverified)
        }
        archive(observations)
        return (MutationVerdictVerifier.verify(observations, policy: session.policy), observations)
    }

    /// Writes `observations` to the run's evidence archive, when one was
    /// requested. Mirrors `MutationEvidenceAssembler.archiveEvidence`: a write
    /// failure is counted on the writer (warned once, aggregated into one
    /// operational issue) and never touches the verdict. One file per
    /// `MutationID`, so a mutation placed in several targets keeps the first
    /// target's observations and the later ones are refused (`duplicate`, counted
    /// as write failures); `verify-run` then reports a mismatch rather than
    /// trusting an archive that does not describe the merged verdict.
    func archive(_ observations: MutationObservations) {
        guard let evidenceArchive else { return }
        do {
            try evidenceArchive.record(observations)
        } catch {
            let diagnosis = "evidence archive write failed for \(observations.plannedMutation.mutationID): \(error)"
            if evidenceArchive.noteWriteFailure(diagnosis) {
                StderrDiagnostics.warning("\(diagnosis) (further archive write failures are counted, not repeated)")
            }
        }
    }

    /// Withdraws what was archived for mutations handed to isolated execution, whose own observations
    /// are the ones that describe their results.
    func withdrawArchived(_ mutationIDs: some Sequence<MutationID>) {
        guard let evidenceArchive else { return }
        for mutationID in mutationIDs {
            do {
                try evidenceArchive.discard(mutationID: mutationID.rawValue)
            } catch {
                let diagnosis = "evidence archive write failed for \(mutationID): \(error)"
                if evidenceArchive.noteWriteFailure(diagnosis) {
                    StderrDiagnostics.warning("\(diagnosis) (further archive write failures are counted, not repeated)")
                }
            }
        }
    }

    /// The same `MutationObservations` shape `finalize` will eventually
    /// verify, built early so `runEntry` can ask `MutationVerdictVerifier
    /// .confirmationRequirement` whether a confirmation is needed *before*
    /// deciding to gather one — mirrors `finalize`'s own construction
    /// exactly (confirmations always empty here; that is the question this
    /// exists to answer, not something it can already know).
    func preliminaryObservations(
        point: MutationPoint, sourceApplication: SourceApplicationOutcome, build: BuildObservation, test: SingleTestObservation
    ) -> MutationObservations {
        MutationObservations(
            plannedMutation: PlannedMutationRef.forPoint(point, planID: planID, workUnitID: workUnitID),
            sourceApplication: sourceApplication, build: build, coverage: nil, test: test
        )
    }
}
