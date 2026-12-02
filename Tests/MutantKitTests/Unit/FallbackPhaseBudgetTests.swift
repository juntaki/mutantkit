import Foundation
@testable import MutationExecution
@testable import MutationModel
import MutationPlanner
import SwiftFrontend
import Testing

/// The isolated-fallback phase of a hybrid run: a few long CPU-bound builds. It runs at most one lane per eight
/// cores (each extra lane repeats a cold build), and it must say what it is doing.
@Suite("Fallback phase: lanes and progress")
struct FallbackPhaseBudgetTests {
    @Test("Fallback lanes: the configured workers, never more than one per eight cores")
    func fallbackWorkerRule() {
        var execution = ExecutionSettings()
        execution.workers = 8
        #expect(execution.fallbackWorkerCount(cores: 16) == 2)
        #expect(execution.fallbackWorkerCount(cores: 8) == 1)
        #expect(execution.fallbackWorkerCount(cores: 4) == 1, "never below one")
        #expect(execution.fallbackWorkerCount(cores: 64) == 8, "never above the configured workers")
        execution.workers = 1
        #expect(execution.fallbackWorkerCount(cores: 16) == 1)
        execution.workers = nil
        execution.strategy = .schemata
        #expect(
            execution.fallbackWorkerCount(cores: 16) == execution.resolvedWorkerCount(cores: 16),
            "the schemata default already is one per eight cores"
        )
    }

    @Test("The fallback pass keeps everything but its bounded workers")
    func fallbackConfigurationOnlyBoundsWorkers() {
        var configuration = Configuration()
        configuration.execution.workers = 8
        let bounded = HybridExecutionEngine.fallbackConfiguration(configuration, cores: 16)
        #expect(bounded.execution.workers == 2)
        var expected = configuration
        expected.execution.workers = 2
        #expect(bounded == expected)
    }

    @Test("A reporter that announces starts says what runs; the heartbeat names the oldest, with elapsed")
    func heartbeatNamesRunningUnits() async {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let reporter = ProgressReporter(total: 8, label: "fallback mutants", startedAt: t0, interactive: false, announcesStarts: true)
        #expect(await reporter.heartbeatLine(now: t0) == nil, "nothing running, nothing to say")
        for (offset, id) in ["a", "b", "c", "d", "e"].enumerated() {
            await reporter.started(id, now: t0.addingTimeInterval(Double(offset)))
        }
        let line = await reporter.heartbeatLine(now: t0.addingTimeInterval(125))
        #expect(line == "fallback mutants [0/8] still running 5 — a 2m05s, b 2m04s, c 2m03s, +2 more\n")
        await reporter.recordCompletion(id: "a", now: t0.addingTimeInterval(130))
        let after = await reporter.heartbeatLine(now: t0.addingTimeInterval(130))
        #expect(after?.contains("still running 4") == true && after?.contains(" a ") == false)
    }

    @Test("A reporter that does not announce starts stays silent about them")
    func plainReporterTracksNothing() async {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let reporter = ProgressReporter(total: 2, startedAt: t0, interactive: false)
        await reporter.started("a", now: t0)
        #expect(await reporter.heartbeatLine(now: t0.addingTimeInterval(500)) == nil)
    }

    @Test("The fallback pass builds and tests at most its lanes at once and still reports every mutant")
    func fallbackPassRunsBoundedLanes() async throws {
        let root = TestTemp.root.appendingPathComponent("mutantkit-slots-project-\(UUID().uuidString)")
        let scratch = TestTemp.root.appendingPathComponent("mutantkit-slots-scratch-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Sources/A.swift")
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fields = (0 ..< 8).map { "var f\($0) = true" }.joined(separator: "; ")
        try Data("struct A { \(fields) }".utf8).write(to: source)
        let toolchain = ToolchainFingerprint(
            toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
        )
        let plan = try await MutationPlanner().makePlan(
            configuration: Configuration(), projectRoot: root, toolchain: toolchain, diffScope: nil
        )
        try #require(plan.mutations.count >= 8)
        var configuration = Configuration()
        configuration.execution.workers = 8
        let build = PeakBuild()
        let runner = try MutationRunner(
            plan: plan, configuration: HybridExecutionEngine.fallbackConfiguration(configuration), projectRoot: root,
            build: build, test: QuickFailingTest(),
            workspaces: WorkspaceManager(projectRoot: root, scratchRoot: scratch)
        )

        let report = try await runner.run()

        let cores = ProcessInfo.processInfo.activeProcessorCount
        let allowed = configuration.execution.fallbackWorkerCount(cores: cores) // the pass runs bounded
        #expect(await build.peak <= allowed, "builds in flight are capped by the lanes")
        #expect(await build.built == plan.mutations.count)
        #expect(report.results.count == plan.mutations.count)
    }
}

private actor PeakBuild: BuildAdapter {
    private var running = 0
    private(set) var peak = 0
    private(set) var built = 0

    func diagnose() async throws -> BuildDiagnosis { BuildDiagnosis(items: []) }

    func buildBaseline(in workspace: URL) async throws -> BuildArtifact { artifact(workspace, hash: "baseline") }

    func buildMutant(_ mutation: AppliedMutation, in workspace: URL) async throws -> BuildArtifact {
        running += 1
        peak = max(peak, running)
        try await Task.sleep(nanoseconds: 60_000_000)
        running -= 1
        built += 1
        return artifact(workspace, hash: "mutant-\(built)")
    }

    private func artifact(_ workspace: URL, hash: String) -> BuildArtifact {
        BuildArtifact(
            productsDirectory: workspace, productHash: hash, xctestrunPath: nil,
            command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: workspace.path)
        )
    }
}

private struct QuickFailingTest: TestAdapter {
    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult { result(.passed) }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult { result(.failed) }

    private func result(_ status: TestRunStatus) -> TestRunResult {
        TestRunResult(
            status: status,
            summary: status == .failed
                ? TestOutcomeSummary(total: 1, passed: 0, failed: 1, failingTests: ["testX"], durationSeconds: 0.01) : nil,
            command: CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t"),
            resultArtifactPath: nil, diagnosis: "scripted \(status.rawValue)"
        )
    }
}
