@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import MutationPlanner
import os
import Reporting
import SwiftFrontend
import Testing

/// Graceful interruption of `mutantkit run`: stop dispatching, keep what is
/// finished, report it as partial, resume later. None of this sends a real
/// signal — the engine is driven through its injectable `RunStopRequest`, the
/// signal handler through its `handle(signalName:)` entry point.
@Suite("Run interruption")
struct RunInterruptionTests {
    private let root = TestTemp.root
        .appendingPathComponent("mutantkit-interrupt-project-\(UUID().uuidString)")
    private let scratchRoot = TestTemp.root
        .appendingPathComponent("mutantkit-interrupt-scratch-\(UUID().uuidString)")
    private let checkpointURL = TestTemp.root
        .appendingPathComponent("mutantkit-interrupt-\(UUID().uuidString).jsonl")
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

    private func makeRunner(
        plan: MutationPlan, adapter: any TestAdapter, checkpoints: CheckpointStore, stop: RunStopRequest?,
        testBatchSize: Int? = nil, artifactsRoot: URL? = nil
    ) throws -> MutationRunner {
        var configuration = Configuration()
        configuration.execution.testBatchSize = testBatchSize
        // One worker: dispatch order is then deterministic.
        configuration.execution.workers = 1
        return try MutationRunner(
            plan: plan, configuration: configuration, projectRoot: root, build: StubBuildAdapter(), test: adapter,
            workspaces: WorkspaceManager(projectRoot: root, scratchRoot: scratchRoot),
            checkpoints: checkpoints, artifactsRoot: artifactsRoot, stop: stop
        )
    }

    @Test("A stop request lets the running mutant finish, starts no new one, and yields a partial, scoreless report")
    func gracefulStopYieldsPartialReport() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let adapter = InterruptingTestAdapter(onFirstMutant: { stop.request(signal: "SIGINT") })
        let checkpoints = CheckpointStore(url: checkpointURL, policy: .permissive)

        let report = try await makeRunner(plan: plan, adapter: adapter, checkpoints: checkpoints, stop: stop).run()

