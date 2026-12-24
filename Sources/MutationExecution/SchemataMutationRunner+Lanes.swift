import MutationModel
import SwiftFrontend

/// Entry lanes: one chunk build, several concurrent test runs.
///
/// A chunk is the unit of build work, but each of its entries is its own test run. Running the entries one after
/// another (`runEntries`) ties test parallelism to the number of chunks, so merging chunks to save builds would cut
/// concurrency to the chunk count. Here the built chunk workspace stays pristine and never runs a test: each lane is
/// a copy-on-write clone of it (`WorkspaceManager.cloneSandbox`) and pulls the chunk's entries from one queue.
///
/// - Test writes: a run writes only below its lane's workspace; the evidence directory and `RunID` were already per
///   entry (`prepareDispatch`), and now live in the lane's own workspace.
/// - Timeouts: a forced kill leaves only that lane's workspace uncontained. The lane is re-cloned from the pristine
///   workspace (no rebuild) before its next spawn — the confirmation of a timed-out primary, or the next entry —
///   and the other lanes never see it. A failed re-clone ends the chunk exactly as a failed rebuild does, and
///   entries already running in other lanes finish normally.
/// - Build state: every clone is byte-identical to the pristine build, so the one receipt proves all of them.
/// - Confirmations stay in the lane of their primary run.
/// - Hang budget: counted across the lanes; an overflow stops the queue, entries in flight finish, and the
///   not-started and already-seen entries close out as `runEntries` does.
extension SchemataMutationRunner {
    /// How many lanes `entryCount` entries of one chunk run in: more than one only when the budget leaves room, the
    /// adapter runs in clones, and the volume can clone a tree. A chunk the lanes do not apply to is `runEntries`'.
    func laneCount(entryCount: Int, context: ChunkRunContext) async -> Int {
        guard context.split.lanes > 1, entryCount > 1,
              testAdapterCapability(SchemataClonedWorkspaceTestable.self, for: test)?.runsSchemataTokensInClonedWorkspaces == true,
              await session.workspaces.supportsTreeClone()
        else { return 1 }
        return min(context.split.lanes, entryCount)
    }

    /// Hands out entries and keeps what the lanes report, in one place so concurrent lanes never share mutable state.
    actor LaneLedger {
        private let entryCount: Int
        private let hangBudget: Int
        private var nextIndex = 0
        private var stopped = false
        private(set) var aborted = false
        private var outcomesByIndex: [Int: EntryRunOutcome] = [:]
        private var failureOutcomes: [EntryRunOutcome] = []
        private var hangCount = 0
        private(set) var overflowed = false

        init(entryCount: Int, hangBudget: Int) {
            self.entryCount = entryCount
            self.hangBudget = hangBudget
        }

        /// The next entry to run, `nil` when the queue is stopped or the run is cancelled: an entry spawned after a
        /// cancel is killed at once and only yields a termination artifact.
        func take() -> Int? {
            guard !stopped, !Task.isCancelled, nextIndex < entryCount else { return nil }
            defer { nextIndex += 1 }
            return nextIndex
        }

        var hasUnstarted: Bool { !stopped && !Task.isCancelled && nextIndex < entryCount }

        /// Records a finalized entry; `true` when it tipped the chunk over its hang budget (the queue is stopped).
        func settled(_ index: Int, _ outcome: EntryRunOutcome, verifiedTimeout: Bool) -> Bool {
            outcomesByIndex[index] = outcome
            if verifiedTimeout { hangCount += 1 }
            if hangCount > hangBudget {
                overflowed = true
                stopped = true
            }
            return overflowed
        }

        /// Ends the chunk's queue after a failed re-clone: returns the indices of every entry that had not started, which
        /// the caller reports. Whoever stopped the queue first owns those entries: after a hang-budget overflow they
        /// are the overflow closure's (isolated fallback, as the serial scheduler reports them), so nothing is returned
        /// and `aborted` stays `false`; after an earlier abort there is nothing left to report.
        func abort() -> [Int] {
            guard !stopped else { return [] }
            stopped = true
            aborted = true
            return Array(nextIndex ..< entryCount)
        }

        func recordFailures(_ outcomes: [EntryRunOutcome]) { failureOutcomes.append(contentsOf: outcomes) }

        /// Indices that were handed out (finalized or not) and those never handed out.
        var startedCount: Int { nextIndex }

        func finalOutcomes() -> (byIndex: [EntryRunOutcome], failures: [EntryRunOutcome]) {
            (outcomesByIndex.sorted { $0.key < $1.key }.map(\.value), failureOutcomes)
        }
    }

