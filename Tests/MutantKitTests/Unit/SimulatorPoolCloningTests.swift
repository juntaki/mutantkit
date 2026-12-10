@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import Testing

/// Unit tests for `SimulatorPool`'s Phase C4 clone-lifecycle additions
/// (`cloneDevice`/`deleteDevice`/`provisionWorkerPool`/`releaseWorkerPool`/
/// `cleanupOrphanClones`), using an injected `ProcessRunner` backed by a
/// small in-memory device-list model — mutable, so `simctl clone`/`delete`
/// calls actually change what a subsequent `simctl list` reports, the same
/// way real `simctl` state evolves across calls. `SimulatorPoolLifecycleTests`'
/// static-JSON scripting is enough for `prepare(udid:)`'s own boot sequence
/// (the device list never changes there); this needs more.
/// A scratch ledger directory, removed with the value.
private final class LedgerDir {
    /// One root per test process, removed at exit: a pool may create its directory after
    /// the value that named it is gone.
    static let root: URL = {
        let root = TestTemp.root
            .appendingPathComponent("mk-ledgers-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        atexit { try? FileManager.default.removeItem(atPath: LedgerDir.root.path) }
        return root
    }()

    let url = LedgerDir.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }
}

/// Recovery, retried until `done`. A session lock is a kernel `flock`; another test in
/// this process can `fork` in the instant before the released descriptor closes and
/// briefly keep it alive in the child, which recovery rightly treats as a live owner.
func recoverRetrying(
    _ pool: SimulatorPool, until done: (SimulatorPool.CloneRecoveryReport) -> Bool
) async -> SimulatorPool.CloneRecoveryReport {
    var report = await pool.recoverAbandonedClones()
    for _ in 0 ..< 100 where !done(report) {
        try? await Task.sleep(for: .milliseconds(20))
        report = await pool.recoverAbandonedClones()
    }
    return report
}

private actor Box {
    var value: Bool?
    func set(_ newValue: Bool) { value = newValue }
}

@Suite("Simulator pool: clone lifecycle (Phase C4)")
struct SimulatorPoolCloningTests {
    private static let workingDirectory = TestTemp.root
    private static let baseUDID = "BASE0000-0000-0000-0000-000000000001"
    private static let baseName = "iPhone 16"
    private static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-18-0"

    private static func success(_ stdout: String = "") -> ProcessResult {
        ProcessResult(
            exitCode: 0, standardOutput: Data(stdout.utf8), standardError: Data(),
            durationSeconds: 0.01, timedOut: false, terminatingSignal: nil, outputComplete: true
        )
    }

    private static func failure(_ stderr: String = "boom") -> ProcessResult {
        ProcessResult(
            exitCode: 1, standardOutput: Data(), standardError: Data(stderr.utf8),
            durationSeconds: 0.01, timedOut: false, terminatingSignal: nil, outputComplete: true
        )
    }

