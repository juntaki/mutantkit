@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// The injected load sampler must reach every `xcresulttool` reader the
/// adapter owns, not only the scheme resolver; otherwise a test pinning an
/// xcresulttool budget through the adapter reads real host load.
@Suite("XcodeBuildAdapter: the injected load sampler reaches every xcresulttool reader")
struct XcodeBuildAdapterLoadSamplerWiringTests {
    @Test("resultReader and the invocation service's reader use the injected sampler")
    func samplerReachesEveryReader() {
        let root = TestTemp.root
        let adapter = XcodeBuildAdapter(
            configuration: Configuration(), kind: .xcodeProject, projectFile: nil, projectRoot: root,
            resolvedDestination: nil, simulators: SimulatorPool(workingDirectory: root),
            loadSampler: { (12, 3) }
        )
        for reader in [adapter.resultReader, adapter.invocationService.resultReader] {
            let budget = LoadScaledBudget.current(base: 120, sampler: reader.tool.loadSampler)
            #expect(budget.load1 == 12)
            #expect(budget.seconds == 480)
        }
    }
}
