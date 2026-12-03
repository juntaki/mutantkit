import AppleBuildAdapters
import ArgumentParser
import Foundation
import MutationExecution
import MutationModel
import Reporting

struct RunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Execute a Mutation Plan and report the results."
    )

    @OptionGroup var common: CommonOptions
    @OptionGroup var overrides: OverrideOptions

    @Option(name: .long, help: "The plan to execute.")
    var plan = "plan.json"

    @Option(name: [.customLong("output"), .customShort("o")], help: "Where to write the JSON report.")
    var output: String?

    @Option(name: .long, help: "Report formats. Overrides the config file.")
    var report: [String] = []

    // Additive counterpart to `--report`: report formats *belong* to the
    // project's `mutantkit.yml` (see `--report`'s own help text above), so a
    // caller that only wants to make sure a couple of extra formats are
    // produced — CI orchestration wiring `github-actions`/`ci-summary`
    // reports on top of whatever a project already configures, say — should
    // not have to first read that config file just to avoid clobbering it.
    // `--report` keeps its existing override semantics unchanged; this is a
    // second, independent flag, not a mode switch on the first one.
    @Option(name: .long, help: "Additional report formats, appended to (and deduped against) --report/the config's reports.")
    var alsoReport: [String] = []

    @Flag(name: .long, help: "Exit non-zero if any mutant survives.")
    var failOnSurvivors = false

    @Flag(name: .long, help: ArgumentHelp(
        "Qualification run: exit non-zero (6) unless schemata mode actually executed. "
            + "Without this, a schemata run that fell back to isolated still exits 0."
    ))
    var requireSchemata = false

    @Option(name: .long, help: "With --require-schemata: how many mutations may fall back to isolated execution before the run is invalid.")
    var maxUnexpectedFallbacks = 0

    @Flag(name: .long, help: "Ignore any checkpoint and re-run every mutant.")
    var noResume = false

    @Flag(name: .long, help: "Fail closed if host resource pressure (memory, load, competing simulators) looks unsafe.")
    var requireHealthyHost = false

    // Off by default so a plain, unsharded `mutantkit run` keeps recording to
    // `.mutantkit/history` exactly as it always has. Meant for one shard of a
    // sharded plan (see `mutantkit shard`/`mutantkit merge`): a shard's score
    // is a partial slice of the project, never the whole thing, and recording
    // it under the same history that `mutantkit history` shows by default
    // would misrepresent it as a whole-project result. `mutantkit merge`
    // records the real, combined number instead — see MergeCommand.
    @Flag(name: .long, help: ArgumentHelp("Skip recording this run to `.mutantkit/history`. Use for each shard of a sharded plan — "
            + "the shard's score is partial; `mutantkit merge`'s combined result is the one that reflects the whole project."))
    var noHistory = false

    func run() async throws {
        // One containment scope over everything this command launches, from
        // adapter resolution and simulator preparation to the report. A
        // process whose post-SIGKILL cleanup cannot be verified anywhere in
        // it aborts the run.
        try await Self.failClosedOnAbort { try await runInContainmentScope() }
    }

    private func runInContainmentScope() async throws {
        let root = common.resolvedProjectRoot
        var settings = try loadedSettings(projectRoot: root)

        try ConfigurationPreflight.run(settings, projectRoot: root)

        settings.reports = try Self.resolvedFinalReports(configured: settings.reports, report: report, alsoReport: alsoReport)

        let planURL = URL(fileURLWithPath: plan)
        guard FileManager.default.fileExists(atPath: planURL.path) else {
            // v0.5 Stable Contracts: diagnostics go to stderr, not stdout.
            StderrDiagnostics.note("No plan at \(planURL.path). Run `mutantkit plan` first.")
            throw ExitCode(MutantKitExit.operationalError)
        }
        let loadedPlan = try MutationPlan.decode(from: Data(contentsOf: planURL))

        let runDirectory = root.appendingPathComponent(".mutantkit")

        var resolution = try await Self.resolveAdapterAndLayout(settings: settings, root: root, runDirectory: runDirectory)

        // The configuration as loaded/overridden (and worker-budgeted: the checkpoint fingerprint includes the
        // worker counts, so a run capped under one limit and resumed under another re-runs its mutants), before
        // `ExecutionProfileSupport.resolveProfile` (below) may turn
        // `execution.profile: optimized`/`experimental` into concrete
        // field values. `plan.json` was written from *this* shape (`plan`
        // never resolves a profile — see `ExecutionProfileResolver`'s own
        // doc comment), so `PlanCompatibilityValidator.check` compares
        // against this, not the resolved settings the run actually
        // executes with: comparing against the resolved settings would
        // report a spurious `plan.configurationHash` mismatch purely
        // because a profile was chosen, with the user's actual
        // `mutantkit.yml` completely unchanged between planning and
        // running.
        let settingsAsConfigured = settings

        // Independent MutantKit processes are not allowed to compete for the same
        // project/destination — see `DestinationLock`'s doc comment. Taken
        // before any simulator side effect.
        let lockAcquisition = try DestinationLock.acquire(context: resolution.context, runDirectory: runDirectory)
        let runLock = lockAcquisition.lock
        defer { runLock.release() }

        // See `ExecutionProfileSupport.resolveProfile`'s own doc comment
        // for why this now runs *after* lock acquisition, not before: a
        // run that is about to lose this lock race should fail here,
        // before doing any other work — including whatever a future
        // `ProjectExecutionCharacteristics` might need to probe — not only
        // before simulator preparation. Still runs before simulator
        // preparation and worker-pool provisioning, which its own doc
        // comment requires.
        if let statusLine = await ExecutionProfileSupport.resolveProfile(
            settings: &settings, plan: loadedPlan, resolution: resolution
        ) { print(statusLine) }

        // After the lock, not before: this run's own lock file is on disk by
        // now, so `runLockFilesPresent` counting one is "as expected, solo,"
        // not a false "nothing is locked" taken before this run committed to
        // anything.
        let resourceSnapshot = ResourceSnapshot.capture(lockRoot: lockAcquisition.lockRoot)

        // Memory/load only, and before simulator preparation: the same codex
        // review that moved the lock up front found this preflight ran only
        // *after* the simulator was already booted, so a host too low on
        // memory to safely run at all would still pay the cost of booting a
        // simulator before `--require-healthy-host` ever got a chance to
        // fail closed. Booted-simulator contention (necessarily a
        // post-preparation question — see `diagnoseSimulators` below) is
        // checked separately, once preparation has actually run.
        let hostOnlyItems = HostResourcePreflight.diagnoseHost(
            snapshot: resourceSnapshot,
            activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
        )
        for item in hostOnlyItems where item.status != .ok {
            print("! \(item.name): \(item.detail)")
            if let remedy = item.remedy { print("  └─ \(remedy)") }
        }
        if requireHealthyHost, hostOnlyItems.contains(where: { $0.status != .ok }) {
            // v0.5 Stable Contracts: diagnostics go to stderr, not stdout.
            StderrDiagnostics.note(
                "Failing closed before the baseline: --require-healthy-host was set and the host does not look healthy."
            )
            throw ExitCode(MutantKitExit.operationalError)
        }

        // Best-effort, once per run: `SimulatorPool` boots the resolved
        // destination and waits for `simctl bootstatus` to report it truly
        // ready, so the first `xcodebuild` invocation does not pay the
        // cold-boot tax or hit the CoreSimulator race (SBMainWorkspace
        // refusing a launch as "Busy") a cold back-to-back install was
        // found to hit. No-op for non-simulator destinations.
        //
        // The outcome is recorded, not swallowed: MutantKit is fail-closed,
        // and a simulator that cannot pass `bootstatus` is a broken
        // environment that would otherwise surface mid-run as a stream of
        // `.infrastructureFailure` verdicts. Stopping before the baseline —
        // only when this run actually resolved to a simulator — keeps that
        // failure cheap and its cause obvious. Warm (`alreadyBooted`) and
        // cold (`prepared`) outcomes are logged and persisted to the
        // `RunManifest` for `--replay`.
        let simulatorPreparation = await resolution.adapter.prepareSimulatorForRun()
        switch simulatorPreparation.outcome {
        case .notApplicable:
            break
        case .alreadyBooted, .prepared:
            print("Simulator ready (\(simulatorPreparation.outcome.rawValue)): \(simulatorPreparation.name ?? "unknown device").")
        case .failed:
            try Self.failClosedForSimulatorPreparationFailure(simulatorPreparation)
        }

        // Warn-only by default — the same signal `doctor` reports, checked
        // again here because a machine that looked fine at `doctor` time can
        // have changed by the time a corpus run actually starts. Fails
        // closed only when explicitly opted into: the corpus runner is the
        // one caller that has already decided a bad reading here should
        // abort before hours of runtime are spent on results a bad host
        // would make indistinguishable from a real finding.
        let simulatorApplicable = simulatorPreparation.outcome != .notApplicable
        let simulatorItems = HostResourcePreflight.diagnoseSimulators(
            bootedSimulatorCount: simulatorApplicable ? await HostResourcePreflight.bootedSimulatorCount() : nil,
            simulatorApplicable: simulatorApplicable
        )
        for item in simulatorItems where item.status != .ok {
            print("! \(item.name): \(item.detail)")
            if let remedy = item.remedy { print("  └─ \(remedy)") }
        }
        if requireHealthyHost, simulatorItems.contains(where: { $0.status != .ok }) {
            // v0.5 Stable Contracts: diagnostics go to stderr, not stdout.
            StderrDiagnostics.note(
                "Failing closed before the baseline: --require-healthy-host was set and the host does not look healthy."
            )
            throw ExitCode(MutantKitExit.operationalError)
        }

        // Simulator worker pool: one real simulator per worker instead of
        // every worker contending for the single destination
        // `simulatorPreparation` just verified. Provisioning failure is
        // never fail-closed here — this is a performance opt-in, not a
        // correctness requirement, so a failure prints a clear message and
        // the run proceeds with today's single-shared-device behavior
        // rather than aborting a run the user otherwise asked for.
        let poolProvision = await Self.provisionSimulatorWorkerPoolIfNeeded(
            resolution: resolution, configuration: settings, projectRoot: root
        )
        resolution = poolProvision.resolution
        // `do`/`catch` around the rest of this function, not a `defer`:
        // `DispatchSemaphore.wait()` is unavailable from an async context
        // (the compiler rejects exactly the sync/async bridge a `defer`
        // would otherwise need here), so cleanup must be an explicit
        // `await` on every exit path instead — one at the end of the `do`
        // block for the success path, one in `catch` for every thrown
        // error (the several early `throw ExitCode(...)` calls below
        // included, since they are ordinary thrown errors from this `do`
        // block's point of view).
        do {
            // Nothing is built or tested if preparation or provisioning
            // already tripped the run-level abort.
            try RunContainmentMonitor.current?.throwIfAborted()
            try await runAfterSimulatorPoolProvisioned(PostProvisioningInputs(
                root: root, settings: RunConfiguration(resolved: settings, asConfigured: settingsAsConfigured),
                loadedPlan: loadedPlan, resolution: resolution,
                runDirectory: runDirectory, resourceSnapshot: resourceSnapshot, simulatorPreparation: simulatorPreparation
            ))
            await poolProvision.cleanup()
        } catch {
            await poolProvision.cleanup()
            throw error
        }
    }

    /// The adapter, rebuilt for the run's sandbox layout: laid out once,
    /// here, and handed to every sandbox of the run, it is the project plus
    /// every local package outside it that the build reads.
    private static func resolveAdapterAndLayout(
        settings: Configuration, root: URL, runDirectory: URL
    ) async throws -> AppleAdapterFactory.Resolution {
        let manifestDumps = SwiftPMManifestDumps()
        let resolution = try await LocalPackageLayout.resolve(
            AppleAdapterFactory.resolve(configuration: settings, in: root, manifestDumps: manifestDumps),
            configuration: settings, projectRoot: root,
            scratchRoot: runDirectory.appendingPathComponent("sandboxes"), manifestDumps: manifestDumps
        )
        print("Project: \(resolution.detection.kind.rawValue) — \(resolution.detection.reason)")
        return resolution
    }

    /// Everything `run()` does from this point on, given a (possibly
    /// simulator-pool-provisioned) `resolution` — split out purely so the
    /// simulator-pool cleanup above can wrap it in a single `do`/`catch`
    /// without re-indenting the whole rest of an already-large function.
    /// An instance method, not `static`, so every bare `output`/`report`/
    /// `failOnSurvivors`/`noResume`/`noHistory`/`common`/`overrides`
    /// reference already inside this body keeps resolving as `self.x`
    /// exactly as it did before the extraction.
    /// Bundles `runAfterSimulatorPoolProvisioned`'s inputs into one value so
    /// the function stays within this project's `function_parameter_count`
    /// limit — the same motive as `ManifestWriteContext`/
    /// `HybridExecutionEngine.IsolatedRunOptions`
    /// elsewhere in this command. Declared here, next to its only caller
    /// and callee, rather than in `RunCommand+ExecutionContext.swift` with
    /// the other bundles: those group a callee's own needs, this one groups
    /// a call boundary both sides share.
    private struct PostProvisioningInputs {
        let root: URL
        let settings: RunConfiguration
        let loadedPlan: MutationPlan
        let resolution: AppleAdapterFactory.Resolution
        let runDirectory: URL
        let resourceSnapshot: ResourceSnapshot
        let simulatorPreparation: SimulatorPreparationRecord
    }

    private func runAfterSimulatorPoolProvisioned(_ inputs: PostProvisioningInputs) async throws {
        if inputs.settings.resolved.execution.strategy == .schemata {
            try Self.requireSchemataRuntime(destination: inputs.resolution.context.resolvedDestination?.destinationArgument)
        }
        let priorityStoreURL = inputs.runDirectory.appendingPathComponent("test-priority.json")
        let (testAdapter, runnerPriorityStore) = Self.resolveTestAdapter(
            inputs.settings.resolved, base: inputs.resolution.adapter.test, priorityStoreURL: priorityStoreURL
        )
        // A throw before an engine owns the store (dependency preflight, input capture, workspace manager,
        // runtime identity, the schemata capability guard) builds no report; the load warning goes to stderr.
        try await Self.draining(runnerPriorityStore) {
            try await runWithPriorityStore(inputs, testAdapter: testAdapter, runnerPriorityStore: runnerPriorityStore)
        }
    }

    private func runWithPriorityStore(
        _ inputs: PostProvisioningInputs, testAdapter: any TestAdapter, runnerPriorityStore: TestPriorityStore?
    ) async throws {
        let root = inputs.root
        let settings = inputs.settings
        let loadedPlan = inputs.loadedPlan
        let resolution = inputs.resolution
        let runDirectory = inputs.runDirectory
        let resourceSnapshot = inputs.resourceSnapshot
        let simulatorPreparation = inputs.simulatorPreparation
        let scratch = runDirectory.appendingPathComponent("sandboxes")
        let artifacts = runDirectory.appendingPathComponent("artifacts")
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)

        try await Self.resolveDependenciesForConfirmationRetestIfNeeded(
            settings.resolved, testAdapter: testAdapter, context: resolution.context
        )

        // The one capture of what every sandbox of this run is built from,
        // proven against the sources the plan was made from. Both workspace
        // managers materialize from it and the run's identities hash it, so
        // an edit after this point fails the sandbox that would have carried
        // it instead of being built, cached or resumed as the planned tree.
        let inputClosure = try Self.captureInputClosure(
            resolution: resolution, plan: loadedPlan, runDirectory: runDirectory
        )

        let executionContext = try await prepareRunExecutionContext(
            settings: settings, loadedPlan: loadedPlan, resolution: resolution, inputClosure: inputClosure,
            runDirectory: runDirectory, noResume: noResume
        )
        let toolchain = executionContext.toolchain
        let checkpoints = executionContext.checkpoints
        let coverageCache = executionContext.coverageCache
        let coverageCacheKey = executionContext.coverageCacheKey
        let resultCache = executionContext.resultCache
        let resultCacheDigest = executionContext.resultCacheDigest
        let evidenceArchive = executionContext.evidenceArchive

        // Deliberately not `sources.exclude`: that governs which files are
        // *mutated*, not which files a sandbox needs to build. Copying build
        // state is actively harmful — SwiftPM records absolute paths in `.build`,
        // so a copy of it at a new path fails before it compiles anything.
        let workspaces = try LocalPackageLayout.workspaceManager(
            layout: resolution.sandboxLayout ?? .projectOnly(root), kind: resolution.detection.kind,
            projectPath: settings.resolved.project.path,
            scratchRoot: scratch, cleanSubtreeCloning: settings.resolved.execution.cleanSubtreeCloning,
            inputClosure: inputClosure
        )
        if await workspaces.supportsAPFSClone() {
            print("Sandboxes: APFS clone (copy-on-write)")
        } else {
            print("Sandboxes: plain copy — this volume does not support cloning, so runs will be slower")
        }

        print("Running \(loadedPlan.mutations.count) mutant(s) with \(settings.resolved.execution.resolvedWorkerCount()) worker(s)…\n")

        // Written before the run starts, not after: a manifest is a record of
        // what this run is *about* to do, and a run that dies partway
        // through (a timeout on the outer process, a crash, `^C`) should
        // still leave behind an accurate account of the destination and
        // timeout it committed to, for `--replay` to use against whichever
        // mutants did get checkpointed. Best-effort — a manifest write
        // failure is not a reason to fail the run itself.
        let manifestURL = RunManifest.url(runDirectory: runDirectory, workUnitID: loadedPlan.workUnitID)
        let manifestContext = ManifestWriteContext(
            resolution: resolution, settings: settings.resolved, toolchain: toolchain,
            resourceSnapshot: resourceSnapshot, simulatorPreparation: simulatorPreparation
        )
        writeManifest(plan: loadedPlan, context: manifestContext, baselineDuration: 0, to: manifestURL)

        // Every strategy is cancellable. Only the isolated backend checkpoints per mutant, so only it
        // has a graceful stage; for the others the first signal cancels (baseline, coverage pass and
        // chunk builds included) through the supervisor.
        let strategy = settings.resolved.execution.strategy
        let stop = RunStopRequest()
        let progress = ProgressReporter(total: loadedPlan.mutations.count, label: "mutants")
        // The run-time identity, derived once and before any work so an encoding failure costs nothing. From the
        // as-configured settings, not `.resolved`: profile resolution decides from this (shard's) plan alone, so two
        // shards of one configuration can legitimately resolve different strategies. The profile and the user's
        // fields are the identity; the per-plan decisions follow from them.
        let runtimeIdentity = try settings.asConfigured.runtimeIdentityHash
        let engineContext = HybridExecutionEngine.Context(
            plan: loadedPlan, configuration: settings.resolved, projectRoot: root,
            adapter: resolution.adapter, testAdapter: testAdapter, toolchain: toolchain, priorityStore: runnerPriorityStore,
            // Deliberately the same two values passed to
            // `HybridExecutionEngine.IsolatedRunOptions` below, not a
            // second cache instance or a second digest computation:
            // whichever backend measures the attribution first, the
            // other one reuses it.
            coverageCache: coverageCache, coverageCacheKey: coverageCacheKey, evidenceArchive: evidenceArchive
        )
        let isolatedOptions = HybridExecutionEngine.IsolatedRunOptions(
            checkpoints: checkpoints, artifactsRoot: artifacts, coverageCache: coverageCache, coverageCacheKey: coverageCacheKey,
            resultCache: resultCache, resultCacheDigest: resultCacheDigest, priorityStore: runnerPriorityStore,
            // Labelled, and only ever handed to the `.isolated` branch of
            // `execute` below, where the whole plan really is what this
            // one runner will work through. A schemata run's own
            // isolated-fallback portion gets a separate reporter totalled
            // on the *fallback* plan (see `runFallbackPortion`) — this
            // total would stall short of completion there, since most of
            // the plan never reaches that portion.
            progress: progress, evidenceArchive: evidenceArchive, stop: stop
        )
        let executed = try await Self.withInterruptHandling(stop: stop, hasGracefulStage: strategy == .isolated) {
            try await Self.execute(
                strategy: strategy, context: engineContext,
                scope: SchemataScope(invocation: resolution.context, inputClosure: inputClosure, runDirectory: runDirectory),
                workspaces: workspaces, isolatedOptions: isolatedOptions
            )
        }
        await progress.finish()
        let sealedReport = Self.sealEvidenceArchive(evidenceArchive, in: executed, retention: settings.resolved.evidence)
            .recordingRuntimeConfigurationHash(runtimeIdentity)
        let report = Self.pruneResultArtifacts(
            in: artifacts, plan: loadedPlan, keep: settings.resolved.evidence?.keep, report: sealedReport
        )

        try await publish(
            report, runPlan: loadedPlan, stop: stop, checkpointURL: checkpoints.fileURL, settings: settings.resolved,
            runDirectory: runDirectory
        ) {
            // Rewritten with the *measured* baseline-adaptive timeout once the
            // baseline has actually run — the pre-run write above used
            // `baselineDuration: 0` as a placeholder for a strategy that scales
            // with it, which is only ever right for `.fixed`. `--replay` needs
            // the number every mutant in this run was actually held to.
            writeManifest(plan: loadedPlan, context: manifestContext, baselineDuration: report.baseline.durationSeconds, to: manifestURL)
        }
    }

    /// What follows a finished (or interrupted) execution: the interruption exit, the reports, the optional
    /// timing file, the history entry, and the integrity, qualification and survivor exits.
    private func concludeRun(
        _ report: RunReport, runPlan: MutationPlan, stop: RunStopRequest?, checkpointURL: URL, settings: Configuration,
        runDirectory: URL
    ) async throws {
        // An interrupted run: write what exists (a report marked partial when
        // any mutant has a result), say how to resume, and exit with a code of
        // its own. No history entry — a partial run is not a data point.
        if let summary = Self.interruptionSummary(
            report: report, stop: stop, checkpointURL: checkpointURL, arguments: CommandLine.arguments
        ) {
            if report.interruption != nil { try emit(report, settings: settings, runDirectory: runDirectory) }
            print(summary)
            throw ExitCode(MutantKitExit.interrupted)
        }

        try emit(report, settings: settings, runDirectory: runDirectory)
        // Diagnostic timing instrumentation only (see
        // `GateTimingRecorder`'s own doc comment) — every other run leaves
        // this env var unset and pays nothing beyond the spans' already-
        // negligible recording cost.
        if let timingOutputPath = ProcessInfo.processInfo.environment["MUTANTKIT_GATE3_TIMING_OUTPUT"] {
            try await GateTimingRecorder.shared.write(to: URL(fileURLWithPath: timingOutputPath))
            print("Wrote \(timingOutputPath) (timing spans)")
        }
        if !noHistory {
            Self.recordHistory(report, plan: runPlan, to: RunHistoryStore(root: runDirectory.appendingPathComponent("history")))
        }

        // Integrity outranks everything: a run whose invariants did not reconcile
        // has no score to threshold against, so there is nothing to compare and
        // reporting a survivor count from it would be a claim we cannot back.
        guard report.integrity.passed else {
            throw ExitCode(MutantKitExit.integrityFailure)
        }
        try enforceSchemataQualification(report)
        try Self.enforceInfrastructurePolicy(report)
        if failOnSurvivors, (report.score?.survived ?? 0) > 0 {
            throw ExitCode(MutantKitExit.survivorsFound)
        }
    }

    private func enforceSchemataQualification(_ report: RunReport) throws {
        guard requireSchemata else { return }
        let problems = SchemataQualification(maximumUnexpectedFallbacks: maxUnexpectedFallbacks).violations(in: report)
        if !problems.isEmpty {
            StderrDiagnostics.error(
                "--require-schemata: this run is not a valid schemata measurement:\n"
                    + problems.map { "  - \($0)" }.joined(separator: "\n")
            )
            throw ExitCode(MutantKitExit.qualificationFailed)
        }
    }

    /// Dispatches to `HybridExecutionEngine.runIsolated` for `.isolated` or
    /// `.runHybrid` for `.schemata` — pulled out of `run()` itself so that
    /// already-large function's own complexity does not keep growing every
    /// time a new execution strategy is added. Plan §3 Step 6's own two-case
    /// dispatch: the *only* residual CLI-side logic is the one line
    /// `classify(context)` that §0's module boundary makes unavoidable — CLI
    /// decides *that* a `.schemata` run needs a classification computed
    /// before the engine can run, because only CLI can reach the code that
    /// computes one (`SwiftPMTargetResolver`/`XcodeTargetResolver` in
    /// `AppleBuildAdapters`, `SchemataChunkPlanner`/`SchemataLowererRegistry`
    /// in `MutationPlanner`, both structurally unreachable from
    /// `MutationExecution` without a new, avoidable dependency edge); it
    /// does not decide *how* the two
    /// backends are sequenced, merged, or how a dynamic fallback is detected
    /// — that is 100% `HybridExecutionEngine` now.
    /// What the schemata side of `execute` needs beyond the engine context: the resolved invocation (root,
    /// package, container, scheme), the input capture and where the run's sandboxes live.
    struct SchemataScope {
        let invocation: ResolvedInvocationContext
        let inputClosure: SandboxInputClosure
        let runDirectory: URL
    }

    private static func execute(
        strategy: ExecutionMode, context: HybridExecutionEngine.Context, scope: SchemataScope,
        workspaces: WorkspaceManager, isolatedOptions: HybridExecutionEngine.IsolatedRunOptions
    ) async throws -> RunReport {
        let (invocation, inputClosure, runDirectory) = (scope.invocation, scope.inputClosure, scope.runDirectory)
        switch strategy {
        case .isolated:
            return try await HybridExecutionEngine.runIsolated(context: context, workspaces: workspaces, options: isolatedOptions)
        case .schemata:
            // Checked here, before `classify(_:)` runs, matching
            // `SchemataRunOrchestration.run`'s own former order exactly —
            // `classify(_:)` does real work (target resolution, source
            // reads, chunk planning, its own diagnostic `print()`s on a
            // partial-failure branch), none of which should happen on an
            // adapter that cannot run schemata at all. `HybridExecutionEngine
            // .runHybrid` re-checks the same fact for its own internal use
            // of the bound `SchemataBuildable`/`SchemataTestable` values —
            // see that function's own doc comment.
            guard context.adapter.schemataBuild != nil, context.testAdapter is SchemataTestable else {
                throw HybridExecutionEngine.EngineError.adapterNotSchemataCapable
            }
            // Must be captured here, before `classify(_:)` runs — moving it
            // into `runHybrid` would start every schemata run's reported
            // wall-clock time (`RunReport.startedAt`, and everything
            // `PerformanceSummary`/`RunHistory` derive from it) after
            // `classify(_:)`'s own real work instead of before it.
            let startedAt = Date()
            // A separate scratch subdirectory from the isolated-fallback
            // pass's `workspaces` so the two passes' sandboxes never
            // collide mid-run.
            let schemataScratch = runDirectory.appendingPathComponent("schemata-sandboxes")
            let schemataWorkspaces = try LocalPackageLayout.workspaceManager(
                layout: workspaces.layout,
                kind: context.adapter.kind,
                projectPath: context.configuration.project.path,
                scratchRoot: schemataScratch,
                cleanSubtreeCloning: context.configuration.execution.cleanSubtreeCloning,
                inputClosure: inputClosure
            )
            // Same "classify" timing span `SchemataRunOrchestration
            // .run`'s own former wrapper body used to wrap this call in
            // directly — preserved here, around the one place `classify(_:)`
            // is still actually called, rather than left inside `runHybrid`
            // where it would measure nothing (see `HybridExecutionEngine
            // .runHybrid`'s own doc comment on this split). No timeout
            // argument: this call site used to pass `timeouts.baselineSeconds`
            // as the *only* limit, which `SchemataMutationRunner` then applied
            // to every per-mutant token run as well as to the baseline —
            // giving a hanging schemata mutant the whole suite's budget
            // (600 s by default) where isolated mode correctly spends
            // `timeouts.mutant`. The runner now reads
            // `context.configuration.timeouts` itself and resolves each
            // limit separately.
            let classifyStart = GateTimingRecorder.shared.now()
            let classification = try await SchemataRunOrchestration.classify(context, invocation: invocation)
            await GateTimingRecorder.shared.record("classify", start: classifyStart)
            return try await HybridExecutionEngine.runHybrid(
                context: context, classification: classification, workspaces: workspaces,
                schemataWorkspaces: schemataWorkspaces, startedAt: startedAt
            )
        }
    }
}