    /// A minimal in-memory model of `simctl`'s own device registry: `list`
    /// reflects whatever `clone`/`delete` have done so far. Boot/bootstatus/
    /// shutdown always succeed unless `failBootFor` names a UDID. Also
    /// models the one real-`simctl` constraint that bit the first version
    /// of `provisionWorkerPool` (confirmed directly against a real
    /// simulator, not assumed): `simctl clone` refuses to clone a
    /// currently-booted source.
    private actor FakeSimctl {
        private(set) var devices: [(udid: String, name: String)]
        var failCloneWithError = false
        /// When set, only this many `clone` calls succeed; every call after
        /// that fails -- models a clone failing partway through
        /// provisioning several devices.
        var succeedCloneCountRemaining: Int?
        var failBootFor: Set<String> = []
        /// When set, `simctl list runtimes` starts failing once a clone has
        /// succeeded — models the post-clone refresh failing.
        var failRuntimesListAfterClone = false
        private(set) var runtimesListFails = false
        private(set) var bootedUDIDs: Set<String>
        private(set) var cloneCallCount = 0
        private(set) var deletedUDIDs: [String] = []
        private var nextCloneUDID = 100
        /// How the fake `simctl clone` reports a clone it actually created.
        enum CloneReport {
            case normal
            case emptyStdout
            case reportsUDID(String)
            case cancelledAfterCreate
        }

        var cloneReport = CloneReport.normal
        var failAllDeletes = false

        init(devices: [(udid: String, name: String)], initiallyBooted: Set<String> = []) {
            self.devices = devices
            bootedUDIDs = initiallyBooted
        }

        func listJSON() -> String {
            let entries = devices.map {
                "{\"udid\": \"\($0.udid)\", \"name\": \"\($0.name)\", \"state\": \"\(bootedUDIDs.contains($0.udid) ? "Booted" : "Shutdown")\", \"isAvailable\": true}"
            }
            return "{\"devices\": {\"\(SimulatorPoolCloningTests.runtime)\": [\(entries.joined(separator: ","))]}}"
        }

        /// `nil` distinguishes "clone refused" from "clone succeeded" the
        /// same way the real runner's failure path does; `sourceBooted`
        /// is the specific, real-`simctl`-confirmed refusal reason.
        enum CloneOutcome {
            case succeeded(udid: String)
            case sourceBooted
            case otherFailure
        }

        func clone(source: String, name: String) -> CloneOutcome {
            cloneCallCount += 1
            guard !failCloneWithError else { return .otherFailure }
            guard !bootedUDIDs.contains(source) else { return .sourceBooted }
            if let remaining = succeedCloneCountRemaining {
                guard remaining > 0 else { return .otherFailure }
                succeedCloneCountRemaining = remaining - 1
            }
            nextCloneUDID += 1
            let udid = "CLONE\(String(format: "%03d", nextCloneUDID))-0000-0000-0000-000000000000"
            devices.append((udid: udid, name: name))
            if failRuntimesListAfterClone { runtimesListFails = true }
            return .succeeded(udid: udid)
        }

        func delete(udid: String) -> Bool {
            guard !failAllDeletes else { return false }
            guard devices.contains(where: { $0.udid == udid }) else { return false }
            devices.removeAll { $0.udid == udid }
            bootedUDIDs.remove(udid)
            deletedUDIDs.append(udid)
            return true
        }

        func boot(udid: String) {
            guard !failBootFor.contains(udid) else { return }
            bootedUDIDs.insert(udid)
        }

        func shutdown(udid: String) {
            bootedUDIDs.remove(udid)
        }

        func setFailRuntimesListAfterClone() {
            failRuntimesListAfterClone = true
        }

        func setFailCloneWithError() {
            failCloneWithError = true
        }

        func setFailCloneAfter(_ succeedCount: Int) {
            succeedCloneCountRemaining = succeedCount
        }

        func addDevice(udid: String, name: String) { devices.append((udid: udid, name: name)) }
        func setCloneReport(_ report: CloneReport) { cloneReport = report }
        func setFailAllDeletes() { failAllDeletes = true }
        func setRuntimesListFails(_ fails: Bool) { runtimesListFails = fails }

        func setFailBoot(udid: String) {
            failBootFor.insert(udid)
        }
    }

    /// Pools given the same `ledger` share an ownership directory, like two processes would.
    private static func pool(_ simctl: FakeSimctl, ledger: LedgerDir = LedgerDir()) -> SimulatorPool {
        SimulatorPool(
            workingDirectory: workingDirectory,
            processRunner: { _, arguments, _, _ in try await respond(to: arguments, simctl: simctl) },
            cloneLedgerDirectory: ledger.url
        )
    }

    private static func respond(to arguments: [String], simctl: FakeSimctl) async throws -> ProcessResult {
        if arguments.contains("runtimes") {
            if await simctl.runtimesListFails { return failure("list runtimes timed out") }
            return success(SimctlFixtures.iOS18RuntimesJSON)
        }
        if arguments.contains("list") {
            return success(await simctl.listJSON())
        }
        if arguments.contains("clone") {
            return try await respondToClone(arguments, simctl: simctl)
        }
        if arguments.contains("delete") {
            guard let udid = arguments.last, await simctl.delete(udid: udid) else {
                return failure("delete failed: unknown device")
            }
            return success()
        }
        if arguments.contains("boot"), !arguments.contains("bootstatus") {
            return await respondToBoot(arguments, simctl: simctl)
        }
        if arguments.contains("bootstatus") {
            guard let udid = arguments.last, await simctl.failBootFor.contains(udid) else {
                return success()
            }
            return failure("bootstatus failed")
        }
        if arguments.contains("shutdown") {
            if let udid = arguments.last { await simctl.shutdown(udid: udid) }
            return success()
        }
        return success()
    }

    private static var baseDevice: SimulatorDevice {
        SimctlFixtures.device(baseName, udid: baseUDID, identifier: runtime).device
    }

    // MARK: - cloneDevice

