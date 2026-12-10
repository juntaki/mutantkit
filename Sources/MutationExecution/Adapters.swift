import Foundation
import MutationModel
import SwiftFrontend

// MARK: - Build

/// The identity of a build product's executable code.
public struct ProductFingerprint: Hashable, Sendable {
    /// Digest over every image's identity and code.
    public let content: String
    /// Digest over the image identities alone. Two products whose inventories
    /// differ are not comparable: their `content` differs whatever the code did.
    public let inventory: String

    public init(content: String, inventory: String) {
        self.content = content
        self.inventory = inventory
    }
}

/// A built, testable product.
///
/// `productHash` is load-bearing: comparing a mutant's product against the
/// baseline's is what proves the mutation actually reached the binary. A build
/// adapter that cannot produce this hash cannot produce activation evidence, and
/// its mutants cannot be scored.
public struct BuildArtifact: Sendable {
    /// Root of the built products (a `.build` directory, or DerivedData's `Build/Products`).
    public let productsDirectory: URL
    /// Content hash over the test binaries. `nil` only when the adapter cannot
    /// identify them — which the integrity check will then treat as unproven.
    public let productHash: String?
    /// `ProductFingerprint.inventory` of the same hash.
    public let productInventory: String?
    /// `.xctestrun` path for `xcodebuild test-without-building`. Located, never guessed.
    public let xctestrunPath: URL?
    public let command: CommandRecord

    public init(
        productsDirectory: URL,
        productHash: String?,
        productInventory: String? = nil,
        xctestrunPath: URL?,
        command: CommandRecord
    ) {
        self.productsDirectory = productsDirectory
        self.productHash = productHash
        self.productInventory = productInventory
        self.xctestrunPath = xctestrunPath
        self.command = command
    }
}

/// One `doctor` check.
public struct DiagnosisItem: Codable, Sendable {
    public enum Status: String, Codable, Sendable {
        case ok
        case warning
        case failure
    }

    /// A stable, documented identifier for *what was checked* — independent
    /// of `status`/`detail`, which describe the outcome and vary run to run.
    /// Follows `QualityGateViolation.Kind`'s own convention (a `String` enum
    /// alongside a free-text `detail`) so `doctor --json` gives an agent the
    /// same thing `gate --json` already does: something to `switch` on
    /// instead of parsing prose. Two different checks that happen to render
    /// under the same display `name` (e.g. `ReadinessCheck`'s "Project" vs.
    /// `Diagnostics.projectKind`'s "Project kind", which `ReadinessCheck
    /// .deduplicated` collapses to one line) intentionally share a `code`
    /// too — the code names the fact being reported, not the source line
    /// that reported it.
    public enum Code: String, Codable, Sendable {
        case configurationInvalid
        case mutantkitVersion
        case swiftToolchain
        case xcodeToolchain
        case projectDetected
        case projectResolutionFailed
        case declaredPlatforms
        case productionProfileRecommended
        case scheme
        case destination
        case derivedData
        case trialBuild
        case trialBuildSkipped
        case xctestrunArtifact
        case testTargets
        case productHash
        case diskSpace
        case availableMemory
        case systemLoad
        case bootedSimulators
        /// `Configuration.execution.sharedModuleCache`'s own status --
        /// added by `DoctorCommand`'s module-cache diagnostic, kept a
        /// narrow, self-contained addition deliberately outside
        /// `ReadinessCheck.diagnose`'s shared item list (see that
        /// command's own doc comment for why).
        case sharedModuleCache
        case macOSVersionFloor
        case schemataExecutionSupport
        /// Whether the schemata runtime archive a schemata build links against can be
        /// found and trusted (bundled and digest/ABI-checked, or an explicit developer override).
        case schemataRuntime
        case perTestCoverageSupport
        case testBatchingSupport
    }

    public let name: String
    public let status: Status
    public let code: Code
    public let detail: String
    /// What the user should do about it. Populated for anything not `ok`.
    public let remedy: String?

    public init(name: String, status: Status, code: Code, detail: String, remedy: String? = nil) {
        self.name = name
        self.status = status
        self.code = code
        self.detail = detail
        self.remedy = remedy
    }
}

