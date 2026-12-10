import Foundation
import MutationExecution
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import SwiftPMToolchain

/// Builds and tests a Swift package on the host with `swift build` / `swift test`.
///
/// Only for packages that actually have a host slice. A package declaring only
/// iOS cannot be tested this way — it has no macOS platform to link against, and
/// forcing it through here is what makes `import UIKit` fail with an error that
/// blames the user's code. `ProjectDetector` is what keeps those packages away
/// from this adapter.
public struct SwiftPackageMacOSAdapter: Sendable {
    let configuration: Configuration
    /// Where each workspace sits inside its sandbox, which is how a build
    /// finds the scratch root its shared module cache lives under. `nil`
    /// means a project-only layout: the workspace is the container.
    let sandboxLayout: SandboxLayout?
    /// How many jobs each `swift build` / `swift test` this adapter launches may use.
    let jobBudget: JobBudget

    public init(configuration: Configuration, sandboxLayout: SandboxLayout? = nil) {
        self.init(configuration: configuration, sandboxLayout: sandboxLayout, cores: ProcessInfo.processInfo.activeProcessorCount)
    }

    init(configuration: Configuration, sandboxLayout: SandboxLayout?, cores: Int) {
        self.configuration = configuration
        self.sandboxLayout = sandboxLayout
        self.jobBudget = JobBudget(execution: configuration.execution, cores: cores)
    }

    /// Where SwiftPM leaves the test bundles.
    func productsDirectory(in workspace: URL) -> URL {
        workspace.appendingPathComponent(".build/debug", isDirectory: true)
    }

    /// Where the package under test actually lives inside `workspace` —
    /// `workspace` itself when `project.path` is unset, empty, `"."`, or
    /// absolute; `workspace` plus that (necessarily relative) path
    /// otherwise. Mirrors `SwiftPMLiveSourceResolution.packageLocation`'s
    /// resolution so the real `swift build`/`swift test` invocation runs
    /// where plan-time discovery already decided the package lives, not at
    /// the sandbox root (which has no `Package.swift` of its own when
    /// `project.path` points at a subdirectory).
    ///
    /// Absolute paths are left unresolved: `workspace` is always a sandbox
    /// clone of `--project-root`, and an absolute path can't express
    /// "somewhere inside this sandbox".
    func resolvedWorkspace(_ workspace: URL) -> URL {
        ProjectPathResolution.packageDirectory(in: workspace, projectPath: configuration.project.path)
    }
}

// MARK: - Build

extension SwiftPackageMacOSAdapter: BuildAdapter {
    public func buildBaseline(in workspace: URL) async throws -> BuildArtifact {
        try await buildWithSharedCacheRecovery(in: workspace)
    }

    /// The mutated source is already on disk in this workspace, so a mutant build
    /// is the same command as the baseline's. The build must be shown to have compiled the mutated file
    /// (`CompiledSourceWitness`): an incremental build that skipped it links the previous mutant's object.
    public func buildMutant(_ mutation: AppliedMutation, in workspace: URL) async throws -> BuildArtifact {
        let source = workspace.appendingPathComponent(mutation.point.file)
        let buildRoot = resolvedWorkspace(workspace).appendingPathComponent(".build", isDirectory: true)
        let before = CompiledSourceWitness.observe(source: source, buildRoot: buildRoot)
        let artifact = try await buildWithSharedCacheRecovery(in: workspace)
        try CompiledSourceWitness.requireCompiled(source: source, buildRoot: buildRoot, since: before, command: artifact.command)
        return artifact
    }

    /// Real build, plus -- only when `sharedModuleCache` is on and the
    /// failure's own captured output gives *specific, positive evidence*
    /// that this build's own shared cache directory is implicated -- one
    /// automatic retry against a freshly emptied cache before giving up.
    ///
    /// This is a level up from `SharedModuleCacheTests
    /// .corruptedCacheEntryStillBuildsCorrectly`: that test already proves
    /// Clang detects and recompiles an individual corrupted cache entry
    /// in-place, without ever failing the build at all. This exists for the
    /// build that fails anyway -- confirmed reproducible, not hypothetical:
    /// making the resolved cache directory itself unwritable before a cold
    /// build (this session's own real reproduction, since Clang's per-file
    /// corruption recovery already covers a damaged-but-writable `.pcm`)
    /// makes `swift build` fail with `<unknown>:0: error: error opening
    /// '<cache-path>/Swift-<hash>.swiftmodule' for output: ...: Permission
    /// denied` -- the cache path itself, verbatim, inside the diagnostic.
    ///
    /// The heuristic below (`isLikelySharedModuleCacheCorruption`) is built
    /// from that same real reproduction, cross-checked against the equally
    /// real negative: a genuine mutation-caused compile error
    /// (`Sources/Calc/Calc.swift:3:59: error: cannot find operator '+++' in
    /// scope`, reproduced the same session) never once mentions the module
    /// cache path anywhere in its output -- compiler diagnostics for a
    /// *source* problem name the source file, never the cache directory.
    /// That gives a genuinely specific, evidence-based signal instead of a
    /// guess, and is exactly why this must never degrade into "retry every
    /// failure once": doing that would silently retry a real, mutation-
    /// caused build failure and either mask it behind a coincidentally-
    /// successful retry (a false, hidden non-failure) or double the wall
    /// clock every unviable mutant already costs, for zero benefit. See
    /// `isLikelySharedModuleCacheCorruption`'s own doc comment for the
    /// exact guard this rests on.
    ///
    /// Retries at most once: a second cache-implicated failure after an
    /// already-fresh cache generation is not cache staleness by this
    /// heuristic's own definition (a fresh cache cannot be *stale*), so the
    /// retry's own failure -- whatever it is -- propagates as the real,
    /// final answer rather than looping.
    ///
    /// `baseArguments` are the build's own extra arguments (a schemata chunk's linker arguments); they are passed on
    /// every attempt, including the private-cache fallback. The module-cache arguments are appended only while a
    /// shared cache path is in use.
    private func buildWithSharedCacheRecovery(in workspace: URL, baseArguments: [String] = []) async throws -> BuildArtifact {
        guard let cachePath = try await resolvedModuleCachePath(for: workspace, baseArguments: baseArguments) else {
            return try await build(in: workspace, extraArguments: baseArguments)
        }

        do {
            return try await build(in: workspace, extraArguments: baseArguments + Self.moduleCacheArguments(for: cachePath))
        } catch let failure as BuildFailure {
            guard Self.isLikelySharedModuleCacheCorruption(failure, cachePath: cachePath) else { throw failure }
            // Never delete: other builds may be using this generation. Move to
            // the next one; with none left the run stops using a shared cache, and this
            // build retries once with the sandbox's own private cache.
            guard let freshPath = await SharedModuleCacheNamespace.shared.rollover(past: cachePath) else {
                return try await build(in: workspace, extraArguments: baseArguments)
            }
            return try await build(in: workspace, extraArguments: baseArguments + Self.moduleCacheArguments(for: freshPath))
        }
    }

