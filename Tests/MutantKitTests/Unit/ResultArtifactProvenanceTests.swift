import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

/// A preserved result bundle keeps the run-scoped identity it was published under: a later
/// run or attempt never replaces it, and a reference that does not resolve is not evidence.
struct ResultArtifactProvenanceTests {
    private struct Fixture {
        let dir: URL
        let artifacts: URL
        let sandbox: URL
        let plan: MutationPlan
        let point: MutationPoint
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("artifact-prov-\(UUID().uuidString)")
        let artifacts = dir.appendingPathComponent("artifacts")
        let sandbox = dir.appendingPathComponent("sandbox")
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let point = try makeAnchoredPoint()
        return Fixture(dir: dir, artifacts: artifacts, sandbox: sandbox, plan: makePlan(mutations: [point]), point: point)
    }

    private func assembler(_ fixture: Fixture, log: OperationalIssueLog = OperationalIssueLog()) -> MutationEvidenceAssembler {
        MutationEvidenceAssembler(
            plan: fixture.plan, policy: .permissive, checkpoints: nil,
            artifactStore: ResultArtifactStore(root: fixture.artifacts, planID: fixture.plan.planID, workUnitID: fixture.plan.workUnitID),
            resultCache: nil, resultCacheDigest: nil, progress: nil, operationalIssues: log
        )
    }

    /// A bundle outside any sandbox, so preserving copies it.
    private func bundle(_ fixture: Fixture, content: String) throws -> URL {
        let url = fixture.dir.appendingPathComponent("results-\(UUID().uuidString)").appendingPathComponent("result.xcresult")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    private func read(_ fixture: Fixture, _ relative: String?) throws -> String {
        let relative = try #require(relative)
        return try String(contentsOf: fixture.artifacts.appendingPathComponent(relative), encoding: .utf8)
    }

    @Test("A later run of the same mutation and basename never replaces an earlier run's artifact")
    func laterRunDoesNotOverwrite() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let first = await assembler(fixture)
            .preserve(try bundle(fixture, content: "run-one"), for: fixture.point, in: fixture.sandbox)?.reference
        let second = await assembler(fixture)
            .preserve(try bundle(fixture, content: "run-two"), for: fixture.point, in: fixture.sandbox)?.reference

        #expect(first != nil && second != nil)
        #expect(first != second)
        #expect(try read(fixture, first) == "run-one")
        #expect(try read(fixture, second) == "run-two")
    }

    @Test("The reference names work unit, run, mutation and attempt label, and resolves back")
    func referenceCarriesProvenance() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let wave = await assembler(fixture).preserve(
            try bundle(fixture, content: "w"), for: fixture.point, in: fixture.sandbox, label: "wave-2"
        )?.reference