        #expect(await adapter.mutantCalls == 1, "no new mutant may start once a stop was requested")
        #expect(report.results.count == 1, "the mutant that was running finished and is reported")
        #expect(report.interruption == RunInterruption(signal: "SIGINT", completedMutants: 1, plannedMutants: plan.mutations.count))
        #expect(report.score == nil, "a partial run never reports a score")
        #expect(!report.integrity.passed, "a partial run cannot pass integrity")
        #expect(try await checkpoints.completedIDs(plan: plan).count == 1, "the finished mutant is in the checkpoint")
    }

    @Test("Resuming after a stop runs only the remaining mutants and ends in a complete, unmarked report")
    func resumeCompletesTheRun() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let first = InterruptingTestAdapter(onFirstMutant: { stop.request(signal: "SIGTERM") })
        _ = try await makeRunner(
            plan: plan, adapter: first, checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop
        ).run()

        let second = InterruptingTestAdapter(onFirstMutant: {})
        let report = try await makeRunner(
            plan: plan, adapter: second, checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: nil
        ).run()

        #expect(await second.mutantCalls == plan.mutations.count - 1)
        #expect(report.interruption == nil)
        #expect(report.integrity.passed)
        #expect(report.results.count == plan.mutations.count)
    }

    @Test("A forced stop discards the mutant it cut short: not checkpointed, not reported")
    func forcedStopDiscardsInFlightMutant() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let adapter = InterruptingTestAdapter(onFirstMutant: {
            stop.request(signal: "SIGINT")
            stop.request(signal: "SIGINT")
        })
        let checkpoints = CheckpointStore(url: checkpointURL, policy: .permissive)

        let report = try await makeRunner(plan: plan, adapter: adapter, checkpoints: checkpoints, stop: stop).run()

        #expect(stop.phase == .forced)
        #expect(report.results.isEmpty)
        #expect(report.interruption?.completedMutants == 0)
        #expect(try await checkpoints.completedIDs(plan: plan).isEmpty, "a cut-short mutant must be re-run on resume")
    }

    @Test("Finalize collects results in memory, and nothing finalized after a forced stop")
    func finalizeCollectsOnlyBeforeForce() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let assembler = MutationEvidenceAssembler(
            plan: plan, policy: .permissive, checkpoints: nil, artifactStore: nil, resultCache: nil, resultCacheDigest: nil,
            progress: nil, operationalIssues: OperationalIssueLog(), stop: stop
        )
        let points = Array(plan.mutations.prefix(3))

        for point in points.prefix(2) {
            _ = await assembler.finalize(point: point, infrastructureFailureDiagnosis: "scripted", durationSeconds: 0)
        }
        stop.request(signal: "SIGINT")
        stop.request(signal: "SIGINT")
        _ = await assembler.finalize(point: points[2], infrastructureFailureDiagnosis: "scripted", durationSeconds: 0)

        let finished = await assembler.finished.all()
        #expect(finished.map(\.id) == points.prefix(2).map(\.id).sorted())
        #expect(stop.wasDiscarded(points[2].id))
    }

    @Test("Finalize collects nothing once the run is aborting")
    func finalizeCollectsNothingAfterAbort() async throws {
        let plan = try await makePlan()
        let assembler = MutationEvidenceAssembler(
            plan: plan, policy: .permissive, checkpoints: nil, artifactStore: nil, resultCache: nil, resultCacheDigest: nil,
            progress: nil, operationalIssues: OperationalIssueLog()
        )
        let monitor = RunContainmentMonitor()
        monitor.recordUnverifiedCleanup("scripted")

        await RunContainmentMonitor.$current.withValue(monitor) {
            _ = await assembler.finalize(
                point: plan.mutations[0], infrastructureFailureDiagnosis: "scripted", durationSeconds: 0
            )
        }

        #expect(await assembler.finished.all().isEmpty)
    }

    @Test("A forced stop raised inside runBatch does not throw out of the batched path: the batches that ran stay recorded")
    func forcedStopInsideBatchedEvaluateKeepsRealBatchFigures() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let fired = OSAllocatedUnfairLock(initialState: false)
        // Stop once, on the first batch: two requests = the forced phase. Later batches
        // must not request again (a third request is the abort phase).
        let adapter = BatchPassingAdapter(onBatch: {
            guard !fired.withLock({ let was = $0; $0 = true; return was }) else { return }
            stop.request(signal: "SIGINT")
            stop.request(signal: "SIGINT")
        })
        let runner = try makeRunner(
            plan: plan, adapter: adapter, checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive),
            stop: stop, testBatchSize: 2
        )

        let report = try await runner.run()

        #expect(stop.phase == .forced)
        let batch = try #require(report.batchExecution, "nil would read as batching off")
        // Nothing in the batched isolated path throws on a stop, so the figures are
        // the real ones: batches ran and are counted.
        #expect(batch.batchCount > 0)
        #expect(report.interruption != nil)
    }

    /// Every run token directory under `artifacts` for the plan's work unit, with its recorded seal time.
    private func sealTimes(_ artifacts: URL, plan: MutationPlan) throws -> [Int64?] {
        let unit = artifacts.appendingPathComponent(plan.workUnitID)
        let tokens = (try? FileManager.default.contentsOfDirectory(atPath: unit.path)) ?? []
        return try tokens.map { token in
            let data = try Data(contentsOf: unit.appendingPathComponent(token).appendingPathComponent(ResultArtifactStore.stateFileName))
            return try JSONDecoder().decode(ResultArtifactRunState.self, from: data).sealedAtMilliseconds
        }
    }

    @Test("A finished run seals the result artifact token it published under, so retention can prune it")
    func runSealsItsArtifactToken() async throws {
        let plan = try await makePlan()
        let artifacts = root.appendingPathComponent("artifacts")
        let adapter = InterruptingTestAdapter(onFirstMutant: {}, bundlesIn: scratchRoot)
        _ = try await makeRunner(
            plan: plan, adapter: adapter, checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: nil,
            artifactsRoot: artifacts
        ).run()

        let seals = try sealTimes(artifacts, plan: plan)
        #expect(seals.count == 1, "one runner publishes under one token")
        #expect(seals.allSatisfy { $0 != nil }, "an unsealed token is never pruned")
    }

    @Test("A forced stop still seals the token: the run is over and nothing more will be published under it")
    func forcedStopSealsItsArtifactToken() async throws {
        let plan = try await makePlan()
        let artifacts = root.appendingPathComponent("artifacts")
        let stop = RunStopRequest()
        let adapter = InterruptingTestAdapter(onFirstMutant: {
            stop.request(signal: "SIGINT")
            stop.request(signal: "SIGINT")
        }, bundlesIn: scratchRoot)
        _ = try await makeRunner(
            plan: plan, adapter: adapter, checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop,
            artifactsRoot: artifacts
        ).run()

        let seals = try sealTimes(artifacts, plan: plan)
        #expect(!seals.isEmpty, "the cut-short mutant's bundle was published, so a token exists")
        #expect(seals.allSatisfy { $0 != nil })
    }

    @Test("A stop that arrives after the last mutant finished leaves a complete report unmarked")
    func lateStopDoesNotMarkCompleteReport() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let adapter = InterruptingTestAdapter(onFirstMutant: {})
        let runner = try makeRunner(
            plan: plan, adapter: adapter, checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop
        )

        var report = try await runner.run()
        stop.request(signal: "SIGINT")
        report = try await makeRunner(
            plan: plan, adapter: InterruptingTestAdapter(onFirstMutant: {}),
            checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop
        ).run()

        #expect(report.interruption == nil, "everything was already checkpointed, so nothing is partial")
        #expect(report.integrity.passed)
    }

    @Test("Further signals escalate: finish in-flight, then terminate, then exit")
    func signalHandlerEscalates() {
        let events = LockedLog()
        let stop = RunStopRequest()
        let handler = RunSignalHandler(
            stop: stop, onForce: { events.add("force") }, onAbort: { events.add("abort") }, log: { events.add($0) },
            now: SteppingClock.pastWindow
        )

        handler.handle(signalName: "SIGHUP")
        #expect(stop.phase == .graceful)
        #expect(events.entries.count == 1)
        #expect(events.entries[0].contains("no new mutants will start"))

        handler.handle(signalName: "SIGINT")
        #expect(stop.phase == .forced)
        #expect(events.entries.contains("force"))

        handler.handle(signalName: "SIGINT")
        #expect(events.entries.last == "abort")
        #expect(stop.signalName == "SIGHUP", "the report names the signal that started the interruption")
    }

    @Test("Finishing restores the dispositions the process had before the run, not the defaults")
    func signalHandlerRestoresDispositions() {
        // SIGHUP ignored is what `nohup` hands a process.
        let original = signal(SIGHUP, SIG_IGN)
        let handler = RunSignalHandler(stop: RunStopRequest(), onForce: {}, onAbort: {}, log: { _ in })
        handler.start()
        handler.finish()
        let restored = signal(SIGHUP, original)
        #expect(unsafeBitCast(restored, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self))
    }

    @Test("The resume command is the typed one without --no-resume, quoted for a shell")
    func resumeCommandDropsNoResume() {
        let command = RunCommand.resumeCommand(
            arguments: ["mutantkit", "run", "--no-resume", "--plan", "my plan.json", "--project-root", "/p"]
        )
        #expect(command == "mutantkit run --plan 'my plan.json' --project-root /p")
    }

    @Test("The summary says partial, names the checkpoint and the resume command; unfingerprinted runs say nothing is resumable")
    func interruptionSummaryText() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let adapter = InterruptingTestAdapter(onFirstMutant: { stop.request(signal: "SIGINT") })
        let report = try await makeRunner(
            plan: plan, adapter: adapter, checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop
        ).run()

        let summary = try #require(RunCommand.interruptionSummary(
            report: report, stop: stop, checkpointURL: checkpointURL, checkpointed: true, arguments: ["mutantkit", "run"]
        ))
        #expect(summary.contains("PARTIAL"))
        #expect(summary.contains(checkpointURL.path))
        #expect(summary.contains("Resume with: mutantkit run"))
        // An isolated partial report still tells its reader to resume.
        #expect(try ConsoleReporter(colorEnabled: false).render(report).contains("Resume the run to finish it."))

        let unsaved = try #require(RunCommand.interruptionSummary(
            report: report, stop: stop,
            checkpointURL: root.appendingPathComponent("checkpoint-x-unfingerprinted.jsonl"), checkpointed: true,
            arguments: ["mutantkit", "run"]
        ))
        #expect(!unsaved.contains("Resume with"))
        #expect(RunCommand.interruptionSummary(
            report: report, stop: nil, checkpointURL: checkpointURL, checkpointed: true, arguments: []
        ) == nil)
    }

    @Test("The interrupt hint states when resuming works")
    func interruptionHintStatesTheResumeCondition() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let report = try await makeRunner(
            plan: plan, adapter: InterruptingTestAdapter(onFirstMutant: { stop.request(signal: "SIGTERM") }),
            checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop
        ).run()

        let summary = try #require(RunCommand.interruptionSummary(
            report: report, stop: stop, checkpointURL: checkpointURL, checkpointed: true, arguments: ["mutantkit", "run"]
        ))
        #expect(summary.contains("Resuming needs the same project files (untracked ones included"))
    }

    @Test("A run without a checkpoint says its finished mutants are in the report and promises no resume")
    func uncheckpointedSummaryPromisesNoResume() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let report = try await makeRunner(
            plan: plan, adapter: InterruptingTestAdapter(onFirstMutant: { stop.request(signal: "SIGTERM") }),
            checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop
        ).run()

        let summary = try #require(RunCommand.interruptionSummary(
            report: report, stop: stop, checkpointURL: checkpointURL, checkpointed: false, arguments: ["mutantkit", "run"]
        ))
        #expect(summary.contains("PARTIAL"))
        #expect(summary.contains("SIGTERM"))
        #expect(summary.contains("in this report; nothing is saved for resume"))
        #expect(!summary.contains("Resume with"))
        #expect(!summary.contains(checkpointURL.path))
        #expect(!summary.contains("checkpoint"))
    }

    @Test("The interruption marker survives a JSON round trip, and reports without it still decode")
    func interruptionRoundTrips() async throws {
        let plan = try await makePlan()
        let stop = RunStopRequest()
        let report = try await makeRunner(
            plan: plan, adapter: InterruptingTestAdapter(onFirstMutant: { stop.request(signal: "SIGINT") }),
            checkpoints: CheckpointStore(url: checkpointURL, policy: .permissive), stop: stop
        ).run()

        let decoded = try RunReport.decode(from: report.encoded())
        #expect(decoded.interruption == report.interruption)

        let object = try #require(JSONSerialization.jsonObject(with: report.encoded()) as? [String: Any])
        var legacy = object
        legacy.removeValue(forKey: "interruption")
        #expect(try RunReport.decode(from: JSONSerialization.data(withJSONObject: legacy)).interruption == nil)
    }
}