    /// Whether `failure` gives specific, positive evidence that the shared
    /// module cache directory at `cachePath` -- this build's own, already
    /// resolved -- is what actually broke the build, as opposed to an
    /// unrelated infrastructure problem, a generic compiler crash, or
    /// (never eligible at all) a real compile error in the mutated source.
    /// See `buildWithSharedCacheRecovery`'s own doc comment for the real
    /// reproduction behind both halves of this guard.
    ///
    /// - `failure.kind == .compilationError` is excluded unconditionally,
    ///   first, before anything else is even considered. `BuildClassifier`
    ///   only reaches that kind by finding a real `file.swift:LINE:COL:
    ///   error:` diagnostic in the output (`BuildClassifier.firstDiagnostic`)
    ///   -- i.e. it has already proven the mutated *source* is what's wrong.
    ///   The shared cache holds only precompiled system modules, never
    ///   project code (`ExecutionSettings.sharedModuleCache`'s own safety
    ///   case), so it has nothing to do with a compile error and must never
    ///   be blamed for one -- this is the guard that makes "a real mutant
    ///   build failure retried into a silent pass" structurally impossible
    ///   here, not merely unlikely.
    /// - `failure.kind == .timedOut` is excluded too, deliberately: a hang
    ///   prints no diagnostic at all while it is stuck, so there is no
    ///   positive evidence available to check either way, and retrying an
    ///   already-timed-out build doubles the wall-clock cost of a build
    ///   that may simply need real investigation. Absence of evidence is
    ///   treated as absence of grounds to retry, per this task's own
    ///   "default to NOT treating an ambiguous failure as corruption".
    /// - Only `.infrastructure` failures are even considered, and only when
    ///   `failure.output` contains the compiler's own `error opening
    ///   '<path>` diagnostic (Clang/Swift's shared "could not open this
    ///   file" template -- confirmed against this machine's real
    ///   `swift-frontend` strings table, which prints it as `error opening
    ///   '%0' for output: %1` and `error opening '%0': %1`) naming a path
    ///   *inside* this build's own resolved `cachePath`. That is real,
    ///   positive evidence the cache directory itself is what the compiler
    ///   failed to read or write, not merely that the cache path was
    ///   mentioned somewhere in the output.
    ///
    ///   Bare-substring matching on `cachePath.path` alone -- this
    ///   heuristic's original shape -- is NOT sufficient and must never come
    ///   back: `-module-cache-path <cachePath>` is one of the arguments on
    ///   every single build's own command line once `sharedModuleCache` is
    ///   on, and a crashing `swift-frontend` unconditionally echoes its full
    ///   argument list (`Stack dump: 0. Program arguments: ...`) as part of
    ///   its crash report, regardless of what actually crashed it. Verified
    ///   live, the same way the false positive was originally found: forcing
    ///   a generic, cache-unrelated crash (`-Xfrontend
    ///   -debug-crash-after-parse`) with the shared cache flag on still
    ///   prints `-module-cache-path <path>` verbatim inside that crash's own
    ///   `Program arguments:` line -- so requiring only "the path appears in
    ///   the output" made *every* frontend crash look like cache corruption,
    ///   not just ones actually caused by it. That same captured crash
    ///   output contains no `error opening '` anywhere, which is exactly the
    ///   distinction this guard now keys on: a crash's own echoed invocation
    ///   is not evidence the cache broke anything, but the compiler's own
    ///   "I tried to open a file under this path and could not" diagnostic
    ///   is.
    static func isLikelySharedModuleCacheCorruption(_ failure: BuildFailure, cachePath: URL) -> Bool {
        guard failure.kind == .infrastructure else { return false }
        return failure.output.contains("error opening '\(cachePath.path)")
    }

    /// `-Xswiftc -module-cache-path` arguments pointing this build at
    /// `cachePath` -- pure string formatting, split out from
    /// `resolvedModuleCachePath(for:)` so `buildWithSharedCacheRecovery`
    /// can build the identical argument list twice (the original attempt
    /// and, when warranted, the retry) from one already-resolved path
    /// without re-resolving or re-probing anything.
    private static func moduleCacheArguments(for cachePath: URL) -> [String] {
        ["-Xswiftc", "-module-cache-path", "-Xswiftc", cachePath.path]
    }

