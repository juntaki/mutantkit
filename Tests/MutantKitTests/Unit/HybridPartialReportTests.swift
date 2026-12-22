import Foundation
import MutationExecution
import MutationModel
import MutationPlanner
import Reporting
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// A hybrid run cancelled mid-schemata or mid-fallback writes the report of what finished, with honest
/// denominators, instead of throwing everything away.
@Suite("Hybrid run: partial report on cancel")
struct HybridPartialReportTests {
    @Test("Cancel mid-schemata: the settled mutants are reported, the rest are listed as unexecuted, no fallback starts")
    func cancelMidSchemata() async throws {
        let fixture = try await PartialRun.make()
        let stop = RunStopRequest()
        // The third bool mutant (first of the second chunk) is cancelled as its run starts.
        let cancelled = fixture.token(2)
        fixture.adapter.beforeNextRun[cancelled] = {
            stop.request(signal: "SIGTERM")
            fixture.box.cancel()
        }
        let report = try await fixture.run(stop: stop)

        let settled = Set(fixture.bool.prefix(2).map(\.id))
        #expect(Set(report.results.map(\.id)) == settled)
        let interruption = try #require(report.interruption)
        #expect(interruption.signal == "SIGTERM")
        #expect(interruption.completedMutants == 2)
        #expect(interruption.plannedMutants == fixture.plan.mutations.count)
        #expect(!report.integrity.passed)
        #expect(report.score == nil)
        // One violation, naming every planned mutant without a result: unsettled embedded ones and planner fallbacks.
        let violations = report.integrity.violations
        #expect(violations.map(\.kind) == [.plannedMutationWithoutResult])
        let unexecuted = Set(fixture.plan.mutations.map(\.id)).subtracting(settled)
        #expect(!unexecuted.isEmpty)
        #expect(Set(try #require(violations.first?.unfinishedMutationIDs)) == unexecuted)
        #expect(fixture.adapter.fallbackRuns.runCount == 0, "no fallback portion after a cancel")
        #expect(fixture.archive.recordedCount == settled.count, "the archive holds exactly the reported results")

        // Schemata keeps nothing for a later run, so no reporter may tell the reader to resume.
        let console = try ConsoleReporter(colorEnabled: false).render(report)
        let summary = try CISummaryReporter().render(report)
        for text in [console, summary] {
            #expect(text.contains("2 of \(fixture.plan.mutations.count) mutants"))
            #expect(text.contains("run the command again to start over"))
            #expect(!text.localizedCaseInsensitiveContains("resume the run"))
        }
    }

    @Test("Cancel mid-fallback: every schemata result and the finished fallbacks are reported")
    func cancelMidFallback() async throws {
        let fixture = try await PartialRun.make()
        let stop = RunStopRequest()
        fixture.adapter.fallbackRuns.onRun = {
            stop.request(signal: "SIGINT")
            fixture.box.cancel()
        }
        let report = try await fixture.run(stop: stop)

        let schemataIDs = Set(fixture.bool.map(\.id))
        let reported = Set(report.results.map(\.id))
        #expect(schemataIDs.isSubset(of: reported), "complete schemata results are kept")
        #expect(fixture.adapter.fallbackRuns.runCount == 1, "no further fallback mutant starts after the cancel")
        #expect(reported.count < fixture.plan.mutations.count)
        let interruption = try #require(report.interruption)
        #expect(interruption.signal == "SIGINT")
        #expect(interruption.completedMutants == reported.count)
        #expect(interruption.plannedMutants == fixture.plan.mutations.count)
        #expect(report.integrity.violations.map(\.kind) == [.plannedMutationWithoutResult])
        #expect(report.score == nil)
        #expect(fixture.archive.recordedCount == reported.count, "the archive holds exactly the reported results")
    }

    @Test("A cancel with no schemata portion keeps what the fallback finished")
    func cancelMidFallbackWithoutSchemata() async throws {
        let fixture = try await PartialRun.make(embedding: false)
        fixture.adapter.fallbackRuns.onRun = { fixture.box.cancel() }
        let report = try await fixture.run(stop: nil)

        let interruption = try #require(report.interruption)
        #expect(interruption.signal == "cancelled")
        #expect(interruption.completedMutants == report.results.count)
        #expect(report.results.count < fixture.plan.mutations.count)
        #expect(fixture.adapter.fallbackRuns.runCount == 1)
    }

    @Test("A run that was not cancelled has no interruption and a score")
    func uncancelledRunIsComplete() async throws {
        let fixture = try await PartialRun.make()
        let report = try await fixture.run(stop: nil)

        #expect(report.interruption == nil)
        #expect(report.results.count == fixture.plan.mutations.count)
        #expect(report.integrity.passed)
    }
}

// MARK: - PartialRun

private struct PartialRun {
    /// The plan's bool-literal mutants in source order: embedded in two chunks of two, unless `embedding` is off.
    let bool: [MutationPoint]
    let plan: MutationPlan
    let configuration: Configuration
    let root: URL
    let base: URL
    let adapter = FakeSchemataAdapter()
    let box = RunTaskBox()
    let archive: EvidenceArchiveWriter
    let programs: [SchemataProgram]
    let source: String
    let embeddingID: SHA256Digest

