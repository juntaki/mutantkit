@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

/// Archives written before run state was recorded: kept and reported, removed only on opt-in.
extension EvidenceArchiveTests {
    /// A legacy archive: observations but no lock record, with no manifest or a manifest carrying no seal time.
    private func makeLegacy(_ root: URL, name: String, manifest: Bool, fixture: Fixture) throws {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(EvidenceArchiveCodec.observationsDirectoryName), withIntermediateDirectories: true
        )
        guard manifest else { return }
        let record = EvidenceArchiveManifest(
            runID: name, planID: fixture.plan.planID, workUnitID: fixture.plan.workUnitID, policy: Self.policy,
            entries: [], sealedAtMilliseconds: nil
        )
        try EvidenceArchiveCodec.encode(record).write(to: directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName))
    }

    @Test("legacy archives are kept and named, never counted against keep")
    func legacyIsKeptAndReported() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("legacy")
        try makeLegacy(root, name: "run-legacy-bare", manifest: false, fixture: fixture)
        try makeLegacy(root, name: "run-legacy-manifest", manifest: true, fixture: fixture)

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 1, current: "run-current")

        #expect(outcome.removed.isEmpty)
        #expect(outcome.legacy == ["run-legacy-bare", "run-legacy-manifest"])
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)) == ["run-legacy-bare", "run-legacy-manifest"])
    }

    @Test("removeLegacy removes legacy archives but never the run's own or a live writer's")
    func legacyRemovedOnOptIn() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("evidence")
        try makeLegacy(root, name: "run-legacy-bare", manifest: false, fixture: fixture)
        try makeLegacy(root, name: "run-legacy-manifest", manifest: true, fixture: fixture)
        let alive = EvidenceArchiveWriter(evidenceRoot: root, runID: "run-alive", plan: fixture.plan, policy: Self.policy)
        try alive.record(observations(fixture, .survived))

        let outcome = EvidenceArchivePruner.prune(root: root, keep: 1, current: "run-current", removeLegacy: true)

        #expect(outcome.removed == ["run-legacy-bare", "run-legacy-manifest"])
        #expect(outcome.legacy.isEmpty)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)) == ["run-alive"])
        #expect(try alive.seal().entryCount == 1)
    }

    @Test("sealing reports kept legacy archives and retention failures as operational issues")
    func retentionProblemsAreOperationalIssues() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("evidence")
        try makeLegacy(root, name: "run-legacy", manifest: false, fixture: fixture)
        try fixture.writer.record(observations(fixture, .survived))
        let report = makeReport(plan: fixture.plan, results: [makeResult(point: fixture.point, outcome: .survived)])

        let kept = RunCommand.sealEvidenceArchive(fixture.writer, in: report, retention: EvidenceSettings(keep: 1))
        let issues = kept.operationalIssues.filter { $0.kind == .evidenceRetentionIncomplete }
        #expect(issues.count == 1)
        #expect(issues.first?.diagnosis.contains("run-legacy") == true)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("run-legacy").path))
    }

    @Test("an archive retention cannot remove is an operational issue, not only stderr")
    func removalFailureIsOperationalIssue() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.dir.appendingPathComponent("evidence")
        // An old sealed archive whose observations directory cannot be emptied.
        let old = root.appendingPathComponent("run-old")
        let observationsDirectory = old.appendingPathComponent(EvidenceArchiveCodec.observationsDirectoryName)
        try FileManager.default.createDirectory(at: observationsDirectory, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: observationsDirectory.appendingPathComponent("a.json"))
        let manifest = EvidenceArchiveManifest(
            runID: "run-old", planID: fixture.plan.planID, workUnitID: fixture.plan.workUnitID, policy: Self.policy,
            entries: [], sealedAtMilliseconds: 1
        )
        try EvidenceArchiveCodec.encode(manifest).write(to: old.appendingPathComponent(EvidenceArchiveCodec.manifestFileName))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: observationsDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: observationsDirectory.path) }
        try fixture.writer.record(observations(fixture, .survived))
        let report = makeReport(plan: fixture.plan, results: [makeResult(point: fixture.point, outcome: .survived)])

        let sealed = RunCommand.sealEvidenceArchive(fixture.writer, in: report, retention: EvidenceSettings(keep: 1))

        let issues = sealed.operationalIssues.filter { $0.kind == .evidenceRetentionIncomplete }
        #expect(issues.count == 1)
        #expect(issues.first?.diagnosis.contains("run-old") == true)
    }

    @Test("evidence.pruneLegacy decodes, defaults off, and requires keep")
    func pruneLegacyConfiguration() throws {
        let decoded = try JSONDecoder().decode(
            Configuration.self, from: Data(#"{"evidence":{"archive":true,"keep":2,"pruneLegacy":true}}"#.utf8)
        )
        #expect(decoded.evidence?.pruneLegacy == true)
        let plain = try JSONDecoder().decode(Configuration.self, from: Data(#"{"evidence":{"archive":true}}"#.utf8))
        #expect(plain.evidence?.pruneLegacy == false)
        var configuration = Configuration()
        configuration.evidence = EvidenceSettings(archive: true, pruneLegacy: true)
        #expect(ConfigurationValidator.validate(configuration).contains { $0.path == "evidence.pruneLegacy" })
        configuration.evidence = EvidenceSettings(archive: true, keep: 1, pruneLegacy: true)
        #expect(!ConfigurationValidator.validate(configuration).contains { $0.path == "evidence.pruneLegacy" })
    }
}