    /// This build's shared module cache directory -- see
    /// `SharedModuleCacheNamespace` for the real toolchain fingerprinting
    /// and run-private ownership behind it -- or `nil` when the flag is off
    /// or this run could not establish a cache, meaning "today's default: a private cache nested inside this
    /// sandbox's own `.build`".
    ///
    /// Also used by `buildSchemataChunk`: a lowered chunk adds only the runtime archive's linker arguments and
    /// source text, never an import of a module the baseline build did not already warm (the runtime is a static
    /// archive linked through `SwiftPMLinkerInjector`, not a Swift module import).
    ///
    /// The scratch root comes from the layout, never from the workspace's
    /// parent directory: a workspace nested in its container would
    /// otherwise put a cache inside every container. A workspace that is
    /// not where the layout says fails the build as infrastructure.
    private func resolvedModuleCachePath(for workspace: URL, baseArguments: [String]) async throws -> URL? {
        guard configuration.execution.sharedModuleCache else { return nil }
        let scratchRoot: URL
        do {
            scratchRoot = try SandboxLayout.container(
                ofWorkspace: workspace, workspaceRelativePath: sandboxLayout?.workspaceRelativePath ?? ""
            ).deletingLastPathComponent()
        } catch {
            throw BuildFailure(
                kind: .infrastructure,
                diagnosis: "The shared module cache has no scratch root for this build: \(error)",
                command: CommandRecording.record(
                    executable: ToolPaths.swift.executable, arguments: buildArguments(extraArguments: baseArguments),
                    workingDirectory: workspace, result: nil
                ),
                output: ""
            )
        }
        return await SharedModuleCacheNamespace.shared.moduleCachePath(scratchRoot: scratchRoot, workingDirectory: workspace)
    }

    /// The `swift build` command line of every baseline, mutant and schemata-chunk build.
    func buildArguments(extraArguments: [String]) -> [String] {
        ToolPaths.swiftBuilding(
            ["build", "--build-tests"] + jobBudget.swiftArguments(coverage: false)
                + HostToolchain.disableIndexStoreArguments() + extraArguments
        )
    }

    /// The start of every `swift test` command line: `-j` is the coverage phase's share while measuring coverage.
    func testArgumentsPrefix(enableCoverage: Bool) -> [String] {
        ToolPaths.swiftBuilding(["test"] + jobBudget.swiftArguments(coverage: enableCoverage))
    }

    private func build(in rawWorkspace: URL, extraArguments: [String] = []) async throws -> BuildArtifact {
        // Resolved once — every use below must agree on where the package is.
        let workspace = resolvedWorkspace(rawWorkspace)

        // `--build-tests` so the test bundle exists before `swift test --skip-build`
        // runs. Without it the test step would silently rebuild, and the build and
        // test timings — which drive the adaptive mutant timeout — would be wrong.
        //
        // `--disable-index-store` skips writing the IDE index, which no test or verdict reads; it only costs
        // build time.
        let arguments = buildArguments(extraArguments: extraArguments)

        let result: ProcessResult
        do {
            result = try await ProcessSupervisor.run(
                executable: ToolPaths.swift.executable,
                arguments: arguments,
                workingDirectory: workspace,
                timeoutSeconds: configuration.timeouts.baselineSeconds,
                terminationGracePeriodSeconds: configuration.timeouts.terminationGracePeriodSeconds
            )
        } catch {
            throw BuildFailure(
                kind: .infrastructure,
                diagnosis: "Could not launch the Swift toolchain: \(error)",
                command: CommandRecording.record(
                    executable: ToolPaths.swift.executable,
                    arguments: arguments,
                    workingDirectory: workspace,
                    result: nil
                ),
                output: ""
            )
        }

        let command = CommandRecording.record(
            executable: ToolPaths.swift.executable,
            arguments: arguments,
            workingDirectory: workspace,
            result: result
        )

        guard result.succeeded else {
            throw BuildClassifier.failure(from: result, command: command)
        }

        let products = productsDirectory(in: workspace)
        let fingerprint = TestProductHasher.hash(productsDirectory: products, workspaceRoot: workspace)
        return BuildArtifact(
            productsDirectory: products,
            productHash: fingerprint?.content,
            productInventory: fingerprint?.inventory,
            // SwiftPM does not produce one; `swift test` needs no such handoff.
            xctestrunPath: nil,
            command: command
        )
    }

    public func diagnose() async throws -> BuildDiagnosis {
        var items: [DiagnosisItem] = []
        let workspace = URL(fileURLWithPath: configuration.project.path ?? ".")

        items.append(await Diagnostics.swiftVersion(workingDirectory: workspace))
        items.append(contentsOf: await Diagnostics.projectKind(workspace: workspace))
        items.append(Diagnostics.diskSpace(at: workspace))

        return BuildDiagnosis(items: items)
    }
}

// MARK: - Schemata build

extension SwiftPackageMacOSAdapter: SchemataBuildable {
    public func buildSchemataChunk(loweredSources: [SchemataSourceFile], in workspace: URL) async throws -> BuildArtifact {
        for source in loweredSources {
            try SchemataSourceWriter.write(source, in: workspace)
        }

        let located = try SchemataRuntimeLibraryLocator.locate(for: .host)
        let linkerArguments = SwiftPMLinkerInjector.extraArguments(archivePath: located.archivePath)
        return try await buildWithSharedCacheRecovery(in: workspace, baseArguments: linkerArguments)
    }

