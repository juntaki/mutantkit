@testable import CLI
import Foundation
import MutationExecution
import Testing

/// `HostResourcePreflight.diagnose` is the pure decision behind both
/// `mutantkit doctor` (always warn-only) and `mutantkit run
/// --require-healthy-host` (fails closed on any non-`.ok` item). These tests
/// pin that it never itself produces `.failure` — only `.ok`/`.warning` —
/// since the fail-closed behavior belongs to the caller opting into it, not
/// to this diagnosis.
///
/// The memory check judges `ResourceSnapshot.availableMemoryBytes` (free +
/// inactive + purgeable pages), never the literal `freeMemoryBytes`: macOS
/// keeps literal free pages low by design, so judging them made a healthy
/// host trip `--require-healthy-host`. Tests inject the snapshot's memory
/// figures; `HostMemory` is tested with an injected statistics source.
@Suite("Host resource preflight")
struct HostResourcePreflightTests {
    private static let gigabyte: UInt64 = 1024 * 1024 * 1024

    private static func snapshot(
        loadAverage1Minute: Double = 0.1,
        freeMemoryBytes: UInt64? = nil,
        availableMemoryBytes: UInt64? = 16 * 1024 * 1024 * 1024
    ) -> ResourceSnapshot {
        ResourceSnapshot(
            capturedAt: Date(),
            loadAverage1Minute: loadAverage1Minute,
            loadAverage5Minute: loadAverage1Minute,
            loadAverage15Minute: loadAverage1Minute,
            freeMemoryBytes: freeMemoryBytes,
            availableMemoryBytes: availableMemoryBytes,
            runLockFilesPresent: 1
        )
    }

    @Test("Plenty of available memory, low load, no contending simulator: everything ok")
    func healthyHostIsAllOK() {
        let items = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(loadAverage1Minute: 0.5),
            activeProcessorCount: 8,
            bootedSimulatorCount: 1
        )

