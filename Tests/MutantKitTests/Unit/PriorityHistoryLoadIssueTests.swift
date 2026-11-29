@testable import CLI
import Foundation
import MutationExecution
import MutationModel
import MutationPlanner
import SwiftFrontend
import Testing

/// A priority-history load problem (ignored file) is a run-level fact. Every run path that loads
/// the store must put it in `RunReport.operationalIssues`, whatever else the run did or skipped.
@Suite("Priority history load issue reaches the report on every run path")
struct PriorityHistoryLoadIssueTests {
    private struct Fixture {
        let root: URL
        let scratch: URL
        let storeURL: URL
        let configuration: Configuration
        let plan: MutationPlan

        static func make() async throws -> Fixture {
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("mutantkit-priority-load-\(UUID().uuidString)", isDirectory: true)
            let root = base.appendingPathComponent("project")
            let source = root.appendingPathComponent("Sources/A.swift")
            try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("struct A { var enabled = true }".utf8).write(to: source)
            let storeURL = base.appendingPathComponent("test-priority.json")
            try Data("not json".utf8).write(to: storeURL) // ignored whole at load
            let configuration = Configuration()
            let toolchain = ToolchainFingerprint(
                toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
            )
            let plan = try await MutationPlanner().makePlan(
                configuration: configuration, projectRoot: root, toolchain: toolchain, diffScope: nil
            )
            try #require(!plan.mutations.isEmpty)
            return Fixture(
                root: root, scratch: base.appendingPathComponent("scratch"), storeURL: storeURL,
                configuration: configuration, plan: plan
            )
        }

        var workspaces: WorkspaceManager { get throws { try WorkspaceManager(projectRoot: root, scratchRoot: scratch) } }
        var schemataWorkspaces: WorkspaceManager {
            get throws { try WorkspaceManager(projectRoot: root, scratchRoot: scratch.appendingPathComponent("schemata")) }
        }

        func context(test: any TestAdapter & SchemataTestable, store: TestPriorityStore) -> HybridExecutionEngine.Context {
            HybridExecutionEngine.Context(
                plan: plan, configuration: configuration, projectRoot: root,
                adapter: Adapter(testAdapter: test), testAdapter: test,
                toolchain: ToolchainFingerprint(
                    toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
                ),
                priorityStore: store,
                coverageCache: CoverageProfileCache(root: scratch.appendingPathComponent("coverage")), coverageCacheKey: nil
            )
        }
    }

    private static func expectIgnoredIssue(_ report: RunReport, sourceLocation: SourceLocation = #_sourceLocation) {
        let kinds = report.operationalIssues.map(\.kind)
        #expect(kinds.filter { $0 == .priorityHistoryIgnored }.count == 1, "got \(kinds)", sourceLocation: sourceLocation)
    }

    @Test("Normal isolated path reports it")
    func normalPath() async throws {
        let fixture = try await Fixture.make()
        let runner = try MutationRunner(
            plan: fixture.plan, configuration: fixture.configuration, projectRoot: fixture.root,
            build: StubBuild(), test: ScriptedTest(baselinePasses: true), workspaces: fixture.workspaces,
            priorityStore: TestPriorityStore(url: fixture.storeURL)
        )
        Self.expectIgnoredIssue(try await runner.run())
    }

    @Test("Fail-closed baseline path reports it")
    func failClosedBaselinePath() async throws {
        let fixture = try await Fixture.make()
        let runner = try MutationRunner(
            plan: fixture.plan, configuration: fixture.configuration, projectRoot: fixture.root,
            build: StubBuild(), test: ScriptedTest(baselinePasses: false), workspaces: fixture.workspaces,
            priorityStore: TestPriorityStore(url: fixture.storeURL)
        )
        let report = try await runner.run()
        #expect(report.integrity.violations.contains { $0.kind == .baselineMismatch })
        Self.expectIgnoredIssue(report)
    }

    @Test("Schemata path with no isolated portion reports it")
    func schemataOnlyPath() async throws {
        let fixture = try await Fixture.make()
        let test = ScriptedTest(baselinePasses: true)
        // Every mutation "embedded" and no program to run: neither portion runs a mutant.
        let report = try await HybridExecutionEngine.runHybrid(
            context: fixture.context(test: test, store: TestPriorityStore(url: fixture.storeURL)),
            classification: HybridExecutionEngine.SchemataClassification(
                programs: [], embeddedIDs: Set(fixture.plan.mutations.map(\.id)), sources: [:], plannerFallbackReasons: [:]
            ),
            workspaces: fixture.workspaces, schemataWorkspaces: fixture.schemataWorkspaces, startedAt: Date()
        )
        Self.expectIgnoredIssue(report)
    }

    @Test("Schemata path whose shared baseline fails reports it")
    func schemataFailedSharedBaselinePath() async throws {
        let fixture = try await Fixture.make()
        let test = ScriptedTest(baselinePasses: false)
        let report = try await HybridExecutionEngine.runHybrid(
            context: fixture.context(test: test, store: TestPriorityStore(url: fixture.storeURL)),
            classification: HybridExecutionEngine.SchemataClassification(
                programs: [], embeddedIDs: Set(fixture.plan.mutations.map(\.id)), sources: [:], plannerFallbackReasons: [:]
            ),
            workspaces: fixture.workspaces, schemataWorkspaces: fixture.schemataWorkspaces, startedAt: Date()
        )
        #expect(report.integrity.violations.contains { $0.kind == .baselineMismatch })
        Self.expectIgnoredIssue(report)
    }