    public func resolveSchemataBuildReceipt(
        for units: [SchemataCompilationUnitTargetRequest],
        artifact: BuildArtifact,
        in workspace: URL,
        context: SchemataBuildReceiptContext
    ) async throws -> SchemataBuildReceipt {
        let discovered = try SchemataBuiltImageInspection.inspect(productsDirectory: artifact.productsDirectory)
        let graph = try await SwiftPMTargetResolver.resolveDependencyGraph(projectRoot: resolvedWorkspace(workspace))

        // Keyed by the *request's own* `buildTarget` — the chunk planner's
        // already-authoritative identity — never a value this resolver
        // recomputes from the dependency graph's own `projectIdentity`.
        // The two can legitimately differ (a caller's `projectIdentity` need
        // not be `Package.swift`'s own path), and a receipt whose
        // `buildTarget` silently disagreed with what the caller requested
        // would make every later `CompilationUnitReceipt.buildTarget ==
        // request.buildTarget` lookup fail closed for the wrong reason.
        let buildTargetsByName = Dictionary(units.map { ($0.buildTarget.targetName, $0.buildTarget) }) { first, _ in first }
        // Executables and dynamic libraries that statically link a requested target are final images too: a test
        // may run one as a child process, and the mutation then activates there. Only products the dependency
        // graph proves to contain one of the targets are inspected.
        var candidates: [String: (name: String, kind: SwiftPMDependencyGraph.ProductKind)] = [:]
        for target in buildTargetsByName.keys {
            for product in graph.finalImageProducts(containing: target) { candidates[product.name] = product }
        }
        let productImages = try SchemataBuiltImageInspection.inspectProductImages(
            candidates.values.sorted { $0.name < $1.name }, in: artifact.productsDirectory
        )
        let resolvedByTarget = try SwiftPMCompilationUnitImageResolver.resolve(
            targets: Set(buildTargetsByName.keys), graph: graph, discovered: discovered, productImages: productImages
        )

        // One receipt per distinct built image (several targets may share the
        // single combined bundle). The owner is left unset: which units an image
        // contains is stated by each unit's `containingImageIDs`.
        var imageByPath: [String: BuiltImageReceipt] = [:]
        for images in resolvedByTarget.values {
            for image in images where imageByPath[image.binaryPath] == nil {
                imageByPath[image.binaryPath] = try BuiltImageReceipt(
                    ownerBuildTarget: nil,
                    binaryPath: image.binaryPath,
                    contentHash: image.contentHash,
                    slices: image.slices
                )
            }
        }

        let compilationUnits = units.map { request -> CompilationUnitReceipt in
            let containing = (resolvedByTarget[request.buildTarget.targetName] ?? []).compactMap { imageByPath[$0.binaryPath]?.imageID }
            return CompilationUnitReceipt(
                compilationUnitID: request.compilationUnitID,
                sourceEmbeddingID: request.sourceEmbeddingID,
                sourceBuildTarget: request.buildTarget,
                containingImageIDs: containing
            )
        }

        return try SchemataBuildReceipt(
            planID: context.planID,
            workUnitID: context.workUnitID,
            chunkID: context.chunkID,
            toolchainHash: context.toolchainHash,
            buildArgumentsHash: context.buildArgumentsHash,
            runtimeABIVersion: UInt32(BoolLiteralSchemataLowerer.runtimeABIVersion),
            images: Array(imageByPath.values),
            compilationUnits: compilationUnits
        )
    }
}

// MARK: - Test

extension SwiftPackageMacOSAdapter: TestAdapter {
    public func runBaseline(
        _ artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double
    ) async throws -> TestRunResult {
        // Coverage is measured on the baseline only, once per run, then reused
        // for every mutant — see `CoverageMeasuring`. Turning the flag on here
        // means SwiftPM re-instruments the build during this test run; the
        // baseline's `productHash` was captured *before* instrumentation, so
        // every mutant is still compared against an uninstrumented reference.
        // Mutants are never built with coverage, so the comparison stays
        // apples-to-apples.
        //
        // The baseline's own build runs alone and gets every core (`JobBudget.withConcurrency`), but this *test*
        // run keeps the jobs a mutant's run gets: its measured duration is what mutant timeouts are calibrated
        // from, so it must not become shorter than what a mutant run needs at its own `-j`. (Without coverage
        // `swift test --skip-build` compiles nothing, so `-j` does not change it either way; with coverage it
        // always had every core.)
        try await atMutantRunJobs {
            try await runTests(
                in: workspace,
                timeoutSeconds: timeoutSeconds,
                enableCoverage: configuration.execution.measureCoverage
            )
        }
    }

    /// Runs `body` with the build/test job count a mutant's run gets, whatever phase this is called from.
    func atMutantRunJobs<Result: Sendable>(_ body: () async throws -> Result) async rethrows -> Result {
        try await JobBudget.$concurrentInvocations.withValue(nil, operation: body)
    }

    public func runMutant(
        _ point: MutationPoint,
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double
    ) async throws -> TestRunResult {
        try await runTests(in: workspace, timeoutSeconds: timeoutSeconds, enableCoverage: false)
    }

    /// The `swift test` build-related flags for one invocation, factored out
    /// so the exact contract is unit-testable without spawning a toolchain.
    ///
    /// - `enableCoverage`: whether `--enable-code-coverage` is passed.
    /// - `skipBuild`: whether `--skip-build` is passed. `nil` reproduces the
    ///   original either/or default (skip only when coverage is off, since a
    ///   coverage-enabled run may need SwiftPM's own one-shot instrumented
    ///   rebuild); an explicit `true`/`false` overrides that default,
    ///   letting a caller that already knows the current artifact's state —
    ///   `measurePerTestCoverage`'s loop, from its second iteration on —
    ///   request both flags together.
    static func swiftTestBuildFlags(enableCoverage: Bool, skipBuild: Bool?) -> [String] {
        var flags: [String] = []

        if enableCoverage {
            flags.append("--enable-code-coverage")
        }

        if skipBuild ?? !enableCoverage {
            flags.append("--skip-build")
        }

        return flags
    }