    @Test("cloneDevice returns the clone's full device record, discovered via a fresh simctl list")
    func cloneDeviceReturnsFullRecord() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)

        let clone = try await pool.cloneDevice(from: Self.baseDevice, label: "test-1")

        #expect(clone.udid != Self.baseUDID)
        #expect(clone.name.hasPrefix(SimulatorPool.clonePrefix) && clone.name.hasSuffix("-test-1"))
        #expect(clone.runtimeIdentifier == Self.runtime)
    }

    @Test("A clone whose post-clone refresh fails is not deleted by an unverified UDID; recovery removes it later")
    func cloneDeviceKeepsRecordWhenRefreshFails() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        await simctl.setFailRuntimesListAfterClone()
        let ledger = LedgerDir()
        let pool = Self.pool(simctl, ledger: ledger)
        _ = try await pool.availableDevices()

        await #expect(throws: SimulatorPoolError.self) {
            _ = try await pool.cloneDevice(from: Self.baseDevice, label: "test-1")
        }

        #expect(await simctl.deletedUDIDs.isEmpty, "the reported string could not be verified, so it is not deleted")
        #expect(await simctl.devices.count == 2)
        #expect(ledger.files.count == 2, "the clone stays recorded for recovery")
        await simctl.setRuntimesListFails(false)
        #expect(await Self.pool(simctl, ledger: ledger).recoverAbandonedClones().deleted.isEmpty, "its owner is still alive")
        await pool.endCloneSession()
        let report = await recoverRetrying(Self.pool(simctl, ledger: ledger)) { !$0.deleted.isEmpty }
        #expect(report.deleted.count == 1)
        #expect(await simctl.devices.map(\.udid) == [Self.baseUDID])
    }

    @Test("cloneDevice throws when simctl clone itself fails")
    func cloneDeviceThrowsOnCloneFailure() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        await simctl.setFailCloneWithError()
        let pool = Self.pool(simctl)

        await #expect(throws: (any Error).self) {
            _ = try await pool.cloneDevice(from: Self.baseDevice, label: "test-1")
        }
    }

    // MARK: - deleteDevice

    @Test("deleteDevice removes the device so it no longer appears in availableDevices")
    func deleteDeviceRemovesFromList() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName), ("EXTRA0000-0000-0000-0000-000000000002", "extra")])
        let pool = Self.pool(simctl)

        try await pool.deleteDevice(udid: "EXTRA0000-0000-0000-0000-000000000002")

        let remaining = try await pool.availableDevices()
        #expect(remaining.map(\.udid) == [Self.baseUDID])
    }

    /// Codex-review MEDIUM finding, fixed as defense-in-depth: `deleteDevice`
    /// must refuse a device this same pool instance currently has leased
    /// out to an in-flight test, rather than silently pulling it out from
    /// under that test.
    @Test("deleteDevice refuses to delete a device this pool has leased out")
    func deleteDeviceRefusesLeasedDevice() async throws {
        let extraUDID = "EXTRA0000-0000-0000-0000-000000000002"
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName), (extraUDID, "extra")])
        let pool = Self.pool(simctl)
        _ = try await pool.lease(udid: extraUDID)

        await #expect(throws: (any Error).self) {
            try await pool.deleteDevice(udid: extraUDID)
        }

        let remaining = try await pool.availableDevices()
        #expect(remaining.map(\.udid).contains(extraUDID), "a leased device must survive a deleteDevice call")
    }

    // MARK: - provisionWorkerPool

    /// The exact real-world sequence `RunCommand` actually produces:
    /// `prepareSimulatorForRun()` boots `base` for the run's own baseline
    /// *before* `provisionWorkerPool` is ever called. `simctl clone`
    /// refuses a booted source (confirmed directly, see this method's own
    /// doc comment), so provisioning must shut `base` down, clone from it,
    /// and reboot both `base` and every clone before returning -- catching
    /// the exact regression this suite's own first version had, which
    /// only ever exercised an already-shutdown base and never caught it.
    @Test("provisionWorkerPool shuts a booted base down before cloning, and reboots it and every clone afterward")
    func provisionShutsDownBootedBaseBeforeCloning() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)], initiallyBooted: [Self.baseUDID])
        let pool = Self.pool(simctl)

        let devices = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 3)

        #expect(devices.count == 3)
        let booted = await simctl.bootedUDIDs
        #expect(booted == Set(devices.map(\.udid)), "base and every clone must all be booted once provisioning returns")
    }

    /// If cloning or booting fails partway through, a `base` this method
    /// itself shut down must not be left shut down on the way out --
    /// the caller handed it a booted device and must get one back.
    @Test("provisionWorkerPool reboots a booted base even when provisioning fails partway through")
    func provisionRebootsBaseEvenOnFailure() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)], initiallyBooted: [Self.baseUDID])
        await simctl.setFailCloneAfter(0)
        let pool = Self.pool(simctl)

        await #expect(throws: (any Error).self) {
            _ = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2)
        }

        let booted = await simctl.bootedUDIDs
        #expect(booted == [Self.baseUDID], "base must be rebooted even though provisioning failed")
    }

    /// Same defense-in-depth guard as `deleteDevice`, at `provisionWorkerPool`'s
    /// own base-shutdown step: this method is about to shut `base` down,
    /// which must not happen while this pool instance has `base` leased.
    @Test("provisionWorkerPool refuses to proceed when base is currently leased")
    func provisionWorkerPoolRefusesLeasedBase() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)
        _ = try await pool.lease(udid: Self.baseUDID)

        await #expect(throws: (any Error).self) {
            _ = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2)
        }

        let cloneCalls = await simctl.cloneCallCount
        #expect(cloneCalls == 0, "must refuse before ever attempting to clone")
    }

    @Test("provisionWorkerPool with count 1 returns just the base device, no clone created")
    func provisionCountOneReturnsBaseOnly() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)

        let devices = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 1)

        #expect(devices == [Self.baseDevice])
        let cloneCalls = await simctl.cloneCallCount
        #expect(cloneCalls == 0, "count 1 must never call simctl clone at all")
    }

    @Test("provisionWorkerPool with count N returns the base plus N-1 distinct, booted clones")
    func provisionCountNReturnsBasePlusClones() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)

        let devices = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 3)

        #expect(devices.count == 3)
        #expect(devices[0] == Self.baseDevice)
        let udids = Set(devices.map(\.udid))
        #expect(udids.count == 3, "every provisioned device must have a distinct UDID")
        for clone in devices.dropFirst() {
            #expect(clone.name.hasPrefix(SimulatorPool.clonePrefix))
        }
    }

    @Test("A clone failure mid-provision rolls back every clone already created, never touching base")
    func provisionFailureRollsBackPartialClones() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)

        // Let the first clone succeed, then force the second to fail.
        await simctl.setFailCloneAfter(1)

        await #expect(throws: (any Error).self) {
            _ = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 3)
        }

        let remaining = try await pool.availableDevices()
        // Only the base device should remain -- the one successful clone
        // must have been rolled back, and base must never be deleted.
        #expect(remaining.map(\.udid) == [Self.baseUDID])
    }

    @Test("A boot failure on a clone rolls back every clone already created")
    func provisionBootFailureRollsBack() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)
        // The first clone created will get UDID CLONE101...; make its boot fail.
        await simctl.setFailBoot(udid: "CLONE101-0000-0000-0000-000000000000")

        await #expect(throws: (any Error).self) {
            _ = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2)
        }

        let remaining = try await pool.availableDevices()
        #expect(remaining.map(\.udid) == [Self.baseUDID])
    }
}

