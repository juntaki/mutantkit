import Foundation
import MutationExecution
import MutationModel

enum RunContextProbeError: Error, CustomStringConvertible {
    case gitUnavailable(String)
    case unprovableWorktreeContent(path: String, reason: String)
    /// At least one cache-identity-relevant `ToolchainProbe` subprocess
    /// (`swift --version`, `xcodebuild -version`, `xcrun --show-sdk-
    /// version`/`--show-sdk-build-version`) exited successfully but its
    /// output could not be proven fully captured — see
    /// `ToolchainProbeResult.identityEvidenceComplete`'s own doc comment.
    /// Routed through the identical fail-closed path as `gitUnavailable`,
    /// for the identical reason: a truncated toolchain probe can read as a
    /// plausible-but-wrong version string just as easily as truncated `git`
    /// output can read as a plausible-but-wrong worktree digest, and both
    /// are cache-identity inputs a resumed run trusts completely.
    case incompleteToolchainIdentity

    var description: String {
        switch self {
        case let .gitUnavailable(detail):
            """
            Could not fingerprint the project state (\(detail)). Checkpoint \
            resume needs git to prove nothing changed since a checkpoint was \
            written; without it, resuming would risk reusing a stale result, \
            so this run will not resume from any existing checkpoint.
            """
        case .incompleteToolchainIdentity:
            """
            Could not fingerprint the toolchain: at least one version probe \
            (swift/xcodebuild/xcrun) exited successfully but its output could \
            not be fully captured before the subprocess ended. Checkpoint \
            resume and the cross-run caches all key on this value; trusting \
            an unconfirmed capture here risks the identical false-cache-hit \
            shape the worktree digest guards against, so this run will not \
            resume from any existing checkpoint and uses no cross-run cache.
            """
        case let .unprovableWorktreeContent(path, reason):
            """
            Could not fingerprint '\(path)' (\(reason)). The project-state \
            digest must be a total function of the bytes of every file in \
            scope: a path whose content cannot be read is a path this run \
            cannot prove is unchanged, and hashing the rest anyway would let \
            "unreadable" and "absent" produce the same digest — a false cache \
            hit. This run therefore uses no cross-run cache and resumes from \
            no checkpoint; it recomputes everything instead.
            """
        }
    }
}

/// Fingerprints everything a checkpoint's cached result depends on, so a
/// resumed run can refuse to reuse an entry written against a different
/// source, test suite, project file, or toolchain.
///
/// Lives in the CLI, not `MutationPlanner` or `MutationExecution`, for the
/// same reason `GitDiff` does: the layers underneath stay subprocess-free
/// and testable against fixtures, and only the CLI actually knows this is a
/// git checkout.
enum RunContextProbe {
    /// Runs a subprocess and returns its result — the route every production
    /// call below uses by default. Injectable (mirroring `SimulatorPool`'s
    /// own `ProcessRunner` seam, for the identical reason) so a test can
    /// substitute a real `ProcessResult` with `outputComplete == false`
    /// without needing to reproduce that exact drain-timeout condition
    /// against a real `git` invocation on every machine and every run.
    typealias ProcessRunner = @Sendable (
        _ executable: String, _ arguments: [String], _ workingDirectory: URL, _ timeoutSeconds: Double
    ) async throws -> ProcessResult

    static let defaultProcessRunner: ProcessRunner = { executable, arguments, workingDirectory, timeoutSeconds in
        try await ProcessSupervisor.run(
            executable: executable, arguments: arguments, workingDirectory: workingDirectory, timeoutSeconds: timeoutSeconds
        )
    }

    /// The checkpoint fingerprint of `inputState` under this configuration,
    /// toolchain and work unit.
    ///
    /// `inputState` is the run's one `RunInputState`, computed once by the
    /// caller; the result-cache and coverage-cache digests hash the same
    /// value.
    static func compute(
        inputState: RunInputState,
        configuration: Configuration,
        toolchain: ToolchainFingerprint,
        workUnitID: String,
        executionVersion: Int = ExecutionImplementationVersion.current,
        toolchainCacheIdentityComplete: Bool = true
    ) throws -> RunContextFingerprint {
        // See `RunContextProbeError.incompleteToolchainIdentity` and
        // `ToolchainProbeResult.identityEvidenceComplete`'s own doc comments:
        // a toolchain identity whose probe output could not be confirmed
        // complete gets the same fail-closed treatment `worktreeContentState`
        // gives a `git` invocation whose output could not be.
        guard toolchainCacheIdentityComplete else {
            throw RunContextProbeError.incompleteToolchainIdentity
        }

        let components = try checkpointComponents(
            inputState: inputState, configuration: configuration, toolchain: toolchain,
            workUnitID: workUnitID, executionVersion: executionVersion
        )

        return RunContextFingerprint(value: ContentHash.of(components.joined(separator: "\u{1F}")))
    }

