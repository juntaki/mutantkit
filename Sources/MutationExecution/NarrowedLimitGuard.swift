import Foundation
import MutationModel

/// The check that keeps a narrowed per-mutant limit (`TimeoutController.mutantLimitSeconds(selectedTests:)`)
/// from turning a slow test into a "hang".
///
/// The limit of a narrowed run comes from its tests' baseline durations, which can be far less than the
/// selection takes alone: setup no test is charged with, and for concurrently run tests a share of the run
/// (`XUnitParser.Report.testDurations`). A timeout under a narrowed limit is therefore evidence about the mutant
/// only if the same selection, unmutated, finishes with the headroom the whole-suite rule gives its baseline:
/// the limit resolved from the control's measured wall time (`TimeoutController.measuredLimitSeconds`) must not
/// exceed it. A control that merely passes is not enough: a test that takes 45 s alone under a 61 s limit would
/// let a mutant (or a loaded host) that slows it by a third become a verified timeout. Otherwise the selection's
/// limit is retired to the measured one (the whole-suite one when the control did not pass) and the mutant runs
/// again under it. The control is run only on such a timeout.
enum NarrowedLimitGuard {
    /// Whether `run` stands as evidence about the mutant. It does not when it timed out under a narrowed `limit` that
    /// leaves an unmutated run of the same selection less than the rule's headroom (or that another worker already
    /// retired, and `limit` is below the limit it was retired to); the selection's limit is then retired and the
    /// caller runs the mutant again under `timeouts.mutantLimitSeconds(selectedTests:)`.
    /// - Parameter control: the unmutated run of the same selection under `limit`; `nil` when none can be made,
    ///   which leaves the narrowed limit unproven.
    static func standsAsEvidence(
        _ run: TestRunResult, limit: Double, selectedTests: Set<TestIdentifier>?, timeouts: TimeoutController,
        control: () async -> TestRunResult?
    ) async -> Bool {
        guard run.status == .timedOut, run.timeoutOrigin?.isObservedTimeout == true, let selectedTests,
              timeouts.isNarrowed(limit: limit, selectedTests: selectedTests)
        else { return true }
        // A run cut short by cancellation says nothing about the limit: no control run, and no retirement.
        if Task.isCancelled { return true }
        // A retired selection's limit comes from a measured control: a run under it stands as one under the
        // whole-suite limit does. A run under a lower limit (resolved before the retirement) does not.
        if timeouts.isRetired(selectedTests) {
            return limit >= timeouts.mutantLimitSeconds(selectedTests: selectedTests) - 0.001
        }
        let controlRun = await control()
        // A control cut short by cancellation proves nothing either way: no retirement.
        if Task.isCancelled { return true }
        let controlSeconds = controlRun?.status == .passed ? controlRun?.command.durationSeconds : nil
        if let controlSeconds, timeouts.measuredLimitSeconds(controlSeconds: controlSeconds) <= limit + 0.001 { return true }
        timeouts.retireNarrowedLimit(for: selectedTests, controlSeconds: controlSeconds)
        return false
    }

    /// `run`, or its rerun under the selection's retired limit when it does not stand (`standsAsEvidence`).
    static func resolve(
        _ run: TestRunResult, limit: Double, selectedTests: Set<TestIdentifier>?, timeouts: TimeoutController,
        control: () async -> TestRunResult?, rerun: (Double) async throws -> TestRunResult
    ) async throws -> TestRunResult {
        if await standsAsEvidence(run, limit: limit, selectedTests: selectedTests, timeouts: timeouts, control: control) { return run }
        try Task.checkCancellation()
        return try await rerun(timeouts.mutantLimitSeconds(selectedTests: selectedTests))
    }
}

/// The run's resolved `TimeoutController`, set once the baseline is known, for the schemata token launches
/// that are not handed one (`SchemataMutationRunner.runSchemataToken`).
final class ResolvedTimeoutBox: @unchecked Sendable {
    private let lock = NSLock()
    private var controller: TimeoutController?

    func set(_ controller: TimeoutController) {
        lock.lock()
        defer { lock.unlock() }
        self.controller = controller
    }

    var current: TimeoutController? {
        lock.lock()
        defer { lock.unlock() }
        return controller
    }
}
