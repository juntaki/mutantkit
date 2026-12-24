@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import MutationPlanner
import SwiftFrontend
import Testing

/// What a run says when an earlier checkpoint exists but changed inputs make it unreachable.
@Suite("Unreachable checkpoint notice")
struct RunResumeNoticeTests {
    private let root = TestTemp.root
        .appendingPathComponent("mutantkit-notice-project-\(UUID().uuidString)")
    private let scratchRoot = TestTemp.root
        .appendingPathComponent("mutantkit-notice-scratch-\(UUID().uuidString)")
    private let toolchain = ToolchainFingerprint(
        toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
    )

    private func makePlan() async throws -> MutationPlan {
        let url = root.appendingPathComponent("Sources/A.swift")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("struct A { var a = true; var b = true; var c = true; var d = true }".utf8).write(to: url)
        let plan = try await MutationPlanner().makePlan(
            configuration: Configuration(), projectRoot: root, toolchain: toolchain, diffScope: nil
        )
        try #require(plan.mutations.count >= 3)
        return plan
    }

    private func makeRunner(plan: MutationPlan, checkpoints: CheckpointStore, stop: RunStopRequest) throws -> MutationRunner {
        var configuration = Configuration()
        configuration.execution.workers = 1
        return try MutationRunner(
            plan: plan, configuration: configuration, projectRoot: root, build: StubBuildAdapter(),
            test: InterruptingTestAdapter(onFirstMutant: { stop.request(signal: "SIGTERM") }),
            workspaces: WorkspaceManager(projectRoot: root, scratchRoot: scratchRoot),
            checkpoints: checkpoints, artifactsRoot: nil, stop: stop
        )
    }

    @Test("A checkpoint left behind by changed inputs is found, and the changed files are named")
    func unreachableCheckpointIsNamedWithItsChanges() async throws {
        let plan = try await makePlan()
        let directory = TestTemp.root.appendingPathComponent("mutantkit-stale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stale = directory.appendingPathComponent("checkpoint-\(plan.workUnitID)-aaaa.jsonl")
        let current = directory.appendingPathComponent("checkpoint-\(plan.workUnitID)-bbbb.jsonl")
        let stop = RunStopRequest()
        _ = try await makeRunner(plan: plan, checkpoints: CheckpointStore(url: stale, policy: .permissive), stop: stop).run()
        let unit = "\u{1F}"
        let before = CheckpointInputsRecord(components: [
            "configurationHash=c", "worktreeContentState=Package.swift=1\(unit)run.log=2\(unit)a.swift=3"
        ])
        let after = CheckpointInputsRecord(components: [
            "configurationHash=c", "worktreeContentState=Package.swift=1\(unit)run.log=9\(unit)a.swift=3\(unit)b.swift=4"
        ])
        try before.write(forCheckpoint: stale)

        let found = try #require(await RunCommand.unreachableCheckpoint(
            runDirectory: directory, workUnitID: plan.workUnitID, current: current, plan: plan, policy: .permissive
        ))
        #expect(found.url == stale)
        #expect(found.recorded == 1)
        let changes = try #require(CheckpointInputsRecord.read(forCheckpoint: stale)).changes(to: after)
        let notice = CheckpointInputsRecord.notResumingNotice(
            staleCheckpoint: found.url, recorded: found.recorded, savedAt: found.savedAt, changes: changes
        )
        #expect(notice.contains("2 project files changed, added or removed (b.swift, run.log)"))
        #expect(notice.contains("holds 1 mutant,"))
        #expect(notice.contains("all mutants run again"))
        #expect(before.changes(to: before).isEmpty)
        // Once the current checkpoint is newer, the older one is not reported again.
        try Data("x\n".utf8).write(to: current)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: current.path)
        #expect(await RunCommand.unreachableCheckpoint(
            runDirectory: directory, workUnitID: plan.workUnitID, current: current, plan: plan, policy: .permissive
        ) == nil)
        // The current checkpoint's own file is never reported as unreachable.
        #expect(await RunCommand.unreachableCheckpoint(
            runDirectory: directory, workUnitID: plan.workUnitID, current: stale, plan: plan, policy: .permissive
        ) == nil)
    }
}

private struct StubBuildAdapter: BuildAdapter {
    func diagnose() async throws -> BuildDiagnosis { BuildDiagnosis(items: []) }

    func buildBaseline(in workspace: URL) async throws -> BuildArtifact {
        BuildArtifact(
            productsDirectory: workspace, productHash: "baseline-hash", xctestrunPath: nil,
            command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: workspace.path)
        )
    }

    func buildMutant(_ mutation: AppliedMutation, in workspace: URL) async throws -> BuildArtifact {
        BuildArtifact(
            productsDirectory: workspace, productHash: "mutant-hash", xctestrunPath: nil,
            command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: workspace.path)
        )
    }
}

/// Fails every mutant, and runs `onFirstMutant` while the first one is "in flight".
private actor InterruptingTestAdapter: TestAdapter {
    private var mutantCalls = 0
    private let onFirstMutant: @Sendable () -> Void

    init(onFirstMutant: @escaping @Sendable () -> Void) {
        self.onFirstMutant = onFirstMutant
    }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        Self.result(.passed)
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        mutantCalls += 1
        if mutantCalls == 1 { onFirstMutant() }
        return Self.result(.failed)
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