        let reference = try #require(wave)
        let parts = reference.split(separator: "/").map(String.init)
        #expect(parts.count == 4)
        #expect(parts[0] == fixture.plan.workUnitID)
        #expect(parts[2] == fixture.point.id.rawValue)
        #expect(parts[3] == "wave-2-result.xcresult")
        #expect(ResultArtifactStore.resolve(reference, under: fixture.artifacts) != nil)
    }

    @Test("A destination that already exists is a collision: nothing is deleted and the failure is reported")
    func collisionIsRejectedAndReported() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let log = OperationalIssueLog()
        let store = ResultArtifactStore(
            root: fixture.artifacts, planID: fixture.plan.planID, workUnitID: fixture.plan.workUnitID, runToken: "fixed-run"
        )
        let existing = try store.publish(
            try bundle(fixture, content: "history"), mutationID: fixture.point.id.rawValue, label: nil, moveSource: false
        ).reference
        let sameRun = MutationEvidenceAssembler(
            plan: fixture.plan, policy: .permissive, checkpoints: nil, artifactStore: store,
            resultCache: nil, resultCacheDigest: nil, progress: nil, operationalIssues: log
        )

        let reference = await sameRun.preserve(try bundle(fixture, content: "intruder"), for: fixture.point, in: fixture.sandbox)

        #expect(reference == nil)
        #expect(try read(fixture, existing) == "history")
        #expect(await log.snapshot().map(\.kind) == [.resultArtifactNotPreserved])
    }

    @Test("A preservation failure is surfaced as an operational issue, not swallowed")
    func copyFailureIsReported() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let log = OperationalIssueLog()
        // A regular file where the artifacts root directory should be.
        let blocker = fixture.dir.appendingPathComponent("blocked")
        try Data("x".utf8).write(to: blocker)
        let blocked = MutationEvidenceAssembler(
            plan: fixture.plan, policy: .permissive, checkpoints: nil,
            artifactStore: ResultArtifactStore(root: blocker, planID: fixture.plan.planID, workUnitID: fixture.plan.workUnitID),
            resultCache: nil, resultCacheDigest: nil, progress: nil, operationalIssues: log
        )

        let reference = await blocked.preserve(try bundle(fixture, content: "x"), for: fixture.point, in: fixture.sandbox)

        #expect(reference == nil)
        #expect(await log.snapshot().count == 1)
    }

    @Test("A shared batch bundle is copied for every survivor, so each keeps its own reference")
    func sharedBundleStaysForEverySurvivor() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let shared = try bundle(fixture, content: "batch")
        let preserver = assembler(fixture)

        let one = await preserver.preserve(shared, for: fixture.point, in: fixture.sandbox, label: "wave-0")?.reference
        let two = await preserver.preserve(shared, for: fixture.point, in: fixture.sandbox, label: "wave-1")?.reference

        #expect(one != two)
        #expect(try read(fixture, one) == "batch")
        #expect(try read(fixture, two) == "batch")
        #expect(FileManager.default.fileExists(atPath: shared.path))
    }

    @Test("Missing, malformed or escaping references do not resolve")
    func staleOrHostileReferencesAreNotVerifiable() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let reference = try #require((await assembler(fixture).preserve(
            try bundle(fixture, content: "x"), for: fixture.point, in: fixture.sandbox
        ))?.reference)
        try FileManager.default.removeItem(at: fixture.artifacts.appendingPathComponent(reference))

        #expect(ResultArtifactStore.resolve(reference, under: fixture.artifacts) == nil)
        #expect(ResultArtifactStore.resolve("mut_x/result.xcresult", under: fixture.artifacts) == nil)
        #expect(ResultArtifactStore.resolve("a/../../b/c.xcresult", under: fixture.artifacts) == nil)
        #expect(ResultArtifactStore.resolve("/etc/passwd", under: fixture.artifacts) == nil)
    }
}

/// Retention for the run-scoped namespace decides from the recorded run state only.
struct ResultArtifactRetentionTests {
    private let workUnit = "wu"

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("artifact-retention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// Publishes one bundle under a fresh token; sealed when `sealedAt` is given, else left in progress.
    @discardableResult
    private func runToken(_ root: URL, token: String, sealedAt: Int64?, record: Bool = true) throws -> URL {
        let dir = root.appendingPathComponent(workUnit).appendingPathComponent(token)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("m1"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dir.appendingPathComponent("m1/result.bin"))
        if record {
            let state = ResultArtifactRunState(runToken: token, sealedAtMilliseconds: sealedAt)
            try JSONEncoder().encode(state).write(to: dir.appendingPathComponent(ResultArtifactStore.stateFileName))
        }
        return dir
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test("Publishing records the run, sealing completes it, and a runner that published nothing leaves no record")
    func storeRecordsAndSeals() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src.bin")
        try Data("x".utf8).write(to: source)
        let store = ResultArtifactStore(root: root, planID: "p", workUnitID: workUnit, runToken: "t1")
        let idle = ResultArtifactStore(root: root, planID: "p", workUnitID: workUnit, runToken: "idle")
        _ = try store.publish(source, mutationID: "m1", label: nil, moveSource: false)
        let stateURL = store.runDirectory.appendingPathComponent(ResultArtifactStore.stateFileName)
        #expect(try JSONDecoder().decode(ResultArtifactRunState.self, from: Data(contentsOf: stateURL)).sealedAtMilliseconds == nil)
        try store.seal()
        try idle.seal()
        #expect(try JSONDecoder().decode(ResultArtifactRunState.self, from: Data(contentsOf: stateURL)).sealedAtMilliseconds != nil)
        #expect(!exists(idle.runDirectory))
    }

    @Test("A runner whose every publish failed leaves no token behind, so it takes no keep slot")
    func failedPublishesLeaveNoSealedToken() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let failing = ResultArtifactStore(root: root, planID: "p", workUnitID: workUnit, runToken: "failed")
        #expect(throws: (any Error).self) {
            try failing.publish(root.appendingPathComponent("missing.bin"), mutationID: "m1", label: nil, moveSource: false)
        }
        try failing.seal()
        let older = try runToken(root, token: "older", sealedAt: 1000)

