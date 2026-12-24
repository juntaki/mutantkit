import Foundation
@testable import MutationExecution
import MutationModel
import MutationPlanner
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// The schemata strategy reuses the cross-run result cache for the mutants it scores: a hit is not run, a chunk whose
/// mutants all hit is not built, and nothing the isolated fallback produced is stored under the schemata digest.
@Suite("Hybrid run: cross-run result cache")
struct HybridResultCacheTests {
    private let digest = "context-digest-a"

    @Test("A second run over the same tree serves every schemata mutant from the cache and builds no chunk")
    func warmRunSkipsEveryChunk() async throws {
        let fixture = try await CachedRun.make()
        let cold = try await fixture.run(digest: digest)
        let builds = fixture.adapter.buildCallCount
        #expect(builds == 2, "the cold run builds both chunks")

        let warm = try await fixture.run(digest: digest)
        #expect(fixture.adapter.buildCallCount == builds, "no chunk is built when every mutant of it hits")
        for point in fixture.bool {
            #expect(try #require(cold.results.first { $0.id == point.id }).origin == .fresh)
            #expect(try #require(warm.results.first { $0.id == point.id }).origin == .crossRunCache)
        }
        #expect(warm.results.count == fixture.plan.mutations.count)
        #expect(warm.integrity.passed)
    }

    @Test("Verdicts are identical with the cache cold, warm and absent")
    func verdictIdentity() async throws {
        let fixture = try await CachedRun.make()
        let uncached = try await fixture.run(digest: nil)
        let cold = try await fixture.run(digest: digest)
        let warm = try await fixture.run(digest: digest)
        #expect(CachedRun.verdicts(uncached) == CachedRun.verdicts(cold))
        #expect(CachedRun.verdicts(uncached) == CachedRun.verdicts(warm))
        #expect(CachedRun.verdicts(warm).count == fixture.plan.mutations.count)
    }

    @Test("A partial hit shrinks the chunk: only the missing mutant runs, and the chunk it was in is the only one built")
    func partialHitShrinksChunk() async throws {
        let fixture = try await CachedRun.make()
        _ = try await fixture.run(digest: digest)
        let builds = fixture.adapter.buildCallCount
        try fixture.removeCachedEntry(of: fixture.bool[0].id)

        let rerun = try await fixture.run(digest: digest)
        #expect(fixture.adapter.buildCallCount == builds + 1, "chunk 1 is all hits and skipped; chunk 0 builds for its one miss")
        let origins = Dictionary(uniqueKeysWithValues: fixture.bool.map { point in
            (point.id, rerun.results.first { $0.id == point.id }?.origin)
        })
        #expect(origins[fixture.bool[0].id] == .fresh)
        #expect(fixture.bool.dropFirst().allSatisfy { origins[$0.id] == .crossRunCache })
    }

    @Test("A different context digest misses every entry")
    func changedDigestMisses() async throws {
        let fixture = try await CachedRun.make()
        _ = try await fixture.run(digest: digest)
        let builds = fixture.adapter.buildCallCount
        let rerun = try await fixture.run(digest: "context-digest-b")
        #expect(fixture.adapter.buildCallCount == builds + 2)
        #expect(rerun.results.allSatisfy { $0.origin != .crossRunCache })
    }

    @Test("A run whose baseline fails reports no cache hits")
    func failedBaselineServesNothing() async throws {
        let fixture = try await CachedRun.make()
        _ = try await fixture.run(digest: digest)
        fixture.adapter.baselineResult = TestRunResult(
            status: .failed, summary: TestOutcomeSummary(total: 10, passed: 8, failed: 2, failingTests: [], durationSeconds: nil),
            command: CommandRecord(executable: "/usr/bin/true", arguments: [], workingDirectory: "/tmp"),
            resultArtifactPath: nil, diagnosis: "2 tests failed"
        )
        let report = try await fixture.run(digest: digest)
        #expect(!report.integrity.passed)
        #expect(report.results.allSatisfy { $0.origin != .crossRunCache })
    }

