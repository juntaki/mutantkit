import Foundation
import MutationExecution
import MutationModel
import Testing

/// A scheduling wrapper whose cumulative budget runs out between passing tests produces a `.timedOut`
/// although no test process hung. Repeated, it must never read as a verified kill.
@Suite("Timeout origin: scheduling-budget expiry is never a verified kill")
struct TimeoutOriginTests {
    private static let tests: Set<TestIdentifier> = [
        TestIdentifier(target: "FakeTests", qualifiedName: "S/testA"),
        TestIdentifier(target: "FakeTests", qualifiedName: "S/testB"),
        TestIdentifier(target: "FakeTests", qualifiedName: "S/testC")
    ]
    private static let provenIsolated = ActivationEvidence.buildProductDiffersFromBaseline(mutantHash: "h1", baselineHash: "h0")

    private func budgetExhaustedRun() async throws -> TestRunResult {
        let store = TestPriorityStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString).json"))
        let adapter = PrioritizingTestAdapter(base: SlowPassingAdapter(), priorityStore: store)
        return try await adapter.runMutant(
            try makeAnchoredPoint(),
            artifact: BuildArtifact(
                productsDirectory: FileManager.default.temporaryDirectory, productHash: "h1", xctestrunPath: nil,
                command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: "/t")
            ),
            in: FileManager.default.temporaryDirectory, timeoutSeconds: 0.25, selectedTests: Self.tests
        )
    }

    @Test("A wrapper whose budget ran out between passing tests reports an unobserved timeout")
    func budgetExpiryCarriesItsOrigin() async throws {
        let run = try await budgetExhaustedRun()
        #expect(run.status == .timedOut)
        #expect(run.timeoutOrigin == .schedulingBudget)
        #expect(run.witnessTest == nil, "a budget expiry names no witness, never the last scheduled test")
    }

    @Test("Two budget expiries with proven activation do not promote to verifiedTimeout")
    func repeatedBudgetExpiryIsNotAVerifiedKill() async throws {
        let first = try await budgetExhaustedRun()
        let second = try await budgetExhaustedRun()
        let point = try makeAnchoredPoint()
        let ref = PlannedMutationRef.forPoint(point, planID: "plan-A", workUnitID: "unit-1")
        let observations = MutationObservations(
            plannedMutation: ref,
            sourceApplication: .applied(makeEvidence(buildProductHash: "h1", activation: Self.provenIsolated)),
            build: BuildObservation(outcome: .succeeded(buildProductHash: "h1", command: nil)),
            test: SingleTestObservation(run: first, applicationEvidence: .isolated(Self.provenIsolated)),
            confirmations: [ConfirmationObservation(
                kind: .timeout, run: second, activation: Self.provenIsolated, confirmingBuildProductHash: "h1"
            )]
        )
        let record = MutationVerdictVerifier.verify(observations, policy: .permissive)
        #expect(record.outcome != .verifiedTimeout)
        #expect(!record.outcome.isKilled)
    }

    @Test("No timeout confirmation is requested for a budget expiry")
    func budgetExpiryRequestsNoConfirmation() async throws {
        let run = try await budgetExhaustedRun()
        let point = try makeAnchoredPoint()
        let observations = MutationObservations(
            plannedMutation: PlannedMutationRef.forPoint(point, planID: "plan-A", workUnitID: "unit-1"),
            sourceApplication: .applied(makeEvidence(buildProductHash: "h1", activation: Self.provenIsolated)),
            build: BuildObservation(outcome: .succeeded(buildProductHash: "h1", command: nil)),
            test: SingleTestObservation(run: run, applicationEvidence: .isolated(Self.provenIsolated))
        )
        let policy = MutationVerdictVerifier.VerdictVerificationPolicy(
            retestKilledMutants: false, confirmCrashKills: false, confirmTimedOutMutants: true
        )
        #expect(MutationVerdictVerifier.confirmationRequirement(for: observations, policy: policy) == .none)
    }

    @Test("A later test that hangs again under the full limit is an observed timeout")
    func laterTestHangConfirmedByFullLimitRerun() async throws {
        let (run, calls) = try await runSelected(SlowPassingAdapter(timeOutOnCalls: [2, 3]))
        #expect(run.status == .timedOut)
        #expect(run.timeoutOrigin == .process)
        #expect(calls.count == 3 && calls[2] == 30 && calls[1] < 30, "the cut-off test is rerun alone under the full limit")
        #expect(run.timeoutLimitSeconds == 30, "the recorded limit is the rerun's full limit, not the shrunken remainder")
    }

    @Test("A later test cut off by the remaining budget that passes under the full limit is no timeout")
    func laterTestCutoffThatPassesOnRerun() async throws {
        let (run, _) = try await runSelected(SlowPassingAdapter(timeOutOnCalls: [2]))
        #expect(run.status == .passed)
    }

    @Test("The first test's own timeout stays an observed process timeout")
    func firstTestTimeoutIsObserved() async throws {
        let (run, calls) = try await runSelected(SlowPassingAdapter(timeOutOnCalls: [1]))
        #expect(run.timeoutOrigin == .process)
        #expect(run.timeoutLimitSeconds == 30, "recorded against the exact limit a confirmation is given")
        #expect(calls.count == 1, "the first test already ran under the full limit; no rerun")
    }

    private func runSelected(_ base: SlowPassingAdapter) async throws -> (TestRunResult, [Double]) {
        let adapter = PrioritizingTestAdapter(
            base: base,
            priorityStore: TestPriorityStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString).json"))
        )
        let run = try await adapter.runMutant(
            try makeAnchoredPoint(),
            artifact: BuildArtifact(
                productsDirectory: FileManager.default.temporaryDirectory, productHash: "h1", xctestrunPath: nil,
                command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: "/t")
            ),
            in: FileManager.default.temporaryDirectory, timeoutSeconds: 30, selectedTests: Self.tests
        )
        return (run, base.recordedTimeouts())
    }

    @Test("The wrapper never writes the priority history; it names the failing test as the witness")
    func wrapperOnlyNamesTheWitness() async throws {
        for status in [TestRunStatus.timedOut, .failed] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString).json")
            let adapter = PrioritizingTestAdapter(base: SlowPassingAdapter(finalStatus: status), priorityStore: TestPriorityStore(url: url))
            let only = Self.tests.first!
            let run = try await adapter.runMutant(
                try makeAnchoredPoint(),
                artifact: BuildArtifact(
                    productsDirectory: FileManager.default.temporaryDirectory, productHash: "h1", xctestrunPath: nil,
                    command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: "/t")
                ),
                in: FileManager.default.temporaryDirectory, timeoutSeconds: 30, selectedTests: [only]
            )
            #expect(!FileManager.default.fileExists(atPath: url.path), "status \(status)")
            #expect(run.witnessTest == only.onlyTestingArgument, "status \(status)")
        }
    }

    @Test("A budget already exhausted before any test names the one test it ran as witness only when it failed")
    func exhaustedFirstTestExitWitnessIsOnlyAVerifiedFailure() async throws {
        for (status, expectsWitness) in [(TestRunStatus.failed, true), (.passed, false)] {
            let only = Self.tests.first!
            let adapter = PrioritizingTestAdapter(
                base: SlowPassingAdapter(finalStatus: status),
                priorityStore: TestPriorityStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString).json"))
            )
            let run = try await adapter.runMutant(
                try makeAnchoredPoint(),
                artifact: BuildArtifact(
                    productsDirectory: FileManager.default.temporaryDirectory, productHash: "h1", xctestrunPath: nil,
                    command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: "/t")
                ),
                in: FileManager.default.temporaryDirectory, timeoutSeconds: 0, selectedTests: [only]
            )
            #expect(run.status == status)
            #expect(run.witnessTest == (expectsWitness ? only.onlyTestingArgument : nil), "status \(status)")
        }
    }

    private struct TimedRun {
        let status: TestRunStatus
        let origin: TimeoutOrigin?
        let limit: Double?
        init(_ status: TestRunStatus, _ origin: TimeoutOrigin?, _ limit: Double?) {
            self.status = status
            self.origin = origin
            self.limit = limit
        }
    }

    private func timeoutRecord(primary: TimedRun, confirming: TimedRun) throws -> VerifiedMutationRecord {
        let command = CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t")
        func run(_ shape: TimedRun) -> TestRunResult {
            TestRunResult(
                status: shape.status, summary: nil, command: command, resultArtifactPath: nil, diagnosis: "d",
                timeoutOrigin: shape.origin, timeoutLimitSeconds: shape.limit, cleanupVerified: true
            )
        }
        let point = try makeAnchoredPoint()
        let proven = Self.provenIsolated
        let observations = MutationObservations(
            plannedMutation: PlannedMutationRef.forPoint(point, planID: "plan-A", workUnitID: "unit-1"),
            sourceApplication: .applied(makeEvidence(buildProductHash: "h1", activation: proven)),
            build: BuildObservation(outcome: .succeeded(buildProductHash: "h1", command: nil)),
            test: SingleTestObservation(run: run(primary), applicationEvidence: .isolated(proven)),
            confirmations: [ConfirmationObservation(
                kind: .timeout, run: run(confirming), activation: proven, confirmingBuildProductHash: "h1"
            )]
        )
        return MutationVerdictVerifier.verify(observations, policy: .permissive)
    }

    private func timeoutVerdict(primary: TimedRun, confirming: TimedRun) throws -> MutationOutcome {
        try timeoutRecord(primary: primary, confirming: confirming).outcome
    }

    @Test("A verified timeout records the origin and limit of the primary and the confirming run")
    func verifiedTimeoutRecordsItsBasis() throws {
        let record = try timeoutRecord(
            primary: TimedRun(.timedOut, .process, 30), confirming: TimedRun(.timedOut, .process, 30)
        )
        #expect(record.outcome == .verifiedTimeout)
        let step = try #require(record.proof.evidence?.confirmationChain.last)
        #expect(step.timeoutBasis == TimeoutConfirmationBasis(
            primaryOrigin: .process, primaryLimitSeconds: 30, confirmingOrigin: .process, confirmingLimitSeconds: 30
        ))
    }

    @Test("A process timeout confirmed under the same limit is a verified timeout")
    func sameLimitConfirms() throws {
        let outcome = try timeoutVerdict(primary: TimedRun(.timedOut, .process, 30), confirming: TimedRun(.timedOut, .process, 30))
        #expect(outcome == .verifiedTimeout)
    }

    @Test("A confirmation that timed out under a different limit than the primary is not confirmed",
          arguments: [Double(60), 10, 30.5])
    func differentLimitDoesNotConfirm(confirmingLimit: Double) throws {
        let primary = TimedRun(.timedOut, .process, 30)
        let outcome = try timeoutVerdict(primary: primary, confirming: TimedRun(.timedOut, .process, confirmingLimit))
        #expect(outcome == .timedOut)
    }

    @Test("A timeout whose limit was never recorded is not confirmed")
    func unrecordedLimitDoesNotConfirm() throws {
        let limited = TimedRun(.timedOut, .process, 30)
        let unlimited = TimedRun(.timedOut, .process, nil)
        #expect(try timeoutVerdict(primary: unlimited, confirming: limited) == .timedOut)
        #expect(try timeoutVerdict(primary: limited, confirming: unlimited) == .timedOut)
    }

    @Test("A shared-batch primary is confirmed by a confirming run that records its own limit")
    func sharedBatchPrimaryNeedsConfirmingLimitOnly() throws {
        let batch = TimedRun(.timedOut, .sharedBatch, 300)
        #expect(try timeoutVerdict(primary: batch, confirming: TimedRun(.timedOut, .process, 30)) == .verifiedTimeout)
        #expect(try timeoutVerdict(primary: batch, confirming: TimedRun(.timedOut, .process, nil)) == .timedOut)
    }

    @Test("A confirmation that finished under a different or unrecorded limit than a process timeout is unconfirmed, not flaky",
          arguments: [TestRunStatus.passed, .failed, .crashed])
    func finishedConfirmationUnderAnotherLimitIsNotFlaky(status: TestRunStatus) throws {
        let primary = TimedRun(.timedOut, .process, 30)
        #expect(try timeoutVerdict(primary: primary, confirming: TimedRun(status, nil, 60)) == .timedOut)
        #expect(try timeoutVerdict(primary: primary, confirming: TimedRun(status, nil, nil)) == .timedOut)
        #expect(try timeoutVerdict(primary: TimedRun(.timedOut, .process, nil), confirming: TimedRun(status, nil, 30)) == .timedOut)
        #expect(try timeoutVerdict(primary: primary, confirming: TimedRun(status, nil, 30)) == .flaky,
                "under the same limit a disagreement is the pipeline disagreeing with itself")
    }

    @Test("Only a process timeout not known to have run under the full limit needs a standalone rerun")
    func timedOutOutsideFullLimitNeedsRerun() {
        let command = CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t")
        func run(_ status: TestRunStatus, _ origin: TimeoutOrigin?, _ limit: Double?) -> TestRunResult {
            TestRunResult(
                status: status, summary: nil, command: command, resultArtifactPath: nil, diagnosis: "d",
                timeoutOrigin: origin, timeoutLimitSeconds: limit, cleanupVerified: true
            )
        }
        #expect(run(.timedOut, .process, nil).timedOutOutsideFullLimit(60))
        #expect(run(.timedOut, .process, 30).timedOutOutsideFullLimit(60))
        #expect(!run(.timedOut, .process, 60).timedOutOutsideFullLimit(60))
        #expect(run(.timedOut, .process, 180).timedOutOutsideFullLimit(60), "a summed batch limit is not the full limit")
        #expect(!run(.timedOut, .sharedBatch, nil).timedOutOutsideFullLimit(60), "a shared-batch timeout has its own handling")
        #expect(!run(.failed, nil, nil).timedOutOutsideFullLimit(60))
    }

    @Test("The diagnosis of a shared-batch timeout confirmation does not claim a same-limit comparison")
    func sharedBatchConfirmationDiagnosisClaimsNoLimitComparison() throws {
        let record = try timeoutRecord(
            primary: TimedRun(.timedOut, .sharedBatch, 300), confirming: TimedRun(.timedOut, .process, 30)
        )
        #expect(record.outcome == .verifiedTimeout)
        #expect(!record.proof.diagnosis.contains("same limit"))
        #expect(record.proof.diagnosis.contains("no limit was compared"))
    }

    /// A batch-attributed timeout whose independent rebuild finished is classified by the one
    /// classification every primary run goes through, so activation guards cannot drift apart.
    @Test("A rebuild that finished after a shared-batch timeout is judged by the primary classification",
          arguments: [
              (TestRunStatus.passed, ActivationEvidence.buildProductIdenticalToBaseline(hash: "h0"), MutationOutcome.notMaterialized),
              (.failed, .buildProductIdenticalToBaseline(hash: "h0"), .infrastructureFailure),
              (.crashed, .buildProductIdenticalToBaseline(hash: "h0"), .infrastructureFailure),
              (.passed, .buildProductDiffersFromBaseline(mutantHash: "h1", baselineHash: "h0"), .survived),
              (.crashed, .buildProductDiffersFromBaseline(mutantHash: "h1", baselineHash: "h0"), .killedByCrash)
          ])
    func sharedBatchTimeoutRecoveryUsesPrimaryClassification(
        status: TestRunStatus, activation: ActivationEvidence, expected: MutationOutcome
    ) throws {
        let point = try makeAnchoredPoint()
        let command = CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t")
        func run(_ status: TestRunStatus) -> TestRunResult {
            TestRunResult(
                status: status, summary: nil, command: command, resultArtifactPath: nil, diagnosis: "d",
                timeoutOrigin: status == .timedOut ? .sharedBatch : nil, cleanupVerified: true
            )
        }
        let proven = Self.provenIsolated
        let observations = MutationObservations(
            plannedMutation: PlannedMutationRef.forPoint(point, planID: "plan-A", workUnitID: "unit-1"),
            sourceApplication: .applied(makeEvidence(buildProductHash: "h1", activation: proven)),
            build: BuildObservation(outcome: .succeeded(buildProductHash: "h1", command: nil)),
            test: SingleTestObservation(run: run(.timedOut), applicationEvidence: .isolated(proven)),
            confirmations: [ConfirmationObservation(
                kind: .timeout, run: run(status), activation: activation,
                confirmingBuildProductHash: activation.provesActivation ? "h1" : "h0", wasBatchAttributed: true
            )]
        )
        #expect(MutationVerdictVerifier.verify(observations, policy: .permissive).outcome == expected)
    }
}

