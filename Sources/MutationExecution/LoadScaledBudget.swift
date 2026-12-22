import Foundation

/// A wall-clock budget grown with host load: the one rule behind every
/// load-scaled deadline (the post-SIGKILL process-table re-check and the
/// read-only Xcode tools, including the simulator listings).
///
/// On an oversubscribed machine a tool or the kernel's own teardown finishes
/// later than on an idle one, so a fixed budget kills healthy work. The budget
/// grows with the 1-minute load per core, never below the base and never above
/// `maximumMultiplier` times it, so a tool that truly hangs is still ended
/// (fail-closed), only later. An unreadable load or core count leaves the base.
public struct LoadScaledBudget: Sendable, Equatable {
    /// The largest factor load may apply to the base budget.
    public static let maximumMultiplier: Double = 4

    /// One reading of host load: 1-minute load average and core count. The
    /// single seam tests inject to pin load.
    public typealias Sampler = @Sendable () -> (load1: Double, cores: Int)

    public static let systemSampler: Sampler = {
        var load = [Double](repeating: 0, count: 1)
        let sampled = getloadavg(&load, 1) == 1
        return (sampled ? load[0] : 0, ProcessInfo.processInfo.activeProcessorCount)
    }

    public let baseSeconds: Double
    public let load1: Double
    public let seconds: Double

    public init(base: Double, load1: Double, cores: Int) {
        baseSeconds = base
        self.load1 = load1
        if load1.isFinite, cores > 0 {
            seconds = base * min(max(load1 / Double(cores), 1), Self.maximumMultiplier)
        } else {
            seconds = base
        }
    }

    public static func current(base: Double, sampler: Sampler = systemSampler) -> LoadScaledBudget {
        let reading = sampler()
        return LoadScaledBudget(base: base, load1: reading.load1, cores: reading.cores)
    }
}