    /// An entry the baseline coverage already proves is never executed runs no test (`prepareDispatch`).
    func isKnownUncovered(_ entry: SchemataPlanEntry, coverage: CoverageMap?) -> Bool {
        points[entry.mutationID].map { coverage?.isKnownUncovered($0) == true } ?? false
    }

    private func isKnownUncovered(_ entry: SchemataPlanEntry, context: ChunkRunContext) -> Bool {
        isKnownUncovered(entry, coverage: context.coverage)
    }

    /// The tests the chunk's entries will run, together: `nil` (the whole configured suite) as soon as one entry runs
    /// it unnarrowed.
    private func controlSelection(_ entries: [SchemataPlanEntry], context: ChunkRunContext) -> Set<TestIdentifier>? {
        var union = Set<TestIdentifier>()
        for entry in entries where !isKnownUncovered(entry, context: context) {
            guard let point = points[entry.mutationID],
                  let selected = context.perTestCoverage?.selection(for: point, originalSource: originalSources[point.file]),
                  !selected.isEmpty
            else { return nil }
            union.formUnion(selected)
        }
        return union.isEmpty ? nil : union
    }

    /// Runs the chunk's entries in `laneCount` lanes. `nil` when lanes cannot be set up safely before any entry ran:
    /// the caller then runs the chunk's entries serially in the built workspace, exactly as before lanes existed.
    ///
    /// Setup, in this order: a template clone of the built workspace (never run, never exposed: the source of every
    /// lane and re-clone); the lane clones; the original workspace made read-only (`SchemataWorkspaceLock`), so a
    /// test writing it through a path compiled into the test binary fails instead of racing with the other lanes; and
    /// an unmutated, token-less run of the whole configured suite in lane 0. That control must pass, as the baseline
    /// did: if the suite only fails here because of the lock (or for any other reason the lanes introduce), no lane
    /// verdict is ever taken from it. Lane 0 is re-cloned afterwards, so the control leaves nothing behind.
    func runEntriesInLanes(
        _ embeddedEntries: [SchemataPlanEntry], program: SchemataProgram, pristine: ChunkExecutionState,
        laneCount: Int, context: ChunkRunContext
    ) async -> ChunkRunResult? {
        // Entries known to be uncovered run no test, so a chunk with fewer than two others gains nothing from lanes.
        guard embeddedEntries.filter({ !isKnownUncovered($0, context: context) }).count > 1 else { return nil }
        func unavailable(_ reason: String) -> ChunkRunResult? {
            StderrDiagnostics.warning("entry lanes unavailable for chunk \(program.chunkID): \(reason); running its entries one at a time")
            return nil
        }
        let cloneStart = GateTimingRecorder.shared.now()
        var clones: [Sandbox] = []
        let root = pristine.container.containerRoot
        var restore: SchemataWorkspaceLock.Restore?
        func tearDown() async {
            if let restore { await Task.detached { SchemataWorkspaceLock.unlock(root, restoring: restore) }.value }
            for clone in clones { try? await session.workspaces.destroySandbox(clone) }
        }
        let template: ChunkExecutionState
        var laneStates: [ChunkExecutionState] = []
        do {
            let templateSandbox = try await session.workspaces.cloneSandbox(pristine.container, id: "\(program.chunkID)#template")
            clones.append(templateSandbox)
            template = ChunkExecutionState(
                container: templateSandbox, artifact: pristine.artifact, receipt: pristine.receipt, buildSlot: pristine.buildSlot
            )
            for lane in 0 ..< laneCount {
                let sandbox = try await session.workspaces.cloneSandbox(template.container, id: Self.laneID(program, lane))
                clones.append(sandbox)
                laneStates.append(ChunkExecutionState(
                    container: sandbox, artifact: pristine.artifact, receipt: pristine.receipt, buildSlot: pristine.buildSlot
                ))
            }
            restore = try await Task.detached { try SchemataWorkspaceLock.lock(root) }.value
        } catch {
            await tearDown()
            return unavailable("\(error)")
        }
        await GateTimingRecorder.shared.record("chunk.laneClone", chunkID: program.chunkID, start: cloneStart)

        // The unmutated control runs what the entries will run: the union of their selections (the whole suite when any
        // entry runs it unnarrowed), so a test that cannot pass in a lane shows here, once, not in every verdict.
        if RunContainmentMonitor.current?.isAborted == true || Task.isCancelled {
            await tearDown()
            return unavailable("the run is aborting or cancelled")
        }
        let selection = controlSelection(embeddedEntries, context: context)
        let controlLimit = context.timeoutController.mutantLimitSeconds(selectedTests: selection)
        let control = try? await test.runSchemataToken(
            pristine.artifact, in: laneStates[0].sandbox, timeoutSeconds: controlLimit, environment: [:], selectedTests: selection
        )
        if let control { RunContainmentMonitor.current?.observe(control) }
        guard control?.status == .passed, !Task.isCancelled else {
            await tearDown()
            return unavailable("the unmutated control run did not pass in a lane (\(control?.status.rawValue ?? "not started"))")
        }
        switch await recloneLane(0, program: program, pristine: template, current: laneStates[0]) {
        case let .success(fresh): laneStates[0] = fresh
        case let .failure(failure):
            await tearDown()
            return unavailable(failure.reason)
        }

        let (result, finalStates) = await JobBudget.withConcurrency(context.split.chunks * laneCount) {
            await self.driveLanes(embeddedEntries, program: program, pristine: template, laneStates: laneStates, context: context)
        }
        for state in finalStates { clones.append(state.container) }
        await tearDown()
        return result
    }

