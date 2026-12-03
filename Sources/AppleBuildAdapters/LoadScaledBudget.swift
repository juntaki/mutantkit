import Foundation
import MutationExecution
import MutationModel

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
    static func hostLoadScaled(
        name: String, baseSeconds: Double, loadSampler: @escaping LoadScaledBudget.Sampler = LoadScaledBudget.systemSampler
    ) -> ScaledReadOnlyTool {
        ScaledReadOnlyTool(
            name: name, baseSeconds: baseSeconds, runner: defaultProcessRunner,
            loadSampler: loadSampler,
            observationLogPath: ProcessInfo.processInfo.environment[SchemeDiscoveryObservationLog.environmentVariable]
        )
    }

    func run(_ executable: String, _ arguments: [String], in workingDirectory: URL) async throws -> ProcessResult {
        try await runBudgeted(executable, arguments, in: workingDirectory).result
    }

    /// `run`, also returning the budget the run was held to, for a diagnosis
    /// that quotes it.
    func runBudgeted(
        _ executable: String, _ arguments: [String], in workingDirectory: URL
    ) async throws -> (result: ProcessResult, budget: LoadScaledBudget) {
        let budget = LoadScaledBudget.current(base: baseSeconds, sampler: loadSampler)
        do {
            let result = try await runner(executable, arguments, workingDirectory, budget.seconds)
            SchemeDiscoveryObservationLog.recordTool(name, result: result, budget: budget, path: observationLogPath)
            return (result, budget)
        } catch {
            SchemeDiscoveryObservationLog.recordTool(name, result: nil, budget: budget, path: observationLogPath)
            throw error
        }
    }
}

extension XCResultAdapter {
    /// Production wiring with an injected load reading: the real runner and
    /// log path, so a caller that was handed a sampler passes it on.
    init(timeoutSeconds: Double = ToolBudgets.readOnlyToolSeconds, loadSampler: @escaping LoadScaledBudget.Sampler) {
        tool = ScaledReadOnlyTool.hostLoadScaled(
            name: "xcresulttool", baseSeconds: timeoutSeconds, loadSampler: loadSampler
        )
    }

    /// Test seam: a fake runner, a pinned load and a chosen log path.
    init(
        timeoutSeconds: Double = ToolBudgets.readOnlyToolSeconds, runner: @escaping ProcessRunner,
        loadSampler: @escaping LoadScaledBudget.Sampler, observationLogPath: String?
    ) {
        tool = ScaledReadOnlyTool(
            name: "xcresulttool", baseSeconds: timeoutSeconds, runner: runner,
            loadSampler: loadSampler, observationLogPath: observationLogPath
        )
    }
}
