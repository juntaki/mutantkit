@testable import CLI
import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

extension EvidenceArchiveTests {
    @Test("The schemata portion stamps the identity the archive is bound to, so its observations are recorded")
    func schemataPortionObservationIsRecorded() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let identity = HybridExecutionEngine.schemataRunnerIdentity(fixture.plan)
        #expect(identity.workUnitID != identity.planID)
        let schemata = makeObservations(
            point: fixture.point, outcome: .survived, planID: identity.planID, workUnitID: identity.workUnitID
        )

        try fixture.writer.record(schemata)

        #expect(fixture.writer.recordedCount == 1)
        let sealed = try fixture.writer.seal()
        let loaded = EvidenceArchiveReader.load(directory: fixture.writer.directory)
        #expect(sealed.entryCount == 1 && loaded.entries.count == 1 && loaded.problems.isEmpty)
    }
}