/// `doctor`'s fully-computed verdict — every check already run, `canProceed`
/// already decided — mirroring `QualityGateResult`'s own shape (`gate`'s
/// analogous decision-before-render result): a stored `schemaVersion` set
/// internally, never a caller-supplied init param, and `canProceed` stored
/// rather than left purely computed so `mutantkit doctor --json` exposes the
/// same verdict `DoctorCommand` itself branches its exit code on, the same
/// way `QualityGateResult.passed` does for `gate --json`.
public struct BuildDiagnosis: Codable, Sendable {
    public let schemaVersion: Int
    public let items: [DiagnosisItem]
    public let canProceed: Bool

    public init(items: [DiagnosisItem]) {
        schemaVersion = SchemaVersion.buildDiagnosis
        self.items = items
        canProceed = !items.contains { $0.status == .failure }
    }
}

/// Builds baselines and mutants.
///
/// Split from `TestAdapter` because the useful combinations differ per project
/// kind, and because forcing one type to do both is how a Swift package for iOS
/// ends up being built with `swift test` and failing to find UIKit.
public protocol BuildAdapter: Sendable {
    /// Checks the environment before any config is written. Backs `doctor`.
    func diagnose() async throws -> BuildDiagnosis
    func buildBaseline(in workspace: URL) async throws -> BuildArtifact
    func buildMutant(_ mutation: AppliedMutation, in workspace: URL) async throws -> BuildArtifact
}

/// A build adapter that can build a schemata chunk — every mutation in
/// `loweredSources` embedded into one shared build, rather than one
/// mutation rebuilt from scratch per mutant.
///
/// Conformance is optional, mirroring `CoverageMeasuring`/`BatchTestable`:
/// only an adapter whose project kind schemata mode actually supports
/// conforms, and `RunCommand` fails closed with a clear message when
/// `.schemata` execution is requested against one that does not, rather
/// than silently falling back to isolated mode.
public protocol SchemataBuildable: BuildAdapter {
    /// Writes every file in `loweredSources` into `workspace` (overwriting
    /// whatever plain, unmutated copy the sandbox already has at that
    /// relative path) and builds once, linked against
    /// `MutantKitSchemataRuntime` — see `SwiftPMLinkerInjector`. The
    /// resulting `BuildArtifact` is expected to serve every embedded
    /// mutation in the chunk, run one token at a time via
    /// `SchemataTestable.runSchemataToken`, not rebuilt per mutant.
    func buildSchemataChunk(loweredSources: [SchemataSourceFile], in workspace: URL) async throws -> BuildArtifact

    /// Builds the real, per-compilation-unit build receipt for everything
    /// `buildSchemataChunk` just produced — the build-time half of
    /// The end-to-end trust chain's proof chain (image identity and unit-to-image mapping). Every `unit` in `units` names
    /// its own real `BuildTargetIdentity` (the chunk planner's own
    /// project/target/module identity, never a name this method has to
    /// guess at); this method's job is only to prove which real built
    /// image that target's code actually ended up in, and extract that
    /// image's real `LC_UUID` — never to invent or assume the mapping.
    ///
    /// Fails closed (throws) for any unit whose target cannot be resolved
    /// to a provably unique built image — an ambiguous or absent mapping
    /// must never silently fall back to a placeholder identity.
    func resolveSchemataBuildReceipt(
        for units: [SchemataCompilationUnitTargetRequest],
        artifact: BuildArtifact,
        in workspace: URL,
        context: SchemataBuildReceiptContext
    ) async throws -> SchemataBuildReceipt
}

/// The identity fields `resolveSchemataBuildReceipt` stamps onto the
/// `SchemataBuildReceipt` it produces — bundled so the method itself stays
/// within SwiftLint's parameter-count threshold, the same discipline
/// `SchemataMutationRunner.EmbeddingContext` already uses.
public struct SchemataBuildReceiptContext: Sendable {
    public let planID: String
    public let workUnitID: String
    public let chunkID: String
    public let toolchainHash: SHA256Digest
    public let buildArgumentsHash: SHA256Digest

    public init(planID: String, workUnitID: String, chunkID: String, toolchainHash: SHA256Digest, buildArgumentsHash: SHA256Digest) {
        self.planID = planID
        self.workUnitID = workUnitID
        self.chunkID = chunkID
        self.toolchainHash = toolchainHash
        self.buildArgumentsHash = buildArgumentsHash
    }
}

