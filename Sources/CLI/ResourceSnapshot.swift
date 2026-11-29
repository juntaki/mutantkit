import Darwin
import Foundation
import MutationExecution

/// The machine's state at one moment, captured for evidence rather than for
/// any decision this tool makes from it.
///
/// A mutant's manifestation was found — on two different projects, on two
/// different machines — to vary between crash, timeout, and flaky under
/// otherwise-identical conditions, with no direction of system load
/// correlating with which one showed up. That finding depended entirely on
/// having `uptime`/`vm_stat` output sitting next to each attempt to compare
/// against by hand. This is that record, captured automatically instead of
/// requiring a human watching the machine at the right moment.
public struct ResourceSnapshot: Codable, Sendable {
    public let capturedAt: Date
    public let loadAverage1Minute: Double
    public let loadAverage5Minute: Double
    public let loadAverage15Minute: Double
    /// Literal unused pages only (`vm_statistics64.free_count`). Always small
    /// on a healthy macOS host; recorded as evidence, never judged. `nil` when
    /// the host statistics call failed — absence of the number, not a
    /// fabricated zero.
    public let freeMemoryBytes: UInt64?
    /// Free + inactive + purgeable pages: what the kernel can hand out without
    /// touching anything in active use. This is the figure the host preflight
    /// judges. `nil` when the host statistics call failed, and for manifests
    /// written before this field existed.
    public let availableMemoryBytes: UInt64?
    /// The number of `RunIsolationLock` files under `run-locks/` currently held
    /// by a live process, across every destination this project has locked.
    /// Lock files themselves persist; only held ones are counted. A coarse signal, not a proof:
    /// what matters is not the exact count but whether it is ever anything
    /// other than the one this run itself just acquired.
    public let runLockFilesPresent: Int

    public init(
        capturedAt: Date,
        loadAverage1Minute: Double,
        loadAverage5Minute: Double,
        loadAverage15Minute: Double,
        freeMemoryBytes: UInt64?,
        availableMemoryBytes: UInt64?,
        runLockFilesPresent: Int
    ) {
        self.capturedAt = capturedAt
        self.loadAverage1Minute = loadAverage1Minute
        self.loadAverage5Minute = loadAverage5Minute
        self.loadAverage15Minute = loadAverage15Minute
        self.freeMemoryBytes = freeMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.runLockFilesPresent = runLockFilesPresent
    }

    /// Captures the current moment. `lockRoot` is the same
    /// `.mutantkit/run-locks` directory `RunIsolationLock.acquire` uses;
    /// passing it after this run's own lock is already held means the count
    /// this returns always includes at least one (this run) — a `1` is "as
    /// expected, solo," not "no lock exists."
    public static func capture(lockRoot: URL, memory: HostMemory? = HostMemory.current()) -> ResourceSnapshot {
        var loads: [Double] = [0, 0, 0]
        // `getloadavg` returns however many of the requested samples the
        // platform can supply; short-reads are left at zero rather than
        // reported as a real (and misleadingly idle) load.
        _ = loads.withUnsafeMutableBufferPointer { buffer in
            getloadavg(buffer.baseAddress, 3)
        }

        return ResourceSnapshot(
            capturedAt: Date(),
            loadAverage1Minute: loads[0],
            loadAverage5Minute: loads[1],
            loadAverage15Minute: loads[2],
            freeMemoryBytes: memory?.freeBytes,
            availableMemoryBytes: memory?.availableBytes,
            runLockFilesPresent: RunIsolationLock.heldLockCount(in: lockRoot)
        )
    }
}

/// The one probe of host memory. Both figures come from a single
/// `host_statistics64` read so they can never disagree about the moment they
/// describe, and each consumer names the one it uses.
public struct HostMemory: Sendable, Equatable {
    /// Raw `vm_statistics64` page counts and the page size they are in.
    public struct Statistics: Sendable, Equatable {
        public let freeCount: UInt64
        public let inactiveCount: UInt64
        public let purgeableCount: UInt64
        public let pageSize: UInt64

        public init(freeCount: UInt64, inactiveCount: UInt64, purgeableCount: UInt64, pageSize: UInt64) {
            self.freeCount = freeCount
            self.inactiveCount = inactiveCount
            self.purgeableCount = purgeableCount
            self.pageSize = pageSize
        }
    }

    /// Literal unused pages. Small by design on macOS, which keeps recently
    /// used data in reclaimable pools instead of freeing it.
    public let freeBytes: UInt64
    /// Free + inactive + purgeable: approximately Activity Monitor's
    /// "available". Use this, not `freeBytes`, to judge headroom.
    public let availableBytes: UInt64

    public init(statistics: Statistics) {
        freeBytes = statistics.freeCount * statistics.pageSize
        availableBytes = (statistics.freeCount + statistics.inactiveCount + statistics.purgeableCount) * statistics.pageSize
    }

    /// `nil` when the statistics call fails — absence of the numbers, not a
    /// fabricated zero.
    public static func current(read: () -> Statistics? = readHostStatistics) -> HostMemory? {
        read().map(HostMemory.init(statistics:))
    }

    public static func readHostStatistics() -> Statistics? {
        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else { return nil }

        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &stats) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Statistics(
            freeCount: UInt64(stats.free_count),
            inactiveCount: UInt64(stats.inactive_count),
            purgeableCount: UInt64(stats.purgeable_count),
            pageSize: UInt64(pageSize)
        )
    }
}
