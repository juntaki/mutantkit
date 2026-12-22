import Foundation
@testable import MutationExecution
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// One chunk build, several concurrent test runs: with `workers` above the chunk count a chunk's entries run in
/// lanes, each a copy-on-write clone of the pristine built workspace (`SchemataMutationRunner+Lanes`).
///
/// Lanes need a whole-tree clone primitive; on a volume without one the runner keeps running a chunk's entries one
/// at a time, so these tests are skipped there (Linux, stage 2).
@Suite("SchemataMutationRunner: entry lanes within one chunk")
struct SchemataMutationRunnerEntryLanesTests {
    private static let source = """
    func flagA() -> Bool { true }
    func flagB() -> Bool { true }
    func flagC() -> Bool { true }
    func flagD() -> Bool { true }

    """
    private static let relativePath = "Widget.swift"
    private static let projectIdentity = "App.xcodeproj"
    private static let target = "TA"
    private static let lowererID = "bool-literal"
    private static let lowererVersion = 1
    private static let sourceEmbeddingID = SHA256Digest.of(Data(source.utf8))
    private static let confirmsTimeoutsOnly = MutationVerdictVerifier.VerdictVerificationPolicy(
        retestKilledMutants: false, confirmCrashKills: false, confirmTimedOutMutants: true
    )

    private static let volumeClones = WorkspaceManager.probeAPFSCloneSupport(at: makeTempDir("probe"))

    private static func makeTempDir(_ prefix: String) -> URL {
        let url = TestTemp.root.appendingPathComponent("mutantkit-lanes-\(prefix)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private struct Fixture {
        let points: [MutationPoint]
        let program: SchemataProgram
        let adapter: FakeSchemataAdapter

        func token(_ index: Int) -> SchemataSelectorToken { SchemataSelectorToken(namespace: UInt64(index + 1), localIndex: 1) }
    }

    /// One chunk with `count` entries (tokens 1...count), each scripted `behaviors[i]` (default: passes with a hit).
    private func fixture(count: Int, behaviors: [Int: [FakeSchemataAdapter.Behavior]] = [:]) throws -> Fixture {
        let discovered = try CoreOperatorExpansionTestSupport.discover(
            Self.source, operatorID: BoolLiteralInversionOperator.descriptor.id, relativePath: Self.relativePath
        )
        let points = Array(discovered.sorted { $0.utf8Range.start < $1.utf8Range.start }.prefix(count))
        precondition(points.count == count)
        let adapter = FakeSchemataAdapter()
        var entries: [SchemataPlanEntry] = []
        for (index, point) in points.enumerated() {
            let token = SchemataSelectorToken(namespace: UInt64(index + 1), localIndex: 1)
            entries.append(SchemataPlanEntry(
                mutationID: point.id,
                placement: .embedded(placements: [SchemataEmbeddedPlacement(
                    chunkID: "chunk-0", selectorToken: token, sourceEmbeddingID: Self.sourceEmbeddingID.rawValue,
                    lowererID: Self.lowererID, lowererVersion: Self.lowererVersion, projectIdentity: Self.projectIdentity,
                    target: Self.target, module: Self.target, product: "TA.app", expectedImages: []
                )]),
                conflictGroup: nil, projectIdentity: Self.projectIdentity, target: Self.target, module: Self.target, product: "TA.app"
            ))
            adapter.scripts[token] = .init(
                compilationUnitID: CompilationUnitID.derive(
                    projectIdentity: Self.projectIdentity, target: Self.target, module: Self.target,
                    sourcePath: point.file, lowererID: Self.lowererID, lowererVersion: Self.lowererVersion
                ),
                sourceEmbeddingID: Self.sourceEmbeddingID, behaviors: behaviors[index] ?? [.passed(includeHit: true)]
            )
        }
        let program = SchemataProgram(
            chunkID: "chunk-0", sourceEmbeddingID: Self.sourceEmbeddingID.rawValue,
            loweredSources: [SchemataSourceFile(relativePath: Self.relativePath, contents: Self.source)], entries: entries
        )
        return Fixture(points: points, program: program, adapter: adapter)
    }

    /// Sandbox containers (chunk, template, lane) still under `scratch`.
    private func leftoverContainers(_ scratch: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []).filter { $0.hasPrefix("sbx_") }
    }