    @Test("Narrowing a program drops the hit entries, also from its per-lowerer programs, and nothing once none is left")
    func narrowedProgramKeepsOnlyMisses() async throws {
        let fixture = try await CachedRun.make()
        let ids = fixture.bool.map(\.id)
        let child = fixture.programs[0]
        let parent = SchemataProgram(
            chunkID: child.chunkID, sourceEmbeddingID: child.sourceEmbeddingID, loweredSources: child.loweredSources,
            entries: child.entries, perLowererPrograms: { [child] }
        )
        let narrowed = try #require(parent.withoutMutations([ids[0]]))
        #expect(narrowed.entries.map(\.mutationID) == [ids[1]])
        #expect(try narrowed.perLowererPrograms?().first?.entries.map(\.mutationID) == [ids[1]])
        #expect(parent.withoutMutations([ids[0], ids[1]]) == nil)
        #expect(parent.withoutMutations([])?.entries.count == 2)
    }

    @Test("Only schemata-scored mutants are stored: the isolated fallback's verdicts never enter the cache")
    func fallbackVerdictsAreNotStored() async throws {
        let fixture = try await CachedRun.make()
        _ = try await fixture.run(digest: digest)
        #expect(fixture.cachedEntryCount() == fixture.bool.count)
        let warm = try await fixture.run(digest: digest)
        let fallbackIDs = Set(fixture.plan.mutations.map(\.id)).subtracting(fixture.bool.map(\.id))
        #expect(warm.results.filter { fallbackIDs.contains($0.id) }.allSatisfy { $0.origin == .fresh })
    }
}

// MARK: - CachedRun

private struct CachedRun {
    let bool: [MutationPoint]
    let plan: MutationPlan
    let configuration: Configuration
    let root: URL
    let base: URL
    let adapter = FakeSchemataAdapter()
    let cache: MutationResultCache
    let programs: [SchemataProgram]
    let source: String
    let embeddingID: SHA256Digest

    private static let projectIdentity = "App.xcodeproj"
    private static let lowererID = "bool-literal"
    private static let lowererVersion = 1

    static func token(_ index: Int) -> SchemataSelectorToken { SchemataSelectorToken(namespace: UInt64(index + 1), localIndex: 1) }

    /// What a verdict is, with where it came from and how long it took left out.
    static func verdicts(_ report: RunReport) -> [String] {
        report.results.sorted { $0.id.rawValue < $1.id.rawValue }.map { "\($0.id.rawValue)=\($0.outcome)" }
    }

