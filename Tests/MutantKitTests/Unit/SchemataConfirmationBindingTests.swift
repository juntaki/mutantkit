import Foundation
import MutationModel
import Testing

/// A confirmation of a schemata run must prove the same mutation in its own
/// invocation: a missing proof, or an internally valid proof of something else,
/// confirms nothing.
@Suite("Schemata confirmation: binding to the confirmed mutation")
struct SchemataConfirmationBindingTests {
    private static let policy = MutationVerdictVerifier.VerdictVerificationPolicy(
        retestKilledMutants: true, confirmCrashKills: true, confirmTimedOutMutants: true
    )

    /// Primary status and the confirmation kind that goes with it.
    private static let scorable: [(TestRunStatus, ConfirmationObservation.Kind)] = [
        (.failed, .kill), (.crashed, .crash), (.timedOut, .timeout)
    ]

    private func run(_ status: TestRunStatus) -> TestRunResult {
        TestRunResult(
            status: status, summary: status == .failed ? makeTestSummary(total: 2, failed: 1) : nil,
            command: CommandRecord(executable: "/usr/bin/xcrun", arguments: [], workingDirectory: "/tmp"),
            resultArtifactPath: nil, diagnosis: "diag:\(status.rawValue)"
        )
    }

    private func confirmation(
        _ kind: ConfirmationObservation.Kind, _ status: TestRunStatus,
        observation: SchemataExecutionObservation? = nil, activation: ActivationEvidence? = nil
    ) -> ConfirmationObservation {
        ConfirmationObservation(
            kind: kind, run: run(status), activation: activation, schemataObservation: observation,
            baselineControl: kind == .kill ? makePassingBaselineControl() : nil
        )
    }

    private func outcome(
        _ status: TestRunStatus, _ confirmations: [ConfirmationObservation],
        primary: SchemataExecutionObservation = makeConsistentSchemataObservation()
    ) throws -> MutationOutcome {
        let point = try makeAnchoredPoint()
        let observations = MutationObservations(
            plannedMutation: PlannedMutationRef.forPoint(point, planID: "plan-bind", workUnitID: "unit-bind"),
            sourceApplication: .applied(MutationEvidence(
                sourceBeforeHash: ContentHash.of("before"), sourceAfterHash: ContentHash.of("after"),
                sourceDiff: "--- a\n+++ b\n", buildProductHash: "h1", applicationEvidence: .schemata(primary)
            )),
            build: BuildObservation(outcome: .succeeded(buildProductHash: "h1", command: nil)),
            test: SingleTestObservation(run: run(status), applicationEvidence: .schemata(primary), execution: wholeSuiteExecution),
            confirmations: confirmations
        )
        return MutationVerdictVerifier.verify(observations, policy: Self.policy).outcome
    }

    @Test("a reproducing confirmation with no proof confirms nothing", arguments: scorable)
    func missingProof(status: TestRunStatus, kind: ConfirmationObservation.Kind) throws {
        #expect(try outcome(status, [confirmation(kind, status)]) == .infrastructureFailure)
    }

    @Test("isolated activation cannot stand in for a schemata proof", arguments: scorable)
    func isolatedProof(status: TestRunStatus, kind: ConfirmationObservation.Kind) throws {
        let activation = ActivationEvidence.buildProductDiffersFromBaseline(mutantHash: "h1", baselineHash: "h0")
        #expect(try outcome(status, [confirmation(kind, status, activation: activation)]) == .infrastructureFailure)
    }

    @Test("another mutation's valid proof confirms nothing", arguments: scorable)
    func otherMutation(status: TestRunStatus, kind: ConfirmationObservation.Kind) throws {
        let foreign = makeSchemataConfirmationObservation(mutationID: MutationID(rawValue: "mut_0123456789abcdef"))
        #expect(try outcome(status, [confirmation(kind, status, observation: foreign)]) == .infrastructureFailure)
    }

    @Test("another token's valid proof confirms nothing", arguments: scorable)
    func otherToken(status: TestRunStatus, kind: ConfirmationObservation.Kind) throws {
        let foreign = makeSchemataConfirmationObservation(token: SchemataSelectorToken(namespace: 42, localIndex: 4))
        #expect(try outcome(status, [confirmation(kind, status, observation: foreign)]) == .infrastructureFailure)
    }

    @Test("a later confirmation cannot replay an earlier confirmation's invocation")
    func replayedAcrossRounds() throws {
        let once = makeSchemataConfirmationObservation()
        let round = confirmation(.kill, .failed, observation: once)
        #expect(try outcome(.failed, [round, round]) == .infrastructureFailure)
    }

    @Test("a foreign primary proof is refused even when its confirmation matches it", arguments: scorable)
    func foreignPrimary(status: TestRunStatus, kind: ConfirmationObservation.Kind) throws {
        let other = MutationID(rawValue: "mut_0123456789abcdef")
        let result = try outcome(
            status, [confirmation(kind, status, observation: makeSchemataConfirmationObservation(mutationID: other))],
            primary: makeSchemataConfirmationObservation(mutationID: other)
        )
        #expect(result == .infrastructureFailure)
    }

    @Test("a schemata proof cannot confirm a run that was not a schemata run")
    func schemataProofOnIsolatedPrimary() throws {
        let point = try makeAnchoredPoint()
        let activation = MutationApplicationEvidence.isolated(
            .buildProductDiffersFromBaseline(mutantHash: "h1", baselineHash: "h0")
        )
        let observations = MutationObservations(
            plannedMutation: PlannedMutationRef.forPoint(point, planID: "plan-bind", workUnitID: "unit-bind"),
            sourceApplication: .applied(MutationEvidence(
                sourceBeforeHash: ContentHash.of("before"), sourceAfterHash: ContentHash.of("after"),
                sourceDiff: "--- a\n+++ b\n", buildProductHash: "h1", applicationEvidence: activation
            )),
            build: BuildObservation(outcome: .succeeded(buildProductHash: "h1", command: nil)),
            test: SingleTestObservation(run: run(.failed), applicationEvidence: activation, execution: wholeSuiteExecution),
            confirmations: [confirmation(.kill, .failed, observation: makeSchemataConfirmationObservation())]
        )
        #expect(MutationVerdictVerifier.verify(observations, policy: Self.policy).outcome == .infrastructureFailure)
    }

    @Test("a confirmation that never launched needs no proof and earns no scorable verdict", arguments: scorable)
    func launchFailure(status: TestRunStatus, kind: ConfirmationObservation.Kind) throws {
        let result = try outcome(status, [confirmation(kind, .infrastructureFailure)])
        #expect(result == (kind == .timeout ? .infrastructureFailure : .flaky))
        #expect(!result.isScorable)
    }
}