    /// The named parts the checkpoint fingerprint hashes, one `name=value`
    /// entry each. The fingerprint is their digest; a later run compares
    /// them part by part to say what changed (`CheckpointInputsRecord`).
    static func checkpointComponents(
        inputState: RunInputState,
        configuration: Configuration,
        toolchain: ToolchainFingerprint,
        workUnitID: String,
        executionVersion: Int = ExecutionImplementationVersion.current
    ) throws -> [String] {
        return [
            "workUnitID=\(workUnitID)",
            "configurationHash=\(try configuration.configurationHash)",
            "swiftVersion=\(toolchain.swiftVersion)",
            "swiftSyntaxVersion=\(toolchain.swiftSyntaxVersion)",
            "xcodeVersion=\(toolchain.xcodeVersion ?? "unknown")",
            "buildSDKIdentity=\(toolchain.buildSDKIdentity ?? "unknown")",
            "destinationRuntimeIdentity=\(toolchain.destinationRuntimeIdentity ?? "unknown")"
        ] + ProducerIdentity(release: toolchain, executionVersion: executionVersion).components
            + inputState.identityComponents
    }

    /// Which MutantKit implementation produced a persisted artifact: the one
    /// place the checkpoint and both cross-run caches get that from.
    ///
    /// `executionVersion` is `ExecutionImplementationVersion`. It is the only
    /// part that separates two development builds, whose release stamp is a
    /// placeholder. The verifier version is deliberately absent: stored
    /// observations are re-judged on every load.
    struct ProducerIdentity {
        /// The toolchain whose release stamp identifies the build, if the
        /// artifact depends on it.
        let release: ToolchainFingerprint?
        let executionVersion: Int

        var components: [String] {
            let stamp = release.map {
                ["toolVersion=\($0.toolVersion)", "toolCommitSHA=\($0.toolCommitSHA ?? "unknown")"]
            } ?? []
            return stamp + ["executionImplementationVersion=\(executionVersion)"]
        }
    }

    /// How much of the run's context a given cached artifact's identity
    /// actually depends on — both how much of the `Configuration`, and how
    /// precisely the tool's own implementation is identified. See
    /// `computeContextDigest`'s "Identity scope" section for why this is
    /// not one answer for both caches.
    enum IdentityScope {
        /// Everything (bar the worker counts, and `qualityGate`, which
        /// `configurationHash` zeroes itself). The conservative default: a
        /// setting added later is folded in without anyone having to
        /// remember to, and an input that turns out not to matter costs only
        /// a missed cache hit.
        case wholeConfiguration
        /// Only what a baseline's per-test coverage attribution is actually
        /// a function of — which is far less than the whole configuration,
        /// and provably so, because the measurement's own inputs are
        /// enumerable: `TestSelecting.measurePerTestCoverage` receives the
        /// baseline artifact, the sandbox, and a timeout, and the adapter it
        /// is called on is constructed from `project` and `tests`.
        ///
        /// Kept, therefore: `project` (which scheme/destination/derived data
        /// the tests run under), `tests` (which targets are enumerated and
        /// run at all), plus the worktree content digest and the toolchain
        /// components the caller folds in separately.
        ///
        /// Dropped, each for a stated reason rather than as a batch:
        /// - `operators`, `reports`, `qualityGate`: inputs to planning,
        ///   reporting and merge policy. The baseline is unmutated; none of
        ///   them is an input to what a test executes.
        /// - `sources`: narrows which files get *mutants*. The map records
        ///   what each test executed, over whatever the suite reaches; it is
        ///   not filtered by source scope, so narrowing `sources.include`
        ///   cannot remove an entry from it.
        /// - `execution`: `selectCoveringTests` gates whether the pass runs
        ///   at all, `strategy` decides which backend consumes the map, and
        ///   the rest (`workers`, `testBatchSize`, the re-test/confirm
        ///   flags, `incrementalBuild`, `simulatorPool`) govern how *mutants*
        ///   are built and run. A schemata run and an isolated run both
        ///   measure this against `buildBaseline`'s own unmutated artifact —
        ///   which is what `SchemataRunOrchestration` already relies on when
        ///   it hands one cache key to both backends within a single run.
        /// - `timeouts`: bounds each isolated test run. It cannot silently
        ///   shrink a map, because a test that times out is not partially
        ///   attributed — it lands in `PerTestCoverageMap.unattributedTests`
        ///   and is then run for every mutant regardless.
        ///
        /// Section-granular, which leaves one obligation: a *new field*
        /// added inside one of the dropped sections that does change what
        /// the baseline measures must bump
        /// `ExecutionImplementationVersion`.
        case coverageAttribution