    /// The `swift test` parallelism flags for one invocation.
    ///
    /// SwiftPM writes the XCTest half of the xunit report only in parallel
    /// mode; without it an XCTest failure has no structured record at all. So
    /// an ordinary run always asks for parallel mode, but with a single XCTest
    /// worker: one XCTest runs at a time, as in a serial run, and the report
    /// names each XCTest that failed. Parallel mode runs every XCTest in its
    /// own process, so a test that only passes after another test left state
    /// behind fails here; the baseline runs with the same flags, so such a
    /// test turns the baseline red instead of killing mutants.
    ///
    /// `tests.parallel: true` keeps its own meaning (`--parallel`, SwiftPM's
    /// default worker count). Coverage runs get neither: their profile data
    /// is collected per invocation, and splitting one invocation into one
    /// process per test is not what that collection was built for.
    ///
    /// `serialTests` (a per-unit coverage run) asks for `--no-parallel`, even under `tests.parallel`: the tests of a suite
    /// and the cases of one parameterized test must run one after another, or the lines the unit executes vary from run
    /// to run and so would the covering sets built from them.
    static func swiftTestParallelismFlags(parallel: Bool, enableCoverage: Bool, serialTests: Bool = false) -> [String] {
        if enableCoverage, serialTests { return ["--no-parallel"] }
        if parallel { return ["--parallel"] }
        if enableCoverage { return [] }
        return ["--parallel", "--num-workers", "1"]
    }

    /// Whether an invocation built with `swiftTestParallelismFlags` asks
    /// SwiftPM for the XCTest xunit report.
    static func requestsXCTestReport(parallel: Bool, enableCoverage: Bool, serialTests: Bool = false) -> Bool {
        swiftTestParallelismFlags(parallel: parallel, enableCoverage: enableCoverage, serialTests: serialTests).contains("--parallel")
    }

    func runTests(
        in rawWorkspace: URL,
        timeoutSeconds: Double,
        enableCoverage: Bool = false,
        skipBuild: Bool? = nil,
        extraEnvironment: [String: String] = [:],
        testFilters: [String]? = nil,
        reliableExpectedTestCount: Int? = nil,
        scratchPath: URL? = nil,
        serialTests: Bool = false
    ) async throws -> TestRunResult {
        // Resolved only for an ordinary sandboxed run (`scratchPath == nil`);
        // a `scratchPath` call already passes an explicitly-resolved
        // `--package-path` (see `runConfirmationRetest`), so resolving again
        // here would join `project.path` a second time.
        let workspace = scratchPath == nil ? resolvedWorkspace(rawWorkspace) : rawWorkspace

        // Written inside `scratchPath` when one is given (a disposable
        // confirmation clone), `workspace` otherwise -- `workspace` can now
        // be the read-only `projectRoot` (see `scratchPath` below).
        //
        // Unique per invocation, not a fixed name: `measurePerTestCoverage`'s
        // loop calls this method many times against the *same* workspace, so
        // a fixed path would be the same file on every call. An earlier
        // version of this cleared that fixed path with a `try?`-guarded
        // delete before each run — but a failed removal (permissions, a
        // locked file, anything) would silently leave the previous
        // iteration's report in place, and `classify`'s shortfall check
        // would read it as this run's own (P12-B Finding C's fail-closed
        // contract broken by exactly the failure mode meant to protect it).
        // A UUID in the filename makes that collision structurally
        // impossible instead of merely attempted — no cleanup to fail.
        let xunitOutput = (scratchPath ?? workspace).appendingPathComponent("mutantkit-xunit-\(UUID().uuidString).xml")

        // `--skip-build` because the build already happened and was already
        // classified. Letting the test step build would turn a compilation error
        // into a test failure, scoring an unviable mutant as killed.
        //
        // The baseline is the exception: `--enable-code-coverage` may force a
        // re-build with instrumentation. That rebuild is bounded and one-shot,
        // and letting SwiftPM do it inside `swift test` is simpler and more
        // reliable than re-deriving the flag's effect on `swift build`.
        //
        // `skipBuild` lets a caller that already knows the coverage-
        // instrumented artifact is current — `measurePerTestCoverage`'s loop,
        // from its second iteration on — pass both flags together. `nil`
        // reproduces the exact pre-existing either/or default: skip only when
        // coverage is off.
        var arguments = testArgumentsPrefix(enableCoverage: enableCoverage)
        arguments.append(contentsOf: Self.swiftTestBuildFlags(enableCoverage: enableCoverage, skipBuild: skipBuild))
        arguments.append(contentsOf: ["--xunit-output", xunitOutput.path])

        // `scratchPath`, when given, means `workspace` is the tool's
        // read-only `projectRoot`, standing in only for the package
        // manifest (`--package-path`); pre-built products live under
        // `scratchPath` instead, nested `<triple>/<configuration>` (`swift
        // test --scratch-path` computes that path itself, confirmed
        // empirically) — see `PackageManifestConfirmationRetesting`.
        if let scratchPath {
            arguments.append(contentsOf: ["--package-path", workspace.path, "--scratch-path", scratchPath.path])
        }

        arguments.append(contentsOf: Self.swiftTestParallelismFlags(
            parallel: configuration.tests.parallel, enableCoverage: enableCoverage, serialTests: serialTests
        ))

        // `testFilters` narrows to a specific set of tests (per-test coverage
        // measurement, `TestSelecting.runMutant`'s selected-test narrowing);
        // `nil` means "no narrowing requested", which falls back to the same
        // configured target list every unnarrowed call already used.
        for filter in testFilters ?? configuration.tests.targets {
            arguments.append(contentsOf: ["--filter", filter])
        }
        arguments.append(contentsOf: configuration.tests.extraArguments)

        let result: ProcessResult
        do {
            // `extraEnvironment` merges over the ambient environment,
            // exactly the default `ProcessSupervisor.run` would otherwise
            // use on its own — this is the only difference from every
            // other call site here, and is empty (a true no-op) for both
            // `runBaseline`/`runMutant`.
            let environment = extraEnvironment.isEmpty
                ? ProcessInfo.processInfo.environment
                : ProcessInfo.processInfo.environment.merging(extraEnvironment) { _, new in new }
            result = try await ProcessSupervisor.run(
                executable: ToolPaths.swift.executable,
                arguments: arguments,
                workingDirectory: workspace,
                environment: environment,
                timeoutSeconds: timeoutSeconds,
                terminationGracePeriodSeconds: configuration.timeouts.terminationGracePeriodSeconds
            )
        } catch {
            return TestRunResult(
                status: .infrastructureFailure,
                summary: nil,
                command: CommandRecording.record(
                    executable: ToolPaths.swift.executable,
                    arguments: arguments,
                    workingDirectory: workspace,
                    result: nil
                ),
                resultArtifactPath: nil,
                diagnosis: "Could not launch the Swift toolchain: \(error)",
                // No process was launched, so none can have escaped.
                cleanupVerified: true
            )
        }

        let command = CommandRecording.record(
            executable: ToolPaths.swift.executable,
            arguments: arguments,
            workingDirectory: workspace,
            result: result
        )

        return Self.classify(
            result: result, command: command, xunitOutput: xunitOutput,
            reliableExpectedTestCount: reliableExpectedTestCount,
            xctestReportRequested: Self.requestsXCTestReport(
                parallel: configuration.tests.parallel, enableCoverage: enableCoverage, serialTests: serialTests
            )
        )
    }

