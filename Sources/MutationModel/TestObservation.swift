import Foundation

// Moved here from `MutationExecution` (the authoritative verdict pipeline): `MutationVerdictVerifier`
// is the only place a mutation's outcome may be decided, and it lives in
// `MutationModel` (so its exclusive-construction guarantee on
// `VerifiedMutationRecord` holds across every caller). It therefore needs
// to inspect these observation types directly, not a lossy re-encoding of
// them — `MutationModel` cannot depend on `MutationExecution`, so the
// types move down instead.

// MARK: - Build

/// Why a build failed, distinguishing "the mutant is not valid Swift" from
/// "this machine cannot build anything".
public enum BuildFailureKind: Codable, Sendable {
    /// The mutated source does not compile. A legitimate `unviable` mutant.
    case compilationError
    /// The compiler itself crashed on the mutated source, and an independent rebuild of the same
    /// mutation in a fresh sandbox crashed it again while the unmutated baseline builds. The mutant
    /// cannot be built into anything testable, so it is `unviable` like a compilation error, but it is
    /// a different build fact: a single crash is never this (see `BuildFailure.isCompilerCrashCandidate`).
    case confirmedCompilerCrash
    /// Toolchain, simulator, signing or disk problem. Never a mutant's fault.
    case infrastructure
    case timedOut
}

public struct BuildFailure: Error, Sendable {
    public let kind: BuildFailureKind
    public let diagnosis: String
    public let command: CommandRecord
    /// Truncated and redacted compiler output.
    public let output: String
    /// The output shows a Swift compiler process crashing (crash banner, stack dump with compiler frames
    /// and a signal frame) with no compiler diagnostic and no environment failure. Only a candidate: one
    /// crash cannot tell a mutant that crashes the compiler from a broken or overloaded machine, so the
    /// kind stays `.infrastructure` until the executor reproduces it in an independent rebuild.
    public let isCompilerCrashCandidate: Bool
    /// What identifies the crash of a candidate, when its output carries enough to tell it from another
    /// crash. A rebuild only confirms a crash that has the same signature as the first; a candidate
    /// without one cannot be confirmed.
    public let compilerCrashSignature: CompilerCrashSignature?

    public init(
        kind: BuildFailureKind, diagnosis: String, command: CommandRecord, output: String,
        isCompilerCrashCandidate: Bool = false, compilerCrashSignature: CompilerCrashSignature? = nil
    ) {
        self.kind = kind
        self.diagnosis = diagnosis
        self.command = command
        self.output = output
        self.isCompilerCrashCandidate = isCompilerCrashCandidate
        self.compilerCrashSignature = compilerCrashSignature
    }
}

// MARK: - Test

/// What a test run did, taken from structured output.
public enum TestRunStatus: String, Codable, Sendable {
    case passed
    /// At least one test assertion failed.
    case failed
    /// The runner died: trap, fatalError, signal.
    case crashed
    case timedOut
    /// Simulator boot failure, missing `.xctestrun`, toolchain error.
    case infrastructureFailure
}

/// Why a run reports `.timedOut`. One typed cause instead of a status plus a
/// Boolean, so every runner records the same thing and the verifier checks one
/// proof shape.
public enum TimeoutOrigin: String, Codable, Sendable, Hashable {
    /// One mutant's own run hit its process limit, or the runner's native
    /// per-test allowance named exactly this configuration. A real,
    /// specific observation of this mutant.
    case process
    /// A shared batch invocation was terminated; every configuration in it is
    /// reported timed out whether or not it individually hung. Which mutant
    /// caused it is unknown.
    case sharedBatch
    /// A scheduling wrapper's cumulative wall-clock budget ran out between
    /// completed tests. No process timed out: the suite may simply have been
    /// slow. Never evidence that the mutation caused anything.
    case schedulingBudget

    /// Whether a test process was actually observed running out of time.
    public var isObservedTimeout: Bool { self != .schedulingBudget }
}