    private func run(
        _ fixture: Fixture, workers: Int, scratch: URL = SchemataMutationRunnerEntryLanesTests.makeTempDir("scratch")
    ) async throws -> SchemataMutationRunner.Outcome {
        let runner = SchemataMutationRunner(
            planID: "plan-1", workUnitID: "wu-1", programs: [fixture.program],
            points: Dictionary(uniqueKeysWithValues: fixture.points.map { ($0.id, $0) }),
            originalSources: [Self.relativePath: Data(Self.source.utf8)],
            build: fixture.adapter, test: fixture.adapter,
            workspaces: try WorkspaceManager(
                projectRoot: Self.makeTempDir("project"), scratchRoot: scratch
            ),
            timeouts: TimeoutSettings(baselineSeconds: 30), toolchainHash: "toolchain", buildArgumentsHash: "args",
            policy: Self.confirmsTimeoutsOnly, maxVerifiedTimeoutsPerChunk: 3, workers: workers
        )
        return try await runner.run()
    }

    @Test("one chunk's entries run concurrently under the worker budget, on a single build", .enabled(if: Self.volumeClones))
    func entriesRunConcurrentlyOnOneBuild() async throws {
        let f = try fixture(count: 4)
        for index in 0 ..< 4 { f.adapter.delayNanosecondsBeforeRun[f.token(index)] = 300_000_000 }

        let outcome = try await run(f, workers: 4)

        #expect(outcome.results.count == 4)
        #expect(outcome.isolatedFallbacks.isEmpty)
        #expect(f.adapter.buildCallCount == 1)
        #expect(f.adapter.maxConcurrentTokenRuns >= 2)
        #expect(f.adapter.maxConcurrentTokenRuns <= 4)
        // Each concurrent run had a workspace of its own, none of them the built original.
        let workspaces = f.adapter.workspacesSeenByToken.values.flatMap { $0 }
        #expect(Set(workspaces.map(\.path)).count >= 2)
    }

    @Test("an adapter that cannot run in clones keeps a chunk's entries serial", .enabled(if: Self.volumeClones))
    func adapterWithoutCloneSupportStaysSerial() async throws {
        let f = try fixture(count: 3)
        f.adapter.runsSchemataTokensInClonedWorkspaces = false
        for index in 0 ..< 3 { f.adapter.delayNanosecondsBeforeRun[f.token(index)] = 100_000_000 }

        let outcome = try await run(f, workers: 4)

        #expect(outcome.results.count == 3)
        #expect(f.adapter.maxConcurrentTokenRuns == 1)
    }