/// One compilation unit's own real target identity, as already known by
/// the chunk planner that assigned it — never a display name a resolver
/// would otherwise have to guess at from a built artifact's filename.
public struct SchemataCompilationUnitTargetRequest: Sendable {
    public let compilationUnitID: CompilationUnitID
    public let sourceEmbeddingID: SHA256Digest
    public let buildTarget: BuildTargetIdentity

    public init(compilationUnitID: CompilationUnitID, sourceEmbeddingID: SHA256Digest, buildTarget: BuildTargetIdentity) {
        self.compilationUnitID = compilationUnitID
        self.sourceEmbeddingID = sourceEmbeddingID
        self.buildTarget = buildTarget
    }
}

// MARK: - Test

//
// TestRunStatus/TestRunResult/BuildFailureKind/BuildFailure moved to
// MutationModel/TestObservation.swift (the authoritative verdict pipeline) — the verifier
// needs to inspect them directly and cannot depend on this module.

public protocol TestAdapter: Sendable {
    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws
        -> TestRunResult

    func runMutant(
        _ point: MutationPoint,
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double
    ) async throws -> TestRunResult
}

/// An adapter whose confirmation retest (`Configuration.execution
/// .retestKilledMutants` — see `MutationConfirmationCoordinator.confirmKill`,
/// the one function every same-artifact confirmation retest, including the
/// inner retest inside `confirmTimeout`, ultimately runs through) cannot run
/// against a bare, products-only clone the way `runMutant` ordinarily does,
/// and needs its own project's stable, read-only root alongside it.
///
/// SwiftPM's `swift test --skip-build` is the reason this exists: unlike
/// Xcode's `.xctestrun`-based lookup — fully self-contained inside the flat
/// products clone `WorkspaceManager.cloneProducts` already produces, nothing
/// downstream of it ever looks outside that directory (see
/// `XcodeBuildDriver`'s own `productsDirectory(in:)`) — SwiftPM needs to resolve a
/// real package graph (`Package.swift`, plus the real target source
/// directories) to find which pre-built `.xctest` bundle a test target maps
/// to, even though it is never going to compile anything (`--skip-build`).
/// A bare products clone has neither, and fails before it runs a single
/// test.
///
///
/// Conformance is optional, mirroring `TestSelecting`/`BatchTestable`: an
/// adapter that does not conform is never asked for anything extra, and
/// `MutationConfirmationCoordinator.confirmKill` runs exactly as it always
/// has, retesting directly against the plain products clone
/// `WorkspaceManager.cloneProducts` produces.
public protocol PackageManifestConfirmationRetesting: TestAdapter {
    /// Retests `point`'s already-built products — found nested under
    /// `productsScratchRoot` in the exact `<triple>/<configuration>` shape
    /// SwiftPM's own `.build` uses (`WorkspaceManager
    /// .cloneProductsForConfirmation`'s own contract, the function every
    /// conforming caller is expected to have produced `productsScratchRoot`
    /// with) — as `packageRoot`'s own package.
    ///
    /// `packageRoot` is the tool's own stable, read-only original project
    /// copy (`MutationRunner`'s own `projectRoot`), never a per-mutant
    /// sandbox: mutations only ever rewrite specific source files' own
    /// *contents*, never `Package.swift` or a target's source directory
    /// layout, so the one project root is exactly as correct for confirming
    /// any mutant's retest as the sandbox that actually built it would be —
    /// and, unlike that sandbox, is guaranteed to still be exactly what it
    /// was when this mutant's own build happened, whenever this retest
    /// actually runs. A persistent, reused incremental-build sandbox is not
    /// that stable (see `Configuration.execution.incrementalBuild`): it can
    /// already be building a *different* mutant by the time a deferred
    /// confirmation retest for this one runs.
    func runConfirmationRetest(
        _ point: MutationPoint,
        packageRoot: URL,
        productsScratchRoot: URL,
        timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult

    /// Ensures `packageRoot`'s own package dependencies are already
    /// resolved — called once, by `RunCommand`, as an explicit, logged
    /// preflight step before any mutation testing begins, gated on
    /// `Configuration.execution.retestKilledMutants` (the only thing that
    /// can ever cause `runConfirmationRetest` to run at all).
    ///
    /// This exists because `runConfirmationRetest`'s own `swift test
    /// --skip-build --package-path <packageRoot> --scratch-path <clone>`
    /// is, for a project whose dependencies were never previously resolved
    /// anywhere (no committed `Package.resolved`, never built by the user
    /// before), SwiftPM's *first-ever* dependency resolution for that
    /// package — and first-ever resolution happens against
    /// `--package-path`, not `--scratch-path`. Nothing else in a normal
    /// MutantKit run resolves against `packageRoot` first: every baseline
    /// and mutant build runs inside its own `WorkspaceManager`-cloned
    /// sandbox (`swift build`'s working directory is the sandbox, never
    /// `packageRoot`), and `ProjectDetector`'s own `swift package
    /// dump-package` call during detection is manifest-only and never
    /// resolves dependencies. Left unresolved, `runConfirmationRetest`
    /// would be the run's only command ever targeting `packageRoot`
    /// itself — meaning a confirmation retest, potentially hours into a
    /// run, would be the first thing to ever write a fresh
    /// `Package.resolved` into the tool's own stable, read-only original
    /// project copy: a real, unexpected side effect on the user's live
    /// tree, and a deviation from `WorkspaceManager.populate`'s own stated
    /// contract that the original tree is only ever read. Resolving once,
    /// explicitly, up front — logged, so it is never a surprise — means
    /// that write (if the project needs it at all; a project with no
    /// dependencies, or one that already committed `Package.resolved`, is
    /// an immediate no-op) happens visibly, before any mutant's own
    /// timing/verdict is on the line, rather than silently inside a
    /// deferred confirmation retest.
    func resolveDependenciesForConfirmationRetest(packageRoot: URL, timeoutSeconds: Double) async throws
}

/// A `TestAdapter` that wraps another `TestAdapter` opaquely — stored as
/// `any TestAdapter` (an existential), not as a generic parameter — and
/// wants a caller doing optional-protocol dispatch (`value as? any
/// SomeProtocol`) on *it* to be able to see through to what it wraps.
///
/// This exists because Swift's `as?` on a value already boxed behind `any
/// TestAdapter` only ever consults that value's own concrete type's
/// declared conformances — never the conformances of whatever a wrapper
/// happens to store inside itself. `PrioritizingTestAdapter`, for example,
/// wraps `base: any TestAdapter` and is itself declared only `TestSelecting
/// & Sendable`; even when `base` genuinely conforms to
/// `PackageManifestConfirmationRetesting`, `prioritizingAdapter as? any
/// PackageManifestConfirmationRetesting` fails, because the cast never
/// looks inside `base`. Swift's conditional-conformance machinery cannot
/// fix this either — it forwards a conformance through a *generic*
/// parameter (`Wrapper<Base>: P where Base: P`), which requires the
/// wrapper to be generic over a concrete `Base` type; a wrapper that
/// stores its wrapped value as an existential (`any TestAdapter`), as
/// `PrioritizingTestAdapter` does, has no generic parameter for a
/// `where`-clause to constrain.
///
/// A wrapper that wants a protocol like `PackageManifestConfirmationRetesting`
/// to keep working through it should instead conform to this protocol and
/// expose the value it wraps, so a caller performing the optional-protocol
/// dispatch (`MutationConfirmationCoordinator.confirmKill`, in particular)
/// can unwrap and retry the cast against what is actually inside, rather
/// than silently and safely falling back to a degraded path. Recursive by
/// construction: a chain of wrappers unwraps one layer at a time until a
/// conforming adapter is found or the chain runs out.
public protocol TestAdapterWrapping: TestAdapter {
    var wrappedTestAdapter: any TestAdapter { get }
}

/// Resolves `adapter`'s `PackageManifestConfirmationRetesting` conformance,
/// unwrapping through any `TestAdapterWrapping` layers first
/// (`PrioritizingTestAdapter`, today's only wrapper — see that type's and
/// `TestAdapterWrapping`'s own doc comments for why a plain `adapter as?
/// any PackageManifestConfirmationRetesting` cannot do this by itself).
///
/// Shared by every call site that needs to know whether a confirmation
/// retest can use the manifest-aware path: `MutationConfirmationCoordinator
/// .confirmKill`, which dispatches to whatever this returns, and
/// `WorkspaceManager.cloneProductsForConfirmationRetest`, which decides the
/// confirmation sandbox's own shape (flat vs. nested) from the identical
/// question. Factored out here rather than duplicated or hung off either
/// type, so the two can never disagree about which test adapter a real
/// confirmation retest ends up using — disagreement either way is a real
/// bug, not just a style issue: a coordinator that unwraps against a
/// sandbox-shape decision that doesn't would point a manifest-aware retest
/// at a flat clone (fails outright, `swift test --scratch-path` cannot find
/// pre-built products there); the reverse would nest a clone that then
/// never actually gets used through the manifest-aware path, for no
/// benefit and a wasted clone.
///
/// `public`, not `internal`: `RunCommand` (a different module, `CLI`) needs
/// the identical answer too, to decide whether an early, explicit
/// dependency-resolution preflight applies before any mutation testing
/// begins — see `PackageManifestConfirmationRetesting
/// .resolveDependenciesForConfirmationRetest`'s own doc comment for why.
public func packageManifestConfirmationRetesting(for adapter: any TestAdapter) -> (any PackageManifestConfirmationRetesting)? {
    testAdapterCapability((any PackageManifestConfirmationRetesting).self, for: adapter)
}

/// Resolves `adapter`'s conformance to `P`, unwrapping through any
/// `TestAdapterWrapping` layer first — the generalized form of
/// `packageManifestConfirmationRetesting(for:)` above (now a one-line caller
/// of this). Kept as its own named function too: call sites that only need
/// that one capability, and existing doc comments/call sites that name it,
/// stay unchanged.
///
/// Recursive by construction, identically to
/// `packageManifestConfirmationRetesting(for:)`'s own original body: a chain
/// of wrappers unwraps one layer at a time until a conforming adapter is
/// found or the chain runs out. See `TestAdapterWrapping`'s doc comment for
/// why a plain `adapter as? P` cannot do this by itself when `adapter` is a
/// wrapper storing its wrapped value as an existential.
public func testAdapterCapability<P>(_ type: P.Type, for adapter: any TestAdapter) -> P? {
    if let direct = adapter as? P { return direct }
    if let wrapping = adapter as? any TestAdapterWrapping {
        return testAdapterCapability(type, for: wrapping.wrappedTestAdapter)
    }
    return nil
}

/// A test adapter that can run an already-built schemata chunk once per
/// requested selector token, without rebuilding.
///
/// `environment` carries the schemata protocol's own env vars
/// (`SchemataEvidenceCollector.tokenEnvironmentVariable` and friends) —
/// the caller is responsible for choosing a fresh `runNonce` per call and
/// collecting evidence afterward via `SchemataEvidenceCollector`; this
/// method's only job is to run the already-built product with those
/// variables set and report the test outcome, exactly like `runMutant`
/// does for isolated mode, just without a build in between calls.
public protocol SchemataTestable: TestAdapter {
    /// - Parameter selectedTests: the same convention `TestSelecting
    ///   .runMutant` establishes: `nil` and an empty set both mean "no
    ///   narrowing, run the full configured test list" — an adapter must
    ///   never turn an empty selection into a filter that runs nothing.
    ///   Populated by the caller from a `PerTestCoverageMap` lookup when
    ///   `execution.selectCoveringTests` is enabled and the adapter also
    ///   conforms to `TestSelecting`; `nil` otherwise, which reproduces the
    ///   exact unrestricted behaviour schemata mode always had before this
    ///   parameter existed.
    func runSchemataToken(
        _ artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        environment: [String: String],
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult
}

/// A `SchemataTestable` whose `runSchemataToken` gives the same result in a byte-for-byte (copy-on-write) clone of
/// the built chunk workspace as in the workspace itself, so one chunk build can serve several concurrent test
/// runs, each in its own clone (`SchemataMutationRunner`'s entry lanes). Nothing a run needs may be located through
/// an absolute path into the original workspace (`BuildArtifact` fields included); a run writes only below the
/// `workspace` it is given. SwiftPM satisfies this (`swift test --skip-build` and the direct test-bundle launch
/// read the package and `.build` relative to the workspace); an `.xctestrun`-based Xcode run does not yet
/// (simulator lease and `__TESTROOT__` handling), so it does not conform and its chunks keep running one entry at
/// a time.
public protocol SchemataClonedWorkspaceTestable: SchemataTestable {
    /// Whether this configuration may run in clones. A conforming adapter can still say no.
    var runsSchemataTokensInClonedWorkspaces: Bool { get }
}

/// One already-built schemata token's slot in a batched test run — the
/// schemata counterpart to `BatchMutantItem`. No `artifact` field: unlike
/// isolated mode, every token in a schemata chunk shares the *same* build
/// (the chunk's own), so the batch as a whole carries one artifact, not
/// one per item.
public struct SchemataBatchTokenItem: Sendable {
    public let mutationID: MutationID
    /// This token's own `EnvironmentVariables` (token/runID/transcript
    /// path — `SchemataEvidenceCollector`'s own env vars), merged into its
    /// `TestConfigurations` entry so each configuration in the shared
    /// batch activates and reports evidence for a different mutation
    /// despite all sharing one binary.
    public let environment: [String: String]
    /// Same meaning and same fallback as `SchemataTestable.runSchemataToken`'s:
    /// `nil` or empty runs the full configured test list. Unlike isolated's
    /// `BatchMutantItem`, an item with `nil`/empty `selectedTests` is never
    /// handed to `runSchemataTokenBatch` at all — see that method's own doc
    /// comment for why an unnarrowed configuration cannot share a batch.
    public let selectedTests: Set<TestIdentifier>?