    @Test("Schemata path with an isolated fallback portion reports it exactly once")
    func schemataWithFallbackPath() async throws {
        let fixture = try await Fixture.make()
        let test = ScriptedTest(baselinePasses: true)
        let report = try await HybridExecutionEngine.runHybrid(
            context: fixture.context(test: test, store: TestPriorityStore(url: fixture.storeURL)),
            classification: HybridExecutionEngine.SchemataClassification(
                programs: [], embeddedIDs: [], sources: [:], plannerFallbackReasons: [:]
            ),
            workspaces: fixture.workspaces, schemataWorkspaces: fixture.schemataWorkspaces, startedAt: Date()
        )
        #expect(!report.results.isEmpty, "the isolated fallback portion must have run")
        Self.expectIgnoredIssue(report)
    }

    /// A run-level abort throws `RunAbortedError` and builds no report, so the load issue can only reach
    /// stderr: it must be taken from the store before the first abort check, not left pending.
    private static func trippedScope(_ body: @Sendable () async throws -> Void) async throws {
        try await RunContainmentMonitor.withRunScope { monitor in
            monitor.recordUnverifiedCleanup("injected before the run started")
            try await body()
        }
    }

    @Test("Isolated path aborted before the baseline still drains the load issue")
    func isolatedAbortPath() async throws {
        let fixture = try await Fixture.make()
        let store = TestPriorityStore(url: fixture.storeURL)
        let runner = try MutationRunner(
            plan: fixture.plan, configuration: fixture.configuration, projectRoot: fixture.root,
            build: StubBuild(), test: ScriptedTest(baselinePasses: true), workspaces: fixture.workspaces,
            priorityStore: store
        )
        await #expect(throws: RunAbortedError.self) { try await Self.trippedScope { _ = try await runner.run() } }
        #expect(await store.takeIssues().isEmpty, "the load issue must have been drained, not left pending")
    }

    @Test("Schemata path aborted before the shared baseline still drains the load issue")
    func schemataAbortPath() async throws {
        let fixture = try await Fixture.make()
        let store = TestPriorityStore(url: fixture.storeURL)
        let context = fixture.context(test: ScriptedTest(baselinePasses: true), store: store)
        let workspaces = try fixture.workspaces
        let schemataWorkspaces = try fixture.schemataWorkspaces
        await #expect(throws: RunAbortedError.self) {
            try await Self.trippedScope {
                _ = try await HybridExecutionEngine.runHybrid(
                    context: context,
                    classification: HybridExecutionEngine.SchemataClassification(
                        programs: [], embeddedIDs: [], sources: [:], plannerFallbackReasons: [:]
                    ),
                    workspaces: workspaces, schemataWorkspaces: schemataWorkspaces, startedAt: Date()
                )
            }
        }
        #expect(await store.takeIssues().isEmpty, "the load issue must have been drained, not left pending")
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private struct EarlyFailure: Error {}

    @Test("A run that throws before an engine starts warns once on stderr")
    func earlyThrowDrainsOnce() async throws {
        let fixture = try await Fixture.make()
        let store = TestPriorityStore(url: fixture.storeURL)
        let lines = Lines()
        await #expect(throws: EarlyFailure.self) {
            try await RunCommand.draining(store, emit: { lines.add($0) }, { throw EarlyFailure() })
        }
        #expect(lines.all.count == 1 && lines.all[0].hasPrefix("warning: Priority history"), "got \(lines.all)")
        #expect(await store.takeIssues().isEmpty)
    }

    @Test("A successful body prints nothing here, leaving the issue to the engine")
    func successDoesNotDrain() async throws {
        let fixture = try await Fixture.make()
        let store = TestPriorityStore(url: fixture.storeURL)
        let lines = Lines()
        try await RunCommand.draining(store, emit: { lines.add($0) }, {})
        #expect(lines.all.isEmpty)
        #expect(await store.takeIssues().count == 1)
    }

    @Test("An engine that already drained the store leaves nothing for the throw path")
    func drainedThenThrowPrintsNothing() async throws {
        let fixture = try await Fixture.make()
        let store = TestPriorityStore(url: fixture.storeURL)
        let lines = Lines()
        await #expect(throws: EarlyFailure.self) {
            try await RunCommand.draining(store, emit: { lines.add($0) }, {
                _ = await store.takeIssues() // what an engine's drain does
                throw EarlyFailure()
            })
        }
        #expect(lines.all.isEmpty, "got \(lines.all)")
    }

    @Test("RunCommand runs everything after the store is built inside the draining wrapper")
    func runCommandWrapsTheRun() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLI/Commands/RunCommand.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try #require(text.range(of: "Self.resolveTestAdapter("))
        #expect(text[start.lowerBound...].prefix(900).contains("try await Self.draining(runnerPriorityStore)"))
    }

    /// The CLI hands the one store to the engine context, which is how the schemata path reaches it.
    @Test("RunCommand gives the schemata engine context the run's priority store")
    func runCommandWiresTheStoreIntoTheEngineContext() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLI/Commands/RunCommand.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try #require(text.range(of: "HybridExecutionEngine.Context("))
        let call = String(text[start.lowerBound...].prefix(1200))
        #expect(call.contains("priorityStore: runnerPriorityStore"))
    }
}

// MARK: - Fakes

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

private actor ScriptedTest: TestAdapter, SchemataTestable {
    let baselinePasses: Bool
    init(baselinePasses: Bool) { self.baselinePasses = baselinePasses }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        Self.result(baselinePasses ? .passed : .failed)
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        Self.result(.failed)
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