        #expect(!items.isEmpty)
        #expect(items.allSatisfy { $0.status == .ok })
    }

    @Test("Low available memory warns, never fails, and explains the remedy")
    func lowAvailableMemoryWarns() throws {
        let items = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(availableMemoryBytes: 512 * 1024 * 1024),
            activeProcessorCount: 8,
            bootedSimulatorCount: 1
        )

        let memoryItem = try #require(items.first { $0.name == "Available memory" })
        #expect(memoryItem.status == .warning)
        #expect(memoryItem.remedy != nil)
    }

    @Test("Unknown available memory (host_statistics64 failed) is reported, not silently zero")
    func unknownAvailableMemoryIsReportedNotFabricatedZero() throws {
        let items = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(availableMemoryBytes: nil),
            activeProcessorCount: 8,
            bootedSimulatorCount: 1
        )

        let memoryItem = try #require(items.first { $0.name == "Available memory" })
        #expect(memoryItem.status == .warning)
        #expect(memoryItem.detail == "could not be determined")
    }

    @Test("Load well above the per-core threshold warns")
    func highLoadWarns() throws {
        let items = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(loadAverage1Minute: 20),
            activeProcessorCount: 4,
            bootedSimulatorCount: 1
        )

        let loadItem = try #require(items.first { $0.name == "System load" })
        #expect(loadItem.status == .warning)
    }

    @Test("More than one booted simulator warns about contention, without proposing to kill anything")
    func multipleBootedSimulatorsWarn() throws {
        let items = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(),
            activeProcessorCount: 8,
            bootedSimulatorCount: 3
        )

        let simItem = try #require(items.first { $0.name == "Booted simulators" })
        #expect(simItem.status == .warning)
        #expect(simItem.detail == "3 booted")
        let remedy = try #require(simItem.remedy)
        #expect(!remedy.lowercased().contains("kill"))
        #expect(!remedy.lowercased().contains("terminate"))
    }

    @Test("A non-simulator destination is never judged on booted-simulator state, even a bad reading")
    func nonSimulatorDestinationSkipsSimulatorCheck() throws {
        // A macOS-destination run never probes `simctl` in the first place
        // (see `RunCommand`), so `bootedSimulatorCount` is `nil` here too —
        // but unlike the genuinely-unknown case, this must stay `.ok`: a
        // failed or contended probe of simulators this run was never going
        // to use is not this run's problem, and `--require-healthy-host`
        // must not abort over it.
        let items = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(),
            activeProcessorCount: 8,
            bootedSimulatorCount: nil,
            simulatorApplicable: false
        )

        let simItem = try #require(items.first { $0.name == "Booted simulators" })
        #expect(simItem.status == .ok)
        #expect(items.allSatisfy { $0.status == .ok })
    }

    @Test("Unknown booted simulator count is reported, not silently zero")
    func unknownBootedSimulatorCountIsReported() throws {
        let items = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(),
            activeProcessorCount: 8,
            bootedSimulatorCount: nil
        )

        let simItem = try #require(items.first { $0.name == "Booted simulators" })
        #expect(simItem.status == .warning)
        #expect(simItem.detail == "could not be determined")
    }

    @Test("diagnose never itself produces a .failure item")
    func neverProducesFailure() {
        let unhealthy = HostResourcePreflight.diagnose(
            snapshot: Self.snapshot(loadAverage1Minute: 999, availableMemoryBytes: 1),
            activeProcessorCount: 1,
            bootedSimulatorCount: nil
        )

        #expect(unhealthy.allSatisfy { $0.status != .failure })
    }

    @Test("Tiny literal free pages with a large reclaimable pool is healthy: the preflight judges available, not free")
    func smallFreePagesWithLargeReclaimablePoolIsOK() throws {
        let memory = HostMemory(statistics: .init(
            freeCount: 20000, inactiveCount: 400_000, purgeableCount: 100_000, pageSize: 16384
        ))
        #expect(memory.freeBytes < HostResourcePreflight.lowAvailableMemoryBytes)
        let items = HostResourcePreflight.diagnoseHost(
            snapshot: ResourceSnapshot.capture(lockRoot: TestTemp.root, memory: memory),
            activeProcessorCount: 8
        )
        let memoryItem = try #require(items.first { $0.name == "Available memory" })
        #expect(memoryItem.status == .ok)
        #expect(memoryItem.detail.contains("available"))
    }

    @Test("HostMemory derives free and available from one injected statistics read")
    func hostMemoryFigures() throws {
        let memory = try #require(HostMemory.current(read: {
            .init(freeCount: 10, inactiveCount: 20, purgeableCount: 5, pageSize: 4096)
        }))
        #expect(memory.freeBytes == 10 * 4096)
        #expect(memory.availableBytes == 35 * 4096)
    }

    @Test("Linux /proc/meminfo: MemFree is free, MemAvailable beyond it is the reclaimable part, in page counts")
    func meminfoFigures() throws {
        let text = "MemTotal:       32000000 kB\nMemFree:         1048576 kB\nMemAvailable:    4194304 kB\nBuffers: 1 kB\n"
        let statistics = try #require(HostMemory.parseMeminfo(text, pageSize: 4096))
        let memory = HostMemory(statistics: statistics)
        #expect(memory.freeBytes == 1_048_576 * 1024)
        #expect(memory.availableBytes == 4_194_304 * 1024)
    }

    @Test("Linux /proc/meminfo that is missing a figure, has another unit, is garbled or has no page size gives nothing, not zero")
    func meminfoRefusals() {
        #expect(HostMemory.parseMeminfo("MemFree: 10 kB\n", pageSize: 4096) == nil)
        #expect(HostMemory.parseMeminfo("MemAvailable: 10 kB\n", pageSize: 4096) == nil)
        #expect(HostMemory.parseMeminfo("MemFree: 10 MB\nMemAvailable: 20 kB\n", pageSize: 4096) == nil)
        #expect(HostMemory.parseMeminfo("MemFree: ten kB\nMemAvailable: 20 kB\n", pageSize: 4096) == nil)
        #expect(HostMemory.parseMeminfo("MemFree: 10 kB\nMemAvailable: 20 kB\n", pageSize: 0) == nil)
        #expect(HostMemory.parseMeminfo("MemFree: 18446744073709551615 kB\nMemAvailable: 20 kB\n", pageSize: 4096) == nil)
    }

    @Test("A failed statistics read yields no memory, and a snapshot records nil for both figures")
    func failedStatisticsReadIsNilNotZero() {
        #expect(HostMemory.current(read: { nil }) == nil)
        let snapshot = ResourceSnapshot.capture(lockRoot: TestTemp.root, memory: nil)
        #expect(snapshot.freeMemoryBytes == nil)
        #expect(snapshot.availableMemoryBytes == nil)
    }

    @Test("A snapshot carries both figures from the same probe")
    func snapshotCarriesBothFigures() {
        let memory = HostMemory(statistics: .init(freeCount: 1, inactiveCount: 2, purgeableCount: 3, pageSize: 100))
        let snapshot = ResourceSnapshot.capture(lockRoot: TestTemp.root, memory: memory)
        #expect(snapshot.freeMemoryBytes == 100)
        #expect(snapshot.availableMemoryBytes == 600)
    }

    @Test("A manifest snapshot written before availableMemoryBytes existed still decodes")
    func legacySnapshotDecodes() throws {
        let json = #"{"capturedAt":0,"loadAverage1Minute":0,"loadAverage5Minute":0,"#
            + #""loadAverage15Minute":0,"freeMemoryBytes":5,"runLockFilesPresent":1}"#
        let snapshot = try JSONDecoder().decode(ResourceSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.freeMemoryBytes == 5)
        #expect(snapshot.availableMemoryBytes == nil)
    }
}
