import Foundation
import MutationModel

extension MutationConfirmationCoordinator {
    /// Runs a mutant's tests (see `runMutantTestsUnguarded`) and, when `baseline` is given, makes sure a timeout
    /// under a narrowed limit is evidence about the mutant (`NarrowedLimitGuard`): the unmutated control of the same
    /// selection must finish with the rule's headroom under that limit, or the selection's limit is retired and the
    /// run repeated under the retired limit. `nil` runs unguarded, which the control run itself needs.
    func runMutantTests(
        _ point: MutationPoint,
        artifact: BuildArtifact,
        in sandbox: URL,
        timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?,
        narrowedLimitGuard baseline: MutationRunner.BaselineContext?
    ) async throws -> TestRunResult {
        guard let baseline else {
            return try await runMutantTestsUnguarded(
                point, artifact: artifact, in: sandbox, timeoutSeconds: timeoutSeconds, selectedTests: selectedTests
            )
        }
        // A limit retired since the caller resolved its own is not used.
        let limit = baseline.timeouts.isRetired(selectedTests)
            ? max(timeoutSeconds, baseline.timeouts.mutantLimitSeconds(selectedTests: selectedTests)) : timeoutSeconds
        let run = try await runMutantTestsUnguarded(
            point, artifact: artifact, in: sandbox, timeoutSeconds: limit, selectedTests: selectedTests
        )
        return try await NarrowedLimitGuard.resolve(
            run, limit: limit, selectedTests: selectedTests, timeouts: baseline.timeouts,
            control: {
                await baselineControl(for: point, baseline: baseline, selectedTests: selectedTests, timeoutSeconds: limit)?.run
            },
            rerun: { retiredLimit in
                try await runMutantTestsUnguarded(
                    point, artifact: artifact, in: sandbox, timeoutSeconds: retiredLimit, selectedTests: selectedTests
                )
            }
        )
    }
}