    private static func laneID(_ program: SchemataProgram, _ lane: Int) -> String { "\(program.chunkID)#lane\(lane)" }

    private func driveLanes(
        _ embeddedEntries: [SchemataPlanEntry], program: SchemataProgram, pristine: ChunkExecutionState,
        laneStates: [ChunkExecutionState], context: ChunkRunContext
    ) async -> (ChunkRunResult, [ChunkExecutionState]) {
        let ledger = LaneLedger(entryCount: embeddedEntries.count, hangBudget: maxVerifiedTimeoutsPerChunk)
        var laneStates = laneStates

        // Batched primaries run first, in lane 0, exactly as in the serial scheduler; their members are not queued
        // again. A forced kill among them leaves lane 0 uncontained.
        let batched = await prepareBatchedPrimaries(
            embeddedEntries, state: laneStates[0], timeoutController: context.timeoutController,
            perTestCoverage: context.perTestCoverage, coverage: context.coverage
        )
        if batched.containmentPending, !Task.isCancelled {
            switch await recloneLane(0, program: program, pristine: pristine, current: laneStates[0]) {
            case let .success(fresh): laneStates[0] = fresh
            case let .failure(failure):
                let outcomes = embeddedEntries.compactMap {
                    infrastructureFailureResult(for: $0, reason: failure.reason)
                }.map(EntryRunOutcome.verified)
                return (ChunkRunResult(outcomes: outcomes, buildFailureEvents: [], infrastructureFallbackEvents: []), laneStates)
            }
        }

        let states = laneStates
        let job = LaneJob(
            entries: embeddedEntries, program: program, pristine: pristine, batched: batched, ledger: ledger, context: context
        )
        var finalStates: [ChunkExecutionState] = []
        await withTaskGroup(of: ChunkExecutionState.self) { group in
            for lane in 0 ..< states.count {
                group.addTask {
                    await self.runLane(lane, state: states[lane], job: job)
                }
            }
            for await final in group { finalStates.append(final) }
        }

        var (outcomes, failures) = await ledger.finalOutcomes()
        outcomes.append(contentsOf: failures.sorted { $0.mutationID.rawValue < $1.mutationID.rawValue })
        if await ledger.overflowed {
            // Entries a failed re-clone already reported are not started ones again.
            let started = await ledger.startedCount
            let latest = await context.ledger.snapshot()
            outcomes.append(contentsOf: hangBudgetOverflowClosure(
                seen: Array(embeddedEntries[..<started]),
                notStarted: await ledger.aborted ? [] : Array(embeddedEntries[started...]),
                ledger: latest
            ))
        }
        return (ChunkRunResult(outcomes: outcomes, buildFailureEvents: [], infrastructureFallbackEvents: []), finalStates)
    }