@Suite("Run progress breakdown")
struct RunProgressBreakdownTests {
    @Test("Completions are broken down by what the mutants turned out to be")
    func breakdownCountsOutcomes() async {
        let started = Date(timeIntervalSince1970: 0)
        let reporter = ProgressReporter(total: 8, label: "mutants", startedAt: started, interactive: false)
        let outcomes: [MutationOutcome] = [
            .killedByAssertion, .killedByCrash, .survived, .unviable, .flaky, .timedOut, .notMaterialized, .noCoverage
        ]
        for outcome in outcomes { await reporter.recordCompletion(outcome: outcome, now: started.addingTimeInterval(8)) }

        let line = await reporter.line(now: started.addingTimeInterval(8))
        #expect(line?.contains("killed 2, survived 1, unviable 1, unstable 2, not materialized 1, other 1") == true)
    }

    @Test("Zero optional buckets stay out of the line; a counter with no outcomes has no breakdown at all")
    func breakdownOmitsEmptyBuckets() async {
        let started = Date(timeIntervalSince1970: 0)
        let reporter = ProgressReporter(total: 4, startedAt: started, interactive: false)
        await reporter.recordCompletion(outcome: .killedByAssertion, now: started)
        #expect(await reporter.line(now: started)?.contains("killed 1, survived 0\n") == true)

        let plain = ProgressReporter(total: 4, startedAt: started, interactive: false)
        await plain.recordCompletion(now: started)
        #expect(await plain.line(now: started)?.contains("killed") == false)
    }

