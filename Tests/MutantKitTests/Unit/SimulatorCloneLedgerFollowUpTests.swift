@testable import AppleBuildAdapters
import Darwin
import Foundation
import MutationExecution
import Testing

/// Follow-ups to the clone ledger: legacy cleanup, overlapping deletes, durable records and
/// a lock a forked child cannot keep alive. A fake `simctl` throughout; no real simulator.
@Suite("Simulator clone ledger follow-ups")
struct SimulatorCloneLedgerFollowUpTests {
    private static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-18-0"

    private static func scratch() -> URL {
        TestTemp.root
            .appendingPathComponent("mk-ledger-followup-\(UUID().uuidString)", isDirectory: true)
    }

    private static func result(_ exit: Int32, _ out: String = "") -> ProcessResult {
        ProcessResult(
            exitCode: exit, standardOutput: Data(out.utf8), standardError: Data(),
            durationSeconds: 0, timedOut: false, terminatingSignal: nil, outputComplete: true
        )
    }

    /// A `simctl` over a fixed device list. `delete` calls are counted; they take `deleteDelay`
    /// and fail when `deleteFails`.
    private final class FakeSimctl: @unchecked Sendable {
        private let lock = NSLock()
        struct Device { let udid: String, name: String, state: String }
        private var devices: [Device]
        private(set) var deleteCalls = 0
        let deleteFails: Bool
        let deleteDelay: Duration

        init(_ devices: [Device], deleteFails: Bool = false, deleteDelay: Duration = .zero) {
            self.devices = devices
            self.deleteFails = deleteFails
            self.deleteDelay = deleteDelay
        }

        var remaining: [String] { lock.withLock { devices.map(\.udid) } }
        var deletes: Int { lock.withLock { deleteCalls } }

        func run(_ arguments: [String]) async -> ProcessResult {
            if arguments.contains("runtimes") { return SimulatorCloneLedgerFollowUpTests.result(0, SimctlFixtures.iOS18RuntimesJSON) }
            if arguments.contains("list") {
                let entries = lock.withLock {
                    devices.map { "{\"udid\": \"\($0.udid)\", \"name\": \"\($0.name)\", \"state\": \"\($0.state)\", \"isAvailable\": true}" }
                }
                return SimulatorCloneLedgerFollowUpTests.result(
                    0, "{\"devices\": {\"\(SimulatorCloneLedgerFollowUpTests.runtime)\": [\(entries.joined(separator: ","))]}}"
                )
            }
            if arguments.contains("delete"), let udid = arguments.last {
                lock.withLock { deleteCalls += 1 }
                try? await Task.sleep(for: deleteDelay)
                if deleteFails { return SimulatorCloneLedgerFollowUpTests.result(1) }
                lock.withLock { devices.removeAll { $0.udid == udid } }
            }
            return SimulatorCloneLedgerFollowUpTests.result(0)
        }
    }

    private static func pool(_ simctl: FakeSimctl, directory: URL) -> SimulatorPool {
        SimulatorPool(
            workingDirectory: TestTemp.root,
            processRunner: { _, arguments, _, _ in await simctl.run(arguments) },
            cloneLedgerDirectory: directory
        )
    }

    private static let prefix = SimulatorPool.clonePrefix

    // MARK: - legacy cleanup

    @Test("Legacy cleanup lists by default and deletes nothing")
    func legacyDryRunDeletesNothing() async throws {
        let simctl = FakeSimctl([.init(udid: "L1", name: "\(Self.prefix)999999-worker1", state: "Shutdown")])
        let report = try await Self.pool(simctl, directory: Self.scratch()).cleanLegacyClones(delete: false)

        #expect(report.candidates.map(\.udid) == ["L1"])
        #expect(report.deleted.isEmpty)
        #expect(simctl.deletes == 0)
    }

