@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

/// The writer refuses, at record time, an observation for another plan or work
/// unit, so an archive that does not match its manifest is never produced.
extension EvidenceArchiveTests {
    private func expectForeign(_ fixture: Fixture, _ foreign: MutationObservations) throws {
        #expect(throws: EvidenceArchiveError.self) { try fixture.writer.record(foreign) }
        #expect(fixture.writer.recordedCount == 0)
        let file = fixture.writer.directory.appendingPathComponent("observations")
            .appendingPathComponent(EvidenceArchiveCodec.fileName(forMutationID: fixture.point.id.rawValue))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // The archive stays sealable and consistent with what it really holds.
        #expect(try fixture.writer.seal().entryCount == 0)
    }

    @Test("record refuses an observation for another work unit of the same plan")
    func recordRefusesOtherWorkUnit() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let foreign = makeObservations(
            point: fixture.point, outcome: .survived, planID: fixture.plan.planID, workUnitID: fixture.plan.workUnitID + "-other"
        )
        try expectForeign(fixture, foreign)
    }

    @Test("record refuses an observation for another plan")
    func recordRefusesOtherPlan() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let foreign = makeObservations(
            point: fixture.point, outcome: .survived, planID: fixture.plan.planID + "-other", workUnitID: fixture.plan.workUnitID
        )
        try expectForeign(fixture, foreign)
    }

    @Test("a refused observation is surfaced as an archive write failure and the matching one is still archived")
    func refusalIsReportedAsWriteFailure() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let foreign = makeObservations(
            point: fixture.point, outcome: .survived, planID: "other", workUnitID: fixture.plan.workUnitID
        )
        do {
            try fixture.writer.record(foreign)
            Issue.record("expected a refusal")
        } catch {
            #expect(fixture.writer.noteWriteFailure("\(error)"))
        }
        #expect(fixture.writer.writeFailureSummary.count == 1)
        #expect(fixture.writer.writeFailureSummary.first?.contains("refusing an observation") == true)
        try fixture.writer.record(observations(fixture, .survived))
        #expect(fixture.writer.recordedCount == 1)
    }
}