    public init(mutationID: MutationID, environment: [String: String], selectedTests: Set<TestIdentifier>?) {
        self.mutationID = mutationID
        self.environment = environment
        self.selectedTests = selectedTests
    }
}

/// An adapter that can test several already-built schemata tokens — all
/// sharing one chunk build — in a single process instead of one process
/// per token. The schemata counterpart to `BatchTestable`; see that
/// protocol's own doc comment for what "batched" empirically costs and
/// recovers from (confirmed there for isolated mode's own per-mutant
/// artifacts; schemata batching reuses the identical `.xctestrun`
/// `TestConfigurations` mechanism, just against one shared artifact
/// instead of several separate ones).
///
/// Conformance is optional, the same shape as `BatchTestable`: an adapter
/// that does not conform simply never gets asked, and every token runs the
/// unbatched way via `SchemataTestable.runSchemataToken`.
public protocol SchemataBatchTestable: SchemataTestable {
    /// Tests every item in one process, against the one already-built
    /// chunk `artifact`. Returns exactly one result per item's
    /// `mutationID` — a batch-level failure reports that item
    /// `.infrastructureFailure` rather than omitting it, the same
    /// never-drop-a-handed-in-item contract `BatchTestable.runBatch`
    /// makes. Every item's `selectedTests` must be non-`nil` and
    /// non-empty (the caller's responsibility, not this method's to
    /// enforce) — an unnarrowed configuration cannot be told apart from
    /// its batch-mates afterward, the identical reason `runBatch` never
    /// batches an unnarrowed `BatchMutantItem` either.
    ///
    /// - Parameter nativeTimeoutAllowanceSeconds: same meaning as
    ///   `BatchTestable.runBatch`'s parameter of the same name — when
    ///   non-`nil`, enables XCTest's own per-test execution-time allowance
    ///   for every configuration in the batch, so one hanging token cannot
    ///   hold the whole batch's outer, aggregate `timeoutSeconds` hostage.
    ///   `nil` (the default, via the protocol-extension overload below) is a
    ///   complete no-op.
    func runSchemataTokenBatch(
        _ artifact: BuildArtifact,
        in workspace: URL,
        items: [SchemataBatchTokenItem],
        timeoutSeconds: Double,
        nativeTimeoutAllowanceSeconds: Double?
    ) async -> [MutationID: TestRunResult]
}

public extension SchemataBatchTestable {
    func runSchemataTokenBatch(
        _ artifact: BuildArtifact,
        in workspace: URL,
        items: [SchemataBatchTokenItem],
        timeoutSeconds: Double
    ) async -> [MutationID: TestRunResult] {
        await runSchemataTokenBatch(
            artifact, in: workspace, items: items, timeoutSeconds: timeoutSeconds, nativeTimeoutAllowanceSeconds: nil
        )
    }
}

/// An adapter that can measure line coverage on the baseline run.
///
/// Conformance is optional: an adapter that cannot produce a coverage map (a
/// host without `llvm-cov`, an xcodebuild setup whose result bundle cannot be
/// parsed) simply does not conform, and the runner treats the run as
/// coverage-blind — every mutant is built and tested. That is the safe
/// fallback: a missing map never turns into a `noCoverage` verdict, because a
/// `noCoverage` claim the data cannot back is the exact laundering this tool
/// exists to prevent.
public protocol CoverageMeasuring: TestAdapter {
    /// Reads the coverage map produced by the most recent `runBaseline` in
    /// `workspace`, normalised against `projectRoot`.
    ///
    /// Called once per execution, after the baseline has passed. `nil` means
    /// "no coverage information", which the runner treats as if the protocol
    /// were not conformed to at all: no mutant is classified `.noCoverage` on
    /// the basis of missing data.
    func readCoverage(in workspace: URL, projectRoot: URL) async -> CoverageMap?

