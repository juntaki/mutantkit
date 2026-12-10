import Foundation
import MutationModel

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The process's open-file limit (`RLIMIT_NOFILE`) and how much parallelism it can carry.
///
/// Every supervised attempt holds its output pipes and, on Linux, its cgroup's directory and control files and the
/// root's pidfd (`LinuxCgroup`); when an attempt is stopped, the close-out also holds a pidfd for each process still
/// in its cgroup until it is confirmed gone. The tools it runs have their own descriptor tables. Parallel workers
/// share this process's table, and macOS starts processes with a soft limit of 256. Running out (`EMFILE`) wastes
/// attempts and starves the other workers' pipes and spawns, so two things keep it rare:
/// - `raiseSoftLimitToHard` lifts the soft limit to the hard limit once, at startup;
/// - `workers(requested:softLimit:)` caps parallel workers so that the descriptors they can hold fit under it.
public enum FileDescriptorBudget {
    /// Descriptors the process itself needs regardless of workers: the standard streams, lock files, logs, the
    /// report and evidence writers, and the runtime's own handles. The whole process with one worker, measured as
    /// below, peaked at 20 (Linux) and 8 (macOS); the larger, times 4 for headroom.
    public static let reservedDescriptors: UInt64 = 80
    /// What one worker may hold at once: the planning figure, not a bound the supervisor enforces (it stays
    /// fail-closed past it). Measured as the peak open descriptors of the whole `mutantkit run` process on the SwiftPM
    /// acceptance fixture (7 mutants, isolated mode), sampled while it ran:
    /// - Linux x86_64, Swift 6.4.2, cgroup v2 supervision, 4 workers: peak 41, i.e. 11 per worker (whole process
    ///   charged to the workers);
    /// - macOS, Xcode toolchain, the default worker count there (6 = half of 12 cores): peak 25, i.e. 5 per worker.
    /// The larger, 11, times 4 for headroom: the fixture's attempts are small, and a close-out of a large process
    /// tree holds a pidfd per remaining process for a moment.
    public static let descriptorsPerWorker: UInt64 = 44

    /// The soft and hard limits; `nil` means unlimited (`RLIM_INFINITY`).
    public struct Limits: Equatable, Sendable {
        public var soft: UInt64?
        public var hard: UInt64?

        public init(soft: UInt64?, hard: UInt64?) {
            self.soft = soft
            self.hard = hard
        }
    }

    /// The system calls, as a seam so tests can inject a low limit.
    public struct Host: Sendable {
        public var read: @Sendable () -> Limits?
        /// Sets the soft limit (the hard limit is left alone); `false` when the kernel refused.
        public var setSoft: @Sendable (UInt64) -> Bool

        public init(read: @escaping @Sendable () -> Limits?, setSoft: @escaping @Sendable (UInt64) -> Bool) {
            self.read = read
            self.setSoft = setSoft
        }

        public static let live = Host(
            read: {
                var value = rlimit()
                guard getrlimit(noFileResource, &value) == 0 else { return nil }
                return Limits(soft: bounded(value.rlim_cur), hard: bounded(value.rlim_max))
            },
            setSoft: { soft in
                var value = rlimit()
                guard getrlimit(noFileResource, &value) == 0 else { return false }
                value.rlim_cur = rlim_t(soft)
                return setrlimit(noFileResource, &value) == 0
            }
        )

        #if canImport(Darwin)
            private static let noFileResource = RLIMIT_NOFILE
        #else
            private static let noFileResource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        #endif

        private static func bounded(_ value: rlim_t) -> UInt64? {
            // `RLIM_INFINITY` is not importable on Darwin; it is 2^63-1 there and all ones on Linux.
            UInt64(value) >= UInt64(Int64.max) ? nil : UInt64(value)
        }
    }

