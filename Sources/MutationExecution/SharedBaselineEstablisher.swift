import Foundation
import MutationModel

/// One baseline (build the project unmutated, run the whole test suite
/// once, optionally measure per-test coverage), established once and
/// shared between backends — the mechanism `SchemataRunOrchestration`
/// uses to run this exactly once per `mutantkit run` invocation instead
/// of once per backend pass. Both passes previously built and ran
/// their own baseline independently; measured on a real iOS
/// project, that redundant work cost ~104s — about 9.5% of total
/// wall clock.
///
/// Mirrors `MutationRunner`'s own private `establishBaseline(in:startedAt:)`
/// exactly (build, test, coverage-cache-or-measure, in that order) —
/// deliberately a parallel implementation, not a refactor of either
/// existing runner's internals: `MutationRunner.establishBaseline()` and
/// `SchemataMutationRunner.establishBaseline()` are untouched for every
/// caller that does not inject a result here (a plain `mutantkit run
/// --strategy isolated`, or a schemata run with no fallback portion —
/// see each runner's own `preEstablishedBaseline` parameter), so neither
/// runner's independently-tested baseline logic is put at risk by this.
public enum SharedBaselineEstablisher {
    public enum Outcome: Sendable {
        case established(EstablishedBaseline)
        case failed(record: BaselineRecord, diagnosis: String)
    }

    /// The per-test coverage cache the baseline pass may load from or store
    /// into, and the key that decides whether a prior measurement matches —
    /// bundled so `establish` stays within swiftlint's parameter-count limit.
    /// Both are optional independently, exactly as the runners' own
    /// `coverageCache`/`coverageCacheKey` pair is.
    public struct CoverageCacheSelection: Sendable {
        public let cache: CoverageProfileCache?
        public let key: CoverageProfileCache.Key?

        public static let none = CoverageCacheSelection(cache: nil, key: nil)

        public init(cache: CoverageProfileCache?, key: CoverageProfileCache.Key?) {
            self.cache = cache
            self.key = key
        }
    }

    public static func establish(
        build: any BuildAdapter,
        test: any TestAdapter,
        in sandbox: URL,
        configuration: Configuration,
        projectRoot: URL,
        coverageCache: CoverageCacheSelection = .none,
        coverageScope: Set<String>?,
        operationalIssues: OperationalIssueLog? = nil,
        workspaces: WorkspaceManager? = nil
    ) async -> Outcome {
        let started = Date()
        let timeouts = TimeoutController(settings: configuration.timeouts)

        let artifact: BuildArtifact
        let buildSpanStart = GateTimingRecorder.shared.now()
        do {
            artifact = try await build.buildBaseline(in: sandbox)
            await GateTimingRecorder.shared.record("baseline.build", start: buildSpanStart)
        } catch let failure as BuildFailure {
            return .failed(
                record: unusableBaseline(startedAt: started),
                diagnosis: "The project does not build unmutated: \(failure.diagnosis)"
            )
        } catch {
            return .failed(
                record: unusableBaseline(startedAt: started),
                diagnosis: "The baseline build could not be run: \(error)"
            )
        }

        // Kept before the baseline test run for kill baseline controls.
        let control = await BaselineControlSource.establish(configuration.execution, from: artifact, workspaces: workspaces, test: test)

        let testStarted = Date()
        let testSpanStart = GateTimingRecorder.shared.now()
        let run: TestRunResult
        do {
            // No baseline test after a build that tripped the run-level abort.
            try RunContainmentMonitor.current?.throwIfAborted()
            run = try await test.runBaseline(artifact, in: sandbox, timeoutSeconds: timeouts.baselineLimitSeconds)
            // Nothing more is launched once the baseline has tripped the
            // monitor, including the coverage pass below; the engine checks
            // the monitor right after this returns and aborts the run before
            // either portion.
            RunContainmentMonitor.current?.observe(run)
            try RunContainmentMonitor.current?.throwIfAborted()
        } catch {
            await control?.teardown()
            return .failed(
                record: unusableBaseline(startedAt: started, buildCommand: artifact.command),
                diagnosis: "The baseline test run could not be completed: \(error)"
            )
        }
        // Measured wall clock, never the reported test duration — see
        // `MutationRunner.establishBaseline(in:startedAt:)`'s own doc
        // comment for why (simulator boot/install/launch dwarfs the
        // assertions' own reported time on a small suite).
        let testDuration = Date().timeIntervalSince(testStarted)
        await GateTimingRecorder.shared.record("baseline.test", start: testSpanStart)

        let record = BaselineRecord(
            passed: run.status == .passed,
            testSummary: run.summary,
            durationSeconds: Date().timeIntervalSince(started),
            buildProductHash: artifact.productHash,
            buildCommand: artifact.command,
            testCommand: run.command,
            buildDurationSeconds: testStarted.timeIntervalSince(started),
            testDurationSeconds: testDuration
        )

        guard run.status == .passed else {
            await control?.teardown()
            return .failed(record: record, diagnosis: suiteDidNotPassDiagnosis(run))
        }

        // The one step this establisher does *not* implement in parallel with
        // `MutationRunner.establishBaseline` -- see
        // `BaselineCoverageMeasurement`'s own doc comment for why this
        // particular step must not have two copies.
        let coverageSpanStart = GateTimingRecorder.shared.now()
        let measured = await BaselineCoverageMeasurement(
            configuration: configuration, cache: coverageCache.cache, cacheKey: coverageCache.key,
            scope: coverageScope, operationalIssues: operationalIssues
        ).measure(
            with: test, against: artifact, in: sandbox, projectRoot: projectRoot,
            timeoutSeconds: timeouts.baselineLimitSeconds, baselineTestDurations: run.testDurations
        )
        await GateTimingRecorder.shared.record("baseline.coverage", start: coverageSpanStart)

        let recordWithProfiling = BaselineRecord(
            passed: record.passed,
            testSummary: record.testSummary,
            durationSeconds: record.durationSeconds,
            buildProductHash: record.buildProductHash,
            buildCommand: record.buildCommand,
            testCommand: record.testCommand,
            buildDurationSeconds: record.buildDurationSeconds,
            testDurationSeconds: record.testDurationSeconds,
            profilingDurationSeconds: measured.profilingDurationSeconds, coverageReused: measured.reusedFromCache ? true : nil
        )

        var established = EstablishedBaseline(
            record: recordWithProfiling,
            productInventory: artifact.productInventory,
            testDurationSeconds: testDuration,
            testDurations: TimeoutController.baselineTestDurations(of: run, execution: configuration.execution),
            perTestCoverage: measured.perTestCoverage,
            coverage: measured.coverage
        )
        established.control = control
        return .established(established)
    }

