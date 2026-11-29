@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

/// An archive is bound to the exact run and work unit that produced it, and
/// the reader checks every file it lists against that identity.
extension EvidenceArchiveTests {
    /// Applies `edit` to the archive's manifest and re-seals it, so the
    /// manifest is self-consistent (its entry hashes are the files' real ones)
    /// and only the property under test is wrong. Returns the new reference.
    private func resealed(
        _ fixture: Fixture, _ edit: (EvidenceArchiveManifest) -> [EvidenceArchiveManifest.Entry]
    ) throws -> EvidenceArchiveReference {
        let url = fixture.writer.directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName)
        let manifest = try EvidenceArchiveCodec.decodeManifest(Data(contentsOf: url))
        let data = try EvidenceArchiveCodec.encode(EvidenceArchiveManifest(
            runID: manifest.runID, planID: manifest.planID, workUnitID: manifest.workUnitID, policy: manifest.policy,
            entries: edit(manifest)
        ))
        try data.write(to: url)
        return EvidenceArchiveReference(
            runID: manifest.runID, workUnitID: manifest.workUnitID, manifestHash: ContentHash.of(data),
            entryCount: manifest.entries.count
        )
    }

    private func entryURL(_ fixture: Fixture) -> URL {
        fixture.writer.directory.appendingPathComponent("observations")
            .appendingPathComponent(EvidenceArchiveCodec.fileName(forMutationID: fixture.point.id.rawValue))
    }

    @Test("An archive written for a sibling work unit of the same plan and point is refused")
    func siblingWorkUnitIsRefused() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let sibling = fixture.plan.narrowed(mutations: [], skipped: [])
        #expect(sibling.planID == fixture.plan.planID)
        #expect(sibling.workUnitID != fixture.plan.workUnitID)
        let writer = EvidenceArchiveWriter(
            evidenceRoot: fixture.dir.appendingPathComponent("sibling"), runID: "run-a", plan: sibling, policy: Self.policy
        )
        let archived = makeObservations(
            point: fixture.point, outcome: .survived, planID: sibling.planID, workUnitID: sibling.workUnitID
        )
        try writer.record(archived)
        let reference = try writer.seal()
        let report = makeReport(
            plan: fixture.plan, results: [try result(fixture, observations: observations(fixture, .survived))]
        ).attachingEvidenceArchive(reference)

        let reverification = ReportReverifier.reverify(
            report: report, plan: fixture.plan, evidence: EvidenceArchiveReader.load(directory: writer.directory),
            expectedPolicy: Self.policy
        )

        let binding = try #require(reverification.checks.first { $0.name == "archive.binding" })
        #expect(binding.status == .fail)
        #expect(!reverification.tierBPerformed)
        #expect(!reverification.checks.contains { $0.name == "tierB.outcome" })
    }

    @Test("A reference that records no work unit is not verifiable and nothing is re-judged from the archive")
    func legacyReferenceIsNotVerifiable() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let (report, archive) = try archivedRun(fixture)
        let reference = try #require(report.evidenceArchive)
        let legacy = report.attachingEvidenceArchive(EvidenceArchiveReference(
            runID: reference.runID, workUnitID: nil, manifestHash: reference.manifestHash, entryCount: reference.entryCount
        ))

        let reverification = ReportReverifier.reverify(
            report: legacy, plan: fixture.plan, evidence: archive, expectedPolicy: Self.policy
        )

        let binding = try #require(reverification.checks.first { $0.name == "archive.binding" })
        #expect(binding.status == .notVerifiable)
        #expect(!reverification.tierBPerformed)
        #expect(!reverification.complete)
    }

    @Test("A reference that records another work unit than the report is refused")
    func referenceWorkUnitMustMatchReport() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let (report, archive) = try archivedRun(fixture)
        let reference = try #require(report.evidenceArchive)
        let other = report.attachingEvidenceArchive(EvidenceArchiveReference(
            runID: reference.runID, workUnitID: "another-unit", manifestHash: reference.manifestHash,
            entryCount: reference.entryCount
        ))

        let reverification = ReportReverifier.reverify(report: other, plan: fixture.plan, evidence: archive)

        #expect(try #require(reverification.checks.first { $0.name == "archive.binding" }).status == .fail)
        #expect(!reverification.tierBPerformed)
    }

    @Test("An archive from another run, or whose manifest hash differs from the recorded one, is refused")
    func otherRunOrHashIsRefused() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let (report, archive) = try archivedRun(fixture)
        let reference = try #require(report.evidenceArchive)
        for changed in [
            EvidenceArchiveReference(
                runID: "run-b", workUnitID: reference.workUnitID, manifestHash: reference.manifestHash,
                entryCount: reference.entryCount
            ),
            EvidenceArchiveReference(
                runID: reference.runID, workUnitID: reference.workUnitID, manifestHash: "0000",
                entryCount: reference.entryCount
            )
        ] {
            let reverification = ReportReverifier.reverify(
                report: report.attachingEvidenceArchive(changed), plan: fixture.plan, evidence: archive
            )
            #expect(try #require(reverification.checks.first { $0.name == "archive.binding" }).status == .fail)
            #expect(!reverification.tierBPerformed)
        }
    }

    @Test("A recorded entry count that differs from the manifest's listing is refused")
    func entryCountMismatch() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let (report, archive) = try archivedRun(fixture)
        let reference = try #require(report.evidenceArchive)
        let counted = report.attachingEvidenceArchive(EvidenceArchiveReference(
            runID: reference.runID, workUnitID: reference.workUnitID, manifestHash: reference.manifestHash, entryCount: 7
        ))

        let reverification = ReportReverifier.reverify(report: counted, plan: fixture.plan, evidence: archive)

        #expect(try #require(reverification.checks.first { $0.name == "archive.binding" }).status == .fail)
        #expect(!reverification.tierBPerformed)
    }

    @Test("An entry whose observations are for another work unit is a problem and is not loaded")
    func entryWorkUnitMismatch() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let sibling = fixture.plan.narrowed(mutations: [], skipped: [])
        // The writer refuses a foreign observation, so tamper with a file it wrote.
        try fixture.writer.record(observations(fixture, .survived))
        _ = try fixture.writer.seal()
        try editFile(entryURL(fixture)) {
            $0.replacingOccurrences(of: fixture.plan.workUnitID, with: sibling.workUnitID)
        }
        let rewrittenHash = ContentHash.of(try Data(contentsOf: entryURL(fixture)))
        _ = try resealed(fixture) { manifest in
            manifest.entries.map { .init(mutationID: $0.mutationID, file: $0.file, hash: rewrittenHash) }
        }

        let loaded = EvidenceArchiveReader.load(directory: fixture.writer.directory)

        #expect(loaded.entries.isEmpty)
        #expect(loaded.problems.contains { $0.detail.contains("work unit") })
    }

    @Test("An entry with an unsupported schema version is a problem and is not loaded")
    func entrySchemaVersion() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.writer.record(observations(fixture, .survived))
        _ = try fixture.writer.seal()
        try editFile(entryURL(fixture)) { $0.replacingOccurrences(of: "\"schemaVersion\" : 1", with: "\"schemaVersion\" : 99") }
        let rewrittenHash = ContentHash.of(try Data(contentsOf: entryURL(fixture)))
        _ = try resealed(fixture) { manifest in
            manifest.entries.map { .init(mutationID: $0.mutationID, file: $0.file, hash: rewrittenHash) }
        }

        let loaded = EvidenceArchiveReader.load(directory: fixture.writer.directory)

        #expect(loaded.entries.isEmpty)
        #expect(loaded.problems.contains { $0.detail.contains("schema version 99") })
    }

    @Test("A manifest file name that is not the canonical one for its mutation is a problem")
    func nonCanonicalFileName() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.writer.record(observations(fixture, .survived))
        _ = try fixture.writer.seal()
        let renamed = entryURL(fixture).deletingLastPathComponent().appendingPathComponent("renamed.json")
        try FileManager.default.moveItem(at: entryURL(fixture), to: renamed)
        _ = try resealed(fixture) { manifest in
            manifest.entries.map { .init(mutationID: $0.mutationID, file: "renamed.json", hash: $0.hash) }
        }

        let loaded = EvidenceArchiveReader.load(directory: fixture.writer.directory)

        #expect(loaded.entries.isEmpty)
        #expect(loaded.problems.contains { $0.detail.contains("canonical") })
    }

    @Test("A mutation listed twice is a problem even though its file loads")
    func duplicateListing() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.writer.record(observations(fixture, .survived))
        _ = try fixture.writer.seal()
        _ = try resealed(fixture) { $0.entries + $0.entries }

        let loaded = EvidenceArchiveReader.load(directory: fixture.writer.directory)

        #expect(loaded.entries.isEmpty)
        #expect(loaded.problems.filter { $0.detail.contains("more than once") }.count == 1)
    }

    @Test("An observations directory that cannot be listed is a problem, not an empty archive")
    func unreadableDirectory() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try fixture.writer.record(observations(fixture, .survived))
        _ = try fixture.writer.seal()
        let directory = entryURL(fixture).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        let loaded = EvidenceArchiveReader.load(directory: fixture.writer.directory)

        #expect(loaded.problems.contains { $0.detail.contains("could not be listed") })
    }
}