    @Test(
        "a timeout in one lane neither rebuilds the chunk nor leaves residue for sibling entries",
        .enabled(if: Self.volumeClones)
    )
    func timeoutIsContainedInItsOwnLane() async throws {
        // Entry 0 times out once, then its confirmation passes (flaky); entries 1 and 2 pass.
        let f = try fixture(count: 3, behaviors: [0: [.timedOut, .passed(includeHit: true)]])
        f.adapter.timedOutRunsLeaveResidue = true
        f.adapter.delayNanosecondsBeforeRun[f.token(1)] = 200_000_000
        f.adapter.delayNanosecondsBeforeRun[f.token(2)] = 200_000_000

        let outcome = try await run(f, workers: 3)

        #expect(outcome.results.count == 3)
        #expect(outcome.isolatedFallbacks.isEmpty)
        // Containment is a re-clone of the pristine build, not a second build.
        #expect(f.adapter.buildCallCount == 1)
        // No run, sibling or confirmation, ran on top of the timed-out run's residue.
        #expect(f.adapter.individualRunsThatSawResidue.isEmpty)
        // The timed-out entry was confirmed in a workspace other than the one it timed out in.
        let entryZero = try #require(f.adapter.workspacesSeenByToken[f.token(0)])
        #expect(entryZero.count == 2)
        #expect(entryZero[0] != entryZero[1] || !FileManager.default.fileExists(
            atPath: entryZero[1].appendingPathComponent(FakeSchemataAdapter.residueFileName).path
        ))
        #expect(outcome.results.first { $0.id == f.points[1].id }?.outcome == .survived)
        #expect(outcome.results.first { $0.id == f.points[2].id }?.outcome == .survived)
    }

    @Test("lane verdicts equal serial verdicts, in the same order", .enabled(if: Self.volumeClones))
    func verdictsMatchSerialRun() async throws {
        let behaviors: [Int: [FakeSchemataAdapter.Behavior]] = [
            0: [.timedOut, .timedOut], 1: [.crashed, .crashed], 3: [.timedOut, .passed(includeHit: true)]
        ]
        let serial = try await run(fixture(count: 4, behaviors: behaviors), workers: 1)
        let lanes = try await run(fixture(count: 4, behaviors: behaviors), workers: 4)

        #expect(lanes.results.map(\.id) == serial.results.map(\.id))
        #expect(lanes.results.map(\.outcome) == serial.results.map(\.outcome))
        #expect(lanes.isolatedFallbacks == serial.isolatedFallbacks)
    }

    /// Write attempts a test makes into the built workspace through an absolute path, and what they did.
    private final class WriteAttempts: @unchecked Sendable {
        private let lock = NSLock()
        private var failed: [String] = []
        private var landed: [String] = []

        func attempt(_ name: String, _ write: () throws -> Void) {
            let outcome: Result<Void, Error> = Result { try write() }
            lock.withLock {
                if case .failure = outcome { failed.append(name) } else { landed.append(name) }
            }
        }

        var snapshot: (failed: Set<String>, landed: Set<String>) { lock.withLock { (Set(failed), Set(landed)) } }
    }

    @Test(
        "every kind of write into the built workspace through an absolute path is prevented, and lanes still produce verdicts",
        .enabled(if: Self.volumeClones)
    )
    func writesIntoBuiltWorkspaceArePrevented() async throws {
        let f = try fixture(count: 3)
        let adapter = f.adapter
        let attempts = WriteAttempts()
        f.adapter.beforeNextRun[f.token(1)] = {
            guard let built = adapter.builtWorkspaces.first else { return }
            let product = built.appendingPathComponent(FakeSchemataAdapter.productRelativePath)
            let source = built.appendingPathComponent(FakeSchemataAdapter.sourceRelativePath)
            let manager = FileManager.default
            // Write and revert.
            attempts.attempt("write-revert") {
                let original = try Data(contentsOf: source)
                try Data("changed".utf8).write(to: source)
                try original.write(to: source)
            }
            // Same size, modification time put back.
            attempts.attempt("same-size-same-mtime") {
                let before = try manager.attributesOfItem(atPath: source.path)[.modificationDate] as? Date
                try Data("BUILT".utf8).write(to: source)
                if let before { try manager.setAttributes([.modificationDate: before], ofItemAtPath: source.path) }
            }
            // A build product, and a new file next to it.
            attempts.attempt("build-product") { try Data("x".utf8).write(to: product) }
            attempts.attempt("new-build-file") {
                try Data("x".utf8).write(to: product.deletingLastPathComponent().appendingPathComponent("new.a"))
            }
            // A new file at the root of the workspace.
            attempts.attempt("new-root-file") { try Data("x".utf8).write(to: built.appendingPathComponent("new.txt")) }
        }

        let scratch = Self.makeTempDir("scratch")
        let outcome = try await run(f, workers: 3, scratch: scratch)

        #expect(leftoverContainers(scratch).isEmpty)
        let seen = attempts.snapshot
        #expect(seen.landed.isEmpty)
        #expect(seen.failed == ["write-revert", "same-size-same-mtime", "build-product", "new-build-file", "new-root-file"])
        // The lock did not cost the chunk its lanes or its verdicts.
        #expect(outcome.results.count == 3)
        #expect(outcome.isolatedFallbacks.isEmpty)
        #expect(f.adapter.tokenlessRunCount == 1)
        #expect(f.adapter.buildCallCount == 1)
    }

    @Test("a suite that cannot pass in a lane runs the chunk's entries serially", .enabled(if: Self.volumeClones))
    func failingControlFallsBackToSerialEntries() async throws {
        let f = try fixture(count: 3)
        f.adapter.controlFails = true
        for index in 0 ..< 3 { f.adapter.delayNanosecondsBeforeRun[f.token(index)] = 50_000_000 }
        // The serial entries run in the built workspace itself, which must be writable again by then.
        let adapter = f.adapter
        let attempts = WriteAttempts()
        f.adapter.beforeNextRun[f.token(0)] = {
            guard let built = adapter.builtWorkspaces.first else { return }
            attempts.attempt("serial-write") { try Data("x".utf8).write(to: built.appendingPathComponent("serial.txt")) }
        }
        let scratch = Self.makeTempDir("scratch")

        let outcome = try await run(f, workers: 3, scratch: scratch)

        #expect(attempts.snapshot.landed == ["serial-write"])
        #expect(leftoverContainers(scratch).isEmpty)
        #expect(f.adapter.tokenlessRunCount >= 1)
        #expect(f.adapter.maxConcurrentTokenRuns == 1)
        #expect(f.adapter.buildCallCount == 1)
        #expect(outcome.results.count == 3)
        #expect(outcome.isolatedFallbacks.isEmpty)
    }

    @Test("an entry that cannot be listed fails closed to serial entries", .enabled(if: Self.volumeClones))
    func unlistableEntryFailsClosed() async throws {
        let f = try fixture(count: 3)
        f.adapter.buildLeavesUnlistableDirectory = true
        for index in 0 ..< 3 { f.adapter.delayNanosecondsBeforeRun[f.token(index)] = 50_000_000 }

        let outcome = try await run(f, workers: 3)

        // The unlistable directory also keeps the chunk's own sandbox from being removed: that failure is the
        // workspace manager's, unchanged; what matters here is that no lane ran and every verdict came serially.
        #expect(f.adapter.maxConcurrentTokenRuns == 1)
        #expect(outcome.results.count == 3)
        #expect(outcome.isolatedFallbacks.isEmpty)
    }

    /// Hands the run task to a hook that fires inside the adapter, so a test can cancel the run at an exact entry.
    private final class RunTaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<SchemataMutationRunner.Outcome, Error>?
        func set(_ task: Task<SchemataMutationRunner.Outcome, Error>) { lock.withLock { self.task = task } }
        func cancel() { lock.withLock { task }?.cancel() }
    }

    /// Runs `f` and cancels the run task as entry 0 starts; returns the tokens whose runs were ever spawned.
    private func tokensSpawnedAfterCancellingAtFirstEntry(_ f: Fixture, workers: Int) async throws -> Set<SchemataSelectorToken> {
        let box = RunTaskBox()
        f.adapter.beforeNextRun[f.token(0)] = { box.cancel() }
        let task = Task { try await self.run(f, workers: workers) }
        box.set(task)
        _ = try? await task.value
        return Set(f.adapter.workspacesSeenByToken.keys)
    }

    @Test("entries still queued in lanes are not dispatched once the run is cancelled", .enabled(if: Self.volumeClones))
    func cancelledRunDispatchesNoMoreEntriesInLanes() async throws {
        let f = try fixture(count: 4)
        for index in 0 ..< 4 { f.adapter.delayNanosecondsBeforeRun[f.token(index)] = 50_000_000 }

        let spawned = try await tokensSpawnedAfterCancellingAtFirstEntry(f, workers: 2)

        #expect(spawned.contains(f.token(0)))
        #expect(!spawned.contains(f.token(2)))
        #expect(!spawned.contains(f.token(3)))
    }

    @Test("a cancelled serial chunk dispatches no further entry")
    func cancelledRunDispatchesNoMoreEntriesSerially() async throws {
        let f = try fixture(count: 4)

        let spawned = try await tokensSpawnedAfterCancellingAtFirstEntry(f, workers: 1)

        #expect(spawned.contains(f.token(0)))
        #expect(spawned.subtracting([f.token(0)]).isEmpty)
    }

    @Test("a lock leaves reads working and is undone on unlock")
    func lockThenUnlock() throws {
        let root = Self.makeTempDir("lock")
        let file = root.appendingPathComponent("a/b.txt")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: file)

        let restore = try SchemataWorkspaceLock.lock(root)
        #expect((try? Data(contentsOf: file)) == Data("hi".utf8))
        #expect((try? Data("x".utf8).write(to: file)) == nil)
        #expect(!FileManager.default.createFile(atPath: root.appendingPathComponent("new").path, contents: Data()))

        #expect(!FileManager.default.isWritableFile(atPath: root.path))
        // A tree whose lock record is gone (a killed run) is made writable again without it.
        SchemataWorkspaceLock.unlockWithoutRecord(root)
        #expect((try? Data("y".utf8).write(to: file)) != nil)
        #expect(FileManager.default.isWritableFile(atPath: root.path))
        let again = try SchemataWorkspaceLock.lock(root)
        SchemataWorkspaceLock.unlock(root, restoring: again)
        SchemataWorkspaceLock.unlock(root, restoring: restore)
        #expect((try? Data("x".utf8).write(to: file)) != nil)
        #expect(((try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]) as? Int) == 0o644)
    }
}
