import AppleBuildAdapters
import ArgumentParser
import Foundation
import MutationExecution
import MutationModel

/// Run setup for `RunCommand`: everything between lock acquisition and the
/// first mutant executing.
///
/// Moved verbatim out of `RunCommand.swift` (which sat 5 lines over this
/// project's `file_length` limit) following the same convention as
/// `RunCommand+DependencyResolutionPreflight.swift` and
/// `RunCommand+Reports.swift`: an `extension RunCommand` in its own file,
/// purely for size. Members that were `private` in `RunCommand.swift` are
/// `internal` here for exactly that reason — their callers (`run()`,
/// `runAfterSimulatorPoolProvisioned`) live in `RunCommand.swift` — while
/// members that were already `internal` are unchanged.
extension RunCommand {
    /// `settings.execution` alongside the configuration exactly as
    /// loaded/overridden before `ExecutionProfileSupport.resolveProfile`
    /// may have resolved `execution.profile` into concrete field values —
    /// bundled into one parameter (rather than adding a second bare
    /// `Configuration` parameter to `runAfterSimulatorPoolProvisioned`/
    /// `prepareRunExecutionContext`, which would push both past this
    /// project's `function_parameter_count` lint threshold) so
    /// `PlanCompatibilityValidator.check` — the one caller that needs the
    /// pre-resolution shape — can reach it without every other caller
    /// having to thread through a value it never uses. See
    /// `settingsAsConfigured`'s own comment in `run()` for why the
    /// distinction matters.
    struct RunConfiguration {
        let resolved: Configuration
        let asConfigured: Configuration
        /// Mutant limits the plan may have been made under besides
        /// `asConfigured`'s; see `runConfiguration`.
        var otherMaxMutants: [Int?] = []
    }

