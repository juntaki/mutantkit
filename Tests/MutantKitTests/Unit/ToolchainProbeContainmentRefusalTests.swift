import ArgumentParser
@testable import CLI
import Foundation
import MutationExecution
import Testing

/// A probe that supervision refused to start (Linux without a delegated cgroup v2 subtree) is not a failed toolchain
/// probe: the refusal and its remedy must reach the user, not "could not establish the toolchain identity".
@Suite("ToolchainProbe: a containment refusal propagates, other launch failures stay probe failures")
struct ToolchainProbeContainmentRefusalTests {
    private static let refusal = ProcessSupervisorError.linuxContainmentUnavailable(
        reason: "the cgroup /user.slice/session.scope is not writable by this user",
        remedy: "run mutantkit inside a delegated cgroup v2 subtree, for example `systemd-run --user --scope -p Delegate=yes`"
    )

    private static func probe(failingWith error: Error) async throws -> ToolchainProbe.VersionProbeOutcome {
        try await ToolchainProbe.firstLine(of: "/bin/sh", arguments: [], in: TestTemp.root) { _, _, _ in
            throw error
        }
    }

    @Test("The containment refusal is rethrown unchanged, remedy included")
    func refusalPropagates() async {
        do {
            let outcome = try await Self.probe(failingWith: Self.refusal)
            Issue.record("the refusal must not be swallowed, got \(outcome)")
        } catch {
            guard case .linuxContainmentUnavailable? = error as? ProcessSupervisorError else {
                Issue.record("expected the containment refusal, got \(error)")
                return
            }
            #expect("\(error)".contains("systemd-run --user --scope -p Delegate=yes"), "\(error)")
        }
    }

    @Test("Any other launch failure is still a probe failure, never a refusal")
    func otherLaunchFailureIsProbeFailed() async throws {
        let outcome = try await Self.probe(failingWith: ProcessSupervisorError.spawnFailed(executable: "/bin/sh", errno: EACCES))
        guard case .probeFailed = outcome else {
            Issue.record("expected probeFailed, got \(outcome)")
            return
        }
    }

    @Test("fingerprint rethrows the refusal from any of its probes")
    func fingerprintPropagates() async {
        do {
            let result = try await ToolchainProbe.fingerprint(workingDirectory: TestTemp.root) { _, _, _ in
                throw Self.refusal
            }
            Issue.record("the refusal must not become an identity, got \(result.fingerprint)")
        } catch {
            guard case .linuxContainmentUnavailable? = error as? ProcessSupervisorError else {
                Issue.record("expected the containment refusal, got \(error)")
                return
            }
        }
    }

    @Test("--json turns the refusal into the operational exit (after its commandError document); without --json it propagates")
    func jsonReportingOfTheRefusal() async {
        do {
            _ = try await JSONOutput.reportingContainmentRefusal(json: true) { () async throws -> Int in throw Self.refusal }
            Issue.record("must not return")
        } catch {
            #expect((error as? ExitCode) == ExitCode(MutantKitExit.operationalError), "\(error)")
        }
        do {
            _ = try await JSONOutput.reportingContainmentRefusal(json: false) { () async throws -> Int in throw Self.refusal }
            Issue.record("must not return")
        } catch {
            #expect(error is ProcessSupervisorError, "\(error)")
        }
        let other = ProcessSupervisorError.spawnFailed(executable: "/bin/sh", errno: EACCES)
        do {
            _ = try await JSONOutput.reportingContainmentRefusal(json: true) { () async throws -> Int in throw other }
            Issue.record("must not return")
        } catch {
            #expect("\(error)" == "\(other)", "any other error propagates unchanged")
        }
    }
}