    /// The most a soft limit is raised to when the hard limit is unlimited or beyond what the platform accepts.
    /// macOS rejects a soft limit above `OPEN_MAX` (10240) with `EINVAL` even when the hard limit is unlimited;
    /// Linux accepts up to `fs.nr_open` (1048576 by default), but every spawned build and test tool inherits the
    /// raised soft limit, and tools that close or select over every descriptor up to it slow down or misbehave at
    /// that size; 65536 still carries over 250 workers.
    #if canImport(Darwin)
        public static let platformCeiling: UInt64 = 10240
    #else
        public static let platformCeiling: UInt64 = 65536
    #endif

    /// What startup found and did, for the run's environment report.
    public struct Outcome: Equatable, Sendable {
        /// The soft limit in force after the attempt; `nil` when unlimited or unreadable.
        public let effectiveSoft: UInt64?
        /// Whether `effectiveSoft` could be read at all.
        public let known: Bool
        /// The soft limit before the attempt.
        public let initialSoft: UInt64?
        /// `true` when the kernel refused the raise and the soft limit stayed where it was.
        public let raiseFailed: Bool
    }

    /// Raises the soft limit to the hard limit (capped at `platformCeiling`), then re-reads what is actually in
    /// force: a refused raise is reported as the unchanged value, never as the one that was asked for.
    @discardableResult
    public static func raiseSoftLimitToHard(host: Host = .live, ceiling: UInt64 = platformCeiling) -> Outcome {
        guard let before = host.read() else {
            return Outcome(effectiveSoft: nil, known: false, initialSoft: nil, raiseFailed: false)
        }
        var failed = false
        if let soft = before.soft {
            let target = min(before.hard ?? ceiling, ceiling)
            if target > soft, !host.setSoft(target) { failed = true }
        }
        guard let after = host.read() else {
            return Outcome(effectiveSoft: nil, known: false, initialSoft: before.soft, raiseFailed: failed)
        }
        return Outcome(effectiveSoft: after.soft, known: true, initialSoft: before.soft, raiseFailed: failed)
    }

    /// The most workers `softLimit` can carry; `nil` when the limit is unlimited or unknown.
    public static func maxWorkers(softLimit: UInt64?) -> Int? {
        guard let softLimit else { return nil }
        let available = softLimit > reservedDescriptors ? softLimit - reservedDescriptors : 0
        return Int(clamping: max(1, available / descriptorsPerWorker))
    }

    /// `requested` workers, reduced to what the descriptor limit can carry (never below one).
    public static func workers(requested: Int, softLimit: UInt64?) -> Int {
        guard let cap = maxWorkers(softLimit: softLimit) else { return requested }
        return min(requested, cap)
    }

    /// Caps `execution.workers` and `execution.coverageWorkers` to the descriptor limit, each against the whole
    /// limit: coverage measurement and mutant workers run one after the other (baseline, then mutants). If a mode
    /// ever overlaps them, budget their sum instead. Returns a one-line note
    /// naming what was reduced, or `nil` when nothing had to change.
    public static func applyBudget(
        to execution: inout ExecutionSettings, softLimit: UInt64?,
        cores: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> String? {
        var reductions: [String] = []
        let requested = execution.resolvedWorkerCount(cores: cores)
        let granted = workers(requested: requested, softLimit: softLimit)
        if granted < requested {
            execution.workers = granted
            reductions.append("workers \(requested) -> \(granted)")
        }
        let coverage = execution.resolvedCoverageWorkerCount(cores: cores)
        let grantedCoverage = workers(requested: coverage, softLimit: softLimit)
        if grantedCoverage < coverage {
            execution.coverageWorkers = grantedCoverage
            reductions.append("coverageWorkers \(coverage) -> \(grantedCoverage)")
        }
        guard !reductions.isEmpty, let softLimit else { return nil }
        return "Open-file limit \(softLimit) cannot carry the requested parallelism; reduced \(reductions.joined(separator: ", ")). "
            + "Raise the hard limit (`ulimit -Hn`) to run more workers."
    }
}
