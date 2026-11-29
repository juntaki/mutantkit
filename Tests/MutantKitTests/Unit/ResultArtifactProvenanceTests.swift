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
            artifactStore: ResultArtifactStore(root: fixture.artifacts, workUnitID: fixture.plan.workUnitID),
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

        let first = await assembler(fixture).preserve(try bundle(fixture, content: "run-one"), for: fixture.point, in: fixture.sandbox)
        let second = await assembler(fixture).preserve(try bundle(fixture, content: "run-two"), for: fixture.point, in: fixture.sandbox)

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
        )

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
        let store = ResultArtifactStore(root: fixture.artifacts, workUnitID: fixture.plan.workUnitID, runToken: "fixed-run")
        let existing = try store.publish(
            try bundle(fixture, content: "history"), mutationID: fixture.point.id.rawValue, label: nil, moveSource: false
        )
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
            artifactStore: ResultArtifactStore(root: blocker, workUnitID: fixture.plan.workUnitID),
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

        let one = await preserver.preserve(shared, for: fixture.point, in: fixture.sandbox, label: "wave-0")
        let two = await preserver.preserve(shared, for: fixture.point, in: fixture.sandbox, label: "wave-1")

        #expect(one != two)
        #expect(try read(fixture, one) == "batch")
        #expect(try read(fixture, two) == "batch")
        #expect(FileManager.default.fileExists(atPath: shared.path))
    }

    @Test("Missing, malformed or escaping references do not resolve")
    func staleOrHostileReferencesAreNotVerifiable() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let reference = try #require(await assembler(fixture).preserve(
            try bundle(fixture, content: "x"), for: fixture.point, in: fixture.sandbox
        ))
        try FileManager.default.removeItem(at: fixture.artifacts.appendingPathComponent(reference))

        #expect(ResultArtifactStore.resolve(reference, under: fixture.artifacts) == nil)
        #expect(ResultArtifactStore.resolve("mut_x/result.xcresult", under: fixture.artifacts) == nil)
        #expect(ResultArtifactStore.resolve("a/../../b/c.xcresult", under: fixture.artifacts) == nil)
        #expect(ResultArtifactStore.resolve("/etc/passwd", under: fixture.artifacts) == nil)
    }
}
