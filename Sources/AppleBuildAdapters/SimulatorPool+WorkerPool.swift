import Foundation
import MutationExecution
import MutationModel

public extension SimulatorPool {
    // MARK: - Worker-pool cloning

    /// Prefix of every clone name this tool creates. A naming convention only: it
    /// is never evidence of ownership. A device is ours only if `SimulatorCloneLedger`
    /// recorded its creation (exact unique name, and UDID once verified).
    static let clonePrefix = "mutantkit-clone-"

    /// How long an unbound record (clone intent, device never seen) is kept before recovery
    /// concludes the clone was never created: `simctl clone` can outlive a killed client.
    static let unboundRecordGraceSeconds: TimeInterval = ToolBudgets.unboundCloneRecordGraceSeconds

    /// What `recoverAbandonedClones()` did.
    struct CloneRecoveryReport: Sendable, Equatable {
        /// UDIDs of abandoned clones that were deleted.
        public var deleted: [String] = []
        /// Anything left undone, with the reason; the records are kept for a later run.
        public var failures: [String] = []
        /// Records of clones whose device has not appeared yet and are too recent to give
        /// up on (the service may still be creating them); kept for a later run.
        public var pending: [String] = []

        public init() {}
    }

    enum SimulatorCloneError: Error, CustomStringConvertible, Sendable {
        case cloneFailed(source: String, detail: String)
        case cloneNotFound(udid: String)
        case bootFailed(udid: String, detail: String)
        /// The ownership record could not be opened or written; no clone was attempted
        /// (or, after creation, it was removed by its recorded name).
        case ownershipUnavailable(detail: String)
        /// `simctl clone` reported a UDID whose device does not carry the unique name
        /// this clone was registered under, so it is not proven ours and is left alone.
        case cloneIdentityMismatch(udid: String, expectedName: String)
        /// A failed provision could not fully undo itself. The undeleted clones stay in
        /// the ownership ledger and are removed by the next `recoverAbandonedClones()`.
        case rollbackIncomplete(cause: String, undeleted: [String], baseRestored: Bool)

        public var description: String {
            switch self {
            case let .cloneFailed(source, detail):
                "Could not clone simulator \(source): \(detail)"
            case let .cloneNotFound(udid):
                "simctl clone reported UDID \(udid), but it does not appear in `simctl list` afterward."
            case let .bootFailed(udid, detail):
                "Clone \(udid) could not be booted: \(detail)"
            case let .ownershipUnavailable(detail):
                "Could not record simulator clone ownership: \(detail)"
            case let .cloneIdentityMismatch(udid, expectedName):
                "simctl clone reported UDID \(udid), but that device is not named \(expectedName); left untouched."
            case let .rollbackIncomplete(cause, undeleted, baseRestored):
                "\(cause); rollback incomplete (undeleted clones: \(undeleted.isEmpty ? "none" : undeleted.joined(separator: ", ")), "
                    + "base \(baseRestored ? "restored" : "NOT restored"))"
            }
        }
    }

