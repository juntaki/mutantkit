@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// `simctl list` was held to a fixed 60s and failed discovery on a loaded
/// host. Its budget now grows with host load, bounded, and a listing that
/// outlives the scaled budget stays a failure.
@Suite("SimulatorPool listing budget scales with host load")
struct SimulatorPoolLoadScaledBudgetTests {
    private final class Budgets: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: [Double] = []
        func append(_ value: Double) { lock.withLock { seconds.append(value) } }
        var all: [Double] { lock.withLock { seconds } }
    }

    private func pool(load1: Double, cores: Int, budgets: Budgets, timingOut: Bool = false) -> SimulatorPool {
        SimulatorPool(workingDirectory: TestTemp.root, processRunner: { _, arguments, _, timeout in
            budgets.append(timeout)
            let body = arguments.contains("runtimes") ? "{\"runtimes\":[]}" : "{\"devices\":{}}"
            return ProcessResult(
                exitCode: timingOut ? 143 : 0, standardOutput: Data(timingOut ? "".utf8 : body.utf8),
                standardError: Data(), durationSeconds: timingOut ? timeout : 0.01, timedOut: timingOut,
                terminatingSignal: timingOut ? 15 : nil, outputComplete: !timingOut
            )
        }, loadSampler: { (load1, cores) })
    }

    @Test("Both listings run under the budget scaled by load per core, from the base to the cap",
          arguments: [(0.5, 3, 60.0), (6.0, 3, 120.0), (12.0, 3, 240.0), (400.0, 3, 240.0)])
    func listingBudget(load1: Double, cores: Int, expected: Double) async throws {
        let budgets = Budgets()
        _ = try await pool(load1: load1, cores: cores, budgets: budgets).availableDevices()
        #expect(budgets.all == [expected, expected])
    }

    @Test("A listing that outlives the scaled budget fails and names that budget")
    func timeoutFailsClosed() async throws {
        let budgets = Budgets()
        let pool = pool(load1: 400, cores: 3, budgets: budgets, timingOut: true)
        let error = await #expect(throws: SimulatorPoolError.self) { try await pool.availableDevices() }
        #expect(error?.description.contains("timed out after 240s at its 240s budget") == true)
        #expect(budgets.all == [240])
    }
}
