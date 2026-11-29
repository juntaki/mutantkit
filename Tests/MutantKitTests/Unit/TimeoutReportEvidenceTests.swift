import Foundation
@testable import MutationModel
import Testing

/// A verified timeout must carry, in the report itself, the origin and limit of the primary and the
/// confirming run, so report-only reverification can check it without raw artifacts.
@Suite("Verified-timeout evidence in stored reports")
struct TimeoutReportEvidenceTests {
    private func report(basis: TimeoutConfirmationBasis?, version: Int? = nil) throws -> (RunReport, MutationPlan) {
        let point = try makeAnchoredPoint()
        let plan = makePlan(mutations: [point])
        let base = makeEvidence(activation: .buildProductDiffersFromBaseline(
            mutantHash: ContentHash.of("mutant-binary"), baselineHash: ContentHash.of("baseline-binary")
        ))
        let evidence = MutationEvidence(
            sourceBeforeHash: base.sourceBeforeHash, sourceAfterHash: base.sourceAfterHash, sourceDiff: base.sourceDiff,
            buildProductHash: base.buildProductHash, applicationEvidence: base.applicationEvidence,
            timeoutConfirmation: TimeoutConfirmation(
                confirmingBuildCommand: nil, confirmingTestCommand: nil, timedOutAgain: true, diagnosis: "again"
            ),
            confirmationChain: [ConfirmationStep(
                kind: "timeout", outcomeBefore: .timedOut, outcomeAfter: .verifiedTimeout, confirmingStatus: "timedOut",
                timeoutBasis: basis
            )]
        )
        var result = makeResult(point: point, outcome: .verifiedTimeout, evidence: evidence)
        if let version { result = result.settingVersion(version) }
        return (makeReport(plan: plan, results: [result]), plan)
    }

    private func status(_ basis: TimeoutConfirmationBasis?, version: Int? = nil) throws -> [ReverificationCheck.Status] {
        let (report, plan) = try report(basis: basis, version: version)
        return ReportReverifier.reverify(report: report, plan: plan).checks
            .filter { $0.name == "evidence.timeoutConfirmation" }.map(\.status)
    }

    private func basis(_ po: TimeoutOrigin?, _ pl: Double?, _ co: TimeoutOrigin?, _ cl: Double?) -> TimeoutConfirmationBasis {
        TimeoutConfirmationBasis(primaryOrigin: po, primaryLimitSeconds: pl, confirmingOrigin: co, confirmingLimitSeconds: cl)
    }

    @Test("A verified timeout with no basis, judged by the current verifier, is a stripped record and fails")
    func missingBasisAtCurrentVersionFails() throws {
        #expect(try status(nil) == [.fail])
    }

    @Test("A verified timeout from before the basis existed is not verifiable, never trusted")
    func missingBasisFromOlderVersionIsNotVerifiable() throws {
        #expect(try status(nil, version: MutationVerdictVerifier.currentVersion - 1) == [.notVerifiable])
    }

    @Test("A consistent basis passes")
    func consistentBasisPasses() throws {
        #expect(try status(basis(.process, 30, .process, 30)) == [.pass])
        #expect(try status(basis(.sharedBatch, 300, .process, 30)) == [.pass])
    }

    @Test("A basis the verifier would not have credited fails")
    func contradictoryBasisFails() throws {
        #expect(try status(basis(.process, 30, .process, 60)) == [.fail])
        #expect(try status(basis(.process, nil, .process, 30)) == [.fail])
        #expect(try status(basis(.process, 30, .process, nil)) == [.fail])
        #expect(try status(basis(.schedulingBudget, nil, .process, 30)) == [.fail])
        #expect(try status(basis(.process, 30, nil, 30)) == [.fail])
    }

    @Test("The recorded basis survives a JSON round trip of the report")
    func basisSurvivesEncoding() throws {
        let (report, plan) = try report(basis: basis(.process, 30, .process, 30))
        let decoded = try JSONDecoder().decode(RunReport.self, from: JSONEncoder().encode(report))
        #expect(ReportReverifier.reverify(report: decoded, plan: plan).checks
            .filter { $0.name == "evidence.timeoutConfirmation" }.map(\.status) == [.pass])
    }
}

private extension MutationResult {
    func settingVersion(_ version: Int) -> MutationResult {
        MutationResult(
            mutationRef: mutationRef, verificationVersion: version, point: point, outcome: outcome, evidence: evidence,
            testSummary: testSummary, diagnosis: diagnosis, durationSeconds: durationSeconds,
            buildDurationSeconds: buildDurationSeconds, testDurationSeconds: testDurationSeconds,
            confirmationDurationSeconds: confirmationDurationSeconds, origin: origin
        )
    }
}