extension SimulatorPoolCloningTests {
    // MARK: - releaseWorkerPool

    @Test("releaseWorkerPool deletes every clone but never the base device")
    func releaseWorkerPoolDeletesClonesNotBase() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)
        let devices = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 3)

        let failures = await pool.releaseWorkerPool(devices, base: Self.baseDevice)

        #expect(failures.isEmpty)
        let remaining = try await pool.availableDevices()
        #expect(remaining.map(\.udid) == [Self.baseUDID])
    }

    @Test("releaseWorkerPool reports a failed deletion but still attempts the rest")
    func releaseWorkerPoolReportsPartialFailure() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let pool = Self.pool(simctl)
        let devices = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 3)
        // Delete one clone out from under the pool first, so releaseWorkerPool's
        // own delete call for it fails (already gone).
        try await pool.deleteDevice(udid: devices[1].udid)

        let failures = await pool.releaseWorkerPool(devices, base: Self.baseDevice)

        #expect(failures == [devices[1].udid])
        // The other clone must still have been deleted despite the failure.
        let remaining = try await pool.availableDevices()
        #expect(remaining.map(\.udid) == [Self.baseUDID])
    }

    // MARK: - ownership and recovery

    private static let prefixed = SimulatorPool.clonePrefix

    /// A clone `owner` made, with `owner` then dropped: its session lock is released
    /// exactly as when a process dies.
    private static func abandonedClone(
        _ simctl: FakeSimctl, ledger: LedgerDir
    ) async throws -> SimulatorDevice {
        let owner = pool(simctl, ledger: ledger)
        let clone = try await owner.cloneDevice(from: baseDevice, label: "worker1")
        await owner.endCloneSession()
        return clone
    }

    @Test("Recovery never deletes a device that only looks like a clone by name")
    func recoveryIgnoresNameOnlyMatches() async throws {
        let simctl = FakeSimctl(devices: [
            (Self.baseUDID, Self.baseName),
            ("MANUAL001-0000-0000-0000-000000000000", "\(Self.prefixed)stale-1"),
            ("MANUAL002-0000-0000-0000-000000000000", "\(Self.prefixed)999999-worker1-abcd1234"),
            ("DEV000002-0000-0000-0000-000000000000", "Developer's own simulator")
        ])
        let report = await Self.pool(simctl).recoverAbandonedClones()

        #expect(report == SimulatorPool.CloneRecoveryReport())
        #expect(await simctl.devices.count == 4)
        #expect(await simctl.deletedUDIDs.isEmpty)
    }

    @Test("Recovery deletes the clone of an abandoned session, and only that one")
    func recoveryDeletesAbandonedOwnedClone() async throws {
        let simctl = FakeSimctl(devices: [
            (Self.baseUDID, Self.baseName),
            ("MANUAL001-0000-0000-0000-000000000000", "\(Self.prefixed)stale-1")
        ])
        let ledger = LedgerDir()
        let abandoned = try await Self.abandonedClone(simctl, ledger: ledger)
        #expect(!ledger.files.isEmpty, "an abandoned session leaves its record behind")

        let report = await recoverRetrying(Self.pool(simctl, ledger: ledger)) { !$0.deleted.isEmpty }

        #expect(report.deleted == [abandoned.udid])
        #expect(report.failures.isEmpty)
        #expect(await simctl.devices.map(\.udid).sorted() == [Self.baseUDID, "MANUAL001-0000-0000-0000-000000000000"])
        #expect(ledger.files.isEmpty, "a fully recovered session leaves nothing behind")
    }

    @Test("Recovery leaves the clones of a session whose owner is still alive")
    func recoveryLeavesLiveOwnerAlone() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let ledger = LedgerDir()
        let owner = Self.pool(simctl, ledger: ledger)
        let clone = try await owner.cloneDevice(from: Self.baseDevice, label: "worker1")

        let report = await Self.pool(simctl, ledger: ledger).recoverAbandonedClones()

        #expect(report == SimulatorPool.CloneRecoveryReport())
        #expect(await simctl.devices.map(\.udid).contains(clone.udid))
    }

    @Test("Recovery with an unreadable catalog deletes nothing and keeps the records")
    func recoveryWithStaleCatalogKeepsRecords() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let ledger = LedgerDir()
        let abandoned = try await Self.abandonedClone(simctl, ledger: ledger)
        await simctl.setRuntimesListFails(true)

        let failed = await recoverRetrying(Self.pool(simctl, ledger: ledger)) { !$0.failures.isEmpty }
        #expect(failed.deleted.isEmpty)
        #expect(failed.failures.count == 1)
        #expect(await simctl.deletedUDIDs.isEmpty)

        await simctl.setRuntimesListFails(false)
        let retried = await recoverRetrying(Self.pool(simctl, ledger: ledger)) { !$0.deleted.isEmpty }
        #expect(retried.deleted == [abandoned.udid])
    }

    @Test("Recovery drops the record of a clone that no longer exists, without deleting anything")
    func recoveryDropsRecordOfVanishedClone() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let ledger = LedgerDir()
        let abandoned = try await Self.abandonedClone(simctl, ledger: ledger)
        _ = await simctl.delete(udid: abandoned.udid)

        let report = await recoverRetrying(Self.pool(simctl, ledger: ledger)) { _ in ledger.files.isEmpty }

        #expect(report == SimulatorPool.CloneRecoveryReport())
        #expect(ledger.files.isEmpty)
    }

    @Test("releaseWorkerPool refuses a device it cannot prove it created")
    func releaseRefusesForeignDevice() async throws {
        let foreign = "FOREIGN01-0000-0000-0000-000000000000"
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName), (foreign, "\(Self.prefixed)looks-ours")])
        let pool = Self.pool(simctl)
        let foreignDevice = SimulatorDevice(
            udid: foreign, name: "\(Self.prefixed)looks-ours", runtimeIdentifier: Self.runtime, state: "Shutdown"
        )

        let failures = await pool.releaseWorkerPool([Self.baseDevice, foreignDevice], base: Self.baseDevice)

        #expect(failures == [foreign])
        #expect(await simctl.deletedUDIDs.isEmpty)
    }

    @Test("The clone is recorded durably before simctl clone runs")
    func recordPrecedesCreation() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let ledger = LedgerDir()
        let seen = Box()
        let pool = SimulatorPool(
            workingDirectory: Self.workingDirectory,
            processRunner: { _, arguments, _, _ in
                if arguments.contains("clone"), let name = arguments.last {
                    let json = ledger.files.first { $0.hasSuffix(".json") }
                        .flatMap { try? String(contentsOf: ledger.url.appendingPathComponent($0), encoding: .utf8) }
                    await seen.set(json?.contains(name) == true)
                }
                return try await Self.respond(to: arguments, simctl: simctl)
            },
            cloneLedgerDirectory: ledger.url
        )

        _ = try await pool.cloneDevice(from: Self.baseDevice, label: "x")

        #expect(await seen.value == true)
    }

    @Test("No clone is attempted when ownership cannot be recorded")
    func noCloneWithoutOwnershipRecord() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let blocker = TestTemp.root.appendingPathComponent("mk-blocker-\(UUID().uuidString)")
        try Data().write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }
        let pool = SimulatorPool(
            workingDirectory: Self.workingDirectory,
            processRunner: { _, arguments, _, _ in try await Self.respond(to: arguments, simctl: simctl) },
            cloneLedgerDirectory: blocker.appendingPathComponent("ledger")
        )

        await #expect(throws: SimulatorPool.SimulatorCloneError.self) {
            _ = try await pool.cloneDevice(from: Self.baseDevice, label: "x")
        }
        #expect(await simctl.cloneCallCount == 0)
    }

    // MARK: - cancellation and ambiguous output after creation

    @Test("Cancellation after simctl created the clone still deletes it, by its registered name")
    func cancellationAfterCreationReclaimsByName() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        await simctl.setCloneReport(.cancelledAfterCreate)
        let ledger = LedgerDir()
        let pool = Self.pool(simctl, ledger: ledger)

        await #expect(throws: CancellationError.self) {
            _ = try await pool.cloneDevice(from: Self.baseDevice, label: "x")
        }

        #expect(await simctl.devices.map(\.udid) == [Self.baseUDID])
        #expect(ledger.files.count == 1, "only the empty session's lock file remains while the pool lives")
    }

    @Test("A clone interrupted before it showed up keeps its record, so a late-registered device is still recovered")
    func interruptedCloneThatAppearsLaterIsRecovered() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let ledger = LedgerDir()
        let pool = SimulatorPool(
            workingDirectory: Self.workingDirectory,
            processRunner: { _, arguments, _, _ in
                if arguments.contains("clone") { throw CancellationError() } // killed before the service finished
                return try await Self.respond(to: arguments, simctl: simctl)
            },
            cloneLedgerDirectory: ledger.url
        )
        await #expect(throws: CancellationError.self) {
            _ = try await pool.cloneDevice(from: Self.baseDevice, label: "late")
        }
        #expect(ledger.files.contains { $0.hasSuffix(".json") }, "nothing was found yet, so the record must stay")
        // Right after the interruption, recovery must not give up on the record either.
        await pool.endCloneSession()
        let early = await recoverRetrying(Self.pool(simctl, ledger: ledger)) { !$0.pending.isEmpty }
        #expect(early.pending.count == 1, "too recent to conclude the clone was never created")
        #expect(ledger.files.contains { $0.hasSuffix(".json") })
        // The service finishes the clone afterwards.
        let recordsFile = try #require(ledger.files.first { $0.hasSuffix(".json") })
        let records = try JSONDecoder().decode(
            [SimulatorCloneRecord].self, from: Data(contentsOf: ledger.url.appendingPathComponent(recordsFile))
        )
        let name = try #require(records.first?.name)
        await simctl.addDevice(udid: "LATE00001-0000-0000-0000-000000000000", name: name)
        await pool.endCloneSession()

        let report = await recoverRetrying(Self.pool(simctl, ledger: ledger)) { !$0.deleted.isEmpty }

        #expect(report.deleted == ["LATE00001-0000-0000-0000-000000000000"])
    }

    @Test("Missing stdout from a successful clone deletes the clone by name instead of leaking it")
    func emptyStdoutReclaimsByName() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        await simctl.setCloneReport(.emptyStdout)
        let pool = Self.pool(simctl)

        await #expect(throws: SimulatorPool.SimulatorCloneError.self) {
            _ = try await pool.cloneDevice(from: Self.baseDevice, label: "x")
        }

        #expect(await simctl.devices.map(\.udid) == [Self.baseUDID])
    }

    @Test("A reported UDID that belongs to another device is never deleted")
    func reportedForeignUDIDIsNotDeleted() async throws {
        let other = "OTHER0001-0000-0000-0000-000000000000"
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName), (other, "Developer's own simulator")])
        await simctl.setCloneReport(.reportsUDID(other))
        let pool = Self.pool(simctl)

        await #expect(throws: SimulatorPool.SimulatorCloneError.self) {
            _ = try await pool.cloneDevice(from: Self.baseDevice, label: "x")
        }

        #expect(await simctl.devices.map(\.udid).sorted() == [Self.baseUDID, other].sorted())
        #expect(await simctl.deletedUDIDs.count == 1, "only the clone registered under our unique name is removed")
    }

    @Test("A failed provision reports a rollback that could not delete its clones")
    func provisionReportsIncompleteRollback() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        await simctl.setFailBoot(udid: "CLONE102-0000-0000-0000-000000000000")
        await simctl.setFailAllDeletes()
        let ledger = LedgerDir()
        let pool = Self.pool(simctl, ledger: ledger)

        do {
            _ = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 3)
            Issue.record("provision should have failed")
        } catch let SimulatorPool.SimulatorCloneError.rollbackIncomplete(_, undeleted, baseRestored) {
            #expect(undeleted.count == 2)
            #expect(baseRestored)
        }
        #expect(ledger.files.contains { $0.hasSuffix(".json") }, "the leftovers stay recorded for recovery")
    }
}