        /// The producer this scope's artifact may be reused from.
        ///
        /// Verdict-bearing artifacts carry the release stamp as well. Coverage
        /// attribution does not: a commit that never touched the measurement
        /// would throw away a map that is expensive to measure.
        func producerIdentity(of toolchain: ToolchainFingerprint, executionVersion: Int) -> ProducerIdentity {
            switch self {
            case .wholeConfiguration:
                ProducerIdentity(release: toolchain, executionVersion: executionVersion)
            case .coverageAttribution:
                ProducerIdentity(release: nil, executionVersion: executionVersion)
            }
        }

        func narrow(_ configuration: inout Configuration) {
            switch self {
            case .wholeConfiguration:
                break
            case .coverageAttribution:
                configuration.sources = SourceSettings()
                configuration.operators = OperatorSettings()
                configuration.execution = ExecutionSettings()
                configuration.timeouts = TimeoutSettings()
                configuration.reports = []
            }
        }
    }

    /// A digest of everything a cached, per-mutation-independent artifact
    /// depends on — used for both `CoverageProfileCache` (baseline per-test
    /// coverage attribution) and `MutationResultCache` (a mutant's
    /// evaluated outcome).
    ///
    /// Same inputs as `compute(inputState:configuration:toolchain:workUnitID:)`
    /// except for `workUnitID`: both coverage attribution and a mutant's
    /// outcome are properties of the source tree, test suite, and toolchain,
    /// not of which mutations happen to be planned alongside them. Two
    /// different plans against the same tree share one digest and therefore
    /// reuse cached entries for anything they have in common; the same plan
    /// against a changed tree produces a different digest and recomputes
    /// from scratch.
    ///
    /// A purpose tag is folded in so the result cache and coverage cache —
    /// which share every other input but have different on-disk formats and
    /// different invalidation-worthy changes (e.g. a `PerTestCoverageMap`
    /// shape bump should not also invalidate every cached result) — maintain
    /// independent invalidation timelines under one shared computation.
    ///
    /// ## Why the version marker reads `v4`
    ///
    /// `v1` keyed on *commit identity* (`git rev-parse HEAD` plus
    /// `git diff HEAD`); `v2` moved to *content identity* — see
    /// `worktreeContentState`. `v3` additionally scopes out
    /// `execution.workers` (see below). `v4` (P4 cache-soundness gap fix)
    /// adds `toolchain.buildSDKIdentity`/`.destinationRuntimeIdentity` to
    /// the inputs below — every
    /// pre-existing entry on disk was written under a digest scheme whose
    /// inputs no longer match, so it misses cleanly and is recomputed. There
    /// is deliberately no migration: a cache entry is a claim about a
    /// context, and a context computed by a scheme this build no longer
    /// implements is a claim this build cannot check. Bumping the shared
    /// marker rather than each `purpose` tag is exact — the change is to the
    /// scheme both purposes share, not to what makes either one's payload
    /// trustworthy. Leaving `execution.workers`/`coverageWorkers` out of
    /// `configurationHash` only widens which entries are equal, so existing
    /// `v4` entries stay valid and need no bump.
    ///
    /// What the run's inputs are is versioned separately, inside
    /// `inputState` (`RunInputState.closureVersion`); the checkpoint
    /// fingerprint folds in the same components.
    ///
    /// ## Configuration scope
    ///
    /// `configurationScope` exists because the two purposes do not depend on
    /// the same configuration. A mutant's evaluated outcome can depend on
    /// nearly all of it, so `.wholeConfiguration` is the default and the
    /// conservative one — a setting added later is folded in automatically,
    /// and the cost of an input that turns out not to matter is only a
    /// missed hit. Baseline per-test coverage attribution genuinely depends
    /// on far less, and scoping it down is not a hit-rate nicety: measured
    /// on a real iOS project, the pass costs ~100 minutes, and keying it on
    /// the whole configuration meant that comparing `strategy: isolated`
    /// against `strategy: schemata`, or raising `budget.maxMutants` from 50
    /// to 150, re-measured all 100 minutes each time — while every one of
    /// those runs measured a provably identical map. See
    /// `ConfigurationScope.coverageAttribution` for what it keeps and the
    /// argument for each thing it drops.
    static func computeContextDigest(
        inputState: RunInputState,
        configuration: Configuration,
        toolchain: ToolchainFingerprint,
        purpose: String,
        identityScope: IdentityScope = .wholeConfiguration,
        executionVersion: Int = ExecutionImplementationVersion.current,
        toolchainCacheIdentityComplete: Bool = true
    ) throws -> String {
        // See `compute`'s identical guard, just above.
        guard toolchainCacheIdentityComplete else {
            throw RunContextProbeError.incompleteToolchainIdentity
        }

        // `execution.workers` and `execution.coverageWorkers` bound parallelism
        // only; `Configuration.configurationHash` leaves both out, so a cache
        // entry written under one worker count is served to any other.
        var scopedConfiguration = configuration
        identityScope.narrow(&scopedConfiguration)

        let components = [
            "\(purpose)=v4"
        ] + [
            "configurationHash=\(try scopedConfiguration.configurationHash)"
        ] + identityScope.producerIdentity(of: toolchain, executionVersion: executionVersion).components + [
            "swiftVersion=\(toolchain.swiftVersion)",
            "swiftSyntaxVersion=\(toolchain.swiftSyntaxVersion)",
            "xcodeVersion=\(toolchain.xcodeVersion ?? "unknown")",
            "buildSDKIdentity=\(toolchain.buildSDKIdentity ?? "unknown")",
            "destinationRuntimeIdentity=\(toolchain.destinationRuntimeIdentity ?? "unknown")"
        ] + inputState.identityComponents

        return ContentHash.of(components.joined(separator: "\u{1F}"))
    }