    /// The one sentence every backend uses for "the unmutated suite ran and
    /// did not pass", public so `SchemataMutationRunner`'s own non-shared
    /// baseline path words it identically instead of keeping a second copy.
    ///
    /// It carries `status` and the adapter's structured `diagnosis` rather
    /// than the test counts, because the counts alone cannot distinguish the
    /// failures that matter: a suite where nothing ran at all and one where
    /// assertions failed both render as "0 of 0 tests failed" once the
    /// summary is reduced to numbers, and the first is an infrastructure
    /// fact while the second is a real red suite.
    public static func suiteDidNotPassDiagnosis(_ run: TestRunResult) -> String {
        let failing = run.summary?.failingTests ?? []
        let named = failing.isEmpty ? "" : " Failing test(s): "
            + failing.prefix(10).joined(separator: ", ")
            + (failing.count > 10 ? " (and \(failing.count - 10) more)" : "") + "."
        return """
        The unmutated suite did not pass (\(run.status.rawValue)): \(run.diagnosis)\(named) Every \
        mutant is measured against this run, so nothing can be concluded until it is green.
        """
    }

    private static func unusableBaseline(startedAt: Date, buildCommand: CommandRecord? = nil) -> BaselineRecord {
        BaselineRecord(
            passed: false,
            testSummary: nil,
            durationSeconds: Date().timeIntervalSince(startedAt),
            buildProductHash: nil,
            buildCommand: buildCommand,
            testCommand: nil
        )
    }
}

/// One backend-agnostic established baseline — everything both
/// `MutationRunner` and `SchemataMutationRunner` need from it. See
/// `SharedBaselineEstablisher`'s own doc comment for why this exists.
public struct EstablishedBaseline: Sendable {
    public let record: BaselineRecord
    /// `BuildArtifact.productInventory` of the baseline build `record` hashes.
    public let productInventory: String?
    /// The real, measured wall-clock baseline test duration — carried
    /// separately from `record.testDurationSeconds` (`Double?`, for
    /// `Codable` robustness reasons unrelated to this type) so a consumer
    /// on this path never has to unwrap an optional that is never actually
    /// absent here.
    public let testDurationSeconds: Double
    /// What each test took in that run, when the adapter recorded it (`TestRunResult.testDurations`).
    public let testDurations: [String: Double]?
    /// Selections whose narrowed limit was found invalid, shared by every pass that runs mutants against this
    /// baseline (schemata, then its isolated fallbacks), so a limit one retires the others do not use again.
    public let retiredNarrowedLimits = RetiredNarrowedLimits()
    public let perTestCoverage: PerTestCoverageMap?
    public let coverage: CoverageMap?
    /// Unmutated products kept for kill baseline controls; its creator
    /// disposes of it (`BaselineControlSource.teardown`).
    var control: BaselineControlSource?

    public init(
        record: BaselineRecord, productInventory: String? = nil, testDurationSeconds: Double, testDurations: [String: Double]? = nil,
        perTestCoverage: PerTestCoverageMap?, coverage: CoverageMap?
    ) {
        self.record = record
        self.productInventory = productInventory
        self.testDurationSeconds = testDurationSeconds
        self.testDurations = testDurations
        self.perTestCoverage = perTestCoverage
        self.coverage = coverage
    }
}
