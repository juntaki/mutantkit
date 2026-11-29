@testable import CLI
import Foundation
@testable import MutationExecution
import Testing

/// The booted-simulator probe is read-only best-effort: it produces no evidence and holds no sandbox,
/// simulator or port. An unverifiable cleanup of it must cost only its own signal ("could not be
/// determined"); the identical failure inside the run's containment must still abort the run. The real
/// supervisor runs here with an injected process-table reader; no `simctl` is launched.
@Suite("HostResourcePreflight: booted-simulator probe vs. run containment", .subprocessExclusive)
struct HostResourcePreflightContainmentTests {
    /// Stands in for `xcrun simctl`: ignores the requested command and runs the fixture whose SIGKILL
    /// close-out cannot read the process table, so the result is timed out and `cleanupVerified == false`.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ProcessResult?
        var result: ProcessResult? { lock.withLock { stored } }
        func record(_ result: ProcessResult) { lock.withLock { stored = result } }
    }

    private static func unverifiableProbe(recording recorder: Recorder) -> HostResourcePreflight.ProbeLauncher {
        { _, _, _, _, _ in
            let result = try await UnverifiedCleanupFixture.run()
            recorder.record(result)
            return result
        }
    }

    @Test("An unverifiable probe cleanup yields 'could not be determined' and leaves the run's monitor untripped")
    func unverifiableProbeDoesNotAbortTheRun() async throws {
        let monitor = RunContainmentMonitor()
        let recorder = Recorder()
        let launch = Self.unverifiableProbe(recording: recorder)
        let count = await RunContainmentMonitor.$current.withValue(monitor) {
            await HostResourcePreflight.bootedSimulatorCount(launch: launch)
        }

        let probe = try #require(recorder.result, "the probe must have run")
        #expect(probe.cleanupVerified == false, "precondition: the probe's cleanup was unverifiable")
        #expect(count == nil)
        #expect(monitor.isAborted == false, "diagnosis: \(monitor.abortDiagnosis ?? "none")")
        try monitor.throwIfAborted()
        // The run keeps launching afterwards.
        try RunContainmentMonitor.$current.withValue(monitor) { try RunContainmentMonitor.refuseLaunchIfAborted() }

        let item = try #require(HostResourcePreflight.diagnoseSimulators(
            bootedSimulatorCount: count, simulatorApplicable: true
        ).first)
        #expect(item.status == .warning)
        #expect(item.detail == "could not be determined")
    }

    @Test("The same unverifiable cleanup inside run containment still aborts the run")
    func sameFailureInsideContainmentAborts() async throws {
        let monitor = RunContainmentMonitor()
        let result = try await RunContainmentMonitor.$current.withValue(monitor) {
            try await UnverifiedCleanupFixture.run()
        }

        #expect(result.cleanupVerified == false, "control: the fixture must be unverifiable")
        #expect(monitor.isAborted)
        #expect(throws: RunAbortedError.self) { try monitor.throwIfAborted() }
    }

    @Test("A verified probe is read normally through the seam and leaves a bound monitor untripped")
    func verifiedProbeCountsBootedDevices() async {
        let json = #"{"devices":{"rt":[{"state":"Booted"},{"state":"Shutdown"},{"state":"Booted"}]}}"#
        let launch: HostResourcePreflight.ProbeLauncher = { _, _, directory, timeout, grace in
            try await ProcessSupervisor.run(
                executable: "/bin/sh", arguments: ["-c", "printf '%s' '\(json)'"],
                workingDirectory: directory, timeoutSeconds: timeout, terminationGracePeriodSeconds: grace
            )
        }
        let monitor = RunContainmentMonitor()
        let count = await RunContainmentMonitor.$current.withValue(monitor) {
            await HostResourcePreflight.bootedSimulatorCount(launch: launch)
        }
        #expect(count == 2)
        #expect(monitor.isAborted == false)
    }
}
