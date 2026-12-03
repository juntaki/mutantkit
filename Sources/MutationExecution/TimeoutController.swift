import Foundation
import MutationModel

/// The selections whose narrowed limit was found invalid in this run (see
/// `TimeoutController.mutantLimitSeconds(selectedTests:)`), each with the limit that replaced it, shared by every
/// copy of one controller so a limit retired by one worker is retired for all.
public final class RetiredNarrowedLimits: @unchecked Sendable {
    private let lock = NSLock()
    private var limits: [String: Double] = [:]

    public init() {}

    func limit(_ key: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return limits[key]
    }

    /// Records `limit` for `key`; a larger limit another worker recorded first stays.
    func insert(_ key: String, limit: Double) {
        lock.lock()
        defer { lock.unlock() }
        limits[key] = max(limits[key] ?? 0, limit)
    }
}

/// Hands out the wall-clock limits a run is allowed to spend.
///
/// A mutant that deletes a `continuation.resume()` or inverts a loop condition
/// does not fail — it hangs, and nothing in the test runner will end it. These
/// numbers are the only reason the tool always terminates.
///
/// The value is immutable and the baseline is folded in by producing a new one,
/// so the limit a worker reads mid-run cannot be the limit some other worker was
/// in the middle of changing.
public struct TimeoutController: Sendable {
    public let settings: TimeoutSettings
    /// How long the unmutated suite took. `nil` until the baseline has run.
    public let baselineDurationSeconds: Double?
    /// What each test cost the baseline run (`classname/name` -> seconds; for a report of concurrently run tests,
    /// its share of the run's wall time: `XUnitParser.Report.testDurations`), when the adapter recorded it. `nil`
    /// leaves every limit scaled from the whole suite.
    public let baselineTestDurations: [String: Double]?
    /// Selections whose narrowed limit was invalid, with the measured or whole-suite limit they run under from now on.
    public let retiredNarrowedLimits: RetiredNarrowedLimits

    public init(
        settings: TimeoutSettings, baselineDurationSeconds: Double? = nil, baselineTestDurations: [String: Double]? = nil,
        retiredNarrowedLimits: RetiredNarrowedLimits = RetiredNarrowedLimits()
    ) {
        self.settings = settings
        self.baselineDurationSeconds = baselineDurationSeconds
        self.baselineTestDurations = baselineTestDurations
        self.retiredNarrowedLimits = retiredNarrowedLimits
    }

    /// The same controller with a measured baseline, which is what makes the
    /// adaptive strategy adaptive.
    public func recordingBaseline(durationSeconds: Double, testDurations: [String: Double]? = nil) -> TimeoutController {
        TimeoutController(
            settings: settings, baselineDurationSeconds: durationSeconds, baselineTestDurations: testDurations,
            retiredNarrowedLimits: retiredNarrowedLimits
        )
    }

    /// The per-test durations of a passing baseline run that may bound a narrowed run. None when the
    /// selection is run one test at a time under one shared budget (`earlyAbortSelectedTests`): every
    /// process then pays its own startup out of that budget, which the tests' own times do not include.
    public static func baselineTestDurations(of run: TestRunResult, execution: ExecutionSettings) -> [String: Double]? {
        execution.earlyAbortSelectedTests ? nil : run.testDurations
    }

    /// `recordingBaseline` for a passing baseline `run` of an adapter that may have recorded per-test durations.
    public func recordingBaseline(durationSeconds: Double, of run: TestRunResult, execution: ExecutionSettings) -> TimeoutController {
        recordingBaseline(durationSeconds: durationSeconds, testDurations: Self.baselineTestDurations(of: run, execution: execution))
    }

    public var baselineLimitSeconds: Double { settings.baselineSeconds }

    /// The limit for one mutant's test run.
    public var mutantLimitSeconds: Double {
        // Before the baseline has been measured there is nothing to scale from,
        // so the configured ceiling is the only defensible bound. In practice
        // the runner always has a baseline by the time it asks.
        guard let baselineDurationSeconds else { return settings.mutant.maximumSeconds }
        return settings.mutant.resolve(baselineDuration: baselineDurationSeconds)
    }

