import Foundation
import MutationExecution
import MutationModel
import MutationPlanner
import SwiftFrontend
import Testing

/// The isolated fallback of a schemata run is part of that run: what the run was asked to keep, it keeps.
@Suite("A hybrid run's isolated fallback keeps the run's services")
struct HybridFallbackServicesTests {
    @Test("Fallback observations reach the run's evidence archive under the run's work unit")
    func fallbackArchivesEvidence() async throws {
        let project = try await Project.make()
        let (base, root, plan) = (project.base, project.root, project.plan)
        let (configuration, toolchain) = (project.configuration, project.toolchain)
        // One mutant stays "embedded" (with no program it simply has no result), so the fallback is a strict subset.
        let embedded = plan.mutations[0].id
        let archive = EvidenceArchiveWriter(
            evidenceRoot: base.appendingPathComponent("evidence"), plan: plan,
            policy: MutationVerdictVerifier.VerdictVerificationPolicy(configuration.execution)
        )
        let scratch = base.appendingPathComponent("scratch")
        let test = FailingMutantTest()
        let report = try await HybridExecutionEngine.runHybrid(
            context: HybridExecutionEngine.Context(
                plan: plan, configuration: configuration, projectRoot: root, adapter: Adapter(testAdapter: test),
                testAdapter: test, toolchain: toolchain,
                coverageCache: CoverageProfileCache(root: scratch.appendingPathComponent("coverage")), coverageCacheKey: nil,
                evidenceArchive: archive, artifactsRoot: base.appendingPathComponent("artifacts")
            ),
            classification: HybridExecutionEngine.SchemataClassification(
                programs: [], embeddedIDs: [embedded], sources: [:], plannerFallbackReasons: [:]
            ),
            workspaces: try WorkspaceManager(projectRoot: root, scratchRoot: scratch),
            schemataWorkspaces: try WorkspaceManager(projectRoot: root, scratchRoot: scratch.appendingPathComponent("schemata")),
            startedAt: Date()
        )

        #expect(report.results.count == plan.mutations.count - 1)
        #expect(archive.recordedCount == report.results.count)
        #expect(archive.writeFailureSummary.count == 0, "\(archive.writeFailureSummary.first ?? "")")
        #expect(report.results.allSatisfy { $0.mutationRef.workUnitID == plan.workUnitID })
        #expect(report.resultWorkUnitIDs == [plan.workUnitID])

        // No store keyed by the run's work unit is written by the subset, so nothing can resume from it.
        let written = FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String] ?? []
        #expect(!written.contains { $0.contains("checkpoint-") || $0.contains("run-manifest-") })

        // What `verify-run` does with the sealed archive.
        let reference = try archive.seal()
        let verification = ReportReverifier.reverify(
            report: report.attachingEvidenceArchive(reference), plan: plan,
            evidence: EvidenceArchiveReader.load(directory: archive.directory),
            expectedPolicy: MutationVerdictVerifier.VerdictVerificationPolicy(configuration.execution)
        )
        for check in verification.checks where check.status == .fail {
            // The mutant held back as embedded has no program here, so it is missing by construction.
            #expect(check.mutationIDs == [embedded.rawValue], "\(check.name): \(check.detail)")
        }
        #expect(verification.tierB?.matchedCount == report.results.count)
        #expect(verification.tierB?.mismatchedCount == 0)
    }

    @Test("Cancelling during the fallback ends the run without starting the remaining mutants, and keeps what finished")
    func cancellationDuringFallback() async throws {
        let project = try await Project.make()
        let (base, root, plan) = (project.base, project.root, project.plan)
        let (configuration, toolchain) = (project.configuration, project.toolchain)
        var serial = configuration
        serial.execution.workers = 1
        let (settings, scratch) = (serial, base.appendingPathComponent("scratch"))
        let run = CancelBox()
        let test = FailingMutantTest(onMutant: { run.cancel() })
        let task = Task {
            try await HybridExecutionEngine.runHybrid(
                context: HybridExecutionEngine.Context(
                    plan: plan, configuration: settings, projectRoot: root, adapter: Adapter(testAdapter: test),
                    testAdapter: test, toolchain: toolchain,
                    coverageCache: CoverageProfileCache(root: scratch.appendingPathComponent("coverage")), coverageCacheKey: nil
                ),
                classification: HybridExecutionEngine.SchemataClassification(
                    programs: [], embeddedIDs: [], sources: [:], plannerFallbackReasons: [:]
                ),
                workspaces: try WorkspaceManager(projectRoot: root, scratchRoot: scratch),
                schemataWorkspaces: try WorkspaceManager(projectRoot: root, scratchRoot: scratch.appendingPathComponent("schemata")),
                startedAt: Date()
            )
        }
        run.set { task.cancel() }
        let report = try await task.value
        #expect(await test.mutantRuns == 1)
        let interruption = try #require(report.interruption)
        #expect(interruption.plannedMutants == plan.mutations.count)
        #expect(interruption.completedMutants == report.results.count)
        #expect(report.results.count < plan.mutations.count)
    }

    @Test("A withdrawn observation leaves the archive free for the backend that scores the mutant")
    func discardFreesTheMutation() throws {
        let base = TestTemp.root.appendingPathComponent("hybrid-discard-\(UUID().uuidString)", isDirectory: true)
        let point = try makeAnchoredPoint()
        let plan = makePlan(mutations: [point])
        let archive = EvidenceArchiveWriter(
            evidenceRoot: base, plan: plan, policy: MutationVerdictVerifier.VerdictVerificationPolicy(Configuration().execution)
        )
        let observations = MutationObservations(
            plannedMutation: .forPoint(point, planID: plan.planID, workUnitID: plan.workUnitID),
            infrastructureFailureDiagnosis: "first"
        )
        try archive.record(observations)
        try archive.discard(mutationID: point.id.rawValue)
        #expect(archive.recordedCount == 0)
        try archive.record(observations)
        #expect(try archive.seal().entryCount == 1)
    }
}

