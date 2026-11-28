import MutationModel
import Testing

@Suite("Configuration.runtimeIdentityHash")
struct RuntimeIdentityHashTests {
    private func hash(_ edit: (inout Configuration) -> Void = { _ in }) throws -> String {
        var configuration = Configuration()
        edit(&configuration)
        return try configuration.runtimeIdentityHash
    }

    @Test("Execution-only settings that change verdicts change the identity, though the plan's hash cannot see them")
    func verdictRelevantSettingsChangeIdentity() throws {
        let base = try hash()
        #expect(try hash { $0.timeouts.baselineSeconds += 1 } != base)
        #expect(try hash { $0.timeouts.terminationGracePeriodSeconds += 1 } != base)
        #expect(try hash { $0.execution.confirmCrashKills.toggle() } != base)
        #expect(try hash { $0.execution.confirmTimedOutMutants.toggle() } != base)
        #expect(try hash { $0.execution.retestKilledMutants.toggle() } != base)
        #expect(try hash { $0.tests.extraArguments = ["-x"] } != base)
    }

    @Test("Host-derived or output-only settings do not change the identity")
    func hostAndOutputSettingsAreIgnored() throws {
        let base = try hash()
        #expect(try hash { $0.execution.workers = 7 } == base)
        #expect(try hash { $0.execution.coverageWorkers = 3 } == base)
        #expect(try hash { $0.project.derivedDataPath = "/elsewhere" } == base)
        #expect(try hash { $0.reports = [.json] } == base)
        #expect(try hash { $0.qualityGate.survived = .init(newMaximum: 1) } == base)
    }
}