    static let emptySummary = TestOutcomeSummary(
        total: 0, passed: 0, failed: 0, failingTests: [], durationSeconds: nil
    )
}

// MARK: - Confirmation retest

extension SwiftPackageMacOSAdapter: PackageManifestConfirmationRetesting {
    /// `PackageManifestConfirmationRetesting.runConfirmationRetest` — see
    /// its doc comment for the full "why".
    public func runConfirmationRetest(
        _ point: MutationPoint,
        packageRoot: URL,
        productsScratchRoot: URL,
        timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        // `packageRoot` is the real, unsandboxed `--project-root`, so it
        // needs the same `project.path` join `resolvedWorkspace(_:)` applies
        // everywhere else — `scratchPath` below tells `runTests` it's
        // already resolved, so it won't do this itself.
        try await runTests(
            in: resolvedWorkspace(packageRoot),
            timeoutSeconds: timeoutSeconds,
            enableCoverage: false,
            testFilters: Self.testFilterArguments(for: selectedTests),
            reliableExpectedTestCount: Self.reliableExpectedCount(for: selectedTests),
            scratchPath: productsScratchRoot
        )
    }
}

// MARK: - Schemata test

extension SwiftPackageMacOSAdapter: SchemataClonedWorkspaceTestable {
    public var runsSchemataTokensInClonedWorkspaces: Bool { true }
}

extension SwiftPackageMacOSAdapter: SchemataTestable {
    /// Reuses the exact `swift test --skip-build` invocation shape
    /// `runMutant` already uses — no rebuild, no extra linker flags needed
    /// here (the chunk was already linked by `buildSchemataChunk`), just
    /// `environment` merged in so the runtime activates the requested
    /// token. Proven end to end by `SchemataSwiftPMLinkerInjectionAcceptanceTests
    /// .testBundleLinksAndActivatesWithNoManifestChange`.
    public func runSchemataToken(
        _ artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        environment: [String: String],
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        let started = ContinuousClock.now
        switch await runSelectedTestsDirectly(
            in: workspace, timeoutSeconds: timeoutSeconds, extraEnvironment: environment, selectedTests: selectedTests
        ) {
        case let .result(direct): return direct
        case .discarded:
            return try await rerunAfterDiscardedDirectRun(
                in: workspace, timeoutSeconds: timeoutSeconds, since: started, extraEnvironment: environment,
                selectedTests: selectedTests
            )
        case .unavailable: break
        }
        let swiftTestStart = GateTimingRecorder.shared.now()
        let result = try await runTests(
            in: workspace,
            timeoutSeconds: timeoutSeconds,
            enableCoverage: false,
            extraEnvironment: environment,
            testFilters: Self.testFilterArguments(for: selectedTests),
            reliableExpectedTestCount: Self.reliableExpectedCount(for: selectedTests)
        )
        await GateTimingRecorder.shared.record("test.swiftTest.run", start: swiftTestStart)
        return result
    }
}

// MARK: - Coverage

extension SwiftPackageMacOSAdapter: CoverageMeasuring {
    /// The per-test pass's first unit writes into the same codecov directory this reads.
    public var readCoverageSurvivesPerTestPass: Bool { false }

    public func readCoverage(in workspace: URL, projectRoot: URL) async -> CoverageMap? {
        // SwiftPM writes codecov JSON under `.build/<arch>/<build>/codecov/`.
        // `.build/debug` is normally a symlink; resolving it is what makes
        // the enumerator actually descend. Resolved via
        // `resolvedWorkspace(_:)` since that's where the build actually ran.
        await readCoverage(
            productsDirectory: productsDirectory(in: resolvedWorkspace(workspace)), projectRoot: workspace
        )
    }

    /// Reads the codecov JSON under `productsDirectory`, which is not necessarily the sandbox's own
    /// build directory: a concurrent measurement slot has a clone of it. `projectRoot` is still the
    /// sandbox, because the paths in the report were recorded where the build ran, not in the clone.
    ///
    /// `scope`, when given, is the files the caller will ask about (see `TestSelecting.measurePerTestCoverage`):
    /// the all-bundles export is restricted to them.
    func readCoverage(
        productsDirectory: URL, projectRoot: URL, scope: Set<String>? = nil, warnings: CoverageWarningOnce = CoverageWarningOnce()
    ) async -> CoverageMap? {
        let buildDir = productsDirectory.resolvingSymlinksInPath()
        let codecovDir = buildDir.appendingPathComponent("codecov", isDirectory: true)
        // Codecov paths are absolute, rooted at the sandbox where the build
        // ran. The plan uses repo-relative paths, and the sandbox is a
        // verbatim copy of the project tree, so stripping the raw
        // `workspace` prefix (not `resolvedWorkspace(workspace)` or the
        // caller's `projectRoot`) keeps whatever `project.path` prefix the
        // plan itself expects.
        // SwiftPM's own file covers only the bundle it chose. When the all-bundles export cannot be
        // completed, what is left in the directory is partial (or stale) and is never read as
        // evidence: no coverage, so callers fall back to the full suite and say why.
        let sources = scope.map { $0.sorted().map { projectRoot.appendingPathComponent($0) } }
        switch await SwiftPMTestBundleCoverageExport.refresh(
            productsDirectory: buildDir, codecovDirectory: codecovDir, sources: sources
        ) {
        case let .incomplete(reason):
            warnings.warn(
                "warning: coverage is incomplete (\(reason)); no test selection is narrowed from it.\n"
            )
            return nil
        case let .exported(skipped), let .notNeeded(skipped):
            if !skipped.isEmpty {
                warnings.warn(
                    "warning: ignored test bundle(s) with no executable: \(skipped.joined(separator: ", ")); "
                        + "they cannot run, so the coverage of the others is complete.\n"
                )
            }
        }
        return SourceCoverageReader.read(directory: codecovDir, projectRoot: projectRoot)
    }
}