    /// What every lane of one chunk shares.
    private struct LaneJob: Sendable {
        let entries: [SchemataPlanEntry]
        let program: SchemataProgram
        let pristine: ChunkExecutionState
        let batched: BatchedPrimaries
        let ledger: LaneLedger
        let context: ChunkRunContext
    }

    private func runLane(_ lane: Int, state initialState: ChunkExecutionState, job: LaneJob) async -> ChunkExecutionState {
        let (entries, program, pristine, batched, ledger, context) = (
            job.entries, job.program, job.pristine, job.batched, job.ledger, job.context
        )
        var state = initialState
        while let index = await ledger.take() {
            let entry = entries[index]
            let primary = await primaryOutcomeOrPrefetched(
                batched.outcomes[entry.mutationID], entry: entry, state: state, timeoutController: context.timeoutController,
                perTestCoverage: context.perTestCoverage, coverage: context.coverage
            )
            guard let settled = await settleEntry(
                entry, primary: primary, state: state,
                containBeforeConfirmation: { current in
                    await self.recloneOrAbort(lane, job: job, current: current, protecting: [entry])
                }
            ) else { return state }
            state = settled.state
            let overflowed = await ledger.settled(index, settled.outcome, verifiedTimeout: settled.verifiedTimeout)
            await context.chunkProgress?.entrySettled(settled.outcome)
            // Overflow closes the chunk out; nothing left to protect. Otherwise, as in the serial scheduler, a lane
            // is made safe only when it has a next entry to run.
            if overflowed { return state }
            if settled.rawTimedOut, await ledger.hasUnstarted {
                guard let fresh = await recloneOrAbort(lane, job: job, current: state, protecting: []) else { return state }
                state = fresh
            }
        }
        return state
    }

    private struct LaneResetFailure: Error { let reason: String }

    /// Replaces a lane's workspace with a fresh clone of the pristine build.
    private func recloneLane(
        _ lane: Int, program: SchemataProgram, pristine: ChunkExecutionState, current: ChunkExecutionState
    ) async -> Result<ChunkExecutionState, LaneResetFailure> {
        // An aborting run clones nothing, so the lane stops; `run()` then throws, so no placeholder is reported.
        if let abort = RunContainmentMonitor.current?.abortDiagnosis {
            return .failure(LaneResetFailure(reason: "not recloned: the run is aborting (\(abort))"))
        }
        let start = GateTimingRecorder.shared.now()
        do {
            try await session.workspaces.destroySandbox(current.container)
        } catch {
            return .failure(LaneResetFailure(reason: "the timed-out lane workspace could not be destroyed: \(error)"))
        }
        do {
            let sandbox = try await session.workspaces.cloneSandbox(pristine.container, id: Self.laneID(program, lane))
            await GateTimingRecorder.shared.record("chunk.laneReclone", chunkID: program.chunkID, start: start)
            return .success(ChunkExecutionState(
                container: sandbox, artifact: pristine.artifact, receipt: pristine.receipt, buildSlot: pristine.buildSlot
            ))
        } catch {
            return .failure(LaneResetFailure(reason: "the lane workspace could not be recloned: \(error)"))
        }
    }

    /// `recloneLane`, and on failure the whole chunk's: `protecting` (entries already taken but not finalized) and
    /// every entry not yet started get an infrastructure failure, the queue ends, and `nil` is returned. Entries
    /// running in other lanes finish normally.
    private func recloneOrAbort(
        _ lane: Int, job: LaneJob, current: ChunkExecutionState, protecting: [SchemataPlanEntry]
    ) async -> ChunkExecutionState? {
        let (program, pristine, entries, ledger) = (job.program, job.pristine, job.entries, job.ledger)
        // A cancelled run takes no further entry, so the lane stops instead of being made safe.
        if Task.isCancelled { return nil }
        switch await recloneLane(lane, program: program, pristine: pristine, current: current) {
        case let .success(fresh):
            return fresh
        case let .failure(failure):
            let unstarted = await ledger.abort().map { entries[$0] }
            let outcomes = (protecting + unstarted).compactMap {
                infrastructureFailureResult(for: $0, reason: failure.reason)
            }.map(EntryRunOutcome.verified)
            await ledger.recordFailures(outcomes)
            return nil
        }
    }
}