        let outcome = ResultArtifactPruner.prune(root: root, workUnitID: workUnit, keep: 1)

        #expect(!exists(failing.runDirectory))
        #expect(outcome.removed.isEmpty)
        #expect(exists(older), "the empty token must not push the only real run out of keep")
    }

    @Test("Only the oldest sealed runs beyond keep are removed, ordered by recorded seal time")
    func prunesOldestSealed() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // Names deliberately disagree with seal order.
        let newest = try runToken(root, token: "a", sealedAt: 3000)
        let middle = try runToken(root, token: "z", sealedAt: 2000)
        let oldest = try runToken(root, token: "m", sealedAt: 1000)
        let outcome = ResultArtifactPruner.prune(root: root, workUnitID: workUnit, keep: 2)
        #expect(outcome.removed == ["m"])
        #expect(exists(newest) && exists(middle) && !exists(oldest))
    }

    @Test("In-progress, unrecorded and unreadable runs are kept and not counted, whatever their age")
    func keepsUndetermined() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inProgress = try runToken(root, token: "live", sealedAt: nil)
        let unknown = try runToken(root, token: "legacy", sealedAt: nil, record: false)
        let garbled = try runToken(root, token: "garbled", sealedAt: nil, record: false)
        try Data("{".utf8).write(to: garbled.appendingPathComponent(ResultArtifactStore.stateFileName))
        let mismatched = try runToken(root, token: "other", sealedAt: 1)
        try JSONEncoder().encode(ResultArtifactRunState(runToken: "someone-else", sealedAtMilliseconds: 1))
            .write(to: mismatched.appendingPathComponent(ResultArtifactStore.stateFileName))
        let kept = try runToken(root, token: "kept", sealedAt: 9000)
        // Back-date the undetermined ones on disk: age must not matter.
        let old = Date(timeIntervalSince1970: 0)
        for dir in [inProgress, unknown, garbled, mismatched] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        }
        let outcome = ResultArtifactPruner.prune(root: root, workUnitID: workUnit, keep: 1)
        #expect(outcome == .init(removed: [], failures: []))
        #expect([inProgress, unknown, garbled, mismatched, kept].allSatisfy(exists))
    }

    @Test("A run the caller's report still cites is kept and not counted")
    func keepsCited() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cited = try runToken(root, token: "cited", sealedAt: 1)
        let newest = try runToken(root, token: "new", sealedAt: 3000)
        let older = try runToken(root, token: "old", sealedAt: 2000)
        let outcome = ResultArtifactPruner.prune(root: root, workUnitID: workUnit, keep: 1, protecting: ["cited"])
        #expect(outcome.removed == ["old"])
        #expect(exists(cited) && exists(newest) && !exists(older))
    }

    @Test("Other work units and a missing root are untouched")
    func scopedToWorkUnit() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mine = try runToken(root, token: "a", sealedAt: 1)
        let otherDir = root.appendingPathComponent("other-wu/t")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(ResultArtifactRunState(runToken: "t", sealedAtMilliseconds: 1))
            .write(to: otherDir.appendingPathComponent(ResultArtifactStore.stateFileName))
        _ = ResultArtifactPruner.prune(root: root, workUnitID: workUnit, keep: 1)
        #expect(exists(mine) && exists(otherDir))
        #expect(ResultArtifactPruner.prune(root: root.appendingPathComponent("absent"), workUnitID: workUnit, keep: 1).failures.isEmpty)
    }
}