    /// The limit for one mutant's test run. Test *selection* is unaffected: this only decides how long the
    /// run of `selectedTests` is allowed to take.
    ///
    /// A run that is narrowed to a few tests is bounded from what those tests took in the baseline, by the
    /// same rule as the whole suite (`MutantTimeoutSettings.resolve`: a multiple of the baseline plus the
    /// flat allowance for the cost of failing, within the configured minimum and maximum), never above the
    /// whole-suite limit. A confirmation compares against the limit its primary run recorded, so the
    /// timeout rules are the same; only the number a narrowed run is held to is smaller.
    ///
    /// The fixed cost of a run (starting the process, loading the bundle) is the flat allowance's. The
    /// baseline's wall time cannot stand in for it: a coverage baseline includes the instrumented rebuild,
    /// which a narrowed run does not repeat, and would make every narrowed limit the whole-suite one. Setup
    /// that no test is charged with and that exceeds the allowance is therefore not covered (it is a
    /// known limit of this rule, as of the whole-suite one).
    ///
    /// The whole-suite limit stays for a selection that is `nil` or empty, and for one with any test the
    /// baseline has no duration for (an adapter that does not record them, or a test it did not run), so
    /// a limit is never derived from part of a selection. A clamp on the selection's size alone lived here
    /// before and was removed: it did not model a run's fixed cost, and killed real 129-test and 8-test
    /// selections at 30 s. The measured durations replace it, and the allowance covers the fixed cost.
    ///
    /// The durations of concurrently run tests are each test's share of the run (`XUnitParser.Report
    /// .testDurations`), which can be far less than the test takes alone. Such a limit is therefore only a first
    /// guess: a timeout under it counts only if the unmutated selection, measured, leaves it the same headroom
    /// (`NarrowedLimitGuard`), and otherwise the selection's limit is retired to one resolved from that
    /// measurement (`retireNarrowedLimit`), which this returns from then on.
    public func mutantLimitSeconds(selectedTests: Set<TestIdentifier>?) -> Double {
        let full = mutantLimitSeconds
        guard let selectedTests, !selectedTests.isEmpty, let durations = baselineTestDurations else { return full }
        if let retired = retiredNarrowedLimits.limit(Self.selectionKey(selectedTests)) { return min(full, retired) }
        guard let selected = Self.baselineSeconds(of: selectedTests, in: durations) else { return full }
        return min(full, settings.mutant.resolve(baselineDuration: selected))
    }

    /// Whether `limit`, given to a run of `selectedTests`, is a narrowed one: smaller than the whole-suite limit
    /// (the baseline has per-test durations to narrow from). A timeout under such a limit is only evidence of a
    /// hang if the same selection, unmutated, finishes well within it (`NarrowedLimitGuard`).
    public func isNarrowed(limit: Double, selectedTests: Set<TestIdentifier>?) -> Bool {
        guard let selectedTests, !selectedTests.isEmpty, baselineTestDurations != nil else { return false }
        return limit < mutantLimitSeconds - 0.001
    }

    /// Whether this selection's narrowed limit was retired (`retireNarrowedLimit`).
    public func isRetired(_ selectedTests: Set<TestIdentifier>?) -> Bool {
        guard let selectedTests, !selectedTests.isEmpty else { return false }
        return retiredNarrowedLimits.limit(Self.selectionKey(selectedTests)) != nil
    }

    /// The limit a run of `selectedTests` gets when the unmutated selection took `controlSeconds`: the whole-suite
    /// rule applied to that measurement (`MutantTimeoutSettings.resolve`), never above the whole-suite limit.
    public func measuredLimitSeconds(controlSeconds: Double) -> Double {
        min(mutantLimitSeconds, settings.mutant.resolve(baselineDuration: controlSeconds))
    }

    /// From now on this selection runs under the limit resolved from what its unmutated run took
    /// (`measuredLimitSeconds`), or under the whole-suite limit when that run did not pass or was not measured: its
    /// narrowed limit left the unmutated selection less than the rule's headroom (a test long on its own, setup no
    /// test is charged with, or a slow host), so a timeout under it proves nothing about a mutant.
    public func retireNarrowedLimit(for selectedTests: Set<TestIdentifier>, controlSeconds: Double?) {
        let limit = controlSeconds.map { measuredLimitSeconds(controlSeconds: $0) } ?? mutantLimitSeconds
        retiredNarrowedLimits.insert(Self.selectionKey(selectedTests), limit: limit)
    }

    static func selectionKey(_ tests: Set<TestIdentifier>) -> String {
        tests.map { "\($0.target).\($0.qualifiedName)" }.sorted().joined(separator: "\n")
    }

    /// What `tests` took in the baseline, or `nil` when any of them has no duration. A test also answers
    /// for its parameterised children (`name/...`), as the filter that selects it does.
    static func baselineSeconds(of tests: Set<TestIdentifier>, in durations: [String: Double]) -> Double? {
        var total = 0.0
        for test in tests {
            guard let seconds = baselineSeconds(of: test, in: durations) else { return nil }
            total += seconds
        }
        return total
    }

    /// What one test took in the baseline (with its parameterised children), or `nil` when it has no duration.
    static func baselineSeconds(of test: TestIdentifier, in durations: [String: Double]) -> Double? {
        let key = "\(test.target).\(test.qualifiedName)"
        let prefix = key + "/"
        var total = 0.0
        var found = false
        // In name order: a sum over a dictionary's own order differs in its last bits from process to process.
        for name in durations.keys.sorted() where name == key || name.hasPrefix(prefix) {
            total += durations[name] ?? 0
            found = true
        }
        return found ? total : nil
    }

    public var terminationGracePeriodSeconds: Double { settings.terminationGracePeriodSeconds }
}