/// Passes each selected test after a short delay, or returns `finalStatus` when it is not `.passed`.
private struct SlowPassingAdapter: TestSelecting {
    var finalStatus: TestRunStatus = .passed
    /// 1-based per-test call numbers that report `.timedOut`.
    var timeOutOnCalls: Set<Int> = []
    private let calls = CallRecorder()

    init(finalStatus: TestRunStatus = .passed, timeOutOnCalls: Set<Int> = []) {
        self.finalStatus = finalStatus
        self.timeOutOnCalls = timeOutOnCalls
    }

    func recordedTimeouts() -> [Double] { calls.timeouts }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        result(.passed)
    }

    func measurePerTestCoverage(artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async -> PerTestCoverageMap? { nil }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        result(finalStatus)
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        try await Task.sleep(for: .milliseconds(150))
        if timeOutOnCalls.contains(calls.record(timeoutSeconds)) { return result(.timedOut) }
        return result(finalStatus)
    }

    private func result(_ status: TestRunStatus) -> TestRunResult {
        TestRunResult(
            status: status, summary: nil,
            command: CommandRecord(executable: "swift", arguments: ["test"], workingDirectory: "/t"),
            resultArtifactPath: nil, diagnosis: "scripted \(status.rawValue)",
            timeoutOrigin: status == .timedOut ? .process : nil, cleanupVerified: true
        )
    }
}

private final class CallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Double] = []
    var timeouts: [Double] { lock.withLock { seen } }
    /// Records one per-test call's timeout and returns its 1-based call number.
    func record(_ timeout: Double) -> Int { lock.withLock { seen.append(timeout); return seen.count } }
}