    /// Clones `source` via `simctl clone`, then re-lists devices so the
    /// clone's full `SimulatorDevice` record (name, runtime, state) is
    /// known — `simctl clone` itself only ever prints the new UDID, never
    /// the rest of the record.
    ///
    /// Does **not** boot or lease the clone; callers needing a ready
    /// device call `prepare(udid:)` afterward, same as any other device —
    /// cloning and booting are kept as separate steps for the same reason
    /// leasing and booting already are (see this type's own doc comment).
    func cloneDevice(from source: SimulatorDevice, label: String, owner: ProvisionToken? = nil) async throws -> SimulatorDevice {
        let ledger = try openedCloneLedger()
        let name = ledger.nextName(prefix: Self.clonePrefix, label: label)
        // Durable before the clone exists: whatever happens next (cancellation, lost or
        // truncated stdout, a crash), the unique name identifies the device as ours.
        do {
            try ledger.register(name: name, sourceUDID: source.udid)
        } catch {
            throw SimulatorCloneError.ownershipUnavailable(detail: "\(error)")
        }

        let result: ProcessResult
        do {
            result = try await runProcess(
                ToolPaths.xcrun, ["simctl", "clone", source.udid, name],
                workingDirectory, timeoutSeconds
            )
        } catch is CancellationError {
            // The client was killed; the service may still finish the clone.
            _ = await reclaimUncancelled(name: name, in: ledger, owner: owner)
            throw CancellationError()
        } catch {
            _ = await reclaimUncancelled(name: name, in: ledger, owner: owner)
            throw SimulatorCloneError.cloneFailed(source: source.udid, detail: "\(error)")
        }

        guard result.succeededWithCompleteOutput else {
            // Only a clean, complete non-zero exit proves nothing was created.
            let definitive = !result.timedOut && result.terminatingSignal == nil && result.outputComplete
            let reclaimed = await reclaimUncancelled(name: name, in: ledger, absentMeansGone: definitive, owner: owner)
            throw SimulatorCloneError.cloneFailed(
                source: source.udid,
                detail: OutputRedactor.redactAndTruncate(result.combinedOutput, limit: 400)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    + (reclaimed ? "" : " (a clone named \(name) may remain; recorded for recovery)")
            )
        }

        let reported = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // The provisioning call owns the clone from the moment its UDID is known, before the
        // catalog shows it: a queued waiter must not be handed a half-built clone.
        if let owner, !reported.isEmpty {
            guard states[reported] == nil else {
                // Held by something else (a lease, a delete, another provisioning): not ours to hand out.
                _ = await reclaimUncancelled(name: name, in: ledger, owner: owner)
                throw SimulatorCloneError.ownershipUnavailable(
                    detail: "simctl clone reported UDID \(reported), which this pool already holds for another use"
                )
            }
            states[reported] = .provisioning(owner)
        }

        // Force a fresh `simctl list` — the clone did not exist at the last load.
        // The reported UDID is trusted only once the catalog shows a device with that
        // UDID *and* the unique name registered above. If the catalog is unavailable
        // the clone stays recorded by name (recovered next run); an unverified string
        // is never deleted.
        invalidate()
        do {
            try await loadIfNeeded()
        } catch {
            if error is CancellationError { _ = await reclaimUncancelled(name: name, in: ledger, owner: owner) }
            throw error
        }

        guard let device = devices.first(where: { $0.udid == reported && $0.name == name }) else {
            let udidExists = devices.contains { $0.udid == reported }
            // Not a device this call proved it created: release the reservation.
            if let owner, states[reported] == .provisioning(owner) { states[reported] = nil }
            _ = await reclaimUncancelled(name: name, in: ledger, owner: owner)
            throw udidExists
                ? SimulatorCloneError.cloneIdentityMismatch(udid: reported, expectedName: name)
                : SimulatorCloneError.cloneNotFound(udid: reported)
        }
        do {
            try ledger.bind(name: name, udid: device.udid)
        } catch {
            _ = await reclaimUncancelled(name: name, in: ledger, owner: owner)
            throw SimulatorCloneError.ownershipUnavailable(detail: "\(error)")
        }
        return device
    }

    internal func openedCloneLedger() throws -> SimulatorCloneLedger {
        if let cloneLedger { return cloneLedger }
        do {
            let opened = try SimulatorCloneLedger.open(directory: cloneLedgerDirectory)
            cloneLedger = opened
            return opened
        } catch {
            throw SimulatorCloneError.ownershipUnavailable(detail: "\(error)")
        }
    }

    /// Ends this pool's ownership session: its lock is released at once (not at some later
    /// deallocation), and a session with no clone records leaves no files behind. Clones
    /// still recorded become recoverable by the next run's `recoverAbandonedClones()`.
    func endCloneSession() {
        cloneLedger = nil
    }

    /// Removes whatever device carries the registered unique `name` (and then its
    /// record), running even when the calling task is cancelled. `false` = could not
    /// confirm (catalog or delete failed): the record is kept so recovery finds it.
    ///
    /// No device found only retires the record when `absentMeansGone`: after a killed or
    /// timed-out `simctl clone` the service may still register the clone a moment later, so
    /// the record stays and recovery drops it once the device is confirmed absent.
    internal func reclaimUncancelled(
        name: String, in ledger: SimulatorCloneLedger, absentMeansGone: Bool = false, owner: ProvisionToken? = nil
    ) async -> Bool {
        await Task { await self.reclaim(name: name, in: ledger, absentMeansGone: absentMeansGone, owner: owner) }.value
    }