// The run-level abort on an unverified post-SIGKILL cleanup. Outside the
// struct body only to keep it within `type_body_length`.
extension RunCommand {
    /// Runs `body` in one `RunContainmentMonitor` scope. If any process in
    /// it had a post-SIGKILL cleanup that could not be verified, the run
    /// fails closed: the diagnosis goes to stderr and the exit is
    /// `operationalError`, whatever `body` returned or threw.
    static func failClosedOnAbort(
        stderr: (String) -> Void = { StderrDiagnostics.write($0) },
        _ body: () async throws -> Void
    ) async throws {
        do {
            try await RunContainmentMonitor.withRunScope { _ in try await body() }
        } catch let abort as RunAbortedError {
            stderr("error: \(abort)\n")
            throw ExitCode(MutantKitExit.operationalError)
        }
    }

    /// Everything `run` does with a finished report: the manifest refresh
    /// (`refreshManifest`, only for a passing baseline), then `concludeRun`.
    /// Throws `RunAbortedError` first, without writing anything, if the
    /// run's containment monitor has tripped: no report file, history entry
    /// or manifest refresh could then be read as a result. What the run
    /// persisted is discarded here, while the run lock is still held, not
    /// only when the scope ends.
    func publish( // swiftlint:disable:this function_parameter_count
        _ report: RunReport, runPlan: MutationPlan, stop: RunStopRequest?, checkpointURL: URL, settings: Configuration,
        runDirectory: URL,
        refreshManifest: () -> Void
    ) async throws {
        if let monitor = RunContainmentMonitor.current, monitor.isAborted {
            await monitor.discardPersistedEvidence()
            try monitor.throwIfAborted()
        }
        if report.baseline.passed {
            refreshManifest()
        }
        try await concludeRun(
            report, runPlan: runPlan, stop: stop, checkpointURL: checkpointURL, settings: settings, runDirectory: runDirectory
        )
    }
}