    @Test("A terminal rewrites one line in place; a non-terminal gets plain, newline-terminated lines")
    func ttyAndPlainRendering() {
        let line = "mutants [1/4] 25% — elapsed 1s, ETA ~3s\n"
        #expect(ProgressReporter.rendered(line, interactive: false, final: false) == line)
        #expect(ProgressReporter.rendered(line, interactive: true, final: false) == "\r\u{1B}[2Kmutants [1/4] 25% — elapsed 1s, ETA ~3s")
        #expect(ProgressReporter.rendered(line, interactive: true, final: true).hasSuffix("ETA ~3s\n"))
    }
}

private final class LockedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var entries: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func add(_ entry: String) {
        lock.lock()
        storage.append(entry)
        lock.unlock()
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
    private(set) var mutantCalls = 0
    private let onFirstMutant: @Sendable () -> Void
    /// When set, each mutant run leaves a result bundle here and reports its path.
    private let bundlesIn: URL?

    init(onFirstMutant: @escaping @Sendable () -> Void, bundlesIn: URL? = nil) {
        self.onFirstMutant = onFirstMutant
        self.bundlesIn = bundlesIn
    }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        Self.result(.passed)
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        mutantCalls += 1
        if mutantCalls == 1 { onFirstMutant() }
        return Self.result(.failed, bundle: try bundlesIn.map { dir in
            let bundle = dir.appendingPathComponent("bundle-\(UUID().uuidString).xcresult")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("result".utf8).write(to: bundle)
            return bundle
        })
    }

    private static func result(_ status: TestRunStatus, bundle: URL? = nil) -> TestRunResult {
        TestRunResult(
            status: status,
            summary: status == .failed
                ? TestOutcomeSummary(total: 1, passed: 0, failed: 1, failingTests: ["testX"], durationSeconds: 0.01)
                : nil,
            command: CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t"),
            resultArtifactPath: bundle, diagnosis: "scripted \(status.rawValue)"
        )
    }
}