    private func reclaim(name: String, in ledger: SimulatorCloneLedger, absentMeansGone: Bool, owner: ProvisionToken?) async -> Bool {
        invalidate()
        do { try await loadIfNeeded() } catch { return false }
        let matches = devices.filter { $0.name == name }
        if matches.isEmpty, !absentMeansGone { return false }
        for device in matches {
            do { try await deleteDevice(udid: device.udid, owner: owner) } catch { return false }
        }
        do { try ledger.remove(name: name) } catch { return false }
        return true
    }

    /// Boots `udid` again (up to three attempts) without consulting the catalog.
    /// `false` = it could not be booted.
    internal func restoreBase(udid: String) async -> Bool {
        for attempt in 0 ..< 3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(ToolBudgets.simulatorRestoreRetryDelaySeconds)) }
            if (try? await attemptBoot(udid: udid, bootTimeoutSeconds: ToolBudgets.simulatorBootSeconds)) != nil { return true }
        }
        return false
    }

    /// Deletes a device this pool's ledger proves it created, and its record.
    /// Rollback uses `deleteUncancelled`, which runs even when the caller is cancelled.
    internal func deleteOwnedClone(udid: String, owner: ProvisionToken? = nil) async throws {
        guard let ledger = cloneLedger, let record = ledger.all.first(where: { $0.udid == udid }) else {
            throw SimulatorPoolError.notOwnedClone(udid: udid)
        }
        try await deleteDevice(udid: udid, owner: owner)
        // A record that outlives its device is dropped by the next recovery.
        try? ledger.remove(name: record.name)
    }

    /// `deleteOwnedClone` as an unstructured `Task`, so the process supervisor does not
    /// kill `simctl delete` on a cancelled caller and leak the device. `false` = not deleted.
    internal func deleteUncancelled(udid: String, owner: ProvisionToken? = nil) async -> Bool {
        await Task { (try? await self.deleteOwnedClone(udid: udid, owner: owner)) != nil }.value
    }

    /// Raw `simctl delete`. It cannot tell whose device this is: every caller
    /// (`deleteOwnedClone`, `reclaim`, `recoverAbandonedClones`) must already hold
    /// ledger proof of creation. Not part of the public surface.
    ///
    /// One delete per UDID: a caller that finds one running awaits its outcome (and
    /// rethrows its failure), so it never reports success — or drops a ledger record —
    /// for a device that is still there. The delete runs to completion even if a
    /// caller is cancelled, as teardown must.
    ///
    /// A device reserved by a provisioning is refused unless `owner` is that provisioning (its rollback).
    internal func deleteDevice(udid: String, owner: ProvisionToken? = nil) async throws {
        switch states[udid] {
        case .leased:
            throw SimulatorPoolError.deviceIsLeased(udid: udid)
        case let .provisioning(holder) where holder != owner:
            throw SimulatorPoolError.deviceIsProvisioning(udid: udid)
        default:
            break
        }
        if let running = inFlightDeletes[udid] {
            return try await running.value
        }
        // Reserve before the first suspension: `shutdown`/`delete` below await, and
        // a lease granted in between would be deleted out from under its holder.
        // A provisioning's own reservation survives a failed delete (restored, not freed), so its
        // device is not handed to a waiter before that provisioning ends.
        let previous = states[udid]
        states[udid] = .deleting
        let work = Task { try await self.performDelete(udid: udid, restoring: previous) }
        inFlightDeletes[udid] = work
        try await work.value
    }

    private func performDelete(udid: String, restoring previous: DeviceState?) async throws {
        var deleted = false
        defer {
            states[udid] = deleted ? nil : previous
            inFlightDeletes[udid] = nil
            serveWaiters()
        }

        // Best-effort shutdown first: `simctl delete` has been observed to
        // succeed against an already-booted device directly, but shutting
        // down first is the documented-safe order and costs nothing when
        // the device is already shut down (a no-op, exit code ignored).
        // Teardown of a clone this pool created: it still runs after a
        // run-level abort on an unverified cleanup, so no clone is left behind.
        let result = try await RunContainmentMonitor.permittingTeardownLaunches {
            _ = try? await runProcess(ToolPaths.xcrun, ["simctl", "shutdown", udid], workingDirectory, timeoutSeconds)
            return try await runProcess(ToolPaths.xcrun, ["simctl", "delete", udid], workingDirectory, timeoutSeconds)
        }
        guard result.succeeded else {
            throw SimulatorPoolError.simctlFailed(
                detail: "could not delete \(udid): "
                    + OutputRedactor.redactAndTruncate(result.combinedOutput, limit: 400)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        deleted = true
        catalog = catalog.removing(udid: udid)
        // A load already in flight may still list the device; discard it.
        generation += 1
    }

    /// Provisions `count` devices for worker-affinity assignment: index 0
    /// is `base` itself — the pool must never delete, shut down, or
    /// otherwise treat as disposable a device it did not create — and
    /// indices `1..<count` are fresh clones of `base`, each booted and
    /// `bootstatus`-verified before this returns.
    ///
    /// **`base` is shut down before cloning, if it is booted, and rebooted
    /// afterward.** Confirmed directly against a real simulator, not
    /// assumed: `simctl clone` refuses to clone a booted source
    /// (`"Unable to clone device in current state: Booted"`, exit 405) —
    /// a real constraint this method works around rather than documents
    /// as a caller's problem, since the realistic caller
    /// (`RunCommand.provisionSimulatorWorkerPoolIfNeeded`) only ever
    /// reaches this *after* `prepareSimulatorForRun()` has already booted
    /// `base` for the run's own baseline. Every clone is created while
    /// `base` is shut down, then `base` and every clone are booted
    /// together at the end — never booted, cloned-from, then rebooted
    /// per clone, which would pay the boot/shutdown cost once per clone
    /// instead of once total.
    ///
    /// Throws, rather than returning a partial pool, on the first clone or
    /// boot failure: a caller that received fewer devices than it asked
    /// for with no error would silently under-parallelize with no signal
    /// at all — exactly the "never silently reduce worker count without
    /// reporting it" requirement this feature is held to. Every clone
    /// already created before the failure is deleted before the error
    /// propagates, so a failed provision leaves no orphaned clones behind
    /// for `recoverAbandonedClones` to find on some later, unrelated run. If
    /// `base` itself had to be shut down to make cloning possible, this
    /// method always attempts to reboot it before returning or throwing —
    /// a caller must never be left with a `base` this method quietly put
    /// to sleep and never woke back up.
    func provisionWorkerPool(base: SimulatorDevice, count: Int) async throws -> [SimulatorDevice] {
        guard count > 1 else { return [base] }

        // This call is about to shut `base` down out from under whatever holds it, so it
        // reserves `base` first, before its first suspension: a lease cannot be granted
        // meanwhile (it waits), and a device already leased, being deleted or being
        // provisioned by another call refuses this one (fail closed, nothing touched).
        let token = ProvisionToken()
        try reserveBase(base.udid, for: token)
        // Success or rollback, this call's reservations end here and waiters are served.
        defer { clearProvisioning(token) }

        // `base.isBooted` (the caller's own copy) is not trusted here: the
        // realistic caller (`RunCommand`) resolves its `SimulatorDevice`
        // value *before* `prepareSimulatorForRun()` boots it, so that
        // value's own `state` field reads stale ("Shutdown") even once the
        // real device is actually booted -- confirmed the hard way, by a
        // unit test written against exactly this sequence that failed
        // against the caller's-copy check and only passed once this was
        // switched to a fresh, forced re-list. Never skip the shutdown
        // step on a state field that might be lying.
        invalidate()
        try await loadIfNeeded()
        let wasBaseBooted = devices.first(where: { $0.udid == base.udid })?.isBooted ?? base.isBooted
        var provisioned: [SimulatorDevice] = [base]

        do {
            if wasBaseBooted {
                do {
                    _ = try await runProcess(ToolPaths.xcrun, ["simctl", "shutdown", base.udid], workingDirectory, timeoutSeconds)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Best effort: a failed shutdown surfaces as the clone's own failure.
                }
            }
            for index in 1 ..< count {
                let clone = try await cloneDevice(from: base, label: "worker\(index)", owner: token)
                // Recorded *before* `prepare`, not after: a boot failure
                // must still roll this clone back. Appending only on
                // success left a booted-but-failed clone permanently
                // untracked and undeleted -- caught by
                // `SimulatorPoolCloningTests.provisionBootFailureRollsBack`.
                provisioned.append(clone)
            }
            // Every device -- base included -- boots only after every
            // clone already exists, so a boot never has to be redone.
            for device in provisioned {
                try await prepare(udid: device.udid)
            }
        } catch {
            // The rollback runs uncancelled (see `deleteUncancelled`): a cancelled
            // provision must still reboot `base` and delete its clones.
            var baseRestored = true
            if wasBaseBooted {
                // By UDID, with no catalog reload: if `simctl list` is what failed,
                // `prepare` would fail the same way and leave `base` shut down.
                baseRestored = await Task { await self.restoreBase(udid: base.udid) }.value
            }
            // Only this call's own clones (past index 0), each proven by the ledger.
            var undeleted: [String] = []
            for created in provisioned.dropFirst() where !(await deleteUncancelled(udid: created.udid, owner: token)) {
                undeleted.append(created.udid)
            }
            if undeleted.isEmpty, baseRestored { throw error }
            if error is CancellationError {
                // Cancellation stays cancellation; the leftovers are still in the ledger.
                StderrDiagnostics.warning(
                    "cancelled simulator provisioning left clone(s) \(undeleted) / base restored: "
                        + "\(baseRestored); the next run removes the clones"
                )
                throw error
            }
            throw SimulatorCloneError.rollbackIncomplete(
                cause: "\(error)", undeleted: undeleted, baseRestored: baseRestored
            )
        }

        return provisioned
    }

    private func reserveBase(_ udid: String, for token: ProvisionToken) throws {
        switch states[udid] {
        case .leased: throw SimulatorPoolError.deviceIsLeased(udid: udid)
        case .provisioning: throw SimulatorPoolError.deviceIsProvisioning(udid: udid)
        case .deleting: throw SimulatorPoolError.deviceIsBeingDeleted(udid: udid)
        case nil: states[udid] = .provisioning(token)
        }
    }

    /// Drops exactly the reservations `token`'s provisioning made, then serves the waiters they blocked.
    private func clearProvisioning(_ token: ProvisionToken) {
        for (udid, state) in states where state == .provisioning(token) {
            states[udid] = nil
        }
        serveWaiters()
    }

    /// Deletes every clone of `devices` this pool's ledger proves it created — never
    /// `base`, and never a device it cannot prove (those are reported as failures, not
    /// deleted). Best-effort per device: one failure does not stop the rest.
    ///
    /// Returns the UDIDs that were not deleted, for the caller to log.
    @discardableResult
    func releaseWorkerPool(_ devices: [SimulatorDevice], base: SimulatorDevice) async -> [String] {
        var failures: [String] = []
        for device in devices where device.udid != base.udid {
            do {
                try await deleteOwnedClone(udid: device.udid)
            } catch {
                failures.append(device.udid)
            }
        }
        return failures
    }

    /// Deletes the clones of sessions whose owning process is gone (crash, `SIGKILL`,
    /// forced quit) — and only those: each session's clones are listed in its ledger, its
    /// owner is dead because the kernel released its lock, and a record deletes a device
    /// only if the fresh `simctl list` shows that exact unique name (and the recorded UDID).
    /// A device matching no record is never touched, whatever it is called. If the
    /// catalog cannot be read nothing is deleted and every record is kept.
    ///
    /// Clones from before ledgers existed carry no proof and are not swept.
    @discardableResult
    func recoverAbandonedClones() async -> CloneRecoveryReport {
        var report = CloneRecoveryReport()
        let (sessions, unreadable) = SimulatorCloneLedger.claimAbandoned(in: cloneLedgerDirectory)
        report.failures += unreadable
        guard sessions.contains(where: { !$0.all.isEmpty }) else { return report }

        invalidate()
        do {
            try await loadIfNeeded()
        } catch {
            report.failures.append("simulator catalog unavailable, abandoned clones kept for a later run: \(error)")
            return report
        }

        for session in sessions {
            for record in session.all {
                let present = devices.filter { $0.name == record.name && (record.udid == nil || $0.udid == record.udid) }
                if present.isEmpty, record.udid == nil,
                   Date().timeIntervalSince(record.createdAt) < Self.unboundRecordGraceSeconds {
                    report.pending.append(record.name)
                    continue
                }
                do {
                    for device in present { try await deleteDevice(udid: device.udid) }
                    try session.remove(name: record.name)
                    report.deleted += present.map(\.udid)
                } catch {
                    report.failures.append("\(record.name): \(error)")
                }
            }
        }
        return report
    }
}