public struct TestRunResult: Codable, Sendable {
    public let status: TestRunStatus
    /// `nil` when the runner produced no structured record of *which* tests ran.
    ///
    /// Optional rather than an empty summary, because those are different facts
    /// and only one of them is true. SwiftPM, for instance, writes no XCTest
    /// counts unless tests run in parallel — substituting a zeroed summary there
    /// would report "0 of 0 tests failed" for a suite that ran and caught the
    /// mutant, which is a fabricated measurement wearing the shape of a real
    /// one. `status` is independent of this and always known, so an absent
    /// summary costs detail, never correctness.
    public let summary: TestOutcomeSummary?
    public let command: CommandRecord
    /// Path to the `.xcresult` bundle, when the adapter produced one.
    public let resultArtifactPath: URL?
    /// One sentence explaining the status, from structured data — not a regex over stdout.
    public let diagnosis: String
    /// Where a `.timedOut` came from; `nil` for every other status. A timeout
    /// whose origin is `nil` or not `isObservedTimeout` is never promoted to a
    /// verified kill (`MutationVerdictVerifier`).
    public let timeoutOrigin: TimeoutOrigin?
    /// The wall-clock limit, in seconds, the process that timed out was actually given; `nil` for a `.schedulingBudget` expiry (no process ran out of
    /// time) and for any run that did not time out and was not run by a runner that records limits. It is the one
    /// number a timeout confirmation is compared on: the verifier credits a confirmation only when the
    /// confirming run timed out under the same limit as the primary run. A single, confirmation or recovery run
    /// the runner launched records the limit it ran under whatever its status.
    public let timeoutLimitSeconds: Double?
    /// The `-only-testing:` argument of the one selected test whose own run produced this
    /// non-passing status, when a scheduling wrapper ran the selection one test at a time; `nil`
    /// when the whole selection ran as one invocation. It is the witness the verifier and any
    /// confirmation must re-check, and the only test a verified detection may credit.
    public let witnessTest: String?
    /// The selected tests a scheduling wrapper ran to completion, in the order it ran them, before the
    /// run this result describes (the witness, or the budget expiry); every selected test when all
    /// passed. `nil` when the selection ran as one invocation. Optional so a record written before it
    /// existed still decodes.
    public let precedingAttempts: [TestAttemptEvidence]?
    /// Present only when `status == .crashed` was inferred from a fixed diagnostic line the test
    /// runner itself printed, because the structured outputs (exit status, xunit) could not record the
    /// crash. It is an observation, never a verdict: a crash that carries it must be independently
    /// confirmed (`MutationVerdictVerifier`), and without that confirmation it is not a kill.
    public let crashProvenance: CrashProvenance?
    /// The supervising `ProcessResult.cleanupVerified` of the process that
    /// produced this run, carried forward explicitly by every adapter.
    /// `false` means a descendant may have outlived the run after SIGKILL.
    /// The run is then never scored (`MutationVerdictVerifier` classifies
    /// it as an infrastructure failure, never flaky or confirmation-failed)
    /// and the whole mutation run aborts (`RunContainmentMonitor`).
    /// `status` is left as the adapter classified it, so `.timedOut` still
    /// maps 1:1 to `ProcessResult.timedOut`.
    public let cleanupVerified: Bool
    /// Why `cleanupVerified` is `false`; `nil` when it is `true`.
    public let cleanupDiagnosis: String?
    /// How long each test of a passing run took (`classname/name` -> seconds, as the framework measured
    /// the test body), when the runner records it. Only a baseline run's is used, to bound a narrowed
    /// run; it is not part of the record (`CodingKeys`) and a result rebuilt through `init` does not carry it.
    public var testDurations: [String: Double]?

    private enum CodingKeys: String, CodingKey {
        case status, summary, command, resultArtifactPath, diagnosis, timeoutOrigin, timeoutLimitSeconds
        case witnessTest, precedingAttempts, crashProvenance, cleanupVerified, cleanupDiagnosis
    }

    /// `cleanupVerified` has no default on purpose: every construction must
    /// say where its value came from, so an adapter or wrapper that forgets
    /// to carry a `ProcessResult`'s value forward fails to compile instead
    /// of reporting success. A result synthesized without launching a
    /// process passes `true`; one derived from another result copies it.
    /// Decoding also requires the key, so a record written before this
    /// field existed is rejected, never read as verified.
    public init(
        status: TestRunStatus,
        summary: TestOutcomeSummary?,
        command: CommandRecord,
        resultArtifactPath: URL?,
        diagnosis: String,
        timeoutOrigin: TimeoutOrigin? = nil,
        timeoutLimitSeconds: Double? = nil,
        witnessTest: String? = nil,
        precedingAttempts: [TestAttemptEvidence]? = nil,
        crashProvenance: CrashProvenance? = nil,
        cleanupVerified: Bool,
        cleanupDiagnosis: String? = nil,
        testDurations: [String: Double]? = nil
    ) {
        self.testDurations = testDurations
        self.cleanupVerified = cleanupVerified
        self.cleanupDiagnosis = cleanupDiagnosis
        self.crashProvenance = crashProvenance
        self.status = status
        self.summary = summary
        self.command = command
        self.resultArtifactPath = resultArtifactPath
        self.diagnosis = diagnosis
        self.timeoutOrigin = timeoutOrigin
        self.timeoutLimitSeconds = timeoutLimitSeconds
        self.witnessTest = witnessTest
        self.precedingAttempts = precedingAttempts
    }

