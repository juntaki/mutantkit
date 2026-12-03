import Foundation
import MutationExecution
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// A schemata run reports progress per finalized mutant, not per chunk: one
/// chunk holding every mutant of a run was silent from its build until its
/// last mutant finished (55+ minutes on a real project).
@Suite("SchemataMutationRunner: progress")
struct SchemataMutationRunnerProgressTests {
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

    private func points() throws -> [MutationPoint] {
        let discovered = try CoreOperatorExpansionTestSupport.discover(
            Self.source, operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: Self.relativePath
        )
        return discovered.sorted { $0.utf8Range.start < $1.utf8Range.start }
    }

    private static func makeTempDir(prefix: String) -> URL {
        let url = TestTemp.root.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("One chunk of four mutants reports each mutant while the chunk is still running")
    func oneChunkReportsEveryMutant() async throws {
        let allPoints = try points()
        let adapter = FakeSchemataAdapter()
        var entries: [SchemataPlanEntry] = []
        var pointsByID: [MutationID: MutationPoint] = [:]
        for (index, point) in allPoints.enumerated() {
            let token = SchemataSelectorToken(namespace: 1, localIndex: UInt32(index + 1))
            entries.append(SchemataPlanEntry(
                mutationID: point.id,
                placement: .embedded(placements: [
                    SchemataEmbeddedPlacement(
                        chunkID: "chunk-0", selectorToken: token, sourceEmbeddingID: Self.sourceEmbeddingID.rawValue,
                        lowererID: Self.lowererID, lowererVersion: Self.lowererVersion, projectIdentity: Self.projectIdentity,
                        target: "TA", module: "TA", product: "TA.app", expectedImages: []
                    )
                ]),
                conflictGroup: nil, projectIdentity: Self.projectIdentity, target: "TA", module: "TA", product: "TA.app"
            ))
            pointsByID[point.id] = point
            adapter.scripts[token] = .init(
                compilationUnitID: CompilationUnitID.derive(
                    projectIdentity: Self.projectIdentity, target: "TA", module: "TA",
                    sourcePath: point.file, lowererID: Self.lowererID, lowererVersion: Self.lowererVersion
                ),
                sourceEmbeddingID: Self.sourceEmbeddingID, includeHit: true
            )
        }
        let programs = [SchemataProgram(
            chunkID: "chunk-0", sourceEmbeddingID: Self.sourceEmbeddingID.rawValue,
            loweredSources: [SchemataSourceFile(relativePath: Self.relativePath, contents: Self.source)], entries: entries
        )]
        #expect(SchemataMutationRunner.embeddedEntryCount(programs: programs) == 4)
        let progress = ProgressReporter(total: 4, label: "schemata mutants", interactive: false)
        let runner = try SchemataMutationRunner(
            planID: "plan-1", workUnitID: "wu-1", programs: programs, points: pointsByID,
            originalSources: [Self.relativePath: Data(Self.source.utf8)], build: adapter, test: adapter,
            workspaces: WorkspaceManager(
                projectRoot: Self.makeTempDir(prefix: "mutantkit-progress-project"),
                scratchRoot: Self.makeTempDir(prefix: "mutantkit-progress-scratch")
            ),
            timeouts: TimeoutSettings(baselineSeconds: 3600), toolchainHash: "toolchain", buildArgumentsHash: "args",
            policy: .init(retestKilledMutants: false, confirmCrashKills: false, confirmTimedOutMutants: true),
            progress: progress
        )
        // The last mutant's test run is held until the first three have been
        // seen on the counter: counting only at chunk end would never get there.
        let lastToken = try #require(entries.last?.selectorToken)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // never leave the held mutant waiting if the test throws first
        adapter.beforeNextRun[lastToken] = { _ = gate.wait(timeout: .now() + 300) }
        let run = Task { try await runner.run() }
        let deadline = Date().addingTimeInterval(300)
        while await progress.completedCount < 3, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let seenWhileRunning = await progress.completedCount
        gate.signal()
        _ = try await run.value
        #expect(seenWhileRunning == 3)
        #expect(await progress.completedCount == 4)
    }
}
