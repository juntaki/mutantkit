import Foundation
import MutationExecution
import MutationModel
import SwiftPMToolchain

// MARK: - Per-test coverage measurement

extension SwiftPackageMacOSAdapter {
    /// Runs every test `swift test list` reports, one at a time, with
    /// coverage enabled, against the artifact already built for the
    /// baseline — no separate coverage build step: `swift test
    /// --enable-code-coverage` re-instruments as a side effect the same way
    /// `runBaseline`'s own coverage pass already relies on (see its doc
    /// comment above), so only the first of these per-test invocations needs
    /// to pay for that one-shot rebuild. Every later one passes `skipBuild:
    /// true` explicitly — sources never change between iterations of this
    /// loop, so there is nothing for SwiftPM's own build-graph check to
    /// find, and skipping it outright avoids paying for that check on every
    /// one of what can be hundreds of invocations, with no change to what
    /// coverage gets attributed to which test (confirmed: `swift test
    /// --skip-build --enable-code-coverage` still exports a fresh, correct,
    /// unaccumulated `codecov/*.json` per invocation). Each individual run's
    /// codecov JSON is read right after that run finishes and merged into a
    /// reverse index.
    ///
    /// A one-time cost paid once per execution, not per mutant: worth it on
    /// a real project, where the fixed cost of re-running an entire suite
    /// dominates every mutant's wall clock regardless of how few tests
    /// actually exercise the mutated line.
    ///
    /// The retry, and what becomes of a test that still cannot be proven,
    /// are `PerTestCoverageAttribution.attribute`'s — see its doc comment,
    /// and `PerTestCoverageMap`'s, for the policy and why it is safe. Two
    /// things specific to this adapter. The failure class includes a
    /// selection SwiftPM silently ran zero of (P12-B Finding A/B/C, before
    /// this adapter's own filter and `classify` fixes), which is why
    /// `reliableExpectedTestCount` is passed below. And a test that
    /// legitimately covers nothing — a genuine, successfully-read empty
    /// `CoverageMap` — is *not* that failure class here, unlike in
    /// `XcodeBuildAdapter`: it is fully attributed, contributing no lines.
    /// - Parameter artifact: `runBaseline`'s own, uninstrumented artifact —
    ///   unused here beyond satisfying the protocol; test identifiers come
    ///   from `swift test list`, not from the artifact, and per-test
    ///   coverage needs its own coverage-instrumented run regardless of what
    ///   `artifact` was built with.
    func measurePerTestCoverageSerial(
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        scope: Set<String>?,
        baselineTestDurations: [String: Double]?
    ) async -> PerTestCoverageMap? {
        let enumerateStart = GateTimingRecorder.shared.now()
        let enumerated = await Self.enumerateTestIdentifiers(
            in: resolvedWorkspace(workspace),
            timeoutSeconds: timeoutSeconds,
            terminationGracePeriodSeconds: configuration.timeouts.terminationGracePeriodSeconds
        )
        // An unproven inventory is no attribution at all (whole-suite fallback), never a narrower one.
        let inventory = enumerated.reconciled(withConfiguredTargets: configuration.tests.targets)
        guard let proven = inventory.tests else {
            if let reason = inventory.unknownReason, !Task.isCancelled {
                StderrDiagnostics.warning("per-test coverage was not measured: \(reason)")
            }
            return nil
        }
        let tests = proven.sorted { ($0.target, $0.qualifiedName) < ($1.target, $1.qualifiedName) }
        await GateTimingRecorder.shared.record("coverage.enumerate", start: enumerateStart)

        // A static initializer has no coverage record of its own; wrapped, the build records it.
        let instrumentation = await instrumentStaticInitializers(in: workspace, timeoutSeconds: timeoutSeconds)
        defer { instrumentation?.restoreReportingFailures() }

        let slots = CoverageSlots()
        let workers = configuration.execution.resolvedCoverageWorkerCount()
        let pass = CoveragePass(
            adapter: self, workspace: workspace, timeoutSeconds: timeoutSeconds, slots: slots, workers: max(1, workers), scope: scope,
            baselineTestDurations: baselineTestDurations
        )
        defer { for scratch in slots.all { try? FileManager.default.removeItem(at: scratch) } }

        let suiteSizes = Self.suiteSizes(of: tests)
        guard let scope, configuration.execution.coverageGranularity == .test else {
            return await pass.run(tests, granularity: configuration.execution.coverageGranularity, suiteSizes: suiteSizes)
        }

        // Whole suites first, then test by test only where a suite reaches a mutated file.
        return await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: scope,
            suiteKey: { Self.coverageUnit(for: $0, granularity: .suite, suiteSizes: suiteSizes).suiteKey },
            measure: { selected, granularity in
                let start = GateTimingRecorder.shared.now()
                let map = await pass.run(selected, granularity: granularity, suiteSizes: suiteSizes)
                await GateTimingRecorder.shared.record("coverage.pass.\(granularity.rawValue)", start: start)
                return map
            }
        )
    }

    /// How many times a unit that cannot be measured is tried before it is given up on.
    static let coverageAttempts = 2

    /// One attribution pass over some tests at one granularity, on the slots shared by every pass of a measurement.
    struct CoveragePass {
        let adapter: SwiftPackageMacOSAdapter
        let workspace: URL
        let timeoutSeconds: Double
        let slots: CoverageSlots
        let workers: Int
        /// The files the run mutates, or `nil` for the whole package: the coverage export is restricted to them.
        let scope: Set<String>?
        /// What each test took in the baseline, to dispatch the longest units first (`nil`: given order).
        let baselineTestDurations: [String: Double]?

        /// The loop, the retry policy and what becomes of a test that cannot be proven are all
        /// `PerTestCoverageAttribution`'s -- see its doc comment. What is adapter-specific, and all
        /// that is left here, is how one test is run and how its coverage is read back.
        func run(
            _ tests: [TestIdentifier], granularity: CoverageGranularity, suiteSizes: [String: Int]
        ) async -> PerTestCoverageMap? {
            let attempts = SwiftPackageMacOSAdapter.coverageAttempts
            let attempt = adapter.coverageAttempt(
                workspace: workspace, timeoutSeconds: timeoutSeconds, slots: slots,
                granularity: granularity, suiteSizes: suiteSizes, scope: scope
            )
            let progress = ProgressReporter(
                total: tests.count, label: granularity == .suite ? "suite coverage" : "per-test coverage"
            )
            guard workers > 1 else {
                return await PerTestCoverageAttribution.attribute(
                    tests: tests, source: "swiftpm-codecov-per-test", attempts: attempts, progress: progress,
                    scopeRestricted: scope != nil
                ) { test, attemptNumber in await attempt(test, attemptNumber, 0) }
            }

            let packageDirectory = adapter.resolvedWorkspace(workspace)
            return await PerTestCoverageAttribution.attributeConcurrently(
                tests: tests, source: "swiftpm-codecov-per-test", attempts: attempts, workers: workers, progress: progress,
                scopeRestricted: scope != nil, baselineTestDurations: baselineTestDurations,
                groupKey: { test in
                    // A suite measured once for all its tests is one group; a test measured alone is its own.
                    SwiftPackageMacOSAdapter.coverageUnit(for: test, granularity: granularity, suiteSizes: suiteSizes).suiteKey
                        ?? test.swiftTestFilterArgument
                },
                prepareSlot: { slot in
                    // Only once the instrumented build exists: a clone of anything earlier would carry nothing to run.
                    guard slots.artifactBuilt else { return false }
                    // A later pass reuses the slot an earlier one cloned: the products are the same.
                    if slots.scratchPath(for: slot) != nil { return true }
                    let scratch = packageDirectory.appendingPathComponent(".build-coverage-slot-\(slot)", isDirectory: true)
                    try? FileManager.default.removeItem(at: scratch)
                    guard SwiftPackageMacOSAdapter.cloneDirectory(
                        packageDirectory.appendingPathComponent(".build", isDirectory: true), to: scratch
                    ) else { return false }
                    slots.register(scratch, for: slot)
                    return true
                },
                attempt: attempt
            )
        }
    }

    /// Measures one test, retrying through the suite memo: a suite is run once and its outcome
    /// shared by every test in it. A failure is only remembered after the last attempt, so the
    /// retry policy still gets its second try at the suite.
    private func coverageAttempt(
        workspace: URL, timeoutSeconds: Double, slots: CoverageSlots,
        granularity: CoverageGranularity, suiteSizes: [String: Int], scope: Set<String>?
    ) -> @Sendable (TestIdentifier, Int, Int) async -> CoverageMap? {
        let suiteMemo = SuiteCoverageMemo()
        let measure = coverageUnitMeasurer(
            workspace: workspace, timeoutSeconds: timeoutSeconds, slots: slots, scope: scope, warnings: CoverageWarningOnce()
        )
        return { test, attemptNumber, slot in
            let unit = Self.coverageUnit(for: test, granularity: granularity, suiteSizes: suiteSizes)
            guard let suiteKey = unit.suiteKey else { return await measure(unit, slot) }

            switch suiteMemo.outcome(for: suiteKey) {
            case let .measured(map): return map
            case .failed: return nil
            case nil: break
            }
            let map = await measure(unit, slot)
            if let map {
                suiteMemo.record(.measured(map), for: suiteKey)
            } else if attemptNumber >= Self.coverageAttempts {
                suiteMemo.record(.failed, for: suiteKey)
            }
            return map
        }
    }

    /// One test, or (`coverageGranularity: suite`) one whole suite, run in isolation with coverage;
    /// the coverage read back is what gets credited. Slot 0 runs in the sandbox itself; every other
    /// slot runs the same already-built products from its own clone, so concurrent runs never share
    /// coverage output.
    private func coverageUnitMeasurer(
        workspace: URL, timeoutSeconds: Double, slots: CoverageSlots, scope: Set<String>?, warnings: CoverageWarningOnce
    ) -> @Sendable (CoverageUnit, Int) async -> CoverageMap? {
        let packageDirectory = resolvedWorkspace(workspace)
        return { unit, slot in
            // Only once the instrumented build exists and the ambient coverage is known, and only for a
            // unit made only of Swift Testing tests; a run the direct path cannot prove is measured below.
            let unitStart = GateTimingRecorder.shared.now()
            if slots.artifactBuilt, let target = unit.directTarget, let ambient = slots.ambient,
               let direct = await self.measureUnitDirectly(
                   unit, target: target, ambient: ambient, workspace: workspace, timeoutSeconds: timeoutSeconds, scope: scope
               ) {
                await GateTimingRecorder.shared.record("coverage.unit.direct", start: unitStart)
                return direct
            }
            // A marker, not a duration: the unit goes the ordinary way (one that was never eligible for the direct
            // one counts too), so the direct application rate is direct / (direct + swiftTest).
            await GateTimingRecorder.shared.record("coverage.unit.swiftTest", start: GateTimingRecorder.shared.now())
            let scratch = slot == 0 ? nil : slots.scratchPath(for: slot)
            if slot != 0, scratch == nil { return nil }
            // Set only once a coverage-enabled run has completed *and* its coverage was actually
            // read -- not merely after an attempt finished. A failed attempt (build error, infra
            // failure, unreadable coverage) must never leave a later iteration skipping the build
            // against an artifact that may not exist or may be stale.
            // The first coverage-enabled run builds the instrumented products; time it as the rebuild.
            let rebuildStart = GateTimingRecorder.shared.now()
            let firstBuild = scratch == nil && !slots.artifactBuilt
            let ran = try? await self.runTests(
                in: scratch == nil ? workspace : packageDirectory,
                timeoutSeconds: timeoutSeconds,
                enableCoverage: true,
                skipBuild: scratch == nil ? slots.artifactBuilt : true,
                testFilters: [unit.filter],
                reliableExpectedTestCount: unit.expectedTestCount,
                scratchPath: scratch,
                serialTests: true
            )
            // Only a completed run: a failed first attempt is retried and its time is not the rebuild.
            if firstBuild, ran?.status == .passed {
                await GateTimingRecorder.shared.record(FixedCostTiming.coverageRebuildSpan, start: rebuildStart)
            }
            guard let run = ran else { return nil }
            // `runTests`'s xunit report path is unique per invocation (never reused by a later
            // iteration), and this loop never preserves it as evidence afterward: once this
            // iteration is done with it, it is pure disk usage a project with many discovered
            // tests would otherwise accumulate one report pair per test.
            let skippedCount = run.resultArtifactPath.flatMap { XUnitParser.observe(requestedOutput: $0).swiftTestingSkippedCount }
            Self.removeXUnitReports(at: run.resultArtifactPath)
            // Tests that ran as skipped execute nothing, here and in every mutant run under the same
            // configuration, so they cover nothing. Leaving them unattributed would put them in every
            // mutant's selection, where they can never run and fail the shortfall check.
            if run.status == .infrastructureFailure,
               Self.allSelectedTestsSkipped(skippedCount: skippedCount, expectedTestCount: unit.expectedTestCount) {
                return CoverageMap(executedLines: [:], source: "swiftpm-codecov-per-test")
            }
            guard run.status == .passed else { return nil }

            let map: CoverageMap? = if let scratch {
                await self.readCoverage(
                    productsDirectory: scratch.appendingPathComponent("debug", isDirectory: true), projectRoot: workspace,
                    scope: scope, warnings: warnings
                )
            } else {
                await self.readCoverage(
                    productsDirectory: self.productsDirectory(in: packageDirectory), projectRoot: workspace,
                    scope: scope, warnings: warnings
                )
            }
            guard let map else { return nil }
            if scratch == nil {
                // Before any other slot starts: it reads the same coverage directory.
                if !slots.artifactBuilt {
                    let ambientStart = GateTimingRecorder.shared.now()
                    slots.setAmbient(await self.measureAmbientCoverage(workspace: workspace, timeoutSeconds: timeoutSeconds, scope: scope))
                    await GateTimingRecorder.shared.record("coverage.ambient", start: ambientStart)
                }
                slots.markBuilt()
            }
            return map
        }
    }
}
