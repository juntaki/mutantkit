import Foundation
import MutationExecution

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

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
    /// The soft `RLIMIT_NOFILE` in force when this was captured, after the startup raise to the hard limit
    /// (`FileDescriptorBudget`). `nil` when unlimited, unreadable, and for manifests written before this field
    /// existed; `openFileLimitKnown` tells the first two apart from the last.
    public let openFileSoftLimit: UInt64?
    /// Whether the limit could be read when this was captured (`false` is also what an older manifest decodes to).
    public let openFileLimitKnown: Bool

    public init(
        capturedAt: Date,
        loadAverage1Minute: Double,
        loadAverage5Minute: Double,
        loadAverage15Minute: Double,
        freeMemoryBytes: UInt64?,
        availableMemoryBytes: UInt64?,
        runLockFilesPresent: Int,
        openFileSoftLimit: UInt64? = nil,
        openFileLimitKnown: Bool = false
    ) {
        self.capturedAt = capturedAt
        self.loadAverage1Minute = loadAverage1Minute
        self.loadAverage5Minute = loadAverage5Minute
        self.loadAverage15Minute = loadAverage15Minute
        self.freeMemoryBytes = freeMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.runLockFilesPresent = runLockFilesPresent
        self.openFileSoftLimit = openFileSoftLimit
        self.openFileLimitKnown = openFileLimitKnown
    }

    private enum CodingKeys: String, CodingKey {
        case capturedAt, loadAverage1Minute, loadAverage5Minute, loadAverage15Minute
        case freeMemoryBytes, availableMemoryBytes, runLockFilesPresent, openFileSoftLimit, openFileLimitKnown
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        capturedAt = try container.decode(Date.self, forKey: .capturedAt)
        loadAverage1Minute = try container.decode(Double.self, forKey: .loadAverage1Minute)
        loadAverage5Minute = try container.decode(Double.self, forKey: .loadAverage5Minute)
        loadAverage15Minute = try container.decode(Double.self, forKey: .loadAverage15Minute)
        freeMemoryBytes = try container.decodeIfPresent(UInt64.self, forKey: .freeMemoryBytes)
        availableMemoryBytes = try container.decodeIfPresent(UInt64.self, forKey: .availableMemoryBytes)
        runLockFilesPresent = try container.decode(Int.self, forKey: .runLockFilesPresent)
        openFileSoftLimit = try container.decodeIfPresent(UInt64.self, forKey: .openFileSoftLimit)
        openFileLimitKnown = try container.decodeIfPresent(Bool.self, forKey: .openFileLimitKnown) ?? false
    }

    /// Captures the current moment. `lockRoot` is the same
    /// `.mutantkit/run-locks` directory `RunIsolationLock.acquire` uses;
    /// passing it after this run's own lock is already held means the count
    /// this returns always includes at least one (this run) — a `1` is "as
    /// expected, solo," not "no lock exists."
    public static func capture(
        lockRoot: URL,
        memory: HostMemory? = HostMemory.current(),
        fileLimits: FileDescriptorBudget.Limits? = FileDescriptorBudget.Host.live.read()
    ) -> ResourceSnapshot {
        var loads: [Double] = [0, 0, 0]
        // `getloadavg` returns however many of the requested samples the
        // platform can supply; short-reads are left at zero rather than
        // reported as a real (and misleadingly idle) load.
        _ = loads.withUnsafeMutableBufferPointer { buffer in
            getloadavg(buffer.baseAddress!, 3)
        }

        return ResourceSnapshot(
            capturedAt: Date(),
            loadAverage1Minute: loads[0],
            loadAverage5Minute: loads[1],
            loadAverage15Minute: loads[2],
            freeMemoryBytes: memory?.freeBytes,
            availableMemoryBytes: memory?.availableBytes,
            runLockFilesPresent: RunIsolationLock.heldLockCount(in: lockRoot),
            openFileSoftLimit: fileLimits?.soft,
            openFileLimitKnown: fileLimits != nil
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
        #if canImport(Darwin)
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
        #else
            guard let text = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8) else { return nil }
            return parseMeminfo(text, pageSize: UInt64(max(sysconf(Int32(_SC_PAGESIZE)), 0)))
        #endif
    }

    /// Linux: `MemFree` is the literal free figure and `MemAvailable` the kernel's own estimate of
    /// what can be handed out without swapping, which is the figure the preflight judges. Expressed
    /// in the macOS page counts (available beyond free is reported as "inactive"). `nil` when
    /// `/proc/meminfo` is unreadable or lacks either figure: absence, not a fabricated zero.
    static func parseMeminfo(_ text: String, pageSize: UInt64) -> Statistics? {
        func kibibytes(_ key: String) -> UInt64? {
            for line in text.split(separator: "\n") where line.hasPrefix(key + ":") {
                let fields = line.dropFirst(key.count + 1).split(separator: " ")
                guard fields.count == 2, fields[1] == "kB", let value = UInt64(fields[0]) else { return nil }
                return value
            }
            return nil
        }
        guard pageSize > 0, let free = kibibytes("MemFree"), let available = kibibytes("MemAvailable"),
              free <= UInt64.max / 1024, available <= UInt64.max / 1024 else { return nil }
        return Statistics(
            freeCount: free * 1024 / pageSize,
            inactiveCount: (max(available, free) - free) * 1024 / pageSize,
            purgeableCount: 0,
            pageSize: pageSize
        )
    }
}
