import Foundation
import MutationModel

/// Wraps a `TestAdapter` with Stryker-style selected-test execution:
/// covering tests are ordered by historical kill usefulness and executed one
/// at a time, stopping as soon as one detects the mutant.
///
/// The wrapper is deliberately transparent for baseline and full-suite runs.
/// It only changes calls that already carry a non-empty per-test selection,
/// so a coverage-blind or attribution-failed run keeps the original safe
/// behaviour of running the complete configured suite.
///
/// Conforms to `TestAdapterWrapping` (in addition to `TestSelecting`) so
/// `MutationConfirmationCoordinator.confirmKill` can see through this
/// wrapper to `base`'s own `PackageManifestConfirmationRetesting`
/// conformance when `base` has one — a plain `as?` on a
/// `PrioritizingTestAdapter` value cannot: see `TestAdapterWrapping`'s own
/// doc comment for exactly why not, and why conditional conformance cannot
/// fix this instead. Without this, wrapping a manifest-dependent SwiftPM
/// adapter (`execution.selectCoveringTests` and `execution
/// .earlyAbortSelectedTests` both on) would silently and completely defeat
/// `retestKilledMutants`'s confirmation retest for the whole run — safely
/// (falling to `.flaky`, never over-claiming a kill) but silently,
/// reproducing the exact bug `PackageManifestConfirmationRetesting` exists
/// to fix.
public struct PrioritizingTestAdapter: TestSelecting, TestAdapterWrapping, Sendable {
    private let base: any TestAdapter
    private let priorityStore: TestPriorityStore
    /// `base`'s `TestSelecting` conformance, resolved once here rather than
    /// re-cast on every `measurePerTestCoverage`/`runMutant(...selectedTests:)`
    /// call — safe because `base` is a `let`, fixed for this wrapper's whole
    /// lifetime, so the cast's result cannot change between calls. Resolved
    /// through the same wrapper-aware `testAdapterCapability` helper every
    /// other memoized capability in this codebase uses (never a bare `as?`),
    /// even though `base` cannot itself be `TestAdapterWrapping`-wrapped
    /// further today — this stays correct if a second wrapper type is ever
    /// introduced.
    private let selectingBase: (any TestSelecting)?

    public init(base: any TestAdapter, priorityStore: TestPriorityStore) {
        self.base = base
        self.priorityStore = priorityStore
        selectingBase = testAdapterCapability((any TestSelecting).self, for: base)
    }

    /// `TestAdapterWrapping.wrappedTestAdapter` — exposes `base` so a caller
    /// doing optional-protocol dispatch can unwrap this wrapper and retry
    /// the cast against what it actually wraps.
    public var wrappedTestAdapter: any TestAdapter { base }

    /// Would `RunCommand.resolveTestAdapter` wrap `base` in a
    /// `PrioritizingTestAdapter` for `settings`? The exact predicate that
    /// method itself evaluates (wave-based batching vs. per-invocation
    /// wrapping — see its own doc comment), pulled out here rather than
    /// left inline there, so a caller that only needs to know *which kind*
    /// of test adapter a real run ends up with — `ExecutionCapabilitiesDiagnosis`'s
    /// schemata-availability check, in particular: this type is
    /// `TestSelecting`-only, never `SchemataTestable`, so wrapping can
    /// silently break schemata even for an otherwise-supported project —
    /// can ask without a real `TestPriorityStore`/priority-store file url,
    /// and without re-deriving this condition by hand and risking it
    /// drifting from what `resolveTestAdapter` actually does. That method
    /// now calls this instead of repeating the condition itself, so the
    /// two can never disagree.
    public static func wouldWrap(_ settings: Configuration, base: any TestAdapter) -> Bool {
        guard settings.execution.selectCoveringTests, settings.execution.earlyAbortSelectedTests else { return false }
        // Wrapper-aware, like the runner's own `batchableTest`: the two must agree on what is batchable.
        return !(settings.execution.testBatchSize != nil && testAdapterCapability((any BatchTestable).self, for: base) != nil)
    }

    public func runBaseline(
        _ artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double
    ) async throws -> TestRunResult {
        try await base.runBaseline(artifact, in: workspace, timeoutSeconds: timeoutSeconds)
    }