    static func make() async throws -> CachedRun {
        let base = TestTemp.root.appendingPathComponent("hybrid-cache-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("project")
        let source = """
        struct A {
            var a = true
            var b = false
            var c = true
            var d = false
            func f(_ x: Int, _ y: Int) -> Bool { x > y }
            func g(_ x: Int, _ y: Int) -> Bool { x < y }
        }

        """
        let file = root.appendingPathComponent("Sources/A.swift")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(source.utf8).write(to: file)
        let configuration = Configuration(execution: ExecutionSettings(workers: 1))
        let toolchain = ToolchainFingerprint(
            toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
        )
        let plan = try await MutationPlanner().makePlan(
            configuration: configuration, projectRoot: root, toolchain: toolchain, diffScope: nil
        )
        let bool = plan.mutations.filter { $0.operatorID == BoolLiteralInversionOperator.descriptor.id }
            .sorted { $0.utf8Range.start < $1.utf8Range.start }
        try #require(bool.count == 4)
        let cache = MutationResultCache(
            root: base.appendingPathComponent("result-cache"),
            policy: MutationVerdictVerifier.VerdictVerificationPolicy(configuration.execution)
        )
        return CachedRun(bool: bool, plan: plan, configuration: configuration, root: root, base: base, cache: cache, source: source)
    }

    private init(
        bool: [MutationPoint], plan: MutationPlan, configuration: Configuration, root: URL, base: URL,
        cache: MutationResultCache, source: String
    ) {
        (self.bool, self.plan, self.configuration, self.root, self.base) = (bool, plan, configuration, root, base)
        (self.cache, self.source) = (cache, source)
        embeddingID = SHA256Digest.of(Data(source.utf8))
        programs = Self.makePrograms(bool, source: source, embeddingID: embeddingID)
        for (index, point) in bool.enumerated() {
            adapter.scripts[Self.token(index)] = .init(
                compilationUnitID: CompilationUnitID.derive(
                    projectIdentity: Self.projectIdentity, target: "App", module: "App", sourcePath: point.file,
                    lowererID: Self.lowererID, lowererVersion: Self.lowererVersion
                ),
                sourceEmbeddingID: embeddingID, includeHit: true
            )
        }
    }

    /// Two chunks of two bool mutants each.
    private static func makePrograms(_ bool: [MutationPoint], source: String, embeddingID: SHA256Digest) -> [SchemataProgram] {
        let relativePath = bool[0].file
        return [0, 2].map { first in
            let chunkID = "chunk-\(first / 2)"
            let entries = (first ..< first + 2).map { index in
                SchemataPlanEntry(
                    mutationID: bool[index].id,
                    placement: .embedded(placements: [SchemataEmbeddedPlacement(
                        chunkID: chunkID, selectorToken: token(index), sourceEmbeddingID: embeddingID.rawValue,
                        lowererID: lowererID, lowererVersion: lowererVersion, projectIdentity: projectIdentity,
                        target: "App", module: "App", product: "App.app", expectedImages: []
                    )]),
                    conflictGroup: nil, projectIdentity: projectIdentity, target: "App", module: "App", product: "App.app"
                )
            }
            return SchemataProgram(
                chunkID: chunkID, sourceEmbeddingID: embeddingID.rawValue,
                loweredSources: [SchemataSourceFile(relativePath: relativePath, contents: source)], entries: entries
            )
        }
    }

    /// `digest: nil` runs without the cache, as `--no-resume` does.
    func run(digest: String?) async throws -> RunReport {
        let scratch = base.appendingPathComponent("scratch-\(UUID().uuidString)")
        let context = HybridExecutionEngine.Context(
            plan: plan, configuration: configuration, projectRoot: root, adapter: Adapter(fake: adapter), testAdapter: adapter,
            toolchain: ToolchainFingerprint(
                toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
            ),
            coverageCache: CoverageProfileCache(root: scratch.appendingPathComponent("coverage")), coverageCacheKey: nil,
            artifactsRoot: base.appendingPathComponent("artifacts"),
            resultCache: digest == nil ? nil : cache, resultCacheDigest: digest
        )
        let classification = HybridExecutionEngine.SchemataClassification(
            programs: programs, embeddedIDs: Set(bool.map(\.id)), sources: [bool[0].file: Data(source.utf8)],
            plannerFallbackReasons: [:]
        )
        let workspaces = try WorkspaceManager(projectRoot: root, scratchRoot: scratch)
        let schemataWorkspaces = try WorkspaceManager(projectRoot: root, scratchRoot: scratch.appendingPathComponent("schemata"))
        return try await HybridExecutionEngine.runHybrid(
            context: context, classification: classification, workspaces: workspaces,
            schemataWorkspaces: schemataWorkspaces, startedAt: Date()
        )
    }

    private var cacheFiles: [URL] {
        let directory = base.appendingPathComponent("result-cache")
        return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
    }

    func cachedEntryCount() -> Int { cacheFiles.count }

    /// Removes the one entry stored for `id`, leaving the others.
    func removeCachedEntry(of id: MutationID) throws {
        let needle = "\"\(id.rawValue)\""
        let matching = try cacheFiles.filter { String(decoding: try Data(contentsOf: $0), as: UTF8.self).contains(needle) }
        try #require(matching.count == 1)
        try FileManager.default.removeItem(at: matching[0])
    }
}

private struct Adapter: ProjectAdapter {
    let fake: FakeSchemataAdapter

    var kind: ProjectKind { .swiftPackageMacOS }
    var build: any BuildAdapter { StubBuild() }
    var test: any TestAdapter { fake }
    var schemataBuild: (any SchemataBuildable)? { fake }
    var schemataTest: (any SchemataTestable)? { fake }
}

/// Builds every mutant to a product that differs from the baseline's, so the fallback's tests really run.
private struct StubBuild: BuildAdapter {
    func diagnose() async throws -> BuildDiagnosis { BuildDiagnosis(items: []) }
    func buildBaseline(in workspace: URL) async throws -> BuildArtifact { artifact("baseline-hash", workspace) }
    func buildMutant(_ mutation: AppliedMutation, in workspace: URL) async throws -> BuildArtifact { artifact("mutant-hash", workspace) }

    private func artifact(_ hash: String, _ workspace: URL) -> BuildArtifact {
        BuildArtifact(
            productsDirectory: workspace, productHash: hash, xctestrunPath: nil,
            command: CommandRecord(executable: "/usr/bin/true", arguments: [], workingDirectory: workspace.path)
        )
    }
}
