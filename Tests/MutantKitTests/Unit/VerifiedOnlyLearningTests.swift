@testable import CLI
import Foundation
@testable import MutationExecution
import MutationModel
import MutationPlanner
import Testing

/// The priority history is an optimization, never a verdict, so it may only learn from outcomes the
/// verifier accepted: once per verified detection, credited to the test that actually witnessed it,
/// and never from a raw failure that confirmation later disproved.
@Suite("Priority history learns only from verified detections")
struct VerifiedOnlyLearningTests {
    private static let testA = TestIdentifier(target: "FakeTests", qualifiedName: "S/testA")
    private static let testB = TestIdentifier(target: "FakeTests", qualifiedName: "S/testB")

    private struct Run {
        let report: RunReport
        let selections: [Set<TestIdentifier>]
        let detections: [String: Int]
    }

    /// One mutant covered by `testA` and `testB`, run through the production wrapper and runner wiring.
    private func run(_ script: [TestIdentifier: [TestRunStatus]], retest: Bool = true) async throws -> Run {
        let fixture = WaveEarlyKillFixture()
        try fixture.writeMutantProject(count: 1)
        let configuration = Configuration(execution: ExecutionSettings(
            workers: 1, retestKilledMutants: retest, confirmCrashKills: false, confirmTimedOutMutants: false,
            selectCoveringTests: true, earlyAbortSelectedTests: true
        ))
        let plan = try await MutationPlanner().makePlan(
            configuration: configuration, projectRoot: fixture.root, toolchain: fixture.toolchain, diffScope: nil
        )
        let point = try #require(plan.mutations.first)
        let adapter = ScriptedPerTestAdapter(
            coverage: PerTestCoverageMap(
                coveringTests: [point.file: [point.line: [Self.testA, Self.testB]]], source: "test"
            ),
            script: script
        )
        let storeURL = fixture.scratchRoot.appendingPathComponent("priority-\(UUID().uuidString).json")
        let (testAdapter, store) = RunCommand.resolveTestAdapter(configuration, base: adapter, priorityStoreURL: storeURL)
        #expect(testAdapter is PrioritizingTestAdapter)
        let runner = MutationRunner(
            plan: plan, configuration: configuration, projectRoot: fixture.root, build: WaveStubBuildAdapter(),
            test: testAdapter, workspaces: try WorkspaceManager(projectRoot: fixture.root, scratchRoot: fixture.scratchRoot),
            priorityStore: store
        )
        let report = try await runner.run()
        return Run(report: report, selections: await adapter.selections, detections: fixture.persistedDetections(at: storeURL))
    }

    @Test("A raw failure that confirmation disproves teaches nothing")
    func flakyDowngradeIsNotLearned() async throws {
        let result = try await run([Self.testA: [.failed, .passed], Self.testB: [.passed]])
        #expect(result.report.results.first?.outcome == .flaky)
        #expect(result.detections.isEmpty, "learned from an unverified failure: \(result.detections)")
    }

    @Test("A verified kill is credited exactly once, not once per confirming rerun")
    func verifiedKillIsCreditedOnce() async throws {
        let result = try await run([Self.testA: [.failed, .failed], Self.testB: [.passed]])
        #expect(result.report.results.first?.outcome.isKilled == true, "\(String(describing: result.report.results.first?.outcome)): \(result.report.results.first?.diagnosis ?? "")")
        #expect(result.detections == [Self.testA.onlyTestingArgument: 1])
    }

    @Test("Confirmation reruns the witness test, not the wider selection, and credits the witness")
    func confirmationRerunsTheWitness() async throws {
        // testA passes, testB (the witness) fails and fails again when confirmed.
        let result = try await run([Self.testA: [.passed], Self.testB: [.failed, .failed]])
        #expect(result.report.results.first?.outcome.isKilled == true, "\(String(describing: result.report.results.first?.outcome)): \(result.report.results.first?.diagnosis ?? "")")
        #expect(result.selections.last == [Self.testB], "confirmation ran \(result.selections)")
        #expect(result.detections == [Self.testB.onlyTestingArgument: 1])
    }

    @Test("The report keeps the tests that actually ran, in order, and which one detected")
    func actualAttemptsAreRetained() async throws {
        let result = try await run([Self.testA: [.passed], Self.testB: [.failed, .failed]])
        let attempts = try #require(result.report.results.first?.evidence?.testAttempts)
        #expect(attempts.map(\.selectedTests) == [[Self.testA.onlyTestingArgument], [Self.testB.onlyTestingArgument]])
        #expect(attempts.map(\.status) == ["passed", "failed"])
    }

    @Test("A survivor keeps every test that ran, in order")
    func survivorKeepsAttempts() async throws {
        let result = try await run([:])
        let attempts = try #require(result.report.results.first?.evidence?.testAttempts)
        #expect(attempts.map(\.status) == ["passed", "passed"])
        #expect(attempts.compactMap(\.selectedTests?.first) == [Self.testA, Self.testB].map(\.onlyTestingArgument))
    }

    @Test("A timeout is never learned from")
    func timeoutIsNotLearned() async throws {
        let result = try await run([Self.testA: [.timedOut, .timedOut], Self.testB: [.passed]])
        #expect(result.report.results.first?.outcome.isKilled == false)
        #expect(result.detections.isEmpty)
    }
}

/// A selecting adapter that answers each selected test from its own script, one entry per call.
private actor ScriptedPerTestAdapter: TestSelecting {
    private let coverage: PerTestCoverageMap
    private var script: [TestIdentifier: [TestRunStatus]]
    private var recorded: [Set<TestIdentifier>] = []

    init(coverage: PerTestCoverageMap, script: [TestIdentifier: [TestRunStatus]]) {
        self.coverage = coverage
        self.script = script
    }

    var selections: [Set<TestIdentifier>] { recorded }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        Self.result(.passed)
    }

    func measurePerTestCoverage(
        artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double, scope: Set<String>?, baselineTestDurations: [String: Double]?
    ) async -> PerTestCoverageMap? {
        coverage
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        Self.result(.passed)
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        guard artifact.productHash != "baseline-hash", let selectedTests, let test = selectedTests.first, selectedTests.count == 1 else {
            // The control run, and any run of the whole selection, is scripted to pass.
            if let selectedTests { recorded.append(selectedTests) }
            return Self.result(.passed)
        }
        recorded.append(selectedTests)
        guard var next = script[test], !next.isEmpty else { return Self.result(.passed) }
        let status = next.removeFirst()
        script[test] = next
        return Self.result(status)
    }

    private static func result(_ status: TestRunStatus) -> TestRunResult {
        TestRunResult(
            status: status,
            summary: status == .failed
                ? TestOutcomeSummary(total: 1, passed: 0, failed: 1, failingTests: [], durationSeconds: 0.01)
                : status == .passed ? TestOutcomeSummary(total: 1, passed: 1, failed: 0, failingTests: [], durationSeconds: 0.01) : nil,
            command: CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t"),
            resultArtifactPath: nil, diagnosis: "scripted \(status.rawValue)",
            timeoutOrigin: status == .timedOut ? .process : nil, cleanupVerified: true
        )
    }
}