    /// A content fingerprint of the project worktree: the sorted list of
    /// `relativePath=contentIdentity` over every path git reports as present
    /// and non-ignored — tracked (`git ls-files`) plus untracked
    /// (`git status --porcelain`'s `??` entries) — minus tool-owned output.
    ///
    /// ## Content identity, not commit identity
    ///
    /// This deliberately does **not** fold in `git rev-parse HEAD`, and does
    /// not read `git diff HEAD` at all. The predecessor did both, and both
    /// were defects rather than safety margin:
    ///
    /// - `HEAD` is not an input to any verdict. `git commit --allow-empty`,
    ///   an amend, a rebase, a merge commit with an identical tree, or a
    ///   commit touching only `README.md` all moved the digest, so every
    ///   cached mutant verdict and the whole cached coverage profile missed.
    ///   Since a commit is the only thing CI ever does, both cross-run
    ///   caches could never survive into a CI run at all.
    /// - Worse, `HEAD` and the diff moved *together and opposite*: with a
    ///   file edited but uncommitted the digest was `(HEAD₀, diff=the edit)`;
    ///   committing that exact edit made it `(HEAD₁, diff=empty)` — a
    ///   different digest for a byte-identical worktree. "Developer runs
    ///   locally, commits, CI runs the commit" was a guaranteed 100% miss.
    ///
    /// Dropping `HEAD` is *sound*, not merely convenient, and the reason is
    /// mechanical: `WorkspaceManager.defaultExcludes` lists `.git`, so no
    /// mutant sandbox contains a git directory. No compiler, build script or
    /// test in a mutant run can observe the commit SHA, so no verdict can
    /// depend on it. The one dimension this digest is coarser in than its
    /// predecessor is a dimension the thing being cached provably cannot see.
    ///
    /// In every other dimension it is strictly *finer*: tracked-file content
    /// is now the SHA-256 of the worktree bytes, rather than being observed
    /// second-hand through rendered `git diff` text and the abbreviated blob
    /// hashes in its `index` lines.
    ///
    /// ## Scope
    ///
    /// This covers the project root. A sandbox also carries every local
    /// package outside the project that the build reads; those are hashed
    /// separately (`RunInputState.externalPackageInputs`), and every run
    /// identity folds in both. Each external root is hashed over exactly
    /// the entries its copy receives. The project root is hashed over its
    /// tracked and untracked, non-ignored files, which is not the whole of
    /// its copy: `WorkspaceManager` copies the project root minus
    /// `defaultExcludes` and does not consult `.gitignore`, so a git-ignored
    /// file outside those excludes (a root `.swiftpm/configuration` file
    /// ignored by the package template, say) reaches the sandbox without
    /// reaching this digest. Apart from such files, equal digests imply
    /// equal bytes for every file the build and the tests can reach.
    ///
    /// ## Untracked paths the sandbox copy omits
    ///
    /// An *untracked* path that `WorkspaceManager.defaultExcludes` omits from the copy (`.build`,
    /// `DerivedData`, `Pods`, `*.log`, …) is not hashed. The run's own SwiftPM calls (`package describe`,
    /// `dump-package`, `resolve`) create `.build/` in the project root, so in a project whose `.gitignore`
    /// does not name it, that directory is untracked, non-ignored, and used to enter the digest: the
    /// first run changed what the second run hashed, and both caches missed for good.
    ///
    /// Sound because: (1) the only manager a run builds (`LocalPackageLayout.workspaceManager`) passes no
    /// `excludes`, so `defaultExcludes` is the list in force, and `WorkspaceManager.copyOmits` is the very
    /// rule its walk applies; (2) a path the copy omits is not in any sandbox, so no build, test or
    /// verdict can read it; (3) only untracked paths are subtracted, so a tracked file below such a root
    /// still enters the digest (conservative; it also draws a warning). If a caller ever passes other
    /// excludes to the manager, this subtraction must follow it. `RunInputState` also folds in the sandbox
    /// input closure digest, taken over exactly what the copy walk carries, as an independent second layer.
    ///
    /// Tool-owned output (`.mutantkit/`, `.mutare/`) *is* stripped: the
    /// digest must not depend on its own output. A run creates its run lock,
    /// coverage cache, result cache and checkpoint *before* this digest is
    /// computed (they are the things the digest keys), so without this
    /// exclusion each run's lock filename and growing cache would land in the
    /// hash whenever the project's own `.gitignore` does not ignore them —
    /// changing the digest every run and silently defeating both caches.
    /// `.mutare/` is the prior tool name and is excluded for the same reason
    /// during any mixed-version transition.
    ///
    /// `excludingProjectRelativePaths` drops named files of the project root from the digest. Only a
    /// file whose meaning reaches every identity some other way may be named: the run's config file is
    /// folded in as the parsed `Configuration` (narrowed per identity scope), so its raw bytes, a
    /// comment or a key that does not apply to the identity, would only cost hit rate.
    static func worktreeContentState(
        in root: URL,
        excludingProjectRelativePaths excluded: Set<String> = [],
        processRunner: ProcessRunner = defaultProcessRunner
    ) async throws -> String {
        // Both listings are made repository-root-relative and resolved
        // against the repository root, not against `root`. `git ls-files`
        // reports paths relative to the working directory while
        // `git status --porcelain` always reports them relative to the
        // repository root, so without `--full-name` the two disagree the
        // moment the project root is a subdirectory of its repository —
        // and one of them would then be resolved against the wrong base.
        let toplevel = URL(fileURLWithPath: try await run(["rev-parse", "--show-toplevel"], in: root, processRunner: processRunner))

        // `-z` on both: NUL-separated output is not C-quoted, so a path with
        // a quote, a newline or a non-ASCII byte in it arrives verbatim
        // instead of arriving escaped and needing to be unescaped correctly
        // to be compared correctly.
        let tracked = try await runRaw(["ls-files", "--full-name", "-z"], in: root, processRunner: processRunner)
        let status = try await runRaw(["status", "--porcelain=v1", "--untracked-files=all", "-z"], in: root, processRunner: processRunner)
        // Mode-160000 index entries (submodule gitlinks): `<mode> <oid> <stage>\t<path>`.
        let staged = try await runRaw(["ls-files", "--full-name", "--stage", "-z"], in: root, processRunner: processRunner)
        var gitlinkOIDs: [String: String] = [:]
        for entry in staged.split(separator: "\0", omittingEmptySubsequences: true) where entry.hasPrefix("160000 ") {
            let parts = entry.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let fields = parts[0].split(separator: " ")
            if fields.count >= 2 { gitlinkOIDs[String(parts[1])] = String(fields[1]) }
        }

        var paths = Set<String>()
        var untrackedPaths = Set<String>()
        // A path in a merge conflict is listed once per stage; the set
        // collapses those, and the worktree file is hashed either way.
        for path in tracked.split(separator: "\0", omittingEmptySubsequences: true) {
            paths.insert(String(path))
        }
        for entry in status.split(separator: "\0", omittingEmptySubsequences: true) {
            // `XY <path>`: only untracked entries are collected here; every
            // tracked path, modified or not, already came from `ls-files`.
            guard entry.hasPrefix("?? ") else { continue }
            paths.insert(String(entry.dropFirst(3)))
            untrackedPaths.insert(String(entry.dropFirst(3)))
        }
        // A tracked path is never "untracked": `ls-files` wins.
        untrackedPaths.subtract(tracked.split(separator: "\0", omittingEmptySubsequences: true).map(String.init))

        let toolOwnedPrefix = projectRelativePrefix(of: root, within: toplevel)
        var entries: [String] = []
        entries.reserveCapacity(paths.count)
        var buildStatePaths: [String] = []
        for path in paths.sorted() where !isToolOwned(repositoryRelativePath: path, projectPrefix: toolOwnedPrefix)
            && !isExcluded(repositoryRelativePath: path, projectPrefix: toolOwnedPrefix, excluded: excluded) {
            if let projectRelative = projectRelativePath(path, projectPrefix: toolOwnedPrefix),
               WorkspaceManager.copyOmits(relativePath: projectRelative) {
                if untrackedPaths.contains(path) { continue }
                if buildStatePaths.count < 3, isBuildStatePath(projectRelative) { buildStatePaths.append(projectRelative) }
            }
            let identity = try contentIdentity(
                of: toplevel.appendingPathComponent(path), path: path, gitlinkOID: gitlinkOIDs[path]
            )
            entries.append("\(path)=\(identity)")
        }

        if !buildStatePaths.isEmpty {
            StderrDiagnostics.note(
                "Warning: build output is tracked by git and is part of the cache key "
                    + "(\(buildStatePaths.joined(separator: ", "))). It changes whenever you build, so the result and "
                    + "coverage caches will miss. Remove it from git and add it to .gitignore."
            )
        }
        return entries.joined(separator: "\u{1F}")
    }

