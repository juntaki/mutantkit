import Foundation
import MutationExecution
import MutationModel

/// One simulator, as `simctl` describes it.
///
/// This is the shape encoded into run manifests (via `ResolvedDestination`), so
/// it must stay `{udid, name, runtimeIdentifier, state}`: the runtime's platform
/// and version are catalog-side facts (`CatalogDevice`), and the identifier is
/// an opaque key that is never parsed.
public struct SimulatorDevice: Codable, Sendable, Hashable {
    public let udid: String
    public let name: String
    /// Opaque runtime key, e.g. `com.apple.CoreSimulator.SimRuntime.iOS-18-2`.
    public let runtimeIdentifier: String
    public let state: String

    public init(udid: String, name: String, runtimeIdentifier: String, state: String) {
        self.udid = udid
        self.name = name
        self.runtimeIdentifier = runtimeIdentifier
        self.state = state
    }

    public var isBooted: Bool { state == "Booted" }
}

/// What `prepare(udid:)` found when it verified a device's readiness, so a run
/// can record whether it found the simulator warm or paid to boot it cold.
public enum BootOutcome: Sendable {
    /// The device was already `Booted` before this call; `bootstatus` confirmed
    /// it ready. The boot command's exit code is irrelevant here (it is non-zero
    /// for an already-booted device — see `prepare`), so this is decided from the
    /// device's state at discovery, not from `boot`'s output.
    case alreadyBooted
    /// The device was not booted; this call booted it and `bootstatus` confirmed
    /// it ready.
    case prepared
}

/// Exclusive use of a simulator for the duration of one mutant's test run.
///
/// The pool hands out at most one lease per device at a time, so two mutants
/// cannot install to the same simulator and read each other's results.
public struct SimulatorLease: Sendable {
    public let device: SimulatorDevice
    /// The `-destination` addressing this device by UDID, with the platform
    /// label taken from its runtime's `platform` field.
    public let destination: String

    /// Proves ownership: only the pool's matching state accepts this lease's release.
    let token: LeaseToken

    init(device: SimulatorDevice, destination: String, token: LeaseToken = LeaseToken()) {
        self.device = device
        self.destination = destination
        self.token = token
    }
}

/// Opaque identity of one lease grant, unforgeable outside this module.
struct LeaseToken: Hashable, Sendable {
    private let id = UUID()
}

/// Opaque identity of one `provisionWorkerPool` call; only that call clears the reservations it made.
public struct ProvisionToken: Hashable, Sendable {
    private let id = UUID()
}

/// What the pool knows about a device it is not free to hand out; absent = available.
enum DeviceState: Equatable {
    case leased(LeaseToken)
    case deleting
    /// Reserved by one `provisionWorkerPool` (its base, and each clone as soon as its UDID is known):
    /// busy to leases, refused by every other provision and delete, until that call clears it.
    case provisioning(ProvisionToken)
}

/// A caller queued for any one of `candidates` (catalog order); `token` is the lease it will be granted.
struct LeaseWaiter {
    let token: LeaseToken
    let candidates: [CatalogDevice]
    /// What the caller asked for, for the `noneAvailable` report.
    let hint: String?
    let continuation: CheckedContinuation<SimulatorLease, Error>
}

public enum SimulatorPoolError: Error, CustomStringConvertible {
    case simctlFailed(detail: String)
    case noneAvailable(runtimeHint: String?)
    case bootFailed(detail: String)
    /// A caller tried to delete or provision over a device this pool currently has leased
    /// out to a mutant's test run; it would be pulled out from under an in-flight test.
    case deviceIsLeased(udid: String)
    /// Another provisioning on this pool holds the device (as base or clone).
    case deviceIsProvisioning(udid: String)
    /// A delete of the device is already running, so it cannot be provisioned from.
    case deviceIsBeingDeleted(udid: String)
    /// A delete was asked for a device the clone ledger does not prove this tool created.
    case notOwnedClone(udid: String)