    @Test("Legacy cleanup deletes only unbooted, unrecorded, old-pattern devices")
    func legacyDeletesOnlyEligible() async throws {
        let directory = Self.scratch()
        // A live ledger session (this pool) owns one new-format clone.
        let ledger = try SimulatorCloneLedger.open(directory: directory)
        let ownedName = ledger.nextName(prefix: Self.prefix, label: "worker1")
        try ledger.register(name: ownedName, sourceUDID: "BASE")

        let alive = ProcessInfo.processInfo.processIdentifier
        let simctl = FakeSimctl([
            .init(udid: "OLD", name: "\(Self.prefix)999999-worker1", state: "Shutdown"),
            .init(udid: "BOOTED", name: "\(Self.prefix)999999-worker2", state: "Booted"),
            .init(udid: "OWNED", name: ownedName, state: "Shutdown"),
            .init(udid: "LIVEPID", name: "\(Self.prefix)\(alive)-worker1", state: "Shutdown"),
            .init(udid: "BOOTING", name: "\(Self.prefix)999999-worker3", state: "Booting"),
            .init(udid: "MINE", name: "My own simulator", state: "Shutdown")
        ])
        let report = try await Self.pool(simctl, directory: directory).cleanLegacyClones(delete: true)

        #expect(report.deleted == ["OLD"])
        #expect(simctl.remaining.sorted() == ["BOOTED", "BOOTING", "LIVEPID", "MINE", "OWNED"])
        #expect(report.skipped.count == 4)
        withExtendedLifetime(ledger) {}
    }