private struct Project {
    let base: URL
    let root: URL
    let configuration: Configuration
    let toolchain: ToolchainFingerprint
    let plan: MutationPlan

    static func make() async throws -> Project {
        let base = TestTemp.root.appendingPathComponent("hybrid-fallback-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("project")
        let source = root.appendingPathComponent("Sources/A.swift")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("struct A { var enabled = true; var visible = false }".utf8).write(to: source)
        let configuration = Configuration()
        let toolchain = ToolchainFingerprint(
            toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
        )
        let plan = try await MutationPlanner().makePlan(
            configuration: configuration, projectRoot: root, toolchain: toolchain, diffScope: nil
        )
        try #require(plan.mutations.count >= 2)
        return Project(base: base, root: root, configuration: configuration, toolchain: toolchain, plan: plan)
    }
}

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

/// Holds the cancel of the run under test, which does not exist yet when its adapter is made.
private final class CancelBox: @unchecked Sendable {
    private let lock = NSCondition()
    private var action: (@Sendable () -> Void)?

    func set(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        self.action = action
        lock.broadcast()
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        while action == nil { lock.wait() }
        action?()
        lock.unlock()
    }
}

private actor FailingMutantTest: TestAdapter, SchemataTestable {
    private(set) var mutantRuns = 0
    private let onMutant: @Sendable () -> Void

    init(onMutant: @escaping @Sendable () -> Void = {}) { self.onMutant = onMutant }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        Self.result(.passed)
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        mutantRuns += 1
        onMutant()
        return Self.result(.failed)
    }

    func runSchemataToken(
        _ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double, environment: [String: String],
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        Issue.record("no schemata token may run in this test")
        return Self.result(.infrastructureFailure)
    }

    private static func result(_ status: TestRunStatus) -> TestRunResult {
        TestRunResult(
            status: status,
            summary: status == .failed
                ? TestOutcomeSummary(total: 1, passed: 0, failed: 1, failingTests: ["testX"], durationSeconds: 0.01)
                : nil,
            command: CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t"),
            resultArtifactPath: nil, diagnosis: "scripted \(status.rawValue)"
        )
    }
}

private struct Adapter: ProjectAdapter {
    let testAdapter: any TestAdapter & SchemataTestable
    private let schemataBuilder = FakeSchemataAdapter()

    var kind: ProjectKind { .swiftPackageMacOS }
    var build: any BuildAdapter { StubBuild() }
    var test: any TestAdapter { testAdapter }
    var schemataBuild: (any SchemataBuildable)? { schemataBuilder }
    var schemataTest: (any SchemataTestable)? { testAdapter }
}