    private static func projectRelativePath(_ path: String, projectPrefix: String?) -> String? {
        guard let projectPrefix else { return nil }
        if projectPrefix.isEmpty { return path }
        return path.hasPrefix(projectPrefix) ? String(path.dropFirst(projectPrefix.count)) : nil
    }

    private static func isBuildStatePath(_ path: String) -> Bool {
        path.split(separator: "/").contains { [".build", "DerivedData"].contains(String($0)) }
    }

    /// Where the project root sits inside its repository, as a
    /// `/`-terminated repository-relative prefix (empty when the two are the
    /// same directory, which is the ordinary case).
    ///
    /// `nil` means the project root could not be located inside the
    /// repository at all. Every path is then treated as *not* tool-owned,
    /// which is the conservative direction: an extra entry in the digest can
    /// only cost hit rate, whereas wrongly dropping one could hide a real
    /// change.
    private static func projectRelativePrefix(of root: URL, within toplevel: URL) -> String? {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let toplevelPath = toplevel.resolvingSymlinksInPath().standardizedFileURL.path
        if rootPath == toplevelPath { return "" }
        guard rootPath.hasPrefix(toplevelPath + "/") else { return nil }
        return String(rootPath.dropFirst(toplevelPath.count + 1)) + "/"
    }

    private static func isExcluded(repositoryRelativePath path: String, projectPrefix: String?, excluded: Set<String>) -> Bool {
        guard !excluded.isEmpty, let projectPrefix else { return false }
        guard projectPrefix.isEmpty || path.hasPrefix(projectPrefix) else { return false }
        return excluded.contains(String(path.dropFirst(projectPrefix.count)))
    }