// MARK: - Test selection

extension SwiftPackageMacOSAdapter: TestSelecting {
    /// `TestSelecting.runMutant`. An empty selection is never turned into
    /// `--filter` arguments — that would filter the run down to nothing, and
    /// a run that tested nothing must never be mistaken for one that passed.
    /// Falls back to the full configured target list, the same behaviour as
    /// `selectedTests == nil` and identical to the unparameterised
    /// `runMutant` above.
    public func runMutant(
        _ point: MutationPoint,
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        try await runTests(
            in: workspace,
            timeoutSeconds: timeoutSeconds,
            enableCoverage: false,
            testFilters: Self.testFilterArguments(for: selectedTests),
            reliableExpectedTestCount: Self.reliableExpectedCount(for: selectedTests)
        )
    }

    /// `selectedTests` -> `swift test --filter` arguments, or `nil` for an
    /// unrestricted run — the one place that empty-means-nil normalisation
    /// (`TestSelecting`'s documented convention) is applied, shared by every
    /// call site that turns a `Set<TestIdentifier>?` into filter arguments
    /// (`TestSelecting.runMutant` above, `SchemataTestable.runSchemataToken`
    /// below) so the rule can never drift between the two.
    static func testFilterArguments(for selectedTests: Set<TestIdentifier>?) -> [String]? {
        selectedTests.flatMap { $0.isEmpty ? nil : $0.map(\.swiftTestFilterArgument) }
    }

    /// How many tests a narrowed selection should produce, when that count
    /// can actually be trusted against SwiftPM's own `--xunit-output` — see
    /// `classify(reliableExpectedTestCount:)`. `nil` for an unrestricted run
    /// (nothing to compare against) and for any selection that includes an
    /// XCTest identifier (its own report requires `tests.parallel`, so its
    /// absence proves nothing under the default configuration); a mixed
    /// selection is left unchecked rather than guessing which half of a
    /// merged count to trust.
    static func reliableExpectedCount(for selectedTests: Set<TestIdentifier>?) -> Int? {
        guard let selectedTests, !selectedTests.isEmpty,
              selectedTests.allSatisfy(\.isSwiftTestingShaped) else { return nil }
        return selectedTests.count
    }

    public func measurePerTestCoverage(
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        scope: Set<String>?, baselineTestDurations: [String: Double]?
    ) async -> PerTestCoverageMap? {
        await PerTestCoverageProfileAttempt.resolve(
            fast: { await measurePerTestCoverageFast(artifact: artifact, in: workspace, timeoutSeconds: timeoutSeconds) },
            serial: {
                await measurePerTestCoverageSerial(
                    artifact: artifact, in: workspace, timeoutSeconds: timeoutSeconds, scope: scope,
                    baselineTestDurations: baselineTestDurations
                )
            }
        )
    }

    private func measurePerTestCoverageFast(
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double
    ) async -> PerTestCoverageProfileAttempt {
        .noFastBackend
    }

    /// Removes the xunit report(s) one `measurePerTestCoverage` iteration's
    /// `runTests` call wrote, once this loop is done reading them. Best-
    /// effort: unlike the freshness fix this exists alongside, a failed
    /// removal here is not a correctness risk -- the path is unique per
    /// invocation and is never read again by anything, so a leftover file
    /// is at worst a little unclaimed disk space, not a stale report a
    /// later run could mistake for its own.
    static func removeXUnitReports(at resultArtifactPath: URL?, fileManager: FileManager = .default) {
        guard let resultArtifactPath else { return }
        for candidate in XUnitParser.candidatePaths(for: resultArtifactPath) {
            try? fileManager.removeItem(at: candidate)
        }
    }

    /// Parses `swift test list`'s stdout: one `<Target>.<Class>/<method>`
    /// per line (confirmed against a real invocation — SwiftPM writes build
    /// progress to stderr, so stdout is test identifiers alone, nothing to
    /// filter out). A non-blank line that is not that shape makes the whole
    /// inventory `unknown` rather than being dropped: a dropped test is
    /// neither covered nor unattributed downstream. Exposed for tests so a
    /// captured sample can drive parsing without a toolchain.
    static func parseTestIdentifiers(_ output: String) -> TestInventory {
        var recognized: [TestIdentifier] = []
        var unrecognized: [String] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if let dotIndex = line.firstIndex(of: ".") {
                let target = String(line[line.startIndex ..< dotIndex])
                let qualifiedName = String(line[line.index(after: dotIndex)...])
                // `<Class>/<method>`, or a Swift Testing function outside any suite: `<name>(...)`.
                let isSuiteLess = qualifiedName.hasSuffix(")") && !qualifiedName.contains(" ")
                if !target.isEmpty, qualifiedName.contains("/") || isSuiteLess {
                    recognized.append(TestIdentifier(target: target, qualifiedName: qualifiedName))
                    continue
                }
            }
            unrecognized.append(line)
        }
        return .make(recognized: recognized, unrecognized: unrecognized)
    }

    /// Runs `swift test list --skip-build` and parses its output. A launch
    /// failure, a timeout, a non-zero exit or a truncated capture is
    /// `unknown`, which `measurePerTestCoverage` treats as "no attribution
    /// possible" — the safe whole-suite fallback every other failure path in
    /// this pass takes.
    static func enumerateTestIdentifiers(
        in workspace: URL,
        timeoutSeconds: Double,
        terminationGracePeriodSeconds: Double
    ) async -> TestInventory {
        let arguments = ToolPaths.swiftBuilding(["test", "list", "--skip-build"])
        let result: ProcessResult
        do {
            result = try await ProcessSupervisor.run(
                executable: ToolPaths.swift.executable,
                arguments: arguments,
                workingDirectory: workspace,
                timeoutSeconds: timeoutSeconds,
                terminationGracePeriodSeconds: terminationGracePeriodSeconds
            )
        } catch {
            return .unknown(.enumerationFailed("\(error)"))
        }
        if let reason = TestInventory.gate(result) { return .unknown(reason) }
        return parseTestIdentifiers(String(decoding: result.standardOutput, as: UTF8.self))
    }
}

