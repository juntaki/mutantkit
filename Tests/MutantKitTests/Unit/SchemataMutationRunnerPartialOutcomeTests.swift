import Foundation
@testable import MutationExecution
import MutationModel
import MutationPlanner
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// A cancelled schemata run returns what settled before the cancel (`Outcome.interrupted`), and nothing a
/// termination could have touched; an abort still outranks it.
@Suite("SchemataMutationRunner: partial outcome on cancel")
struct SchemataMutationRunnerPartialOutcomeTests: SchemataBatchingTestHarness {
    private static let source = """
    func flagA() -> Bool { true }
    func flagB() -> Bool { true }
    func flagC() -> Bool { true }
    func flagD() -> Bool { true }

    """
    private static let relativePath = "Widget.swift"
    private static let projectIdentity = "App.xcodeproj"
    private static let lowererID = "bool-literal"
    private static let lowererVersion = 1
    private static let sourceEmbeddingID = SHA256Digest.of(Data(source.utf8))

    /// One placement of a mutation: `point` is an index into the four discovered points, `namespace` its token.
    private struct Spec {
        let point: Int
        let target: String
        let namespace: UInt64
        var behaviors: [FakeSchemataAdapter.Behavior] = [.passed(includeHit: true)]
    }

    private final class RunTaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<SchemataMutationRunner.Outcome, Error>?
        func set(_ task: Task<SchemataMutationRunner.Outcome, Error>) { lock.withLock { self.task = task } }
        func cancel() { lock.withLock { task }?.cancel() }
    }

    private struct Fixture {
        let points: [MutationPoint]
        let programs: [SchemataProgram]
        let adapter = FakeSchemataAdapter()
        let archive: EvidenceArchiveWriter
        let plan: MutationPlan
        let box = RunTaskBox()
        let maxVerifiedTimeoutsPerChunk: Int

        func id(_ point: Int) -> MutationID { points[point].id }
        func token(_ namespace: UInt64) -> SchemataSelectorToken { SchemataSelectorToken(namespace: namespace, localIndex: 1) }
    }

    private func makePlan() async throws -> MutationPlan {
        let root = TestTemp.root.appendingPathComponent("mutantkit-partial-plan-\(UUID().uuidString)")
        let url = root.appendingPathComponent("Sources/A.swift")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("struct A { var a = true }".utf8).write(to: url)
        return try await MutationPlanner().makePlan(
            configuration: Configuration(), projectRoot: root,
            toolchain: ToolchainFingerprint(
                toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
            ),
            diffScope: nil
        )
    }

    /// `chunks[i]` is chunk i's entries, run one chunk at a time, one entry at a time.
    private func fixture(_ chunks: [[Spec]], maxVerifiedTimeoutsPerChunk: Int = 3) async throws -> Fixture {
        let discovered = try CoreOperatorExpansionTestSupport.discover(
            Self.source, operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: Self.relativePath
        )
        let points = discovered.sorted { $0.utf8Range.start < $1.utf8Range.start }
        let plan = try await makePlan()
        let archive = EvidenceArchiveWriter(
            evidenceRoot: TestTemp.root.appendingPathComponent("mutantkit-partial-evidence-\(UUID().uuidString)"),
            plan: plan, policy: Self.confirmsTimeoutsOnly
        )
        let fixture = Fixture(
            points: points,
            programs: chunks.enumerated().map { index, specs in
                SchemataProgram(
                    chunkID: "chunk-\(index)", sourceEmbeddingID: Self.sourceEmbeddingID.rawValue,
                    loweredSources: [SchemataSourceFile(relativePath: Self.relativePath, contents: Self.source)],
                    entries: specs.map { spec in
                        SchemataPlanEntry(
                            mutationID: points[spec.point].id,
                            placement: .embedded(placements: [SchemataEmbeddedPlacement(
                                chunkID: "chunk-\(index)", selectorToken: SchemataSelectorToken(namespace: spec.namespace, localIndex: 1),
                                sourceEmbeddingID: Self.sourceEmbeddingID.rawValue, lowererID: Self.lowererID,
                                lowererVersion: Self.lowererVersion, projectIdentity: Self.projectIdentity, target: spec.target,
                                module: spec.target, product: "\(spec.target).app", expectedImages: []
                            )]),
                            conflictGroup: nil, projectIdentity: Self.projectIdentity, target: spec.target, module: spec.target,
                            product: "\(spec.target).app"
                        )
                    }
                )
            },
            archive: archive, plan: plan, maxVerifiedTimeoutsPerChunk: maxVerifiedTimeoutsPerChunk
        )
        for specs in chunks {
            for spec in specs {
                fixture.adapter.scripts[fixture.token(spec.namespace)] = .init(
                    compilationUnitID: CompilationUnitID.derive(
                        projectIdentity: Self.projectIdentity, target: spec.target, module: spec.target,
                        sourcePath: points[spec.point].file, lowererID: Self.lowererID, lowererVersion: Self.lowererVersion
                    ),
                    sourceEmbeddingID: Self.sourceEmbeddingID, behaviors: spec.behaviors
                )
            }
        }
        return fixture
    }

    private func runner(_ f: Fixture) throws -> SchemataMutationRunner {
        SchemataMutationRunner(
            planID: f.plan.planID, workUnitID: f.plan.workUnitID, programs: f.programs,
            points: Dictionary(uniqueKeysWithValues: f.points.map { ($0.id, $0) }),
            originalSources: [Self.relativePath: Data(Self.source.utf8)], build: f.adapter, test: f.adapter,
            workspaces: try WorkspaceManager(
                projectRoot: Self.makeTempDir(prefix: "mutantkit-partial-project"),
                scratchRoot: Self.makeTempDir(prefix: "mutantkit-partial-scratch")
            ),
            timeouts: TimeoutSettings(baselineSeconds: 30), toolchainHash: "toolchain", buildArgumentsHash: "args",
            policy: Self.confirmsTimeoutsOnly, maxVerifiedTimeoutsPerChunk: f.maxVerifiedTimeoutsPerChunk, workers: 1,
            evidenceArchive: f.archive
        )
    }

    /// Runs the fixture, cancelling the run task as the run of `cancelAt` starts (never when `nil`).
    private func run(_ f: Fixture, cancelAt namespace: UInt64?) async throws -> SchemataMutationRunner.Outcome {
        if let namespace { f.adapter.beforeNextRun[f.token(namespace)] = { f.box.cancel() } }
        let runner = try runner(f)
        let task = Task { try await runner.run() }
        f.box.set(task)
        return try await task.value
    }

    private func ids(_ outcome: SchemataMutationRunner.Outcome) -> Set<MutationID> { Set(outcome.results.map(\.id)) }

    @Test("a chunk cancelled mid-way keeps the entries settled before the cancel, as a full run scores them")
    func settledEntriesSurviveACancel() async throws {
        let specs = (0 ..< 4).map { Spec(point: $0, target: "TA", namespace: UInt64($0 + 1)) }
        let cancelled = try await fixture([specs])
        let outcome = try await run(cancelled, cancelAt: 4)

        #expect(outcome.interrupted)
        #expect(ids(outcome) == Set((0 ..< 3).map(cancelled.id)))
        #expect(outcome.isolatedFallbacks.isEmpty)

        let full = try await run(try await fixture([specs]), cancelAt: nil)
        #expect(!full.interrupted)
        for result in outcome.results {
            let twin = try #require(full.results.first { $0.id == result.id })
            #expect(twin.outcome == result.outcome)
        }
        for verdict in outcome.multiTargetVerdicts {
            let twin = try #require(full.multiTargetVerdicts.first { $0.mutationRef == verdict.mutationRef })
            #expect(twin.perTarget.map(\.targetIdentity) == verdict.perTarget.map(\.targetIdentity))
            #expect(twin.perTarget.map(\.record.outcome) == verdict.perTarget.map(\.record.outcome))
            #expect(twin.perTarget.map(\.record.verificationVersion) == verdict.perTarget.map(\.record.verificationVersion))
        }
    }

    @Test("an entry whose confirmation the cancel cut short is not kept, and later entries are not run")
    func confirmationCutByCancelIsAbsent() async throws {
        let f = try await fixture([[
            Spec(point: 0, target: "TA", namespace: 1),
            Spec(point: 1, target: "TA", namespace: 2, behaviors: [.timedOut, .passed(includeHit: true)]),
            Spec(point: 2, target: "TA", namespace: 3)
        ]])
        // The primary of entry 1 times out; the cancel lands as its confirmation (the second run) starts.
        f.adapter.beforeNextRun[f.token(2)] = { f.adapter.beforeNextRun[f.token(2)] = { f.box.cancel() } }
        let task = Task { try await self.runner(f).run() }
        f.box.set(task)
        let outcome = try await task.value

        #expect(outcome.interrupted)
        #expect(ids(outcome) == [f.id(0)])
        #expect(f.adapter.runIDsSeenByToken[f.token(3)] == nil)
    }

    @Test("a multi-target mutation with one placement settled in a cancelled chunk is not kept, even with a kill")
    func multiTargetPlacementOfCancelledChunkIsAbsent() async throws {
        // Placement TA (chunk 0) kills and returned in full; placement TB (chunk 1) settled before the cancel.
        let f = try await fixture([
            [Spec(point: 0, target: "TA", namespace: 1, behaviors: [.crashed])],
            [Spec(point: 0, target: "TB", namespace: 2), Spec(point: 1, target: "TB", namespace: 3)]
        ])
        let outcome = try await run(f, cancelAt: 3)

        #expect(outcome.interrupted)
        #expect(outcome.results.isEmpty)
        #expect(outcome.isolatedFallbacks.isEmpty)
    }

    @Test("a chunk that returned before the cancel keeps its hang-budget fallbacks, and scores nothing it superseded")
    func overflowOfAFinishedChunkIsHonoured() async throws {
        let f = try await fixture([
            [Spec(point: 0, target: "TA", namespace: 1, behaviors: [.timedOut]), Spec(point: 1, target: "TA", namespace: 2)],
            [Spec(point: 2, target: "TB", namespace: 3)]
        ], maxVerifiedTimeoutsPerChunk: 0)
        let outcome = try await run(f, cancelAt: 3)

        #expect(outcome.interrupted)
        #expect(ids(outcome) == [f.id(0)])
        #expect(outcome.isolatedFallbacks.map(\.mutationID) == [f.id(1)])
        #expect(outcome.isolatedFallbacks.first?.reason == .hangBudgetExceeded)
    }

    @Test("the evidence archive holds exactly the mutations the partial outcome scored")
    func archiveHoldsOnlyScoredMutations() async throws {
        let specs = (0 ..< 4).map { Spec(point: $0, target: "TA", namespace: UInt64($0 + 1)) }
        let f = try await fixture([specs])
        let outcome = try await run(f, cancelAt: 4)

        #expect(outcome.results.count == 3)
        #expect(f.archive.recordedCount == 3)
    }

    @Test("an abort during a cancelled run still throws, and returns no outcome")
    func abortOutranksCancel() async throws {
        let f = try await fixture([[Spec(point: 0, target: "TA", namespace: 1), Spec(point: 1, target: "TA", namespace: 2)]])
        f.adapter.unverifiedCleanupOnDispatch[f.token(1)] = 0
        await #expect(throws: RunAbortedError.self) { _ = try await self.run(f, cancelAt: 1) }
    }

    @Test("a cancel during the chunk build starts no batched run")
    func cancelledChunkStartsNoBatchedPrimary() async throws {
        let fixture = try BatchingChunkFixture.make(entryCount: 3)
        let adapter = FakeSchemataAdapter()
        for index in 0 ..< 3 {
            adapter.scripts[fixture.token(at: index)] = .init(
                compilationUnitID: fixture.compilationUnitID(at: index), sourceEmbeddingID: fixture.sourceEmbeddingID, includeHit: true
            )
        }
        let box = RunTaskBox()
        adapter.buildStarts.beforeBuild[1] = { box.cancel() }
        let task = Task { try await self.run(fixture, adapter: adapter, schemataTokenBatchSize: 3) }
        box.set(task)
        let outcome = try await task.value

        #expect(outcome.interrupted)
        #expect(outcome.results.isEmpty)
        #expect(adapter.schemataBatchCallCount == 0)
    }

    @Test("a cancel during the first batch starts no further batch and no recovery run")
    func cancelledRunStartsNoFurtherBatch() async throws {
        let fixture = try BatchingChunkFixture.make(entryCount: 4)
        let adapter = FakeSchemataAdapter()
        for index in 0 ..< 4 {
            adapter.scripts[fixture.token(at: index)] = .init(
                compilationUnitID: fixture.compilationUnitID(at: index), sourceEmbeddingID: fixture.sourceEmbeddingID, includeHit: true
            )
        }
        let box = RunTaskBox()
        for index in 0 ..< 4 { adapter.beforeNextRun[fixture.token(at: index)] = { box.cancel() } }
        let task = Task { try await self.run(fixture, adapter: adapter, schemataTokenBatchSize: 2) }
        box.set(task)
        let outcome = try await task.value

        #expect(outcome.interrupted)
        #expect(adapter.schemataBatchCallCount == 1)
        #expect(adapter.individualRunSchemataTokenCallCount == 0)
    }

    @Test("a cancel during a timed-out entry's confirmation does not rebuild the chunk for the next entry")
    func cancelledChunkDoesNotRebuildAfterTimeout() async throws {
        let f = try await fixture([[
            Spec(point: 0, target: "TA", namespace: 1, behaviors: [.timedOut]),
            Spec(point: 1, target: "TA", namespace: 2)
        ]])
        // Entry 0 times out, is rebuilt for its confirmation (build 2), and the confirmation times out too: the
        // cancel lands as it starts, so no third build may protect entry 1.
        f.adapter.beforeNextRun[f.token(1)] = { f.adapter.beforeNextRun[f.token(1)] = { f.box.cancel() } }
        let task = Task { try await self.runner(f).run() }
        f.box.set(task)
        _ = try await task.value

        #expect(f.adapter.buildCallCount == 2)
        #expect(f.adapter.runIDsSeenByToken[f.token(2)] == nil)
    }
}