    public func runMutant(
        _ point: MutationPoint,
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double
    ) async throws -> TestRunResult {
        try await base.runMutant(point, artifact: artifact, in: workspace, timeoutSeconds: timeoutSeconds)
    }

    public func measurePerTestCoverage(
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        scope: Set<String>?, baselineTestDurations: [String: Double]?
    ) async -> PerTestCoverageMap? {
        guard let selecting = selectingBase else { return nil }
        return await selecting.measurePerTestCoverage(
            artifact: artifact,
            in: workspace,
            timeoutSeconds: timeoutSeconds,
            scope: scope,
            baselineTestDurations: baselineTestDurations
        )
    }

    /// One selected test under what is left of the budget. A test after the first that times out ran
    /// under that remainder, not the full limit, so running out of it proves nothing about the test:
    /// it is run once more alone under the full limit, and only a timeout there is an observed one.
    private func runOne(
        remaining: Double, fullLimit: Double, afterEarlierTests: Bool, _ run: (Double) async throws -> TestRunResult
    ) async throws -> TestRunResult {
        // The first test owns the whole budget: it is run under exactly the full limit, so a timeout
        // there is recorded against the same number a confirmation will be given, not a few
        // microseconds less.
        let result = try await run(afterEarlierTests ? remaining : fullLimit)
        guard result.status == .timedOut, afterEarlierTests, result.cleanupVerified else { return result }
        return try await run(fullLimit)
    }

    public func runMutant(
        _ point: MutationPoint,
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        guard let selecting = selectingBase,
              let selectedTests,
              !selectedTests.isEmpty
        else {
            return try await base.runMutant(
                point,
                artifact: artifact,
                in: workspace,
                timeoutSeconds: timeoutSeconds
            )
        }

        let ordered = await priorityStore.order(selectedTests)
        let clock = ContinuousClock()
        let startedAt = clock.now
        var accumulated = AccumulatedSummary()
        var lastResult: TestRunResult?
        // Every test that ran so far, in the order it ran: the evidence of what this selection did.
        var attempts: [TestAttemptEvidence] = []

        for (index, test) in ordered.enumerated() {
            let remaining = timeoutSeconds - startedAt.duration(to: clock.now).secondsValue
            guard remaining > 0 else {
                guard let lastResult else {
                    // Nothing ran yet, so only the first ordered test runs. It is the witness only
                    // if it did not pass and its cleanup was verified; a budget expiry (below) names none.
                    let only = try await selecting.runMutant(
                        point,
                        artifact: artifact,
                        in: workspace,
                        timeoutSeconds: timeoutSeconds,
                        selectedTests: [test]
                    )
                    return only.status == .passed || !only.cleanupVerified ? only : only.witnessed(by: test.onlyTestingArgument)
                }
                let why = "Selected-test execution exhausted the mutant timeout before all covering tests ran."
                return Self.budgetExpiry(after: lastResult, why, attempts: attempts)
            }

            let result = try await runOne(remaining: remaining, fullLimit: timeoutSeconds, afterEarlierTests: index > 0) {
                try await selecting.runMutant(
                    point, artifact: artifact, in: workspace, timeoutSeconds: $0, selectedTests: [test]
                ).recordingTimeoutLimit($0)
            }
            lastResult = result
            let attempt = TestAttemptEvidence(
                selectedTests: [test.onlyTestingArgument], status: result.status.rawValue, summary: result.summary,
                command: result.command, resultArtifact: nil, waveIndex: nil
            )
            // An unverified cleanup ends the sequence here and is returned
            // as-is, never folded into an aggregate that could read as a
            // clean pass.
            if !result.cleanupVerified { return result }

            if let summary = result.summary { accumulated.add(summary) }

            // First non-passing run wins. Mutation testing only needs one trustworthy
            // witness; running the rest of the covering tests would add cost without
            // changing the verdict. The run is only an observation: the caller learns
            // from `witnessTest` once the verifier has accepted the outcome, never here.
            if result.status != .passed {
                return result.witnessed(by: test.onlyTestingArgument, after: attempts)
            }
            attempts.append(attempt)
        }

        guard let lastResult else {
            return try await base.runMutant(
                point,
                artifact: artifact,
                in: workspace,
                timeoutSeconds: timeoutSeconds
            )
        }

        return TestRunResult(
            status: .passed,
            summary: accumulated.summary,
            command: lastResult.command,
            resultArtifactPath: lastResult.resultArtifactPath,
            diagnosis: "All \(ordered.count) covering test(s) passed; selected tests were executed in historical kill-priority order with early abort enabled.",
            precedingAttempts: attempts,
            cleanupVerified: lastResult.cleanupVerified, cleanupDiagnosis: lastResult.cleanupDiagnosis
        )
    }
}