    public var description: String {
        switch self {
        case let .simctlFailed(detail):
            "Could not list simulators: \(detail)"
        case let .noneAvailable(hint):
            if let hint {
                "No available simulator matches \(hint). Install one in Xcode > Settings > Components."
            } else {
                "No available simulators are installed. Add one in Xcode > Settings > Components."
            }
        case let .bootFailed(detail):
            "Could not boot the simulator: \(detail)"
        case let .deviceIsLeased(udid):
            "Refusing to delete or provision \(udid): it is currently leased to an in-flight test run."
        case let .deviceIsProvisioning(udid):
            "Refusing to touch \(udid): it is being provisioned as a worker simulator."
        case let .deviceIsBeingDeleted(udid):
            "Refusing to provision from \(udid): it is being deleted."
        case let .notOwnedClone(udid):
            "Refusing to delete \(udid): this tool has no record of creating it."
        }
    }
}

/// Leases simulators to concurrent mutants.
///
/// Boot policy: the pool does **not** boot or shut down implicitly on lease
/// — a lease is mutual exclusion, not lifecycle. What changed the original
/// "never boot at all" stance was an empirical finding: the implicit boot
/// `xcodebuild` does on each invocation can race CoreSimulator on a cold
/// device (SBMainWorkspace refusing a launch as "Busy"), and an explicit
/// `simctl boot` + `simctl bootstatus` once, up front, removes that failure
/// mode. So the pool gained `prepare(udid:)` for exactly that call site
/// (`RunCommand`), while lease still has no boot responsibility. A lease
/// taken out on a device the caller has not `prepare`d still works — it
/// just pays the cold-boot tax the first time.
///
/// The pool still never shuts a device down. A booted simulator left
/// behind after a run is no different from one a developer's own
/// Simulator.app session leaves behind, and owning shutdown would mean
/// owning cleanup for processes the pool cannot guarantee it outlives (a
/// killed worker, a `^C`, a timeout). Warm-is-the-new-default: a second
/// run finds the device already booted and skips the boot half of
/// `prepare` entirely.
public actor SimulatorPool {
    /// The process-running capability the pool uses for every `simctl`
    /// invocation. Injectable so the `prepare(udid:)` boot/bootstatus
    /// sequence — which has no other test seam — can be exercised against
    /// scripted `ProcessResult`s without a real simulator.
    public typealias ProcessRunner = (
        _ executable: String,
        _ arguments: [String],
        _ workingDirectory: URL,
        _ timeoutSeconds: Double
    ) async throws -> ProcessResult

    /// The one source of truth for discovered devices; `devices` is a view of it.
    var catalog = SimulatorRuntimeCatalog(runtimes: [])
    var devices: [SimulatorDevice] { catalog.devices.map(\.device) }
    /// Every device that is leased, being deleted or being provisioned, by UDID. A `deleteDevice` reserves
    /// `.deleting` before its first `await`, so no lease is granted on a device being deleted.
    var states: [String: DeviceState] = [:]
    /// The one `simctl delete` running per UDID in `states` as `.deleting`; a second caller awaits it.
    var inFlightDeletes: [String: Task<Void, Error>] = [:]
    /// Callers waiting for a device to come back, first come first served.
    var waiters: [LeaseWaiter] = []
    var loaded = false
    /// Bumped by every `invalidate()` and `deleteDevice`; a load started under an
    /// older generation is stale and its result is never committed.
    var generation = 0
    let timeoutSeconds: Double
    /// Host load, read per listing to scale its budget (see `LoadScaledBudget`).
    let loadSampler: LoadScaledBudget.Sampler
    let workingDirectory: URL
    let runProcess: ProcessRunner
    /// Where this tool records the clones it creates (see `SimulatorCloneLedger`).
    let cloneLedgerDirectory: URL
    /// This pool's own ownership session, opened by the first clone.
    var cloneLedger: SimulatorCloneLedger?

    public init(
        workingDirectory: URL,
        timeoutSeconds: Double = ToolBudgets.boundedToolSeconds,
        processRunner: ProcessRunner? = nil,
        cloneLedgerDirectory: URL? = nil,
        loadSampler: @escaping LoadScaledBudget.Sampler = LoadScaledBudget.systemSampler
    ) {
        self.loadSampler = loadSampler
        self.cloneLedgerDirectory = cloneLedgerDirectory ?? SimulatorCloneLedger.defaultDirectory
        self.workingDirectory = workingDirectory
        self.timeoutSeconds = timeoutSeconds
        self.runProcess = processRunner ?? Self.defaultProcessRunner
    }

    private static func defaultProcessRunner(
        executable: String,
        arguments: [String],
        workingDirectory: URL,
        timeoutSeconds: Double
    ) async throws -> ProcessResult {
        try await ProcessSupervisor.run(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// The runtime catalog, discovering it once per pool.
    public func runtimeCatalog() async throws -> SimulatorRuntimeCatalog {
        try await loadIfNeeded()
        return catalog
    }

    /// Every available device with its runtime's platform and version.
    public func catalogDevices() async throws -> [CatalogDevice] {
        try await loadIfNeeded()
        return catalog.devices
    }

    /// Every available device, discovering them once per pool.
    public func availableDevices() async throws -> [SimulatorDevice] {
        try await loadIfNeeded()
        return devices
    }

    /// Boots a device (best-effort) and waits for `simctl bootstatus` to
    /// report it truly ready — past the boot animation, SpringBoard up.
    ///
    /// Called once at run start, against the destination the run resolved
    /// to, so the first `xcodebuild` invocation does not pay the cold-boot
    /// cost or hit the "Busy" race a back-to-back install on a cold device
    /// was found to hit. Does **not** take out a lease: callers still need
    /// `lease`/`withLease` to claim exclusive use. Safe to call on a device
    /// that is already booted.
    ///
    /// The boot command's exit code is **ignored**. `simctl boot` returns
    /// non-zero for a device that is already booted (CoreSimulator's actual
    /// message is `"Unable to boot device in current state: Booted"`, which
    /// a prior version of this code tried to string-match against a
    /// nonexistent `"already booted"` token — silently breaking every warm
    /// run). Rather than chase the exact phrasing across toolchain
    /// versions, the boot command is treated as a hint: the real readiness
    /// gate is `simctl bootstatus`, which blocks until the device is past
    /// the boot animation and actually usable, and is a fast no-op on a
    /// warm device. A genuine boot failure (corrupt device, missing
    /// runtime) surfaces as a bootstatus failure with a more informative
    /// diagnostic than `simctl boot` would have produced anyway.
    ///
    /// Returns whether the device was already booted (`.alreadyBooted`) or
    /// booted by this call (`.prepared`), decided from the device's state at
    /// discovery — `simctl boot`'s exit code cannot tell the two apart, since an
    /// already-booted device exits non-zero (see above). Throws on any failure
    /// to launch the process, or on a `bootstatus` that still does not report
    /// ready after every retry (see `bootstatusRetries`). Propagates
    /// cancellation immediately — a caller that cancelled `prepare` (a CLI
    /// stop, an overall run timeout) must never see one more `simctl`
    /// process launched on its behalf after that.
    ///
    /// `bootstatusRetries` exists because a `bootstatus` **non-zero exit or
    /// timeout** under real, heavy host contention (many concurrent
    /// simulator boots on a shared CI runner) is routinely transient, not a
    /// genuinely broken device — a second attempt on the same UDID, moments
    /// later, has repeatedly succeeded in exactly that situation. Only that
    /// case retries. A `boot`/`bootstatus` process that could not even be
    /// *launched* (`xcrun` missing, a sandboxing/permission failure) is a
    /// structural host problem retrying cannot fix, and throws immediately
    /// — see `BootAttemptFailure`. Each retry re-issues *both* `boot` and
    /// `bootstatus`, since a `bootstatus` that gave up may have left the
    /// device in a state only a fresh `boot` call resolves. A short fixed
    /// delay between attempts (`retryDelaySeconds`) gives transient host
    /// load a moment to actually clear rather than hammering an
    /// already-overloaded host immediately again.
    @discardableResult
    public func prepare(
        udid: String,
        bootTimeoutSeconds: Double = ToolBudgets.simulatorBootSeconds,
        bootstatusRetries: Int = 2,
        retryDelaySeconds: Double = ToolBudgets.simulatorBootRetryDelaySeconds
    ) async throws -> BootOutcome {
        try await loadIfNeeded()
        guard let device = devices.first(where: { $0.udid == udid }) else {
            throw SimulatorPoolError.noneAvailable(runtimeHint: udid)
        }
        let wasBooted = device.isBooted

        var lastRetryableDetail = "prepare never attempted a boot"
        for attempt in 0 ... max(bootstatusRetries, 0) {
            if attempt > 0 {
                // Not `try?`: a cancellation here must abort `prepare`
                // outright, not be swallowed into "start the next attempt
                // anyway".
                try await Task.sleep(for: .seconds(retryDelaySeconds))
            }
            do {
                try await attemptBoot(udid: udid, bootTimeoutSeconds: bootTimeoutSeconds)
                return wasBooted ? .alreadyBooted : .prepared
            } catch let error as BootAttemptFailure {
                switch error {
                case let .retryableBootstatus(detail):
                    lastRetryableDetail = detail
                case let .fatalInvocation(detail):
                    throw SimulatorPoolError.bootFailed(detail: detail)
                }
            }
        }
        throw SimulatorPoolError.bootFailed(detail: lastRetryableDetail)
    }

    /// `attemptBoot`'s own failure classification — kept separate from the
    /// public `SimulatorPoolError` so `prepare`'s retry loop can tell "worth
    /// trying again" apart from "a structural problem retrying cannot fix"
    /// without re-deriving that distinction from a `bootFailed` string.
    private enum BootAttemptFailure: Error {
        /// `bootstatus` ran and reported not-ready (non-zero exit or
        /// timeout) — the one case `prepare` retries.
        case retryableBootstatus(detail: String)
        /// `boot` or `bootstatus` itself could not be launched at all — a
        /// structural host problem, not a device-readiness one; retrying
        /// would just repeat the same failure.
        case fatalInvocation(detail: String)
    }

    /// One `simctl boot` + `simctl bootstatus` attempt — the body `prepare`
    /// retries as a unit. Split out purely so retrying means calling this
    /// again, not duplicating the sequence inline per attempt.
    ///
    /// `Task.checkCancellation()` before each of the two process launches,
    /// not just at the top: `runProcess` blocks on a real subprocess and
    /// does not itself observe cancellation, so a cancellation that lands
    /// *while* `boot` is running would otherwise still be free to launch
    /// `bootstatus` next, once `boot` happens to finish — the exact "one
    /// more process launched after cancellation" `prepare`'s own doc
    /// promises never happens. A `CancellationError` the injected
    /// `runProcess` itself throws is rethrown as-is (never folded into
    /// `.fatalInvocation`), so it keeps propagating as cancellation rather
    /// than becoming an ordinary, retryable-looking failure.
    func attemptBoot(udid: String, bootTimeoutSeconds: Double) async throws {
        try Task.checkCancellation()

        // Best-effort boot: the exit code is intentionally not checked.
        // See `prepare`'s own doc for why — the short version is that every
        // already-booted device exits non-zero here, and the string the
        // tool prints varies across toolchain versions, so the only robust
        // signal is bootstatus below. A throw here means the process could
        // not be *launched* at all (not a non-zero exit) — fatal, not
        // retried.
        do {
            _ = try await runProcess(
                ToolPaths.xcrun, ["simctl", "boot", udid],
                workingDirectory, bootTimeoutSeconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BootAttemptFailure.fatalInvocation(detail: "boot could not be launched: \(error)")
        }

        try Task.checkCancellation()

        // bootstatus blocks until the device is past the boot animation and
        // actually usable. On a warm device it returns immediately. This is
        // the real gate: a failure here means the device is genuinely
        // unavailable, regardless of what `boot` printed.
        let statusResult: ProcessResult
        do {
            statusResult = try await runProcess(
                ToolPaths.xcrun, ["simctl", "bootstatus", udid],
                workingDirectory, bootTimeoutSeconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BootAttemptFailure.fatalInvocation(detail: "bootstatus could not be launched: \(error)")
        }

        try Task.checkCancellation()

        if !statusResult.succeeded {
            let output = OutputRedactor.redactAndTruncate(statusResult.combinedOutput, limit: 400)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw BootAttemptFailure.retryableBootstatus(detail: output)
        }
    }

    /// Takes exclusive use of a simulator, waiting if every match is busy.
    ///
    /// `runtimeHint` narrows by runtime or device name (e.g. `iOS-18`, `iPhone`);
    /// `nil` accepts any available device.
    ///
    /// Ambiguous by construction when a name matches devices under more than
    /// one runtime: `candidates` keeps every match in catalog order (runtime
    /// version ascending, then runtime identifier, then name, then UDID), so the
    /// *oldest* matching runtime's device wins if several are free — not
    /// necessarily the latest. Callers that already know exactly which device a
    /// run resolved to — see `DestinationResolver` — should use `lease(udid:)`
    /// instead, which has no such ambiguity to resolve.
    func lease(matching runtimeHint: String? = nil) async throws -> SimulatorLease {
        try await loadIfNeeded()

        let candidates = catalog.devices.filter { device in
            guard let runtimeHint else { return true }
            return device.runtimeIdentifier.localizedCaseInsensitiveContains(runtimeHint)
                || device.name.localizedCaseInsensitiveContains(runtimeHint)
        }

        guard !candidates.isEmpty else {
            throw SimulatorPoolError.noneAvailable(runtimeHint: runtimeHint)
        }

        return try await waitForLease(among: candidates, hint: runtimeHint)
    }

    /// Takes exclusive use of one exact device, waiting if it is busy.
    ///
    /// Unlike `lease(matching:)`, there is nothing to disambiguate: the
    /// caller already resolved which device it wants (see
    /// `DestinationResolver`), and this either has that UDID or it doesn't.
    func lease(udid: String) async throws -> SimulatorLease {
        try await loadIfNeeded()

        guard states[udid] != .deleting, let device = catalog.devices.first(where: { $0.udid == udid }) else {
            throw SimulatorPoolError.noneAvailable(runtimeHint: udid)
        }

        return try await waitForLease(among: [device], hint: udid)
    }

    private func waitForLease(among candidates: [CatalogDevice], hint: String?) async throws -> SimulatorLease {
        try Task.checkCancellation()
        if let lease = grantIfFree(among: candidates) { return lease }
        if !candidates.contains(where: isInCatalog) { throw SimulatorPoolError.noneAvailable(runtimeHint: hint) }

        // Every match is busy: queue. A release (or a delete) hands a device straight to the
        // first waiter that wants it; cancellation removes this waiter without waiting for either.
        let token = LeaseToken()
        let lease: SimulatorLease
        do {
            lease = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SimulatorLease, Error>) in
                    enqueue(LeaseWaiter(token: token, candidates: candidates, hint: hint, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(token) }
            }
        } catch {
            // A cancelled caller reports cancellation, whichever failure reached it first.
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        // Granted but cancelled meanwhile: a cancelled caller must not take the device.
        if Task.isCancelled {
            release(lease)
            throw CancellationError()
        }
        return lease
    }

    private func isInCatalog(_ candidate: CatalogDevice) -> Bool {
        catalog.devices.contains { $0.udid == candidate.udid }
    }

    /// Marks the first free, still-listed candidate leased to a fresh token.
    private func grantIfFree(among candidates: [CatalogDevice]) -> SimulatorLease? {
        guard let free = candidates.first(where: { isInCatalog($0) && states[$0.udid] == nil }) else { return nil }
        let token = LeaseToken()
        states[free.udid] = .leased(token)
        return SimulatorLease(device: free.device, destination: free.destination, token: token)
    }

    /// Runs on the actor with no suspension since the free-device check, so no release can slip in
    /// between. A cancellation that already happened is seen here; a later one reaches `cancelWaiter`.
    private func enqueue(_ waiter: LeaseWaiter) {
        if Task.isCancelled {
            waiter.continuation.resume(throwing: CancellationError())
        } else {
            waiters.append(waiter)
        }
    }

    /// Whichever of this and `serveWaiters` removes the waiter first owns its continuation.
    private func cancelWaiter(_ token: LeaseToken) {
        guard let index = waiters.firstIndex(where: { $0.token == token }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    /// After a device is freed: each waiter, in arrival order, takes a free device it wants, or
    /// fails if every device it wanted has left the catalog. Waiters whose devices are all still
    /// busy stay queued, untouched.
    func serveWaiters() {
        var index = 0
        while index < waiters.count {
            let waiter = waiters[index]
            if let device = waiter.candidates.first(where: { isInCatalog($0) && states[$0.udid] == nil }) {
                states[device.udid] = .leased(waiter.token)
                waiters.remove(at: index)
                waiter.continuation.resume(returning: SimulatorLease(
                    device: device.device, destination: device.destination, token: waiter.token
                ))
            } else if !waiter.candidates.contains(where: isInCatalog) {
                waiters.remove(at: index)
                waiter.continuation.resume(throwing: SimulatorPoolError.noneAvailable(runtimeHint: waiter.hint))
            } else {
                index += 1
            }
        }
    }

    /// Returns a leased device to the pool and hands it to the first waiter that wants it. Must be
    /// called for every `lease`, including on the failure paths, or the pool leaks capacity. A lease
    /// that is not the device's current one (released already, or from another pool) does nothing.
    func release(_ lease: SimulatorLease) {
        guard states[lease.device.udid] == .leased(lease.token) else { return }
        states[lease.device.udid] = nil
        serveWaiters()
    }

    /// Leases a device, runs `body`, and always returns the device.
    ///
    /// Preferred over the bare calls: the release happens even when `body` throws
    /// or the task is cancelled, which is what keeps a timed-out mutant from
    /// permanently removing a simulator from the pool.
    public func withLease<T: Sendable>(
        matching runtimeHint: String? = nil,
        _ body: (SimulatorLease) async throws -> T
    ) async throws -> T {
        let lease = try await lease(matching: runtimeHint)
        defer { release(lease) }
        return try await body(lease)
    }

    /// Leases one exact device, runs `body`, and always returns the device.
    /// See `lease(udid:)`.
    public func withLease<T: Sendable>(
        udid: String,
        _ body: (SimulatorLease) async throws -> T
    ) async throws -> T {
        let lease = try await lease(udid: udid)
        defer { release(lease) }
        return try await body(lease)
    }

    // MARK: - Discovery

    /// Forces the next `loadIfNeeded` to list again. A load already running in
    /// another caller started before this call is stale and is never committed.
    func invalidate() {
        loaded = false
        generation += 1
    }

    /// Loads the catalog if it is not loaded: each caller lists in its own task
    /// (structured, so its cancellation is its own; concurrent cold callers may
    /// list twice, as they always did).
    ///
    /// A result is committed only if no `invalidate()`/`deleteDevice` happened
    /// while it was being read and nobody else committed meanwhile. A stale
    /// result — or a failure of a stale load — is dropped and the loop re-reads,
    /// so it can neither overwrite newer state nor fail a caller whose own,
    /// newer state is fine.
    func loadIfNeeded() async throws {
        while !loaded {
            try Task.checkCancellation()
            let startedAt = generation
            let built: SimulatorRuntimeCatalog
            do {
                built = try await fetchCatalog()
            } catch {
                if error is CancellationError { throw error }
                if startedAt != generation || loaded { continue }
                throw error
            }
            try Task.checkCancellation()
            guard startedAt == generation, !loaded else { continue }
            catalog = built
            loaded = true
            // A reload can drop or restore devices a queued waiter is waiting on.
            serveWaiters()
        }
        // A warm pool, or a loop left by a stale failure, never saw the caller's
        // cancellation: a cancelled caller must not proceed to lease or boot.
        try Task.checkCancellation()
    }

    private func fetchCatalog() async throws -> SimulatorRuntimeCatalog {
        try Task.checkCancellation()
        let runtimesJSON = try await runSimctlList(SimulatorRuntimeCatalog.runtimesArguments)
        try Task.checkCancellation()
        let devicesJSON = try await runSimctlList(SimulatorRuntimeCatalog.devicesArguments)
        try Task.checkCancellation()
        do {
            return try SimulatorRuntimeCatalog.build(runtimesJSON: runtimesJSON, devicesJSON: devicesJSON)
        } catch {
            throw SimulatorPoolError.simctlFailed(detail: "\(error)")
        }
    }

    private func runSimctlList(_ arguments: [String]) async throws -> Data {
        let budget = LoadScaledBudget.current(base: timeoutSeconds, sampler: loadSampler)
        let result: ProcessResult
        do {
            result = try await runProcess(ToolPaths.xcrun, arguments, workingDirectory, budget.seconds)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SimulatorPoolError.simctlFailed(detail: "\(error)")
        }
        guard result.succeededWithCompleteOutput else {
            // A timeout names its budget first, so truncation cannot drop it.
            let output = result.timedOut
                ? "\(result.failureDiagnosis(budgetSeconds: budget.seconds))\n\(result.combinedOutput)"
                : result.combinedOutput
            throw SimulatorPoolError.simctlFailed(
                detail: OutputRedactor.redactAndTruncate(output, limit: 400)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result.standardOutput
    }
}