extension SimulatorPoolCloningTests {
    // MARK: - fake simctl responders

    /// `simctl clone <source> <name>`.
    private static func respondToClone(_ arguments: [String], simctl: FakeSimctl) async throws -> ProcessResult {
        guard arguments.count >= 4 else { return failure("malformed clone invocation") }
        let source = arguments[arguments.count - 2]
        let name = arguments[arguments.count - 1]
        switch await simctl.clone(source: source, name: name) {
        case let .succeeded(udid):
            switch await simctl.cloneReport {
            case .normal: return success(udid)
            case .emptyStdout: return success("")
            case let .reportsUDID(other): return success(other)
            case .cancelledAfterCreate:
                // The caller really is cancelled while the clone exists, as in a ^C.
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }
        case .sourceBooted:
            return failure(
                "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):\n"
                    + "Unable to clone device in current state: Booted"
            )
        case .otherFailure:
            return failure("clone failed")
        }
    }

    private static func respondToBoot(_ arguments: [String], simctl: FakeSimctl) async -> ProcessResult {
        guard let udid = arguments.last else { return success() }
        if await simctl.failBootFor.contains(udid) {
            return failure("boot failed")
        }
        await simctl.boot(udid: udid)
        return success()
    }
}

// MARK: - Provisioning state (slice 2)