private extension PrioritizingTestAdapter {
    /// A `.timedOut` that no process produced: the wrapper's cumulative budget ran out.
    static func budgetExpiry(after result: TestRunResult, _ diagnosis: String, attempts: [TestAttemptEvidence]) -> TestRunResult {
        TestRunResult(
            status: .timedOut, summary: nil, command: result.command, resultArtifactPath: result.resultArtifactPath,
            diagnosis: diagnosis, timeoutOrigin: .schedulingBudget, precedingAttempts: attempts,
            cleanupVerified: result.cleanupVerified, cleanupDiagnosis: result.cleanupDiagnosis
        )
    }
}

/// The running total of every selected test's own summary, folded into the
/// one summary a passing multi-test run reports.
private struct AccumulatedSummary {
    private var total = 0
    private var passed = 0
    private var failed = 0
    private var failingTests: [String] = []
    private var duration: Double = 0

    mutating func add(_ summary: TestOutcomeSummary) {
        total += summary.total
        passed += summary.passed
        failed += summary.failed
        failingTests.append(contentsOf: summary.failingTests)
        duration += summary.durationSeconds ?? 0
    }

    /// `nil` while no test has reported anything.
    var summary: TestOutcomeSummary? {
        total > 0
            ? TestOutcomeSummary(
                total: total, passed: passed, failed: failed, failingTests: failingTests, durationSeconds: duration
            )
            : nil
    }
}