/// Passes every run; batch-capable so the runner takes the batched dispatch path.
/// `onBatch` runs inside `runBatch`, i.e. inside the batched evaluate path itself.
private actor BatchPassingAdapter: BatchTestable {
    private let onBatch: @Sendable () -> Void

    init(onBatch: @escaping @Sendable () -> Void = {}) {
        self.onBatch = onBatch
    }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        Self.passed()
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        Self.passed()
    }

    func runBatch(
        _ items: [BatchMutantItem], in workspace: URL, timeoutSeconds: Double, nativeTimeoutAllowanceSeconds: Double?
    ) async -> [MutationID: TestRunResult] {
        onBatch()
        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, Self.passed()) })
    }

    private static func passed() -> TestRunResult {
        TestRunResult(
            status: .passed, summary: nil,
            command: CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t"),
            resultArtifactPath: nil, diagnosis: "scripted pass"
        )
    }
}

/// A clock that moves past `RunSignalHandler.repeatWindow` on every read, so consecutive signals are separate requests.
enum SteppingClock {
    static var pastWindow: @Sendable () -> TimeInterval {
        let ticks = OSAllocatedUnfairLock(initialState: 0.0)
        return { ticks.withLock { $0 += RunSignalHandler.repeatWindow + 1; return $0 } }
    }
}