    @Test("Legacy cleanup is not blocked by an owner that exited but is still an unreaped zombie")
    func legacyCleanupIgnoresZombieOwner() async throws {
        // `true` exits at once and is never waited on, so it stays a zombie holding its pid:
        // `kill(pid, 0)` still succeeds for it, the process table says it is not running.
        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, "/usr/bin/true", nil, nil, [nil], environ)
        try #require(spawnStatus == 0)
        defer { var status: Int32 = 0; waitpid(pid, &status, 0) }
        let deadline = ContinuousClock.now + .seconds(120)
        while ProcessTree.isRunning(pid: pid), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!ProcessTree.isRunning(pid: pid), "the child never became a zombie")
        try #require(kill(pid, 0) == 0, "a zombie must still answer kill(pid, 0); otherwise this test proves nothing")

        let simctl = FakeSimctl([.init(udid: "ZOMBIE", name: "\(Self.prefix)\(pid)-worker1", state: "Shutdown")])
        let report = try await Self.pool(simctl, directory: Self.scratch()).cleanLegacyClones(delete: true)

        #expect(report.deleted == ["ZOMBIE"], "skipped: \(report.skipped)")
        #expect(simctl.remaining.isEmpty)
    }

    @Test("Legacy cleanup refuses while another cleanup holds the lock, and when a ledger is unreadable")
    func legacyCleanupExclusiveAndFailClosed() async throws {
        let directory = Self.scratch()
        let simctl = FakeSimctl([.init(udid: "OLD", name: "\(Self.prefix)999999-worker1", state: "Shutdown")])
        let pool = Self.pool(simctl, directory: directory)

        let held = try #require(try SimulatorCleanupGuard.acquire(in: directory))
        await #expect(throws: SimulatorPool.LegacyCloneCleanupError.self) { try await pool.cleanLegacyClones(delete: true) }
        withExtendedLifetime(held) {}

        try Data("not json".utf8).write(to: directory.appendingPathComponent("broken.json"))
        await #expect(throws: SimulatorPool.LegacyCloneCleanupError.self) { try await pool.cleanLegacyClones(delete: true) }
        #expect(simctl.deletes == 0)
    }

    @Test("An unreadable ledger directory is an error, not an empty ledger")
    func unreadableLedgerDirectoryIsNotEmpty() throws {
        let directory = Self.scratch()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(try SimulatorCloneLedger.recordedNames(in: directory).isEmpty)
        chmod(directory.path, 0)
        #expect(throws: (any Error).self) { try SimulatorCloneLedger.recordedNames(in: directory) }
        chmod(directory.path, 0o700)
        #expect(try SimulatorCloneLedger.recordedNames(in: directory.appendingPathComponent("missing")).isEmpty)
    }

    // MARK: - overlapping deletes

    @Test("A second delete of the same device awaits the first and sees its failure")
    func overlappingDeleteSharesFailure() async throws {
        let simctl = FakeSimctl([.init(udid: "D1", name: "\(Self.prefix)1-a", state: "Shutdown")], deleteFails: true, deleteDelay: .milliseconds(200))
        let pool = Self.pool(simctl, directory: Self.scratch())
        _ = try await pool.availableDevices()

        async let first: Void = pool.deleteDevice(udid: "D1")
        try await Task.sleep(for: .milliseconds(50))
        async let second: Void = pool.deleteDevice(udid: "D1")

        var failures = 0
        do { try await first } catch { failures += 1 }
        do { try await second } catch { failures += 1 }
        #expect(failures == 2, "the second caller must not report success for a device that is still there")
        #expect(simctl.deletes == 1, "one simctl delete per device")
    }

    @Test("A second delete of the same device waits for the first and issues no second delete")
    func overlappingDeleteRunsOnce() async throws {
        let simctl = FakeSimctl([.init(udid: "D1", name: "\(Self.prefix)1-a", state: "Shutdown")], deleteDelay: .milliseconds(200))
        let pool = Self.pool(simctl, directory: Self.scratch())
        _ = try await pool.availableDevices()

        async let first: Void = pool.deleteDevice(udid: "D1")
        try await Task.sleep(for: .milliseconds(50))
        async let second: Void = pool.deleteDevice(udid: "D1")
        try await first
        try await second

        #expect(simctl.deletes == 1)
        #expect(simctl.remaining.isEmpty, "the device is gone by the time the second caller returns")
    }

    // MARK: - durable records

    @Test("A record is flushed (file, then directory) before register returns")
    func registerFlushesBeforeReturning() throws {
        final class Flushes: @unchecked Sendable {
            let lock = NSLock()
            var paths: [String] = []
        }
        let flushes = Flushes()
        let directory = Self.scratch()
        let ledger = try SimulatorCloneLedger.open(directory: directory) { descriptor in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            _ = fcntl(descriptor, F_GETPATH, &buffer)
            let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            flushes.lock.withLock { flushes.paths.append(path) }
        }
        try ledger.register(name: "n", sourceUDID: "s")

        let seen = flushes.lock.withLock { flushes.paths }
        #expect(seen.count == 2)
        #expect(seen.first?.hasSuffix(".json.tmp") == true, "the file is flushed before it is renamed into place")
        #expect(seen.last.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
            == directory.standardizedFileURL.resolvingSymlinksInPath().path, "then the directory entry")
    }

    @Test("A failed flush fails the registration and leaves no record")
    func failedFlushFailsRegister() throws {
        struct Boom: Error {}
        let directory = Self.scratch()
        let ledger = try SimulatorCloneLedger.open(directory: directory) { _ in throw Boom() }

        #expect(throws: SimulatorCloneLedgerError.self) { try ledger.register(name: "n", sourceUDID: "s") }
        #expect(ledger.all.isEmpty)
        let json = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".json") }
        #expect(json.isEmpty)
    }

    // MARK: - fork

    @Test("A forked child does not keep a released session lock alive")
    func forkedChildDoesNotInheritLock() throws {
        typealias Fork = @convention(c) () -> Int32
        let forkSymbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "fork"))
        let forkNow = unsafeBitCast(forkSymbol, to: Fork.self)
        let directory = Self.scratch()

        var ledger: SimulatorCloneLedger? = try SimulatorCloneLedger.open(directory: directory)
        try ledger?.register(name: "n", sourceUDID: "s")
        let child = forkNow()
        if child == 0 {
            usleep(3_000_000)
            _exit(0)
        }
        try #require(child > 0)
        defer {
            kill(child, SIGKILL)
            var status: Int32 = 0
            waitpid(child, &status, 0)
        }

        ledger = nil // the owner lets go while the child is still alive
        // Another test's spawn may hold the descriptor for the instant before its exec (that
        // is `O_CLOEXEC`'s window, not a fork's), so retry briefly; the forked child lives 3 s.
        var claim = SimulatorCloneLedger.claimAbandoned(in: directory)
        for _ in 0 ..< 50 where claim.claimed.isEmpty {
            usleep(10000)
            claim = SimulatorCloneLedger.claimAbandoned(in: directory)
        }
        #expect(claim.claimed.count == 1, "the child must not hold the lock the owner released")
    }
}
