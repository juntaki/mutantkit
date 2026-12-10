import Foundation
import MutationModel
import MutationPlanner

/// `execution.budget.maxMutants` (or `--max-mutants`) at run time.
extension RunCommand {
    /// The plan this run executes. When the limit narrows `plan`, the result is
    /// also saved under `runDirectory`, since `verify-run`, `trust` and
    /// `inspect` need the plan that was actually run. The supplied file is left
    /// as it is.
    ///
    /// A limit from the configuration file (`fromCommandLine` false) leaves a
    /// plan that a budget already cut as it is: that plan was made on purpose,
    /// possibly with its own `plan --max-mutants`.
    static func applyingMutantLimit(
        _ budget: BudgetSettings, fromCommandLine: Bool, to plan: MutationPlan, runDirectory: URL
    ) throws -> MutationPlan {
        guard fromCommandLine || !plan.skipped.contains(where: { $0.reason == .budgetExceeded }) else { return plan }
        let narrowed = try MutationPlanner().narrowing(plan, toBudget: budget)
        guard narrowed.workUnitID != plan.workUnitID else { return plan }

        let file = runDirectory.appendingPathComponent(PlanLocator.narrowedPlanFileName(workUnitID: narrowed.workUnitID))
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        try narrowed.encoded().write(to: file, options: .atomic)
        print("""
        Mutant limit: running \(narrowed.mutations.count) of the plan's \(plan.mutations.count) mutant(s); \
        the rest are recorded as budgetExceeded skips.
        The plan being run is saved to \(file.path) (pass it as --plan to verify-run or inspect).
        """)
        return narrowed
    }

    /// The run's settings, with the other limits the supplied plan may have been
    /// made under when this run has one: none, and the configuration file's own.
    func runConfiguration(
        _ resolved: Configuration, asConfigured: Configuration, projectRoot: URL
    ) throws -> RunConfiguration {
        var configuration = RunConfiguration(resolved: resolved, asConfigured: asConfigured)
        if asConfigured.execution.budget.maxMutants != nil {
            let file = try ConfigurationLoader.load(explicitPath: common.configPath, projectRoot: projectRoot)
            configuration.otherMaxMutants = [nil, file.execution.budget.maxMutants]
        }
        return configuration
    }
}
