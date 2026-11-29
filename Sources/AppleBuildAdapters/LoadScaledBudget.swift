import Foundation
import MutationExecution

/// A read-only tool's wall-clock budget, grown with host load.
///
/// `xcresulttool` and `xcodebuild -list` read local state, so a fixed budget
/// is generous on an idle machine and still too short on an oversubscribed
/// hosted runner, where three scheme listings were killed at 120.0s with
/// empty output. The budget grows with the 1-minute load per core, bounded so
/// a tool that truly hangs is still killed (fail-closed), only later. Same
/// shape as `ProcessSupervisor.scaledVerificationSeconds`, which lives in a
/// module this one cannot reach.
struct LoadScaledBudget: Sendable, Equatable {
    /// The largest factor load may apply to the base budget.
    static let maximumMultiplier: Double = 4

    /// One reading of host load: 1-minute load average and core count.
    typealias Sampler = @Sendable () -> (load1: Double, cores: Int)

    static let systemSampler: Sampler = {
        var load = [Double](repeating: 0, count: 1)
        let sampled = getloadavg(&load, 1) == 1
        return (sampled ? load[0] : 0, ProcessInfo.processInfo.activeProcessorCount)
    }

    let baseSeconds: Double
    let load1: Double
    let seconds: Double

    init(base: Double, load1: Double, cores: Int) {
        baseSeconds = base
        self.load1 = load1
        if load1.isFinite, cores > 0 {
            seconds = base * min(max(load1 / Double(cores), 1), Self.maximumMultiplier)
        } else {
            seconds = base
        }
    }

    static func current(base: Double, sampler: Sampler = systemSampler) -> LoadScaledBudget {
        let reading = sampler()
        return LoadScaledBudget(base: base, load1: reading.load1, cores: reading.cores)
    }
}

/// Runs a read-only tool under a `LoadScaledBudget` and logs each run's
/// duration and budget. One value per caller, so every invocation of that
/// caller's tool is scaled and logged the same way.
struct ScaledReadOnlyTool: Sendable {
    let name: String
    let baseSeconds: Double
    let runner: ProcessRunner
    let loadSampler: LoadScaledBudget.Sampler
    let observationLogPath: String?

    /// The production wiring: the real process runner, the real load, and the
    /// log path from the environment.
    static func hostLoadScaled(name: String, baseSeconds: Double) -> ScaledReadOnlyTool {
        ScaledReadOnlyTool(
            name: name, baseSeconds: baseSeconds, runner: defaultProcessRunner,
            loadSampler: LoadScaledBudget.systemSampler,
            observationLogPath: ProcessInfo.processInfo.environment[SchemeDiscoveryObservationLog.environmentVariable]
        )
    }

    func run(_ executable: String, _ arguments: [String], in workingDirectory: URL) async throws -> ProcessResult {
        let budget = LoadScaledBudget.current(base: baseSeconds, sampler: loadSampler)
        do {
            let result = try await runner(executable, arguments, workingDirectory, budget.seconds)
            SchemeDiscoveryObservationLog.recordTool(name, result: result, budget: budget, path: observationLogPath)
            return result
        } catch {
            SchemeDiscoveryObservationLog.recordTool(name, result: nil, budget: budget, path: observationLogPath)
            throw error
        }
    }
}

extension XCResultAdapter {
    /// Test seam: a fake runner, a pinned load and a chosen log path.
    init(
        timeoutSeconds: Double = 120, runner: @escaping ProcessRunner,
        loadSampler: @escaping LoadScaledBudget.Sampler, observationLogPath: String?
    ) {
        tool = ScaledReadOnlyTool(
            name: "xcresulttool", baseSeconds: timeoutSeconds, runner: runner,
            loadSampler: loadSampler, observationLogPath: observationLogPath
        )
    }
}