    /// Whether `readCoverage` still answers for the whole baseline after a per-test coverage pass ran in the
    /// same workspace. An adapter whose per-test runs write into the output `readCoverage` reads (SwiftPM's
    /// shared codecov directory) answers `false`: what it would read is the last unit's measurement.
    var readCoverageSurvivesPerTestPass: Bool { get }
}

public extension CoverageMeasuring {
    var readCoverageSurvivesPerTestPass: Bool { true }
}

/// An adapter that can attribute baseline coverage to individual tests, and
/// run a mutant against only the tests that cover it.
///
/// Conformance is optional, the same shape as `CoverageMeasuring`: an
/// adapter that cannot (or was not asked to) produce this attribution simply
/// does not conform, and every mutant runs the full configured test list —
/// the safe, unrestricted default. `runMutant(...selectedTests:)` mirrors
/// that same fallback at the call level: `nil` means "no narrowing", and a
/// caller with an attribution that turned out empty must pass `nil` rather
/// than an empty set, because an empty `-only-testing:` selection runs
/// nothing and a run that tests nothing must never be mistaken for one that
/// passed.
public protocol TestSelecting: TestAdapter {
    /// Runs every test individually against `artifact` — already built for
    /// the baseline, not rebuilt — with coverage enabled, and returns the
    /// resulting per-test attribution.
    ///
    /// Called once per execution, after the baseline has passed, from
    /// inside the same sandbox `runBaseline` used. `nil` means no
    /// attribution could be produced (as `CoverageMeasuring.readCoverage`
    /// does), which the runner treats as if this protocol were not
    /// conformed to at all.
    ///
    /// - Parameter scope: the repository-relative files the run mutates, or `nil` for the whole
    ///   package. Only these files are ever asked about the returned map (a mutant's selection is
    ///   `testsCovering(file:line:)` of its own file), so an adapter may measure them alone, and
    ///   must attribute them exactly as a whole-package pass would: for every line of a scope
    ///   file, the same covering tests. Coverage of other files may be absent from the result.
    ///   An adapter that cannot scope ignores it and measures everything.
    /// - Parameter baselineTestDurations: what each test took in the baseline run (`classname/name` ->
    ///   seconds), when it recorded them. Only a hint for the order units are dispatched in; it never
    ///   changes what is measured, and an adapter that does not dispatch concurrently ignores it.
    func measurePerTestCoverage(
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        scope: Set<String>?, baselineTestDurations: [String: Double]?
    ) async -> PerTestCoverageMap?