    /// This result with the limit its timed-out process ran under recorded. A no-op unless the result is a
    /// `.timedOut` with an observed origin that has no limit yet, so a limit an inner runner already
    /// recorded (the scheduling wrapper's per-test limit) is never overwritten by an outer, wider one.
    /// A batch adapter records its own: it alone knows which limit cut a member off.
    public func recordingTimeoutLimit(_ seconds: Double) -> TestRunResult {
        guard status == .timedOut, timeoutOrigin?.isObservedTimeout == true else { return self }
        return recordingRunLimit(seconds)
    }

    /// This result with the limit its process ran under recorded, whatever the status: a confirmation that
    /// passes is compared with the timeout it confirms on that number too. Never overwrites a limit already
    /// recorded.
    public func recordingRunLimit(_ seconds: Double) -> TestRunResult {
        guard timeoutLimitSeconds == nil else { return self }
        return TestRunResult(
            status: status, summary: summary, command: command, resultArtifactPath: resultArtifactPath,
            diagnosis: diagnosis, timeoutOrigin: timeoutOrigin, timeoutLimitSeconds: seconds, witnessTest: witnessTest,
            precedingAttempts: precedingAttempts,
            crashProvenance: crashProvenance, cleanupVerified: cleanupVerified, cleanupDiagnosis: cleanupDiagnosis
        )
    }

    /// Whether this is a `.process` timeout that is not known to have run under `fullLimit`, the limit a
    /// confirmation runs under (a lone survivor's wave batch gets only what its earlier waves left of the
    /// budget, a summed batch limit is larger, a limit never recorded is unknown). Such a timeout is not
    /// comparable to its confirmation.
    public func timedOutOutsideFullLimit(_ fullLimit: Double) -> Bool {
        status == .timedOut && timeoutOrigin == .process && abs((timeoutLimitSeconds ?? 0) - fullLimit) > 0.001
    }

    /// This result, attributed to the one selected test that produced it, after `attempts` earlier tests.
    public func witnessed(by onlyTestingArgument: String, after attempts: [TestAttemptEvidence]? = nil) -> TestRunResult {
        TestRunResult(
            status: status, summary: summary, command: command, resultArtifactPath: resultArtifactPath,
            diagnosis: diagnosis, timeoutOrigin: timeoutOrigin, timeoutLimitSeconds: timeoutLimitSeconds,
            witnessTest: onlyTestingArgument, precedingAttempts: attempts,
            crashProvenance: crashProvenance, cleanupVerified: cleanupVerified, cleanupDiagnosis: cleanupDiagnosis
        )
    }
}

/// Why a test run was called a crash without a structured record of one: the exact diagnostic line, who
/// printed it, and the raw output it came from, so the claim can be re-examined offline.
public struct CrashProvenance: Codable, Sendable, Hashable {
    public enum Source: String, Codable, Sendable, Hashable {
        /// SwiftPM's `error: Process '<cmd>' exited with unexpected signal code <N>`, printed by
        /// `swift test` when its test helper process is killed by a signal.
        case swiftPMTestHelperSignalDiagnostic
    }

    public let source: Source
    public let matchedLine: String
    public let signal: Int32
    /// Bounded, redacted tails of the raw streams (the evidence the line was read from).
    public let standardErrorTail: String
    public let standardOutputTail: String

    public init(source: Source, matchedLine: String, signal: Int32, standardErrorTail: String, standardOutputTail: String) {
        self.source = source
        self.matchedLine = matchedLine
        self.signal = signal
        self.standardErrorTail = standardErrorTail
        self.standardOutputTail = standardOutputTail
    }
}

/// Whether the mutated code was executed by the suite.
public struct CoverageObservation: Codable, Sendable, Hashable {
    public let mutatedLineWasExecuted: Bool
    /// Where the claim came from, so a wrong one can be traced back.
    public let source: String

    public init(mutatedLineWasExecuted: Bool, source: String) {
        self.mutatedLineWasExecuted = mutatedLineWasExecuted
        self.source = source
    }
}