/// Persistent, deterministic test ordering learned from previous detected
/// mutants. A test that has killed more mutants is tried earlier next time.
/// Ties fall back to the stable `-only-testing:` identifier, so plans remain
/// reproducible even when the history file is absent or newly created.
///
/// The file is a versioned snapshot. A snapshot that cannot be read, decoded
/// or has a version this build does not know is ignored as a whole (never
/// half-read) and reported as an issue. Writers on the same file are serialized
/// by an advisory lock and merge: each persist re-reads the file and adds only
/// this instance's not-yet-persisted detections, then replaces the file atomically.
/// Failures are collected for `takeIssues()`; they never affect ordering or score.
public actor TestPriorityStore {
    static let snapshotVersion = 1

    private struct Snapshot: Codable {
        var version: Int
        var detections: [String: Int]
    }

    private struct VersionProbe: Decodable {
        var version: Int?
    }

    private let url: URL
    private var detections: [String: Int] = [:]
    /// Detections recorded by this instance that are not yet in the file.
    private var unpersisted: [String: Int] = [:]
    private var issues: [OperationalIssue] = []
    private var reported: Set<String> = []

    public init(url: URL) {
        self.url = url
        switch Self.read(url) {
        case let .snapshot(loaded): detections = loaded
        case .absent: break
        case let .ignored(reason, _):
            let diagnosis = "Priority history at \(url.path) was ignored: \(reason)."
            reported.insert("\(OperationalIssue.Kind.priorityHistoryIgnored.rawValue)|\(diagnosis)")
            issues.append(OperationalIssue(severity: .warning, kind: .priorityHistoryIgnored, mutationID: nil, diagnosis: diagnosis))
        }
    }

    public func order(_ tests: Set<TestIdentifier>) -> [TestIdentifier] {
        tests.sorted { lhs, rhs in
            let left = detections[lhs.onlyTestingArgument, default: 0]
            let right = detections[rhs.onlyTestingArgument, default: 0]
            if left != right { return left > right }
            return lhs.onlyTestingArgument < rhs.onlyTestingArgument
        }
    }

    public func recordDetection(by test: TestIdentifier) {
        detections[test.onlyTestingArgument, default: 0] += 1
        unpersisted[test.onlyTestingArgument, default: 0] += 1
        persist()
    }

    /// Issues raised since the last call (load or persistence problems), for the run's operational log.
    public func takeIssues() -> [OperationalIssue] {
        defer { issues = [] }
        return issues
    }

    private enum ReadOutcome {
        case absent
        case snapshot([String: Int])
        /// `replaceable`: the file is only malformed or unversioned. An unreadable file or one from a
        /// newer version is never overwritten.
        case ignored(String, replaceable: Bool)
    }

    /// One issue per distinct kind and text: a failure that repeats on every detection is reported once.
    private func report(_ kind: OperationalIssue.Kind, _ diagnosis: String) {
        guard reported.insert("\(kind.rawValue)|\(diagnosis)").inserted else { return }
        issues.append(OperationalIssue(severity: .warning, kind: kind, mutationID: nil, diagnosis: diagnosis))
    }

    private static func read(_ url: URL) -> ReadOutcome {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            return .ignored("unreadable (\(error.localizedDescription))", replaceable: false)
        }
        let version = (try? JSONDecoder().decode(VersionProbe.self, from: data))?.version
        guard let version else { return .ignored("no readable version", replaceable: true) }
        guard version == snapshotVersion else {
            return .ignored("unsupported version \(version)", replaceable: version < snapshotVersion)
        }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              !snapshot.detections.values.contains(where: { $0 < 0 })
        else { return .ignored("invalid version \(version) contents", replaceable: true) }
        return .snapshot(snapshot.detections)
    }

    private func persist() {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let lockPath = url.path + ".lock"
            let fd = PlatformLibc.open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw PersistError("cannot open lock \(lockPath): \(String(cString: strerror(errno)))") }
            defer { PlatformLibc.close(fd) } // closing drops the flock
            var locked = flock(fd, LOCK_EX)
            while locked != 0, errno == EINTR { locked = flock(fd, LOCK_EX) }
            guard locked == 0 else { throw PersistError("cannot lock \(lockPath): \(String(cString: strerror(errno)))") }

            var merged: [String: Int] = [:]
            switch Self.read(url) {
            case let .snapshot(onDisk): merged = onDisk
            case .absent: break
            case let .ignored(reason, replaceable):
                // A malformed or unversioned file is replaced, never merged half-way. One that may hold
                // someone else's data (unreadable, or a newer version) is left alone.
                report(.priorityHistoryIgnored, "Priority history at \(url.path) was ignored: \(reason).")
                guard replaceable else { throw PersistError("existing history was left untouched (\(reason))") }
            }
            for (key, count) in unpersisted { merged[key, default: 0] += count }
            let data = try JSONEncoder().encode(Snapshot(version: Self.snapshotVersion, detections: merged))
            try data.write(to: url, options: .atomic)
            // In-run order stays this run's own view (start file + own kills), so it does not drift
            // with when another process happened to write.
            unpersisted = [:]
        } catch {
            let reason = (error as? PersistError)?.message ?? error.localizedDescription
            report(.priorityHistoryWriteFailed, "Priority history at \(url.path) could not be written: \(reason).")
        }
    }

    private struct PersistError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }
}

private extension Duration {
    var secondsValue: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

extension TestPriorityStore {
    /// Moves the store's pending issues into the run's log and onto stderr. Every run path that
    /// loaded the store and builds a report calls this once before the report is built.
    func drainIssues(into log: OperationalIssueLog) async {
        for issue in await takeIssues() {
            await log.append(issue)
            Self.writeWarning(issue, to: Self.standardError)
        }
    }

    /// For a run that throws before any report exists: the pending issues go only to `emit`
    /// once, since `takeIssues()` consumes them.
    public func drainWarnings(emit: @Sendable (String) -> Void) async {
        for issue in await takeIssues() { Self.writeWarning(issue, to: emit) }
    }

    private static func writeWarning(_ issue: OperationalIssue, to emit: @Sendable (String) -> Void) {
        emit("warning: \(issue.diagnosis)\n")
    }

    @Sendable private static func standardError(_ line: String) {
        StderrDiagnostics.write(line)
    }
}