extension TestIdentifier {
    /// The exact string `swift test --filter` accepts for exactly this one
    /// test: an anchored regex over the same `<target>.<Class>/<method>`
    /// shape `swift test list` itself emits (see
    /// `SwiftPackageMacOSAdapter.parseTestIdentifiers`). `--filter` matches
    /// as a substring regex search, not an exact-match lookup, so both
    /// `target` and `qualifiedName` are escaped as regex *literals* — not
    /// just the `.` between them — and the whole thing is anchored with
    /// `^…`.
    ///
    /// `qualifiedName` is not just letters and slashes: a Swift Testing
    /// `@Test` function's own identifier includes its call parentheses
    /// (`seniorRateBoundary()`), which are regex metacharacters. Left
    /// unescaped, `()` at the end of a pattern is an empty capture group,
    /// not a literal match for the two characters `(` `)` — direct
    /// reproduction against a real Swift Testing target confirmed this
    /// alone is enough to make the previous, dot-only-escaped filter match
    /// **zero** tests, silently, exit code 0 included (P12-B Finding A/B).
    ///
    /// Swift Testing also filters at *runtime*, not in SwiftPM itself the
    /// way XCTest is, against `Test.ID.description` — which appends
    /// `/<file>:<line>:<column>` after the exact identifier `swift test
    /// list` reports, confirmed by direct reproduction against a throwaway
    /// probe package (`idprobeTests.idprobeTests/printsID()/…swift:6:6`).
    /// `list` itself never includes that suffix, so a bare `…$` anchor —
    /// correct for XCTest, which SwiftPM filters before that suffix ever
    /// enters the picture — cannot match a Swift Testing identifier's real
    /// runtime ID at all. `(?:/.*)?$` accepts that optional suffix without
    /// widening the match: `qualifiedName`'s own trailing `()` (or
    /// `(label:)` for a parameterised test) already means no *other*
    /// discovered identifier can share this literal prefix immediately
    /// followed by `/` or the end of the string, so this cannot pull in a
    /// second test the way a bare, unanchored prefix would.
    var swiftTestFilterArgument: String {
        let escapedTarget = NSRegularExpression.escapedPattern(for: target)
        let escapedQualifiedName = NSRegularExpression.escapedPattern(for: qualifiedName)
        return "^\(escapedTarget)\\.\(escapedQualifiedName)(?:/.*)?$"
    }

    /// Whether `swift test list` shaped this identifier the way it shapes
    /// every Swift Testing test: `qualifiedName` ending in the test
    /// function's own call parentheses (`Suite/method()`, or
    /// `Suite/method(label:)` for a parameterised one) — confirmed live in
    /// B0 reproduction against this package's own fixtures. An XCTest
    /// identifier's `qualifiedName` never does (`Class/method`, no trailing
    /// `()`). See `SwiftPackageMacOSAdapter.reliableExpectedCount(for:)` for
    /// why this specific, real distinction — not a guess — is what this
    /// adapter trusts before treating a narrowed selection's executed count
    /// as reliable evidence.
    var isSwiftTestingShaped: Bool { qualifiedName.hasSuffix(")") }
}

// MARK: - Project adapter

/// Pairs the host build and test halves.
public struct SwiftPackageMacOSProjectAdapter: ProjectAdapter {
    public let kind: ProjectKind = .swiftPackageMacOS
    public let build: any BuildAdapter
    public let test: any TestAdapter
    /// Populated from the same `SwiftPackageMacOSAdapter` instance
    /// `build`/`test` already share — zero `as?`, a compile-time-checked
    /// upcast. `batchTestable`/`schemataBatchTestable` are left at
    /// `ProjectAdapter`'s own `nil` default: `SwiftPackageMacOSAdapter`
    /// does not conform to `BatchTestable`/`SchemataBatchTestable` (no
    /// such extension exists in this file — confirmed by grep, and a real,
    /// load-bearing difference `ExecutionCapabilitiesDiagnosis
    /// .testBatchingItem`'s `is` checks already depend on), so no upcast is
    /// possible here — the compiler would refuse one that doesn't hold,
    /// itself a permanent, free check that a future `BatchTestable`
    /// conformance can't be added to the adapter body without this file
    /// being updated too.
    public let schemataBuild: (any SchemataBuildable)?
    public let schemataTest: (any SchemataTestable)?
    public let coverageMeasuring: (any CoverageMeasuring)?
    public let testSelecting: (any TestSelecting)?

    public init(configuration: Configuration, sandboxLayout: SandboxLayout? = nil) {
        let adapter = SwiftPackageMacOSAdapter(configuration: configuration, sandboxLayout: sandboxLayout)
        build = adapter
        test = adapter
        schemataBuild = adapter
        schemataTest = adapter
        coverageMeasuring = adapter
        testSelecting = adapter
    }
}