    /// Tool-owned roots live under the *project* root, but git reports paths
    /// relative to the *repository* root. Re-relativize before asking, so
    /// that a project nested inside a larger repository still excludes its
    /// own `.mutantkit/` — without which every run's freshly-named lock and
    /// growing cache would enter the digest and defeat both caches.
    private static func isToolOwned(repositoryRelativePath path: String, projectPrefix: String?) -> Bool {
        guard let projectPrefix else { return false }
        guard projectPrefix.isEmpty else {
            guard path.hasPrefix(projectPrefix) else { return false }
            return isToolOwnedPath(String(path.dropFirst(projectPrefix.count)))
        }
        return isToolOwnedPath(path)
    }

    /// What this path contributes to the digest — a total function of the
    /// path's own bytes, or a thrown error.
    ///
    /// The throwing cases are the point. Skipping an entry that cannot be
    /// hashed would make "present but unreadable" and "not present at all"
    /// hash identically, which is a false cache hit — precisely the class of
    /// silent wrong answer this tool exists to rule out. So an unreadable
    /// file, a submodule gitlink (a separate repository whose contents this
    /// digest does not descend into), or any non-regular, non-symlink entry
    /// aborts the whole digest, and the caller degrades to running with no
    /// cross-run cache rather than with a cache it cannot vouch for.
    ///
    /// A symlink contributes its *link target text*, never the bytes it
    /// points at: the target may be outside the repository entirely, and it
    /// is the link itself that git tracks and that a sandbox copy reproduces.
    /// What a link leads to is covered by `SandboxInputClosure.digest(excludingProjectRelativePaths:)`.
    /// A tracked path confirmed deleted from the worktree contributes `absent`, which
    /// no readable file can collide with because every other branch returns
    /// either a `sha256:`-prefixed digest or a `symlink:` prefix.
    static func contentIdentity(of url: URL, path: String, gitlinkOID: String? = nil) throws -> String {
        let fileManager = FileManager.default
        // `attributesOfItem` does not follow symlinks, so a symlink is
        // classified as one rather than as whatever it resolves to.
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            var info = stat()
            if lstat(url.path, &info) != 0, errno == ENOENT || errno == ENOTDIR { return "absent" }
            throw RunContextProbeError.unprovableWorktreeContent(path: path, reason: "metadata could not be read")
        }
        switch attributes[.type] as? FileAttributeType {
        case .typeSymbolicLink:
            guard let target = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else {
                throw RunContextProbeError.unprovableWorktreeContent(
                    path: path, reason: "symlink target could not be read"
                )
            }
            return "symlink:" + ContentHash.of(target)
        case .typeRegular:
            guard let hash = try? ContentHash.ofFile(at: url) else {
                throw RunContextProbeError.unprovableWorktreeContent(
                    path: path, reason: "file could not be read"
                )
            }
            return hash
        case .typeDirectory:
            // A submodule: the recorded commit (gitlink OID) plus every byte the sandbox copy of the
            // subtree carries. The OID alone would miss an initialized submodule's dirty or untracked
            // files; the subtree alone would not tell an uninitialized checkout from an empty one.
            return "gitlink:\(gitlinkOID ?? "none"):" + (try subtreeIdentity(of: url, path: path))
        default:
            throw RunContextProbeError.unprovableWorktreeContent(
                path: path, reason: "not a regular file or symlink"
            )
        }
    }

    /// Digest of everything below a submodule directory that a sandbox copy carries (`.git` is excluded
    /// from sandboxes, so it is excluded here). Unreadable entries throw, as for any other path.
    static func subtreeIdentity(of directory: URL, path: String) throws -> String {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0 != ".git" }.sorted()
        } catch {
            throw RunContextProbeError.unprovableWorktreeContent(path: path, reason: "submodule directory could not be listed")
        }
        var entries: [String] = []
        for name in names {
            let childPath = path + "/" + name
            entries.append("\(name)=" + (try contentIdentity(of: directory.appendingPathComponent(name), path: childPath)))
        }
        return ContentHash.of(entries.joined(separator: "\u{1F}"))
    }

    /// Directories the tool itself writes under the project root. The digest
    /// folds in everything git can see, so any of these that are not covered
    /// by the project's own `.gitignore` must be dropped here, or the digest
    /// becomes a function of the tool's own output.
    private static let toolOwnedRoots = [".mutantkit", ".mutare"]

    /// True if `relativePath` — *project*-root-relative, which for a project
    /// nested inside a larger repository is not the same thing as the
    /// repository-root-relative path git reports; see `isToolOwned(
    /// repositoryRelativePath:projectPrefix:)` — lives under one of the
    /// tool-owned roots.
    static func isToolOwnedPath(_ relativePath: String) -> Bool {
        let path = unquotedGitPath(relativePath)
        for root in toolOwnedRoots {
            if path == root || path.hasPrefix(root + "/") { return true }
        }
        return false
    }

    /// Reverses the C-style quoting `git status --porcelain` applies to paths
    /// that contain bytes needing escaping (the raw entry may be wrapped in
    /// double quotes). Only the outer quotes are unwrapped here: the tool-owned
    /// roots and the paths we compare them against are ASCII, so no further
    /// unescaping is needed to make the prefix check exact.
    ///
    /// `worktreeContentState` no longer produces quoted paths — it reads
    /// `-z` (NUL-separated) output from both git commands, which is never
    /// quoted, precisely so an awkward path arrives verbatim. This is kept
    /// because `isToolOwnedPath` is a public-to-the-module predicate whose
    /// contract has always been "a path as git might spell it", and
    /// unwrapping an unquoted path is a no-op.
    private static func unquotedGitPath(_ entry: String) -> String {
        guard entry.hasPrefix("\""), entry.hasSuffix("\""), entry.count >= 2 else { return entry }
        return String(entry.dropFirst().dropLast())
    }

    /// `run` without the trailing-whitespace trim. `-z` output is
    /// NUL-separated and NUL is not whitespace, so trimming would be
    /// harmless — but a path may legitimately *end* in a space or a newline,
    /// and trimming the last record's trailing bytes would silently rename
    /// it. Splitting on NUL is the only framing this output has.
    private static func runRaw(_ arguments: [String], in root: URL, processRunner: ProcessRunner) async throws -> String {
        String(decoding: try await runBytes(arguments, in: root, processRunner: processRunner), as: UTF8.self)
    }

    private static func run(_ arguments: [String], in root: URL, processRunner: ProcessRunner) async throws -> String {
        String(decoding: try await runBytes(arguments, in: root, processRunner: processRunner), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func runBytes(_ arguments: [String], in root: URL, processRunner: ProcessRunner) async throws -> Data {
        let result: ProcessResult
        do {
            result = try await processRunner("/usr/bin/git", arguments, root, 60)
        } catch {
            throw RunContextProbeError.gitUnavailable("\(error)")
        }
        // Checked before `succeeded`, and just as fatal to trust when it exits
        // 0: an exit code proves nothing about the bytes behind it unless the
        // drain that captured them is known to have actually finished (see
        // `ProcessResult.outputComplete`'s own doc comment for the real CI
        // incident this closes — a non-zero `simctl` exit that reached its
        // caller with an empty detail string, immediately contradicted by an
        // identical, fully-captured failure on the very next call). A worktree
        // digest built from truncated `git` output could look complete and
        // still silently omit files, which is exactly the false-cache-hit
        // shape this probe exists to rule out — so incomplete output is
        // routed into the identical fail-closed path a failed subprocess
        // already uses, rather than trusted just because the exit succeeded.
        guard result.outputComplete else {
            throw RunContextProbeError.gitUnavailable(
                "git \(arguments.joined(separator: " ")) exited (status \(result.exitStatusDescription)) but its output could not be " +
                    "fully captured before the subprocess ended"
            )
        }
        guard result.succeeded else {
            throw RunContextProbeError.gitUnavailable(
                String(decoding: result.standardError, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return result.standardOutput
    }
}