/// Holds the first simctl call whose arguments contain `trigger` until `open()`.
private actor ProcessGate {
    let trigger: String
    private var hit = false
    private var opened = false
    private var waiting: CheckedContinuation<Void, Never>?

    private var armed = false

    init(trigger: String) { self.trigger = trigger }

    func arm() { armed = true }

    var isHeld: Bool { hit && !opened }

    func passIfTriggered(_ arguments: [String]) async {
        guard armed, !hit, arguments.contains(trigger) else { return }
        hit = true
        if opened { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiting = continuation
        }
    }

    func open() {
        opened = true
        waiting?.resume()
        waiting = nil
    }
}

/// A flag a detached task sets, so a test can poll it with a bound instead of awaiting it.
private actor Flag {
    private(set) var value = false
    private(set) var failure: String?
    func finish(failure: String? = nil) { value = true; self.failure = failure }
}

extension SimulatorPoolCloningTests {
    private static func gatedPool(_ simctl: FakeSimctl, gate: ProcessGate) -> SimulatorPool {
        SimulatorPool(
            workingDirectory: workingDirectory,
            processRunner: { _, arguments, _, _ in
                await gate.passIfTriggered(arguments)
                return try await respond(to: arguments, simctl: simctl)
            },
            cloneLedgerDirectory: LedgerDir().url
        )
    }

