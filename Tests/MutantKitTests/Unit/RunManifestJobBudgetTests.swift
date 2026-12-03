@testable import CLI
import Foundation
import MutationModel
import Testing

@Suite("RunManifest job budget")
struct RunManifestJobBudgetTests {
    private func manifest(_ budget: JobBudget?) -> RunManifest {
        RunManifest(
            planID: "plan", workUnitID: "wu", startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            resolvedDestination: nil, scheme: nil, testTargets: [], extraTestArguments: [],
            mutantTimeoutSeconds: 30, baselineTimeoutSeconds: 600, toolchain: makeToolchain(),
            configurationHash: "hash", jobBudget: budget
        )
    }

    @Test("The effective budget round-trips; a manifest without it decodes as nil")
    func roundTrip() throws {
        let url = TestTemp.root.appendingPathComponent("run-manifest-jobs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let budget = JobBudget(cores: 8, workers: 4)
        try manifest(budget).write(to: url)
        #expect(try RunManifest.read(from: url).jobBudget == budget)

        try manifest(nil).write(to: url)
        #expect(try RunManifest.read(from: url).jobBudget == nil)
    }
}