    private static let projectIdentity = "App.xcodeproj"
    private static let lowererID = "bool-literal"
    private static let lowererVersion = 1

    static func token(_ index: Int) -> SchemataSelectorToken { SchemataSelectorToken(namespace: UInt64(index + 1), localIndex: 1) }
    func token(_ index: Int) -> SchemataSelectorToken { Self.token(index) }

    static func make(embedding: Bool = true) async throws -> PartialRun {
        let base = TestTemp.root.appendingPathComponent("hybrid-partial-\(UUID().uuidString)", isDirectory: true)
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
        // Workers 1: chunks and fallback mutants run one at a time, so a cancel lands between known entries.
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
        try #require(plan.mutations.count - bool.count >= 2, "the fallback needs at least two mutants")
        let archive = EvidenceArchiveWriter(
            evidenceRoot: base.appendingPathComponent("evidence"), plan: plan,
            policy: MutationVerdictVerifier.VerdictVerificationPolicy(configuration.execution)
        )
        return PartialRun(
            bool: bool, plan: plan, configuration: configuration, root: root, base: base, archive: archive,
            source: source, embedding: embedding
        )
    }

    private init(
        bool: [MutationPoint], plan: MutationPlan, configuration: Configuration, root: URL, base: URL,
        archive: EvidenceArchiveWriter, source: String, embedding: Bool
    ) {
        (self.bool, self.plan, self.configuration, self.root, self.base) = (bool, plan, configuration, root, base)
        (self.archive, self.source) = (archive, source)
        embeddingID = SHA256Digest.of(Data(source.utf8))
        programs = embedding ? Self.makePrograms(bool, source: source, embeddingID: embeddingID) : []
        script()
    }

    private static func makePrograms(_ bool: [MutationPoint], source: String, embeddingID: SHA256Digest) -> [SchemataProgram] {
        let relativePath = bool[0].file
        return [0, 2].map { first in
            let chunkID = "chunk-\(first / 2)"
            let entries = (first ..< first + 2).map { index in
                SchemataPlanEntry(
                    mutationID: bool[index].id,
                    placement: .embedded(placements: [SchemataEmbeddedPlacement(
                        chunkID: chunkID, selectorToken: Self.token(index), sourceEmbeddingID: embeddingID.rawValue,
                        lowererID: Self.lowererID, lowererVersion: Self.lowererVersion, projectIdentity: Self.projectIdentity,
                        target: "App", module: "App", product: "App.app", expectedImages: []
                    )]),
                    conflictGroup: nil, projectIdentity: Self.projectIdentity, target: "App", module: "App", product: "App.app"
                )
            }
            return SchemataProgram(
                chunkID: chunkID, sourceEmbeddingID: embeddingID.rawValue,
                loweredSources: [SchemataSourceFile(relativePath: relativePath, contents: source)], entries: entries
            )
        }
    }

    /// Every bool mutant survives with an activation proof.
    private func script() {
        for (index, point) in bool.enumerated() {
            adapter.scripts[token(index)] = .init(
                compilationUnitID: CompilationUnitID.derive(
                    projectIdentity: Self.projectIdentity, target: "App", module: "App", sourcePath: point.file,
                    lowererID: Self.lowererID, lowererVersion: Self.lowererVersion
                ),
                sourceEmbeddingID: embeddingID, includeHit: true
            )
        }
    }

    func run(stop: RunStopRequest?) async throws -> RunReport {
        let scratch = base.appendingPathComponent("scratch")
        let (adapter, plan, configuration, root) = (adapter, plan, configuration, root)
        let (embedded, programs, source) = (Set(programs.isEmpty ? [] : bool.map(\.id)), programs, source)
        let context = HybridExecutionEngine.Context(
            plan: plan, configuration: configuration, projectRoot: root, adapter: Adapter(fake: adapter), testAdapter: adapter,
            toolchain: ToolchainFingerprint(
                toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
            ),
            coverageCache: CoverageProfileCache(root: scratch.appendingPathComponent("coverage")), coverageCacheKey: nil,
            evidenceArchive: archive, artifactsRoot: base.appendingPathComponent("artifacts"), stop: stop
        )
        let classification = HybridExecutionEngine.SchemataClassification(
            programs: programs, embeddedIDs: embedded,
            sources: programs.isEmpty ? [:] : [bool[0].file: Data(source.utf8)], plannerFallbackReasons: [:]
        )
        let workspaces = try WorkspaceManager(projectRoot: root, scratchRoot: scratch)
        let schemataWorkspaces = try WorkspaceManager(projectRoot: root, scratchRoot: scratch.appendingPathComponent("schemata"))
        let task = Task {
            try await HybridExecutionEngine.runHybrid(
                context: context, classification: classification, workspaces: workspaces,
                schemataWorkspaces: schemataWorkspaces, startedAt: Date()
            )
        }
        box.set(task)
        return try await task.value
    }
}

private final class RunTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<RunReport, Error>?
    func set(_ task: Task<RunReport, Error>) { lock.withLock { self.task = task } }
    func cancel() { lock.withLock { task }?.cancel() }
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
            command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: workspace.path)
        )
    }
}