    /// Polls `condition` for at most `seconds`; a RED run must fail, never hang.
    private static func eventually(seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Runs `body` in its own task and reports whether it finished in time.
    private static func finishes(within seconds: Double = 5, _ body: @escaping @Sendable () async throws -> Void) async -> Bool {
        let flag = Flag()
        let task = Task {
            do { try await body(); await flag.finish() } catch { await flag.finish(failure: "\(error)") }
        }
        let done = await eventually(seconds: seconds) { await flag.value }
        if !done { task.cancel() }
        let failure = await flag.failure
        return done && failure == nil
    }

    @Test("a lease for the base waits while provisioning holds it, then gets it once provisioning ends")
    func leaseWaitsForProvisioningOfBase() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)], initiallyBooted: [Self.baseUDID])
        let gate = ProcessGate(trigger: "runtimes")
        let pool = Self.gatedPool(simctl, gate: gate)
        _ = try await pool.availableDevices()
        await gate.arm()

        let provisioning = Task { try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2) }
        #expect(await Self.eventually { await gate.isHeld }, "provisioning must reach its first suspension")

        let leased = Flag()
        let lease = Task {
            try await pool.withLease(udid: Self.baseUDID) { _ in await leased.finish() }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !leased.value, "the base must not be leased while it is being provisioned")

        await gate.open()
        let devices = try await provisioning.value
        #expect(devices.count == 2)
        #expect(await Self.eventually { await leased.value }, "the waiting lease is served when provisioning ends")
        try await lease.value
        #expect(await pool.states.isEmpty)
    }

    @Test("an any-device waiter is not handed a clone that provisioning has not finished")
    func waiterIsNotHandedHalfBuiltClone() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let gate = ProcessGate(trigger: "boot")
        let pool = Self.gatedPool(simctl, gate: gate)
        _ = try await pool.availableDevices()
        await gate.arm()

        let provisioning = Task { try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2) }
        #expect(await Self.eventually { await gate.isHeld }, "provisioning must reach its boot step, clones created")
        let leased = Flag()
        let lease = Task { try await pool.withLease { _ in await leased.finish() } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !leased.value, "no device is free while the base and its clone are provisioning")

        await gate.open()
        _ = try await provisioning.value
        #expect(await Self.eventually { await leased.value })
        try await lease.value
        #expect(await pool.states.isEmpty)
    }

    @Test("a second provisioning of a device already being provisioned is refused and the first is unaffected")
    func doubleProvisioningIsRefused() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let gate = ProcessGate(trigger: "runtimes")
        let pool = Self.gatedPool(simctl, gate: gate)
        _ = try await pool.availableDevices()
        await gate.arm()

        let first = Task { try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2) }
        #expect(await Self.eventually { await gate.isHeld })

        do {
            _ = try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2)
            Issue.record("the second provisioning must be refused")
        } catch let error as SimulatorPoolError {
            guard case .deviceIsProvisioning = error else {
                Issue.record("wrong error: \(error)")
                return
            }
        }
        #expect(await simctl.cloneCallCount == 0, "the refused call must not clone")

        await gate.open()
        #expect(try await first.value.count == 2)
        #expect(await simctl.cloneCallCount == 1)
        #expect(await pool.states.isEmpty)
    }

    @Test("a provisioning that fails on its second clone clears every reservation and serves the waiters")
    func rollbackClearsReservations() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        await simctl.setFailCloneAfter(1)
        let gate = ProcessGate(trigger: "runtimes")
        let pool = Self.gatedPool(simctl, gate: gate)
        _ = try await pool.availableDevices()
        await gate.arm()

        let provisioning = Task { try await pool.provisionWorkerPool(base: Self.baseDevice, count: 3) }
        #expect(await Self.eventually { await gate.isHeld })
        let leased = Flag()
        let lease = Task { try await pool.withLease(udid: Self.baseUDID) { _ in await leased.finish() } }
        try await Task.sleep(for: .milliseconds(100))

        await gate.open()
        await #expect(throws: (any Error).self) { _ = try await provisioning.value }
        #expect(await simctl.deletedUDIDs.count == 1, "the first clone is rolled back")
        #expect(await Self.eventually { await leased.value }, "the waiter is served after the rollback")
        try await lease.value
        #expect(await pool.states.isEmpty)
    }

    @Test("a cancelled provisioning still ends with no reservation left")
    func cancelledProvisioningClearsState() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)], initiallyBooted: [Self.baseUDID])
        let gate = ProcessGate(trigger: "runtimes")
        let pool = Self.gatedPool(simctl, gate: gate)
        _ = try await pool.availableDevices()
        await gate.arm()

        let provisioning = Task { try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2) }
        #expect(await Self.eventually { await gate.isHeld })
        provisioning.cancel()
        await gate.open()
        await #expect(throws: CancellationError.self) { _ = try await provisioning.value }

        #expect(await pool.states.isEmpty)
        #expect(await Self.finishes { try await pool.withLease(udid: Self.baseUDID) { _ in } }, "the base is leasable again")
    }

    @Test("deleting a device that a provisioning reserved is refused unless the caller is that provisioning")
    func deleteRefusesProvisioningDevice() async throws {
        let simctl = FakeSimctl(devices: [(Self.baseUDID, Self.baseName)])
        let gate = ProcessGate(trigger: "runtimes")
        let pool = Self.gatedPool(simctl, gate: gate)
        _ = try await pool.availableDevices()
        await gate.arm()

        let provisioning = Task { try await pool.provisionWorkerPool(base: Self.baseDevice, count: 2) }
        #expect(await Self.eventually { await gate.isHeld })
        await #expect(throws: SimulatorPoolError.self) { try await pool.deleteDevice(udid: Self.baseUDID) }
        await gate.open()
        _ = try await provisioning.value
    }
}