    /// `TestAdapter.runMutant`, parameterised by which tests to run.
    /// `selectedTests == nil` must behave identically to the unparameterised
    /// `runMutant` — every configured test target, unrestricted.
    func runMutant(
        _ point: MutationPoint,
        artifact: BuildArtifact,
        in workspace: URL,
        timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult
}

/// One already-built mutant's slot in a batched test run.
///
/// The build already happened — `artifact` is whatever `BuildAdapter`
/// produced, exactly as it would be for an unbatched `runMutant` — this
/// only asks for it to be *tested* together with others in one process
/// instead of alone in its own.
public struct BatchMutantItem: Sendable {
    public let id: MutationID
    public let artifact: BuildArtifact
    /// Same meaning and same fallback as `TestSelecting`'s: `nil` or empty
    /// runs the full configured test list, never nothing.
    public let selectedTests: Set<TestIdentifier>?

    public init(id: MutationID, artifact: BuildArtifact, selectedTests: Set<TestIdentifier>?) {
        self.id = id
        self.artifact = artifact
        self.selectedTests = selectedTests
    }
}

/// An adapter that can test several already-built mutants in a single
/// process instead of one process per mutant.
///
/// Conformance is optional, the same shape as `CoverageMeasuring` and
/// `TestSelecting`: an adapter that does not conform simply never gets
/// asked, and every mutant is tested the unbatched way. Confirmed on a real
/// project that `xcodebuild test-without-building` accepts an `.xctestrun`
/// naming several `TestConfigurations` and pays its fixed per-invocation
/// cost (device install/launch, tens of seconds) once for the whole batch
/// rather than once per mutant — and that it recovers on its own from a
/// configuration whose test process crashes, continuing to the rest of the
/// batch rather than losing it.
public protocol BatchTestable: TestAdapter {
    /// Tests every item in one process. Returns exactly one result per
    /// item's `id` — a batch-level failure (the process itself could not
    /// run, or a specific configuration's result went missing from the
    /// bundle even though others in the same batch succeeded) reports that
    /// item `.infrastructureFailure` rather than omitting it: every mutant
    /// handed in must come back out, proven or not.
    ///
    /// - Parameter nativeTimeoutAllowanceSeconds: When non-`nil`, enables
    ///   XCTest's own per-test execution-time allowance
    ///   (`-test-timeouts-enabled`) at this value for every configuration in
    ///   the batch — confirmed to cut a single hanging configuration off
    ///   without killing the shared `xcodebuild` invocation or losing its
    ///   siblings' results. This is *containment*, layered underneath —
    ///   never a replacement for — `timeoutSeconds`, which remains the
    ///   outer, aggregate fail-safe for the whole invocation exactly as
    ///   before. `nil` (the default) is a complete no-op: every caller that
    ///   does not pass it gets today's behavior unchanged.
    func runBatch(
        _ items: [BatchMutantItem],
        in workspace: URL,
        timeoutSeconds: Double,
        nativeTimeoutAllowanceSeconds: Double?
    ) async -> [MutationID: TestRunResult]
}

public extension BatchTestable {
    func runBatch(
        _ items: [BatchMutantItem],
        in workspace: URL,
        timeoutSeconds: Double
    ) async -> [MutationID: TestRunResult] {
        await runBatch(items, in: workspace, timeoutSeconds: timeoutSeconds, nativeTimeoutAllowanceSeconds: nil)
    }
}

/// A build+test pair for one project kind, chosen by detection or configuration.
public protocol ProjectAdapter: Sendable {
    var kind: ProjectKind { get }
    var build: any BuildAdapter { get }
    var test: any TestAdapter { get }

