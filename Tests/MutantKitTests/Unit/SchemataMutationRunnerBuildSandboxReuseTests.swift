import Foundation
import MutationExecution
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// The runner leases one slot per chunk: consecutive chunks build in the same workspace, a failure sends the next
/// chunk to a cold one, and chunks that run at once never share one.
@Suite("SchemataMutationRunner: build sandbox reuse across chunks")
struct SchemataMutationRunnerBuildSandboxReuseTests {
    private static let source = "func flagA() -> Bool { true }\nfunc flagB() -> Bool { true }\n"
    private static let relativePath = "Widget.swift"
    private static let projectIdentity = "App.xcodeproj"
    private static let sourceEmbeddingID = SHA256Digest.of(Data(source.utf8))

    private func twoChunkRun(
        workers: Int, configure: (FakeSchemataAdapter) -> Void = { _ in }
    ) async throws -> FakeSchemataAdapter {
        let discovered = try CoreOperatorExpansionTestSupport.discover(
            Self.source, operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: Self.relativePath
        ).sorted { $0.utf8Range.start < $1.utf8Range.start }
        let adapter = FakeSchemataAdapter()
        var programs: [SchemataProgram] = []
        var points: [MutationID: MutationPoint] = [:]
        for (index, point) in discovered.enumerated() {
            let target = "T\(index)"
            let chunkID = "chunk-\(index)"
            let entry = SchemataPlanEntry(
                mutationID: point.id,
                placement: .embedded(placements: [
                    SchemataEmbeddedPlacement(
                        chunkID: chunkID, selectorToken: SchemataSelectorToken(namespace: UInt64(index + 1), localIndex: 1),
                        sourceEmbeddingID: Self.sourceEmbeddingID.rawValue, lowererID: "bool-literal", lowererVersion: 1,
                        projectIdentity: Self.projectIdentity, target: target, module: target, product: "\(target).app", expectedImages: []
                    )
                ]),
                conflictGroup: nil, projectIdentity: Self.projectIdentity, target: target, module: target, product: "\(target).app"
            )
            programs.append(SchemataProgram(
                chunkID: chunkID, sourceEmbeddingID: Self.sourceEmbeddingID.rawValue,
                loweredSources: [SchemataSourceFile(relativePath: Self.relativePath, contents: Self.source)], entries: [entry]
            ))
            points[point.id] = point
            adapter.scripts[SchemataSelectorToken(namespace: UInt64(index + 1), localIndex: 1)] = .init(
                compilationUnitID: CompilationUnitID.derive(
                    projectIdentity: Self.projectIdentity, target: target, module: target, sourcePath: point.file,
                    lowererID: "bool-literal", lowererVersion: 1
                ),
                sourceEmbeddingID: Self.sourceEmbeddingID, includeHit: true
            )
        }
        configure(adapter)
        let temp = { (prefix: String) -> URL in
            let url = TestTemp.root.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let runner = SchemataMutationRunner(
            planID: "plan-1", workUnitID: "wu-1", programs: programs, points: points,
            originalSources: [Self.relativePath: Data(Self.source.utf8)], build: adapter, test: adapter,
            workspaces: try WorkspaceManager(projectRoot: temp("reuse-project"), scratchRoot: temp("reuse-scratch")),
            timeouts: TimeoutSettings(baselineSeconds: 30), toolchainHash: "toolchain", buildArgumentsHash: "args",
            policy: .init(retestKilledMutants: false, confirmCrashKills: false, confirmTimedOutMutants: false), workers: workers,
            minMutantsPerChunk: 1
        )
        _ = try await runner.run()
        return adapter
    }

    @Test("Consecutive chunks build in the same workspace; the build state stays and the previous chunk's strays are gone")
    func consecutiveChunksShareTheBuildWorkspace() async throws {
        let adapter = try await twoChunkRun(workers: 1)
        #expect(adapter.builtWorkspaces.count == 2)
        #expect(adapter.builtWorkspaces[0] == adapter.builtWorkspaces[1])
        #expect(adapter.workspaceStateAtBuildStart[0].hadProduct == false)
        #expect(adapter.workspaceStateAtBuildStart[1].hadProduct)
        #expect(adapter.workspaceStateAtBuildStart[1].hadStraySource == false)
    }

    @Test("Tests run in a reused slot leave nothing under its build state for the next chunk's tests")
    func serialChunkTestsDoNotShareBuildStateResidue() async throws {
        let adapter = try await twoChunkRun(workers: 1)
        #expect(adapter.builtWorkspaces[0] == adapter.builtWorkspaces[1])
        #expect(adapter.workspaceStateAtBuildStart[1].hadProduct, "the build state itself is still reused")
        #expect(adapter.workspaceStateAtBuildStart[0].hadTestResidue == false)
        #expect(adapter.workspaceStateAtBuildStart[1].hadTestResidue == false)
    }

    @Test("A chunk whose build failed leaves a cold workspace for the next chunk")
    func failedBuildStartsTheNextChunkCold() async throws {
        let adapter = try await twoChunkRun(workers: 1) {
            $0.buildFailureScript[1] = .throwBuildFailure(kind: .compilationError, diagnosis: "boom")
        }
        #expect(adapter.builtWorkspaces.count == 2)
        #expect(adapter.workspaceStateAtBuildStart[1].hadProduct == false)
    }

    @Test("A chunk whose receipt could not be resolved leaves a cold workspace for the next chunk")
    func failedReceiptStartsTheNextChunkCold() async throws {
        let adapter = try await twoChunkRun(workers: 1) { $0.buildFailureScript[1] = .throwOnReceiptResolution }
        #expect(adapter.builtWorkspaces.count == 2)
        #expect(adapter.workspaceStateAtBuildStart[1].hadProduct == false)
    }

    @Test("A forced timeout kill on the chunk's last entry leaves a cold workspace for the next chunk")
    func timeoutKillWithoutRebuildStartsTheNextChunkCold() async throws {
        let adapter = try await twoChunkRun(workers: 1) {
            let token = SchemataSelectorToken(namespace: 1, localIndex: 1)
            let old = $0.scripts[token]!
            $0.scripts[token] = .init(
                compilationUnitID: old.compilationUnitID, sourceEmbeddingID: old.sourceEmbeddingID, behaviors: [.timedOut]
            )
        }
        #expect(adapter.builtWorkspaces.count == 2)
        #expect(adapter.workspaceStateAtBuildStart[1].hadProduct == false)
    }

    @Test("Chunks running at once build in different workspaces")
    func concurrentChunksNeverShareAWorkspace() async throws {
        let adapter = try await twoChunkRun(workers: 2) {
            $0.delayNanosecondsBeforeRun[SchemataSelectorToken(namespace: 1, localIndex: 1)] = 200_000_000
            $0.delayNanosecondsBeforeRun[SchemataSelectorToken(namespace: 2, localIndex: 1)] = 200_000_000
        }
        #expect(adapter.builtWorkspaces.count == 2)
        #expect(adapter.builtWorkspaces[0] != adapter.builtWorkspaces[1])
    }
}
