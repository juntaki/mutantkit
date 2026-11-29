@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

/// `evidence.keep` and the aggregated archive-write-failure report.
extension EvidenceArchiveTests {
    /// A sealed archive: a real manifest recording `sealedAt` (milliseconds).
    /// The directory's modification time is set to the opposite order on
    /// purpose, so a decision made from mtime would be wrong.
    private func makeArchive(
        _ root: URL, name: String, sealedAt: Int64?, runID: String? = nil, fixture: Fixture, sealed: Bool = true
    ) throws {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(EvidenceArchiveCodec.observationsDirectoryName), withIntermediateDirectories: true
        )
        if sealed {
            let manifest = EvidenceArchiveManifest(
                runID: runID ?? name, planID: fixture.plan.planID, workUnitID: fixture.plan.workUnitID, policy: Self.policy,
                entries: [], sealedAtMilliseconds: sealedAt
            )
            try EvidenceArchiveCodec.encode(manifest).write(to: directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName))
        }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -Double(10000 - (sealedAt ?? 0)))], ofItemAtPath: directory.path
        )
    }

    @Test("keep removes the oldest archives, never the run's own, and nothing that is not an archive")
    func pruneKeepsNewest() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("pruned")
        try makeArchive(root, name: "run-old", sealedAt: 1000, fixture: fixture)
        try makeArchive(root, name: "run-mid", sealedAt: 2000, fixture: fixture)
        try makeArchive(root, name: "run-new", sealedAt: 3000, fixture: fixture)
        // The run's own archive has the oldest seal time but still counts as the newest.
        try makeArchive(root, name: "run-current", sealedAt: 10, fixture: fixture)
        // Not archives: a stray directory, a file with a valid name, an invalid name.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("run-file"))
        try makeArchive(root, name: "not.valid", sealedAt: 1, fixture: fixture)

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 2, current: "run-current")

        #expect(outcome.removed == ["run-mid", "run-old"])
        #expect(outcome.failures.isEmpty)
        let left = try Set(FileManager.default.contentsOfDirectory(atPath: root.path))
        #expect(left == ["run-current", "run-new", "notes", "run-file", "not.valid"])
    }

    @Test("keep never prunes an archive that is still recording, even the oldest by every clock")
    func pruneKeepsActiveArchives() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("pruned")
        // `run-active` has observations but no manifest yet; its mtime is the oldest.
        try makeArchive(root, name: "run-active", sealedAt: 0, fixture: fixture, sealed: false)
        try makeArchive(root, name: "run-sealed-1", sealedAt: 2000, fixture: fixture)
        try makeArchive(root, name: "run-sealed-2", sealedAt: 3000, fixture: fixture)
        try makeArchive(root, name: "run-current", sealedAt: 4000, fixture: fixture)

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 1, current: "run-current")

        #expect(outcome.removed == ["run-sealed-1", "run-sealed-2"])
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("run-active").path))
    }

    @Test("keep decides by recorded seal time, not modification time")
    func pruneOrdersBySealTime() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("pruned")
        try makeArchive(root, name: "run-a", sealedAt: 5000, fixture: fixture)
        try makeArchive(root, name: "run-b", sealedAt: 1000, fixture: fixture)
        try makeArchive(root, name: "run-c", sealedAt: 3000, fixture: fixture)
        // No recorded seal time: its age is unknown, so it is kept and not counted.
        try makeArchive(root, name: "run-legacy", sealedAt: nil, fixture: fixture)
        try makeArchive(root, name: "run-current", sealedAt: 9000, fixture: fixture)
        // Make mtime say the opposite: run-b newest.
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: root.appendingPathComponent("run-b").path)

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 3, current: "run-current")

        #expect(outcome.removed == ["run-b"])
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("run-legacy").path))
    }

    @Test("an archive whose state cannot be determined is kept")
    func pruneKeepsUndeterminedArchives() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("pruned")
        try makeArchive(root, name: "run-garbled", sealedAt: 1, fixture: fixture)
        try Data("{".utf8).write(to: root.appendingPathComponent("run-garbled").appendingPathComponent("manifest.json"))
        // A manifest that names another run is not this directory's record.
        try makeArchive(root, name: "run-mismatch", sealedAt: 1, runID: "someone-else", fixture: fixture)
        try makeArchive(root, name: "run-current", sealedAt: 9000, fixture: fixture)

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 1, current: "run-current")

        #expect(outcome.removed.isEmpty)
        #expect(outcome.failures.isEmpty)
    }

    @Test("a root that cannot be listed is reported, not a quiet no-op")
    func pruneReportsListingFailure() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let file = fixture.dir.appendingPathComponent("not-a-directory")
        try Data("x".utf8).write(to: file)

        let outcome = EvidenceArchivePruner.prune(root: file, keep: 1, current: "run-a")

        #expect(outcome.removed.isEmpty)
        #expect(outcome.failures.count == 1)
    }

    @Test("a sealed archive refuses further records and a second seal, and its manifest stays as sealed")
    func writeAfterSealIsRefused() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let first = observations(fixture, .survived)
        try fixture.writer.record(first)
        let reference = try fixture.writer.seal()
        let manifest = fixture.writer.directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName)
        let sealedBytes = try Data(contentsOf: manifest)
        let observationsPath = fixture.writer.directory.appendingPathComponent("observations").path
        let before = try FileManager.default.contentsOfDirectory(atPath: observationsPath)

        #expect(throws: EvidenceArchiveError.self) { try fixture.writer.record(first) }
        #expect(throws: EvidenceArchiveError.self) { try fixture.writer.seal() }
        // A second writer for the same run ID is refused too: the manifest on disk is the seal.
        let other = EvidenceArchiveWriter(
            evidenceRoot: fixture.dir.appendingPathComponent("evidence"), runID: fixture.writer.runID,
            plan: fixture.plan, policy: Self.policy
        )
        #expect(throws: EvidenceArchiveError.self) { try other.record(first) }

        #expect(try Data(contentsOf: manifest) == sealedBytes)
        #expect(ContentHash.of(sealedBytes) == reference.manifestHash)
        let after = try FileManager.default.contentsOfDirectory(atPath: observationsPath)
        #expect(Set(after) == Set(before))
    }

    /// A writer that records one observation and is then dropped without sealing: its lock is released as
    /// the OS releases a dead process's, leaving an archive that never sealed.
    private func abandonRun(_ root: URL, runID: String, fixture: Fixture) throws {
        var writer: EvidenceArchiveWriter? = EvidenceArchiveWriter(
            evidenceRoot: root, runID: runID, plan: fixture.plan, policy: Self.policy
        )
        try writer?.record(observations(fixture, .survived))
        writer = nil
    }

    @Test("an archive whose run died unsealed is pruned under keep; one whose writer is alive is not")
    func pruneRemovesAbandonedArchives() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("pruned")
        try abandonRun(root, runID: "run-dead", fixture: fixture)
        let alive = EvidenceArchiveWriter(evidenceRoot: root, runID: "run-alive", plan: fixture.plan, policy: Self.policy)
        try alive.record(observations(fixture, .survived))
        // Written before the lock existed: no record of liveness, so no proof of abandonment.
        try makeArchive(root, name: "run-legacy", sealedAt: 0, fixture: fixture, sealed: false)
        try makeArchive(root, name: "run-sealed", sealedAt: Int64(Date().timeIntervalSince1970 * 1000) + 60000, fixture: fixture)
        // Oldest by every clock the pruner could use.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: root.appendingPathComponent("run-dead").path
        )

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 1, current: "run-sealed")

        #expect(outcome.removed == ["run-dead"])
        let left = try Set(FileManager.default.contentsOfDirectory(atPath: root.path))
        #expect(left == ["run-alive", "run-legacy", "run-sealed"])
        // The live writer is undisturbed and can still seal.
        #expect(try alive.seal().entryCount == 1)
    }

    @Test("a sealed archive is never treated as abandoned once its writer released the lock")
    func sealedArchiveIsNotAbandoned() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("evidence")
        try fixture.writer.record(observations(fixture, .survived))
        _ = try fixture.writer.seal()
        try makeArchive(root, name: "run-newer", sealedAt: Int64.max / 2, fixture: fixture)

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 1, current: "run-newer")

        // Removed as an old sealed archive by its recorded seal time, not as an abandoned one.
        #expect(outcome.removed == ["run-a"])
    }

    @Test("a second record for a mutation ID is refused and the first observation stays")
    func duplicateRecordIsRefused() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let first = observations(fixture, .survived)
        try fixture.writer.record(first)
        let file = fixture.writer.directory.appendingPathComponent("observations")
            .appendingPathComponent(EvidenceArchiveCodec.fileName(forMutationID: first.plannedMutation.mutationID.rawValue))
        let before = try Data(contentsOf: file)

        #expect(throws: EvidenceArchiveError.self) { try fixture.writer.record(self.observations(fixture, .killedByAssertion)) }

        #expect(try Data(contentsOf: file) == before)
        #expect(fixture.writer.recordedCount == 1)
    }

    @Test("a second live writer for the same run ID is refused")
    func concurrentWriterIsRefused() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.writer.record(observations(fixture, .survived))
        let other = EvidenceArchiveWriter(
            evidenceRoot: fixture.dir.appendingPathComponent("evidence"), runID: fixture.writer.runID,
            plan: fixture.plan, policy: Self.policy
        )
        do {
            _ = try other.seal()
            Issue.record("a second live writer must be refused")
        } catch let error as EvidenceArchiveError {
            if case .writerActive = error { return }
            Issue.record("expected writerActive, got \(error)")
        }
    }

    @Test("Without keep, or with a keep larger than the archive count, nothing is removed")
    func pruneWithoutPressure() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("pruned")
        try makeArchive(root, name: "run-a", sealedAt: 10, fixture: fixture)
        try makeArchive(root, name: "run-b", sealedAt: 20, fixture: fixture)
        #expect(EvidenceArchivePruner.prune(root: root, keep: 5, current: "run-a").removed.isEmpty)
        #expect(EvidenceArchivePruner.prune(root: root, keep: 0, current: "run-a").removed.isEmpty)
    }

    @Test("Sealing with keep prunes older archives and still records the run's own")
    func sealAppliesKeep() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("evidence")
        try makeArchive(root, name: "run-old", sealedAt: 1, fixture: fixture)
        let observations = observations(fixture, .survived)
        try fixture.writer.record(observations)
        let report = makeReport(plan: fixture.plan, results: [try result(fixture, observations: observations)])

        let sealed = RunCommand.sealEvidenceArchive(fixture.writer, in: report, retention: EvidenceSettings(keep: 1))

        #expect(sealed.evidenceArchive?.runID == fixture.writer.runID)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("run-old").path))
        #expect(FileManager.default.fileExists(atPath: fixture.writer.directory.path))
    }

    @Test("Many failed archive writes are one operational issue with a count and one stderr warning")
    func writeFailuresAreAggregated() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let blocker = fixture.dir.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let writer = EvidenceArchiveWriter(
            evidenceRoot: blocker.appendingPathComponent("evidence"), runID: "run-x", plan: fixture.plan, policy: Self.policy
        )
        #expect(writer.noteWriteFailure("first"))
        #expect(!writer.noteWriteFailure("second"))
        #expect(!writer.noteWriteFailure("third"))
        let report = makeReport(plan: fixture.plan, results: [makeResult(point: fixture.point, outcome: .survived)])

        let sealed = RunCommand.sealEvidenceArchive(writer, in: report)

        let failed = sealed.operationalIssues.filter { $0.kind == .evidenceArchiveWriteFailed && $0.mutationID == nil }
        let aggregated = failed.filter { $0.diagnosis.contains("3 mutation(s); first: first") }
        #expect(aggregated.count == 1)
    }

    @Test("evidence.keep decodes, defaults to unlimited, and must be at least 1")
    func keepConfiguration() throws {
        let decoded = try JSONDecoder().decode(Configuration.self, from: Data(#"{"evidence":{"archive":true,"keep":3}}"#.utf8))
        #expect(decoded.evidence?.keep == 3)
        #expect(try JSONDecoder().decode(Configuration.self, from: Data(#"{"evidence":{"archive":true}}"#.utf8)).evidence?.keep == nil)
        var invalid = Configuration()
        invalid.evidence = EvidenceSettings(archive: true, keep: 0)
        #expect(ConfigurationValidator.validate(invalid).contains { $0.path == "evidence.keep" })
        invalid.evidence = EvidenceSettings(archive: true, keep: 1)
        #expect(!ConfigurationValidator.validate(invalid).contains { $0.path == "evidence.keep" })
    }
}