    /// The adapter, rebuilt for the run's sandbox layout: laid out once,
    /// here, and handed to every sandbox of the run, it is the project plus
    /// every local package outside it that the build reads.
    static func resolveAdapterAndLayout(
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

    /// The outcome of `provisionSimulatorWorkerPoolIfNeeded`: a
    /// (possibly-unchanged) `Resolution` to use for the rest of the run,
    /// and the cleanup to run when it ends, whichever way it ends.
    /// `cleanup` is always safe to call — a no-op when nothing was ever
    /// provisioned.
    struct SimulatorWorkerPoolProvision {
        let resolution: AppleAdapterFactory.Resolution
        let cleanup: @Sendable () async -> Void
    }

    /// Provisions one real simulator per worker — `execution.simulatorPool:
    /// true`'s whole effect — or leaves `resolution` untouched when the
    /// feature is off, inapplicable to this run's configuration, or fails.
    ///
    /// Deliberately narrow eligibility (see `ExecutionSettings
    /// .simulatorPool`'s own doc comment for the full reasoning): only an
    /// `XcodeBuildProjectAdapter` with a resolved simulator device, only
    /// `incrementalBuild: true` with `testBatchSize` unset (the one
    /// execution shape this has actually been benchmarked against —
    /// per-worker persistent sandboxes give a stable identity to key a
    /// device assignment on; batched/pipelined execution's single shared
    /// test lane does not), only `resolvedWorkerCount() > 1` (nothing to
    /// parallelize otherwise).
    static func provisionSimulatorWorkerPoolIfNeeded(
        resolution: AppleAdapterFactory.Resolution,
        configuration: Configuration
    ) async -> SimulatorWorkerPoolProvision {
        let workers = configuration.execution.resolvedWorkerCount()
        guard configuration.execution.simulatorPool,
              configuration.execution.strategy == .isolated,
              configuration.execution.incrementalBuild,
              configuration.execution.testBatchSize == nil,
              workers > 1,
              let projectAdapter = resolution.adapter as? XcodeBuildProjectAdapter,
              let baseDevice = projectAdapter.resolvedDestination?.device
        else {
            return SimulatorWorkerPoolProvision(resolution: resolution, cleanup: {})
        }

        // The run's own pool: provisioning reserves devices in the same state the run's leases
        // are granted from, and the rebuilt adapter below keeps leasing from this very pool.
        guard let provisioningPool = projectAdapter.simulators else {
            return SimulatorWorkerPoolProvision(resolution: resolution, cleanup: {})
        }
        let recovery = await provisioningPool.recoverAbandonedClones()
        if !recovery.deleted.isEmpty {
            print("Simulator pool: cleaned up \(recovery.deleted.count) clone(s) left by a previous interrupted run.")
        }
        if !recovery.failures.isEmpty {
            StderrDiagnostics.warning("could not recover abandoned simulator clone(s): \(recovery.failures.joined(separator: "; "))")
        }

        let devices: [SimulatorDevice]
        do {
            devices = try await provisioningPool.provisionWorkerPool(base: baseDevice, count: workers)
        } catch {
            print(
                "Simulator pool: could not provision \(workers) worker slot(s) (\(error)) — "
                    + "falling back to a single shared simulator for this run."
            )
            return SimulatorWorkerPoolProvision(resolution: resolution, cleanup: {})
        }

        let cloneCount = devices.count - 1
        print(
            cloneCount > 0
                ? "Simulator pool: \(devices.count) worker slot(s) ready (\(cloneCount) clone(s) of \(baseDevice.name))."
                : "Simulator pool: only 1 slot available; running with a single shared simulator."
        )

        var devicesByWorkspace: [String: SimulatorDevice] = [:]
        for (index, device) in devices.enumerated() {
            devicesByWorkspace[WorkspaceManager.directoryName(for: "incr-worker-\(index)")] = device
        }

        let newAdapter = AppleAdapterFactory.adapter(
            for: resolution.context,
            configuration: configuration,
            workerDevicesByWorkspace: devicesByWorkspace,
            sandboxLayout: resolution.sandboxLayout,
            simulators: provisioningPool
        )

        return SimulatorWorkerPoolProvision(
            resolution: AppleAdapterFactory.Resolution(
                adapter: newAdapter, context: resolution.context, sandboxLayout: resolution.sandboxLayout
            ),
            cleanup: {
                let failures = await provisioningPool.releaseWorkerPool(devices, base: baseDevice)
                await provisioningPool.endCloneSession()
                if !failures.isEmpty {
                    StderrDiagnostics.warning("could not delete simulator clone(s): \(failures.joined(separator: ", "))")
                }
            }
        )
    }

    /// Everything `runAfterSimulatorPoolProvisioned` needs from the
    /// toolchain/checkpoint/cache setup below, bundled so the caller reads
    /// one destructuring assignment instead of the setup's own six local
    /// `let`s inline.
    struct RunExecutionContext {
        let toolchain: ToolchainFingerprint
        let checkpoints: CheckpointStore
        let coverageCache: CoverageProfileCache
        let coverageCacheKey: CoverageProfileCache.Key?
        let resultCache: MutationResultCache?
        let resultCacheDigest: String?
        /// Present only when `evidence.archive` is on.
        var evidenceArchive: EvidenceArchiveWriter?
    }

    /// Computed once, up front, so both the checkpoint file name and the run
    /// itself see the identical toolchain — a probe taken after some mutants
    /// had already built would date the run by whichever mutant happened to
    /// be in flight when it ran.
    func prepareRunExecutionContext(
        settings: RunConfiguration, loadedPlan: MutationPlan,
        resolution: AppleAdapterFactory.Resolution, inputClosure: SandboxInputClosure, runDirectory: URL, noResume: Bool
    ) async throws -> RunExecutionContext {
        let root = resolution.context.projectRoot
        let toolchainProbe = try await ToolchainProbe.fingerprint(
            workingDirectory: root, resolvedDestination: (resolution.adapter as? XcodeBuildProjectAdapter)?.resolvedDestination
        )
        let toolchain = toolchainProbe.fingerprint

        // Against `settings.asConfigured`, not `.resolved`: `plan.json`'s
        // own `configurationHash` was written from the configuration
        // exactly as `mutantkit plan` loaded it, which never resolves
        // `execution.profile` (see `ExecutionProfileResolver`'s own doc
        // comment) — comparing against the resolved settings here would
        // report a spurious mismatch purely because a profile was chosen,
        // with the user's actual `mutantkit.yml` unchanged between
        // planning and running.
        for issue in PlanCompatibilityValidator.check(
            loadedPlan, against: settings.asConfigured, toolchain: toolchain, otherMaxMutants: settings.otherMaxMutants
        ) {
            print(issue.description)
        }
        let settings = settings.resolved

        // One input state for the whole run: the project worktree plus every
        // local package outside it that the sandboxes copy. The checkpoint
        // and both caches below all hash this value; `nil` (an input that
        // cannot be read, or a toolchain identity that cannot be trusted)
        // disables all three, and the reason is printed once here.
        let inputState = await Self.runInputState(
            root: root, closure: inputClosure,
            toolchainCacheIdentityComplete: toolchainProbe.identityEvidenceComplete,
            planProjectRelativePath: Self.projectRelativePath(of: URL(fileURLWithPath: plan), in: root)
        )
        let identities = Self.runIdentities(
            inputState: inputState, configuration: settings, toolchain: toolchain, workUnitID: loadedPlan.workUnitID
        )

        // Keyed by work unit and by everything the checkpoint's cached
        // results depend on, not by work unit alone: a checkpoint exists to
        // survive an interruption *within* one attempt at a run, not to
        // survive the source, the test suite, a fixture, or the toolchain
        // changing since it was written. Folding the fingerprint into the
        // file name means a changed context is never even found, rather
        // than found and then having to be distrusted — see
        // `RunContextFingerprint`'s doc comment for why that distinction
        // mattered in practice.
        let fingerprint = identities.checkpoint

        let verificationPolicy = MutationVerdictVerifier.VerdictVerificationPolicy(settings.execution)
        let checkpoints = try Self.openCheckpoint(
            runDirectory: runDirectory, workUnitID: loadedPlan.workUnitID, fingerprint: fingerprint,
            noResume: noResume, policy: verificationPolicy
        )
        let alreadyDone = (try? await checkpoints.completedIDs(plan: loadedPlan).count) ?? 0
        if alreadyDone > 0 {
            print("Resuming: \(alreadyDone) of \(loadedPlan.mutations.count) mutants already recorded.")
        }
        if fingerprint != nil, let inputState {
            let record = (try? RunContextProbe.checkpointComponents(
                inputState: inputState, configuration: settings, toolchain: toolchain, workUnitID: loadedPlan.workUnitID
            )).map(CheckpointInputsRecord.init)
            if let record {
                if alreadyDone == 0, !noResume, let stale = await Self.unreachableCheckpoint(
                    runDirectory: runDirectory, workUnitID: loadedPlan.workUnitID, current: checkpoints.fileURL,
                    plan: loadedPlan, policy: verificationPolicy
                ) {
                    let changes = CheckpointInputsRecord.read(forCheckpoint: stale.url)?.changes(to: record) ?? []
                    print(CheckpointInputsRecord.notResumingNotice(
                        staleCheckpoint: stale.url, recorded: stale.recorded, savedAt: stale.savedAt, changes: changes
                    ))
                }
                try? record.write(forCheckpoint: checkpoints.fileURL)
            }
        }

        // Per-test coverage attribution is the single most expensive baseline
        // cost on a real project and also the most stable across iterations:
        // it depends on the source tree and test suite, not on which mutants
        // are planned. The cache persists the measured attribution keyed by a
        // digest of those inputs (see `RunContextProbe.computeContextDigest`),
        // so the second run of an unchanged project skips the profiling pass
        // entirely. Like the checkpoint, the cache is best-effort — a digest
        // computation failure means coverage is re-measured, not a failed run.
        let coverageCacheRoot = runDirectory.appendingPathComponent("coverage-cache")
        let coverageCache = CoverageProfileCache(root: coverageCacheRoot)
        let coverageCacheKey = identities.coverageCacheDigest.map { CoverageProfileCache.Key(contextDigest: $0) }

        // Cross-run result cache: a mutant whose MutationID was already
        // evaluated against an identical execution context (same source,
        // tests, toolchain, configuration) is reused without rebuilding or
        // retesting. The cache's purpose is iteration speed — a developer
        // who re-plans and re-runs pays only for the mutants that changed,
        // not the entire plan. The digest deliberately excludes the plan's
        // workUnitID so overlapping mutants across different plans hit.
        // Best-effort, like the checkpoint: a digest failure means no
        // caching, not a failed run.
        //
        // `--no-resume`'s help text promises every mutant is re-run, which a
        // user typically reaches for specifically to get a measurement that
        // is not served from anything stale — e.g. suspecting flakiness or
        // environment drift the cache's digest doesn't model. Mirroring the
        // checkpoint's own `noResume` handling above, the cache is simply
        // not constructed for this run: neither read from nor written to.
        // The on-disk cache is left alone — only this run's use of it is
        // disabled, the same way clearing the checkpoint file above never
        // touches the result cache directory.
        let resultCache: MutationResultCache?
        let resultCacheDigest: String?
        if noResume {
            resultCache = nil
            resultCacheDigest = nil
        } else {
            let resultCacheRoot = runDirectory.appendingPathComponent("result-cache")
            resultCache = MutationResultCache(root: resultCacheRoot, policy: verificationPolicy)
            resultCacheDigest = identities.resultCacheDigest
        }

        return RunExecutionContext(
            toolchain: toolchain, checkpoints: checkpoints, coverageCache: coverageCache,
            coverageCacheKey: coverageCacheKey, resultCache: resultCache, resultCacheDigest: resultCacheDigest,
            evidenceArchive: settings.evidence?.archive == true
                ? EvidenceArchiveWriter(
                    evidenceRoot: runDirectory.appendingPathComponent("evidence"), plan: loadedPlan, policy: verificationPolicy
                )
                : nil
        )
    }

    /// The checkpoint fingerprint and both cross-run cache digests, each
    /// derived from the same `RunInputState`. A `nil` state gives `nil` for
    /// all three: no resumable checkpoint, and neither cache this run.
    struct RunIdentities: Equatable {
        let checkpoint: RunContextFingerprint?
        let coverageCacheDigest: String?
        let resultCacheDigest: String?
    }

    /// The closure of what the run's sandboxes carry, captured once against
    /// the sources `plan` was made from. An edit between planning and now (or
    /// a planned source the sandbox copy would not carry) is an operational
    /// error on stderr, not a silently different tree.
    static func captureInputClosure(
        resolution: AppleAdapterFactory.Resolution, plan: MutationPlan, runDirectory: URL
    ) throws -> SandboxInputClosure {
        do {
            return try SandboxInputClosure.capture(
                context: resolution.context,
                layout: resolution.sandboxLayout ?? .projectOnly(resolution.context.projectRoot),
                plannedFileHashes: plan.sourceFileHashes,
                scratchRoots: [
                    runDirectory.appendingPathComponent("sandboxes"),
                    runDirectory.appendingPathComponent("schemata-sandboxes")
                ]
            )
        } catch {
            StderrDiagnostics.note("The sandbox inputs cannot be captured: \(error)")
            throw ExitCode(MutantKitExit.operationalError)
        }
    }

    /// The run's input state, or `nil` with the reason printed once.
    ///
    /// Not computed at all when the toolchain identity is already known to
    /// be incomplete: every identity would refuse it anyway, and the
    /// worktree and package walks are the slow part.
    static func runInputState(
        root: URL,
        closure: SandboxInputClosure,
        toolchainCacheIdentityComplete: Bool,
        planProjectRelativePath: String? = nil,
        processRunner: RunContextProbe.ProcessRunner = RunContextProbe.defaultProcessRunner
    ) async -> RunInputState? {
        guard toolchainCacheIdentityComplete else {
            print("\(RunContextProbeError.incompleteToolchainIdentity)")
            return nil
        }
        do {
            // The project's `mutantkit.yml` is keyed as the parsed configuration, per identity scope, not
            // as bytes: editing `workers` or `budget` must not discard a coverage map they cannot affect.
            //
            // The plan file the run executes is left out too. `mutantkit plan` writes it into the project
            // root, where it is an untracked file, so a re-plan with another budget would otherwise change
            // the digest and throw away a coverage map the plan cannot affect. It reaches the checkpoint
            // through the work unit ID, and neither cache keys on which mutants were planned.
            let excluded = Set([ConfigurationLoader.fileName] + [planProjectRelativePath].compactMap { $0 })
            return try await RunInputState.compute(
                projectRoot: root, closure: closure,
                excludingProjectRelativePaths: excluded, processRunner: processRunner
            )
        } catch {
            // Printed, not swallowed: "no cache this run" is a real slowdown
            // (the per-test coverage pass is the most expensive thing a
            // baseline does), and a user staring at an unexpectedly slow run
            // deserves the reason. The run itself continues — recomputing is
            // always correct, just slower.
            print("\(error)")
            return nil
        }
    }

    /// `file`'s path relative to `root`, or `nil` when it is not inside the project root.
    static func projectRelativePath(of file: URL, in root: URL) -> String? {
        let filePath = file.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard filePath.hasPrefix(prefix) else { return nil }
        return String(filePath.dropFirst(prefix.count))
    }

    static func runIdentities(
        inputState: RunInputState?,
        configuration: Configuration,
        toolchain: ToolchainFingerprint,
        workUnitID: String
    ) -> RunIdentities {
        guard let inputState else {
            return RunIdentities(checkpoint: nil, coverageCacheDigest: nil, resultCacheDigest: nil)
        }
        // Keyed by work unit and by everything the checkpoint's cached
        // results depend on; see `prepareRunExecutionContext`.
        let checkpoint = try? RunContextProbe.compute(
            inputState: inputState, configuration: configuration, toolchain: toolchain, workUnitID: workUnitID
        )
        // The purpose tags only keep the two caches' keys apart. A change in how
        // observations are gathered or trusted bumps
        // `ExecutionImplementationVersion` (see `RunContextProbe.ProducerIdentity`).
        let coverage = try? RunContextProbe.computeContextDigest(
            inputState: inputState, configuration: configuration, toolchain: toolchain,
            purpose: "coverageProfileCache4", identityScope: .coverageAttribution
        )
        let result = try? RunContextProbe.computeContextDigest(
            inputState: inputState, configuration: configuration, toolchain: toolchain, purpose: "resultCache3"
        )
        return RunIdentities(checkpoint: checkpoint, coverageCacheDigest: coverage, resultCacheDigest: result)
    }

    /// Everything `writeManifest` needs that stays identical across
    /// `runAfterSimulatorPoolProvisioned`'s two calls to it — bundled so
    /// that function stays under this project's `function_parameter_count`
    /// limit, and so the two call sites cannot accidentally pass slightly
    /// different values for one of these by hand.
    struct ManifestWriteContext {
        let resolution: AppleAdapterFactory.Resolution
        let settings: Configuration
        let toolchain: ToolchainFingerprint
        let resourceSnapshot: ResourceSnapshot
        let simulatorPreparation: SimulatorPreparationRecord
    }

    /// Shared by `runAfterSimulatorPoolProvisioned`'s two manifest writes —
    /// before the run starts (`baselineDuration: 0`, the only value correct
    /// for a `.fixed` timeout strategy) and again once the baseline has
    /// actually measured a real duration a `.adaptive` strategy needs. Every
    /// field except `mutantTimeoutSeconds`/`startedAt` is identical between
    /// the two calls, so duplicating this inline a second time would only
    /// ever drift the two writes apart by accident, not by design.
    func writeManifest(plan: MutationPlan, context: ManifestWriteContext, baselineDuration: Double, to url: URL) {
        try? RunManifest(
            planID: plan.planID,
            workUnitID: plan.workUnitID,
            startedAt: Date(),
            resolvedDestination: (context.resolution.adapter as? XcodeBuildProjectAdapter)?.resolvedDestination,
            scheme: context.resolution.context.scheme,
            schemeSource: context.resolution.context.schemeSource,
            testTargets: context.settings.tests.targets,
            extraTestArguments: context.settings.tests.extraArguments,
            mutantTimeoutSeconds: context.settings.timeouts.mutant.resolve(baselineDuration: baselineDuration),
            baselineTimeoutSeconds: context.settings.timeouts.baselineSeconds,
            toolchain: context.toolchain,
            configurationHash: try context.settings.configurationHash,
            resourceSnapshot: context.resourceSnapshot,
            simulatorPreparation: context.simulatorPreparation,
            jobBudget: JobBudget(execution: context.settings.execution)
        ).write(to: url)
    }
}

extension RunCommand {
    /// The run's configuration: loaded, overridden from the command line, and worker-budgeted. Parallel workers
    /// share one descriptor table (pipes, plus cgroup and pidfd handles on Linux), so they are sized to the limit
    /// this run has before anything copies the configuration (the adapter keeps its own copy, and coverage slots
    /// read `coverageWorkers` from it; simulator provisioning comes later too).
    func loadedSettings(projectRoot root: URL) throws -> Configuration {
        var settings = try ConfigurationLoader.load(explicitPath: common.configPath, projectRoot: root)
        try overrides.apply(to: &settings)
        Self.budgetWorkers(&settings, softLimit: FileDescriptorBudget.Host.live.read()?.soft)
        return settings
    }

    /// Caps the run's workers to the number of mutants it will execute: a worker beyond that never gets a mutant
    /// but still prepares a sandbox. Settings only; verdicts and the configuration hash (which ignores workers)
    /// are unaffected. Says so on stderr when it had to.
    static func capWorkersToMutantCount(_ settings: inout Configuration, mutantCount: Int) {
        let requested = settings.execution.resolvedWorkerCount()
        let cap = max(1, mutantCount)
        guard requested > cap else { return }
        settings.execution.workers = cap
        StderrDiagnostics.note("Running \(mutantCount) mutant(s); reduced workers \(requested) -> \(cap).")
    }

    /// Caps the run's parallelism to the open-file limit, saying so on stderr when it had to.
    static func budgetWorkers(_ settings: inout Configuration, softLimit: UInt64?) {
        if let note = FileDescriptorBudget.applyBudget(to: &settings.execution, softLimit: softLimit) {
            StderrDiagnostics.note(note)
        }
    }
}
