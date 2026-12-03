import Foundation

/// The one build/test job budget of a run: every `swift build`, `swift test` and `xcodebuild` mutantkit
/// launches is told explicitly how many jobs it may use, so concurrent workers never each take every core.
///
/// The total is the host's core count. While mutants are built it is split across `execution.workers`
/// concurrent builds; each gets at least one job, so a worker count above the core count oversubscribes by
/// that rounding only. The per-test coverage phase compiles exactly once (one slot builds, the others only
/// clone and run with `--skip-build`), so its build gets every core, whatever `execution.coverageWorkers` is.
public struct JobBudget: Codable, Equatable, Sendable {
    /// Total jobs the host offers (its active processor count).
    public let cores: Int
    /// Concurrent invocations while mutants are built and tested.
    public let workers: Int

    public init(cores: Int, workers: Int) {
        self.cores = max(1, cores)
        self.workers = max(1, workers)
    }

    public init(execution: ExecutionSettings, cores: Int = ProcessInfo.processInfo.activeProcessorCount) {
        self.init(cores: cores, workers: execution.resolvedWorkerCount(cores: cores))
    }

    /// How many invocations actually run at once, when that is fewer than `workers` (or only one): a phase that has
    /// fewer jobs than workers, or none beside it (the baseline, the isolated fallbacks of a hybrid run), must not
    /// leave the idle workers' share of the cores unused. Set for the dynamic extent of the phase with
    /// `withConcurrency`; unset means `workers`.
    @TaskLocal public static var concurrentInvocations: Int?

    /// Runs `operation` with at most `invocations` build/test invocations in flight, each getting the cores
    /// divided by that many (never below one). The count never exceeds the configured workers.
    public static func withConcurrency<Result: Sendable>(
        _ invocations: Int, isolation: isolated (any Actor)? = #isolation, operation: () async throws -> Result
    ) async rethrows -> Result {
        try await $concurrentInvocations.withValue(max(1, invocations), operation: operation, isolation: isolation)
    }

    /// The `-j` / `-jobs` value for one invocation of the mutant phase (`cores / workers`, or `cores / n` for a
    /// phase that runs `n < workers` at once), or the single coverage build (`cores`).
    public func jobsPerInvocation(coverage: Bool) -> Int {
        coverage ? cores : max(1, cores / min(workers, Self.concurrentInvocations ?? workers))
    }

    /// `-j <n>` for `swift build` / `swift test`.
    public func swiftArguments(coverage: Bool) -> [String] {
        ["-j", String(jobsPerInvocation(coverage: coverage))]
    }

    /// `-jobs <n>` for `xcodebuild`.
    public func xcodebuildArguments(coverage: Bool) -> [String] {
        ["-jobs", String(jobsPerInvocation(coverage: coverage))]
    }
}