    /// The following six properties surface `build`/`test`'s own optional
    /// capability-protocol conformances as facts resolved once, at
    /// construction, from a concrete adapter type's compile-time-known
    /// conformance — never a runtime `as?`/`is` cast at the call site. `nil`
    /// for every adapter that does not conform to the capability in
    /// question (mirroring `prepareSimulatorForRun()`'s own existing
    /// defaulted-no-op pattern below).
    var schemataBuild: (any SchemataBuildable)? { get }
    var schemataTest: (any SchemataTestable)? { get }
    var coverageMeasuring: (any CoverageMeasuring)? { get }
    var testSelecting: (any TestSelecting)? { get }
    var batchTestable: (any BatchTestable)? { get }
    var schemataBatchTestable: (any SchemataBatchTestable)? { get }

    /// Boots and verifies readiness of whatever simulator this run's tests
    /// will execute on, if any. Called once at run start; a no-op
    /// `.notApplicable` for adapters whose destination is not a simulator.
    /// The returned record records whether the device was warm, cold, or
    /// failed readiness, so a run can log it, persist it to the
    /// `RunManifest`, and fail closed on a device that did not verify.
    func prepareSimulatorForRun() async -> SimulatorPreparationRecord
}

public extension ProjectAdapter {
    var schemataBuild: (any SchemataBuildable)? { nil }
    var schemataTest: (any SchemataTestable)? { nil }
    var coverageMeasuring: (any CoverageMeasuring)? { nil }
    var testSelecting: (any TestSelecting)? { nil }
    var batchTestable: (any BatchTestable)? { nil }
    var schemataBatchTestable: (any SchemataBatchTestable)? { nil }

    func prepareSimulatorForRun() async -> SimulatorPreparationRecord {
        SimulatorPreparationRecord(outcome: .notApplicable)
    }
}
