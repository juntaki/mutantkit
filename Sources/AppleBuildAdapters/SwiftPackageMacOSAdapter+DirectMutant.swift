import Foundation
import MutationExecution
import MutationModel
import SwiftPMToolchain

extension SwiftPackageMacOSAdapter {
    /// `runTests` for a narrowed all-Swift-Testing selection, without `swift test`'s start-up: see
    /// `SwiftPMDirectMutantRunner`. `nil` means "not run this way" (the selection or configuration is not
    /// one the direct launch reproduces, the helper could not be launched, or its outcome is one `swift test`
    /// must decide), and the caller runs `swift test` as before.
    ///
    /// The result is classified by the same `classify` as a `swift test` run. The XCTest report is marked
    /// requested so an exit 1 with no record naming a failed test is never taken as a kill, which is the
    /// stricter of the two readings.
    func runSelectedTestsDirectly(
        in rawWorkspace: URL, timeoutSeconds: Double, extraEnvironment: [String: String], selectedTests: Set<TestIdentifier>?
    ) async -> DirectRunOutcome {
        // Why a run is not direct is a span name, so the run's timing file (`MUTANTKIT_GATE3_TIMING_OUTPUT`) shows
        // the application rate and the reasons without a new mechanism.
        func declined(_ reason: String) async -> DirectRunOutcome {
            await GateTimingRecorder.shared.record("test.direct.fallback.\(reason)", start: GateTimingRecorder.shared.now())
            return .unavailable
        }
        guard let selectedTests, !selectedTests.isEmpty else { return await declined("noSelection") }
        guard let expectedCount = Self.reliableExpectedCount(for: selectedTests) else { return await declined("unreliableCount") }
        guard configuration.tests.extraArguments.isEmpty else { return await declined("extraArguments") }
        let targets = Set(selectedTests.map(\.target))
        guard targets.count == 1, let target = targets.first else { return await declined("severalTargets") }
        let workspace = resolvedWorkspace(rawWorkspace)
        let products = productsDirectory(in: workspace).resolvingSymlinksInPath()
        guard let binary = SwiftPMTestProductResolver.resolve(productsDirectory: products, testTarget: target) else {
            return await declined("noTestBinary")
        }

        let parallelism = Self.swiftTestParallelismFlags(parallel: configuration.tests.parallel, enableCoverage: false)
        let launchStart = GateTimingRecorder.shared.now()
        guard let launched = await SwiftPMDirectMutantRunner.launch(SwiftPMDirectMutantRunner.Request(
            testBundleBinary: binary,
            leadingArguments: jobBudget.swiftArguments(coverage: false) + HostToolchain.buildSystemArguments(),
            parallelismFlags: parallelism,
            filters: selectedTests.map(\.swiftTestFilterArgument).sorted(),
            extraEnvironment: extraEnvironment, workingDirectory: workspace, reportDirectory: workspace,
            timeoutSeconds: timeoutSeconds,
            terminationGracePeriodSeconds: configuration.timeouts.terminationGracePeriodSeconds
        )) else { return await declined("notLaunched") }
        let result = launched.result
        await GateTimingRecorder.shared.record("test.direct.run", start: launchStart)

        // A run whose cleanup is not verified is final as it stands: another process must not start on top of it.
        guard SwiftPMDirectMutantRunner.isAuthoritative(result) || !result.cleanupVerified else {
            Self.removeXUnitReports(at: launched.requestedReport)
            await GateTimingRecorder.shared.record("test.direct.fallback.discarded", start: GateTimingRecorder.shared.now())
            return .discarded
        }
        let command = CommandRecording.record(
            executable: launched.executable, arguments: launched.arguments, workingDirectory: workspace, result: result
        )
        return .result(Self.classify(
            result: result, command: command, xunitOutput: launched.requestedReport,
            reliableExpectedTestCount: expectedCount, xctestReportRequested: true
        ))
    }

    enum DirectRunOutcome {
        /// The selection or configuration is not one the direct launch reproduces, or nothing ran.
        case unavailable
        /// A direct run happened and `swift test` must decide: see `rerunAfterDiscardedDirectRun`.
        case discarded
        case result(TestRunResult)
    }

    /// `swift test` run after a direct run whose outcome was discarded (it trapped, or exited in a way `swift
    /// test` reports differently). Two things carried over from that run must not count:
    /// - its activation evidence: the runtime appends to the transcript, so the discarded process's startup
    ///   and hit records would read as proof for this run;
    /// - a pass: a trap that does not recur is not evidence the mutant survives. The `swift test` path would
    ///   have seen the first observation only, so a rerun may only confirm a failure, never clear it.
    /// The rerun gets what is left of the mutant's time budget, not a second one.
    func rerunAfterDiscardedDirectRun(
        in workspace: URL, timeoutSeconds: Double, since started: ContinuousClock.Instant,
        extraEnvironment: [String: String], selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        let elapsed = started.duration(to: ContinuousClock.now)
        let remaining = timeoutSeconds - (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
        return try await Self.repeatingDiscardedRun(
            workspace: workspace, remainingSeconds: remaining,
            transcriptPath: extraEnvironment[SchemataEvidenceCollector.transcriptPathEnvironmentVariable]
        ) { seconds in
            try await runTests(
                in: workspace, timeoutSeconds: seconds, enableCoverage: false, extraEnvironment: extraEnvironment,
                testFilters: Self.testFilterArguments(for: selectedTests),
                reliableExpectedTestCount: Self.reliableExpectedCount(for: selectedTests)
            )
        }
    }

    static func repeatingDiscardedRun(
        workspace: URL, remainingSeconds: Double, transcriptPath: String?, rerun: (Double) async throws -> TestRunResult
    ) async throws -> TestRunResult {
        if let transcriptPath { try? FileManager.default.removeItem(atPath: transcriptPath) }
        func unusable(_ reason: String) -> TestRunResult {
            TestRunResult(
                status: .infrastructureFailure, summary: nil,
                command: CommandRecording.record(
                    executable: ToolPaths.swift.executable, arguments: [], workingDirectory: workspace, result: nil
                ),
                resultArtifactPath: nil, diagnosis: reason, cleanupVerified: true
            )
        }
        guard remainingSeconds > 0 else {
            return unusable("The direct test run was discarded and no time was left to repeat it with swift test.")
        }
        let result = try await rerun(remainingSeconds)
        guard result.status == .passed else { return result }
        return unusable(
            "A direct test run was discarded (it did not end in a status swift test reports the same way), and "
                + "the repeat under swift test passed. A run that cannot be reproduced is not scored."
        )
    }
}
