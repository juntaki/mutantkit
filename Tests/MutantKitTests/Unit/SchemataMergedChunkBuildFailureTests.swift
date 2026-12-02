import Foundation
import MutationExecution
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// A program that merges several lowerers' points and does not build proves nothing about any one lowerer's
/// points, so the runner runs the per-lowerer programs instead of giving the whole chunk up.
@Suite("SchemataMutationRunner: a merged chunk that does not build is run as its per-lowerer chunks")
struct SchemataMergedChunkBuildFailureTests {
    private static let relativePath = "Widget.swift"
    private static let source = "func a() -> Bool { true }\nfunc b() -> Bool { true }\n"
    private static let sourceEmbeddingID = SHA256Digest.of(Data(source.utf8))

    private func points() throws -> [MutationPoint] {
        let discovered = try CoreOperatorExpansionTestSupport.discover(
            Self.source, operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: Self.relativePath
        )
        return discovered.sorted { $0.utf8Range.start < $1.utf8Range.start }
    }

    private func entry(_ point: MutationPoint, chunkID: String, lowererID: String) -> SchemataPlanEntry {
        SchemataPlanEntry(
            mutationID: point.id,
            placement: .embedded(placements: [
                SchemataEmbeddedPlacement(
                    chunkID: chunkID, selectorToken: SchemataSelectorToken(namespace: 1, localIndex: 1),
                    sourceEmbeddingID: Self.sourceEmbeddingID.rawValue, lowererID: lowererID, lowererVersion: 1,
                    projectIdentity: "App.xcodeproj", target: "App", module: "App", product: "App.app", expectedImages: []
                )
            ]),
            conflictGroup: nil, projectIdentity: "App.xcodeproj", target: "App", module: "App", product: "App.app"
        )
    }

    private func program(
        _ chunkID: String, entries: [SchemataPlanEntry], perLowerer: (@Sendable () throws -> [SchemataProgram])? = nil
    ) -> SchemataProgram {
        SchemataProgram(
            chunkID: chunkID, sourceEmbeddingID: Self.sourceEmbeddingID.rawValue,
            loweredSources: [SchemataSourceFile(relativePath: Self.relativePath, contents: Self.source)],
            entries: entries, perLowererPrograms: perLowerer
        )
    }

    private func temporaryDirectory(_ prefix: String) -> URL {
        let url = TestTemp.root.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func run(
        _ points: [MutationPoint], programs: [SchemataProgram], adapter: FakeSchemataAdapter
    ) async throws -> SchemataMutationRunner.Outcome {
        let runner = SchemataMutationRunner(
            planID: "plan-1", workUnitID: "wu-1", programs: programs,
            points: Dictionary(uniqueKeysWithValues: points.map { ($0.id, $0) }),
            originalSources: [Self.relativePath: Data(Self.source.utf8)], build: adapter, test: adapter,
            workspaces: try WorkspaceManager(
                projectRoot: temporaryDirectory("merged-failure-project"), scratchRoot: temporaryDirectory("merged-failure-scratch")
            ),
            timeouts: TimeoutSettings(baselineSeconds: 30), toolchainHash: "toolchain", buildArgumentsHash: "args", policy: .permissive
        )
        return try await runner.run()
    }

    @Test("When the merged build fails, each per-lowerer chunk gets its own build and reports its own failure")
    func perLowererChunksAreBuiltInstead() async throws {
        let points = try points()
        let first = program("chunk-1", entries: [entry(points[0], chunkID: "chunk-1", lowererID: "lowerer-a")])
        let second = program("chunk-2", entries: [entry(points[1], chunkID: "chunk-2", lowererID: "lowerer-b")])
        let merged = program("chunk-M", entries: first.entries + second.entries, perLowerer: { [first, second] })
        let adapter = FakeSchemataAdapter()
        adapter.buildFailureScript[1] = .throwBuildFailure(kind: .compilationError, diagnosis: "merged build failed")
        adapter.buildFailureScript[2] = .throwBuildFailure(kind: .compilationError, diagnosis: "chunk-1 build failed")
        adapter.buildFailureScript[3] = .throwBuildFailure(kind: .compilationError, diagnosis: "chunk-2 build failed")

        let outcome = try await run(points, programs: [merged], adapter: adapter)

        #expect(Set(outcome.isolatedFallbacks.map(\.mutationID)) == Set(points.map(\.id)))
        // The merged chunk's own failure is not reported: its mutations were given real chunks of their own.
        #expect(Set(outcome.sharedChunkBuildFailureEvents.map(\.chunkID)) == ["chunk-1", "chunk-2"])
        #expect(adapter.buildCallCount == 3)
    }

    @Test("A program that is already one lowerer's, or whose per-lowerer programs cannot be made, is reported as it failed")
    func noPerLowererProgramsMeansTheWholeChunkFalls() async throws {
        let points = try points()
        let entries = [
            entry(points[0], chunkID: "chunk-M", lowererID: "lowerer-a"), entry(points[1], chunkID: "chunk-M", lowererID: "lowerer-b")
        ]
        struct CannotReplan: Error {}
        typealias Replan = @Sendable () throws -> [SchemataProgram]
        let failing: Replan = { throw CannotReplan() }
        for perLowerer in [nil, failing] as [Replan?] {
            let adapter = FakeSchemataAdapter()
            adapter.buildFailureScript[1] = .throwBuildFailure(kind: .compilationError, diagnosis: "build failed")
            let outcome = try await run(points, programs: [program("chunk-M", entries: entries, perLowerer: perLowerer)], adapter: adapter)
            #expect(outcome.sharedChunkBuildFailureEvents.map(\.chunkID) == ["chunk-M"])
            #expect(adapter.buildCallCount == 1)
        }
    }
}
