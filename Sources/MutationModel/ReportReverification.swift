/// One re-verification result for a finished report: what was checked, whether
/// it held, and which mutations (if any) it concerns.
///
/// `notVerifiable` is a first-class state, never a pass: it means the
/// report alone cannot prove or refute the claim (the observations that
/// decided the verdict are not stored in it). It is reported as such and never
/// counted towards "verified".
public struct ReverificationCheck: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable, Hashable {
        case pass
        case fail
        case notVerifiable
    }

    public let name: String
    public let status: Status
    public let detail: String
    /// The mutation IDs this check concerns; empty for a whole-report check.
    public let mutationIDs: [String]

    public init(name: String, status: Status, detail: String, mutationIDs: [String] = []) {
        self.name = name
        self.status = status
        self.detail = detail
        self.mutationIDs = mutationIDs
    }
}

/// The outcome of re-verifying a report from what it contains.
public struct ReportReverification: Codable, Sendable {
    public let checks: [ReverificationCheck]
    /// Present only when an evidence archive was read and at least one result
    /// was re-judged from its raw observations (Tier B).
    public let tierB: TierBSummary?
    /// How many leading entries of `checks` are the report-only (Tier A) checks;
    /// whatever follows (`archive.*`, `tierB.*`) came from the evidence archive.
    /// `nil` means every check is a Tier A check (callers that never ran Tier B).
    public let tierACheckCount: Int?

    public init(checks: [ReverificationCheck], tierB: TierBSummary? = nil, tierACheckCount: Int? = nil) {
        self.checks = checks
        self.tierB = tierB
        self.tierACheckCount = tierACheckCount
    }

    /// The checks the report alone can run, in the order they were made.
    public var tierAChecks: [ReverificationCheck] { Array(checks.prefix(tierACheckCount ?? checks.count)) }

    /// Whether any result was re-verified from raw observations rather than
    /// only from what the report stores.
    public var tierBPerformed: Bool { tierB != nil }

    public var failureCount: Int { checks.filter { $0.status == .fail }.count }
    public var notVerifiableCount: Int { checks.filter { $0.status == .notVerifiable }.count }
    public var passCount: Int { checks.filter { $0.status == .pass }.count }

    /// `true` only when no check failed. A `notVerifiable` check does not make
    /// this `false` (the report simply cannot say), and it is never counted
    /// as a pass either: see `passCount`.
    public var passed: Bool { failureCount == 0 }

    /// `true` only when every check passed: none failed and none is
    /// `notVerifiable`. `passed` alone says "no mismatch found"; a report with
    /// any not-verifiable check is PARTIAL (`passed && !complete`) and must
    /// never be read as fully verified.
    public var complete: Bool { failureCount == 0 && notVerifiableCount == 0 }

    /// Tier A (report-only) completeness: every check the report alone can run
    /// passed (none failed, none not verifiable). Computed from `tierAChecks`
    /// only, so reading an evidence archive (whose `archive.*` / `tierB.*`
    /// checks are appended after them) cannot change it. `complete` still
    /// covers all checks, Tier B included. A schemata run whose activation
    /// facts need the raw archive is legitimately `false` here while still
    /// `passed` and trustworthy; that is not a verdict problem.
    public var tierAComplete: Bool { tierAChecks.allSatisfy { $0.status == .pass } }

    /// Full-evidence re-verification (Tier B): an evidence archive was read,
    /// every result was re-judged from its raw observations with zero
    /// mismatches, zero results without usable observations and zero archive
    /// problems, and no check failed. Independent of `complete`: a report can
    /// be Tier A partial and still fully re-verified from its archive. Report
    /// only; it changes no check and no verdict.
    public var fullEvidenceReverified: Bool {
        guard let tierB, failureCount == 0 else { return false }
        return tierB.mismatchedCount == 0 && tierB.notVerifiableCount == 0 && tierB.archiveProblemCount == 0
            && tierB.reverifiedCount == tierB.matchedCount
    }
}

/// Re-derives, from a decoded `RunReport` (and optionally its plan), every
/// claim that is a pure function of the fields the report actually stores.
///
/// This is a consistency check, not a second verdict authority:
/// `MutationVerdictVerifier` still decides verdicts from raw observations,
/// which a report does not carry. Everything here compares stored facts with
/// each other, or recomputes a value through the one existing implementation
/// (`IntegrityChecker`, `MutationScore.tally`, `ActivationEvidence
/// .provesActivation`, `MutationEvidence.provesSourceApplication`). It proves
/// internal consistency and re-derivability, not authenticity.
public enum ReportReverifier {
    struct Finding {
        let name: String
        let status: ReverificationCheck.Status
        let mutationID: String
        let reason: String
    }

    /// Runs every report-level check. `plan` is optional: without it the
    /// checks that need it are reported `notVerifiable`.
    public static func reverify(report: RunReport, plan: MutationPlan?) -> ReportReverification {
        reverify(report: report, plan: plan, evidence: nil)
    }

    /// As `reverify(report:plan:)`, and, when `evidence` is supplied, also
    /// re-runs the verifier over the archived raw observations (Tier B).
    /// Without it Tier A is exactly what it was.
    ///
    /// `expectedPolicy` is the confirmation policy derived independently of the
    /// archive (from the project configuration the plan's hash binds); without
    /// it Tier B's policy is the archive's own and is reported as such.
    public static func reverify(
        report: RunReport, plan: MutationPlan?, evidence: LoadedEvidenceArchive?,
        expectedPolicy: MutationVerdictVerifier.VerdictVerificationPolicy? = nil
    ) -> ReportReverification {
        var checks: [ReverificationCheck] = []

        checks.append(resultCountCheck(report))
        checks.append(contentsOf: planChecks(report: report, plan: plan))
        checks.append(contentsOf: resultChecks(report: report, plan: plan))
        checks.append(baselineConsistencyCheck(report))
        checks.append(integrityCheck(report: report, plan: plan))
        checks.append(scoreCheck(report))
        // Everything above is Tier A; the archive-derived checks follow it.
        let tierACount = checks.count
        let tierB = tierBChecks(report: report, evidence: evidence, expectedPolicy: expectedPolicy)
        checks.append(contentsOf: tierB.checks)
        return ReportReverification(checks: checks, tierB: tierB.summary, tierACheckCount: tierACount)
    }

    /// The checks a single report can answer about itself with no plan and no
    /// evidence archive, for consumers (the quality gate) that must not act on
    /// a self-contradicting report. The score and ledger checks are the ones
    /// `reverify` runs; the classified-count and duplicate-ID checks are
    /// report-only and not part of `reverify`. `.notVerifiable` means the report cannot
    /// say (legacy or absent evidence) and is not a contradiction; only
    /// `.fail` is. Passing proves internal consistency, not that the raw
    /// evidence exists or is authentic. Per-result identity/provenance checks
    /// are deliberately not part of this set: they judge stored evidence, not
    /// the aggregate the gate consumes.
    public static func reportOnlyChecks(_ report: RunReport) -> [ReverificationCheck] {
        var checks: [ReverificationCheck] = []
        if case let .failure(failure) = buildLedger(report) {
            checks.append(ReverificationCheck(
                name: "report.ledger", status: .fail,
                detail: "The report's results do not form a valid ledger: \(failure.error)", mutationIDs: [failure.mutationID]
            ))
        }
        checks.append(duplicateMutationIDCheck(report))
        checks.append(baselineConsistencyCheck(report))
        checks.append(classifiedCountCheck(report))
        checks.append(scoreCheck(report))
        return checks
    }

    /// The same mutation may not be reported twice, whatever its work unit or
    /// plan identity: `ResultLedger` keys on the whole `PlannedMutationRef`, so
    /// it alone misses a second result for one `MutationID`.
    private static func duplicateMutationIDCheck(_ report: RunReport) -> ReverificationCheck {
        var seen = Set<MutationID>()
        let repeated = report.results.map(\.id).filter { !seen.insert($0).inserted }
        if repeated.isEmpty {
            return ReverificationCheck(name: "report.duplicates", status: .pass, detail: "No mutation is reported twice.")
        }
        return ReverificationCheck(
            name: "report.duplicates", status: .fail,
            detail: "\(repeated.count) mutation(s) are reported more than once.", mutationIDs: repeated.map(\.rawValue).sorted()
        )
    }

    /// `IntegrityChecker` sets `classified` to the ledger size, and a passing
    /// integrity means every planned mutation has a result and no result is
    /// unplanned (so `planned` equals it) and no `notApplied` result exists
    /// (each one is a `phantomMutant` violation). A stored integrity that says
    /// otherwise contradicts the stored results.
    private static func classifiedCountCheck(_ report: RunReport) -> ReverificationCheck {
        let integrity = report.integrity
        var problems: [String] = []
        if integrity.classified != report.results.count {
            problems.append("classified \(integrity.classified) result(s) but the report holds \(report.results.count)")
        }
        if integrity.passed, integrity.planned != integrity.classified {
            problems.append("passed with \(integrity.planned) planned but \(integrity.classified) classified")
        }
        if integrity.passed, report.results.contains(where: { $0.outcome == .notApplied }) {
            problems.append("passed although a result was never applied")
        }
        if problems.isEmpty {
            return ReverificationCheck(
                name: "integrity.classified", status: .pass, detail: "Stored integrity counts agree with the stored results."
            )
        }
        return ReverificationCheck(
            name: "integrity.classified", status: .fail,
            detail: "Stored integrity " + problems.joined(separator: "; ") + "."
        )
    }

    /// The baseline record decides whether any mutant verdict may stand:
    /// `IntegrityChecker` raises `baselineMismatch` exactly when the baseline
    /// did not pass, and a failed integrity withholds the score. A report whose
    /// baseline record disagrees with its integrity or score (a failed baseline
    /// next to a passing integrity or a score; a passing baseline next to a
    /// baseline violation) was edited or stitched together, whichever side is
    /// the wrong one. Killed/survived results beside a failed baseline are not
    /// a contradiction by themselves: a merged report's baseline fails when any
    /// shard's did, and it keeps the other shards' results.
    private static func baselineConsistencyCheck(_ report: RunReport) -> ReverificationCheck {
        let name = "baseline.consistency"
        let integrity = report.integrity
        let recordsBaselineViolation = integrity.violations.contains { $0.kind == .baselineMismatch }
        var problems: [String] = []
        if report.baseline.passed {
            if recordsBaselineViolation {
                problems.append("integrity records a baseline mismatch although the baseline passed")
            }
        } else {
            if integrity.passed { problems.append("integrity passed") }
            if !recordsBaselineViolation { problems.append("integrity records no baseline mismatch") }
            if report.score != nil { problems.append("a score is stored") }
        }
        if problems.isEmpty {
            return ReverificationCheck(
                name: name, status: .pass, detail: "The baseline record agrees with the stored integrity and score."
            )
        }
        let which = report.baseline.passed ? "passed" : "failed"
        return ReverificationCheck(
            name: name, status: .fail,
            detail: "The baseline \(which) but " + problems.joined(separator: "; ") + "."
        )
    }

    // MARK: - Whole-report checks

    private static func resultCountCheck(_ report: RunReport) -> ReverificationCheck {
        if report.results.isEmpty {
            return ReverificationCheck(
                name: "report.results", status: .fail,
                detail: "The report contains no results; zero verified work is not a pass."
            )
        }
        return ReverificationCheck(
            name: "report.results", status: .pass, detail: "\(report.results.count) result(s) present."
        )
    }

    private static func planChecks(report: RunReport, plan: MutationPlan?) -> [ReverificationCheck] {
        guard let plan else {
            return [
                ReverificationCheck(
                    name: "plan.identity", status: .notVerifiable,
                    detail: "No plan was supplied, so the report's planID cannot be matched to a plan."
                ),
                ReverificationCheck(
                    name: "plan.mutationIDs", status: .notVerifiable,
                    detail: "No plan was supplied; only the IDs of mutations stored in the report were recomputed (see result.identity)."
                )
            ]
        }

        var checks: [ReverificationCheck] = [identityCheck(report: report, plan: plan)]

        let violations = IntegrityChecker.validatePlan(plan)
        if violations.isEmpty {
            checks.append(ReverificationCheck(
                name: "plan.mutationIDs", status: .pass,
                detail: "Every planned mutation ID recomputes from its own components (\(plan.mutations.count) checked)."
            ))
        } else {
            checks.append(ReverificationCheck(
                name: "plan.mutationIDs", status: .fail,
                detail: violations.map(\.detail).joined(separator: " "),
                mutationIDs: violations.compactMap { $0.mutationID?.rawValue }
            ))
        }
        return checks
    }

    /// `planID` names only the parent plan: every shard and subset carries the
    /// same one, so it cannot tell a shard's report from the whole plan's. The
    /// work set (`workUnitID`) and the `configurationHash` (the same work unit
    /// planned under another configuration) are cross-checked too. A different
    /// value fails and outranks a legacy report that never recorded one, which
    /// is `notVerifiable`, never accepted.
    private static func identityCheck(report: RunReport, plan: MutationPlan) -> ReverificationCheck {
        func fail(_ detail: String) -> ReverificationCheck {
            ReverificationCheck(name: "plan.identity", status: .fail, detail: detail)
        }
        guard report.planID == plan.planID else {
            return fail("The report's planID is \(report.planID) but the supplied plan's is \(plan.planID).")
        }
        if let reported = report.workUnitID, reported != plan.workUnitID {
            return fail(
                "The report covers work unit \(reported) but the supplied plan's is \(plan.workUnitID). "
                    + "A shard's report binds only to that shard's plan, a merged report only to the whole plan."
            )
        }
        if let reported = report.configurationHash, reported != plan.configurationHash {
            return fail(
                "The report ran under configuration \(reported) but the supplied plan was made under "
                    + "\(plan.configurationHash), so its results are not for this plan's configuration."
            )
        }
        var unrecorded: [String] = []
        if report.workUnitID == nil { unrecorded.append("workUnitID") }
        if report.configurationHash == nil { unrecorded.append("configurationHash") }
        guard unrecorded.isEmpty else {
            return ReverificationCheck(
                name: "plan.identity", status: .notVerifiable,
                detail: "The report predates plan binding (no recorded \(unrecorded.joined(separator: " or "))), "
                    + "so it cannot be tied to this plan's work set and configuration."
            )
        }
        return ReverificationCheck(
            name: "plan.identity", status: .pass,
            detail: "planID \(plan.planID), work unit \(plan.workUnitID) and configuration match the supplied plan."
        )
    }

    private static func integrityCheck(report: RunReport, plan: MutationPlan?) -> ReverificationCheck {
        guard let plan else {
            return ReverificationCheck(
                name: "integrity.recompute", status: .notVerifiable,
                detail: "Reconciliation against the plan needs the plan, and none was supplied."
            )
        }

        let ledger: ResultLedger<MutationResult>
        switch buildLedger(report) {
        case let .success(built): ledger = built
        case let .failure(failure):
            return ReverificationCheck(
                name: "integrity.recompute", status: .fail,
                detail: "The report's results do not form a valid ledger: \(failure.error)", mutationIDs: [failure.mutationID]
            )
        }

        let recomputed = IntegrityChecker.check(
            plan: plan, ledger: ledger, baselinePassed: report.baseline.passed, interruptedBy: report.interruption
        )
        let differences = integrityDifferences(stored: report.integrity, recomputed: recomputed)
        if differences.isEmpty {
            return ReverificationCheck(
                name: "integrity.recompute", status: .pass,
                detail: "Recomputed integrity equals the stored integrity (\(recomputed.violations.count) violation(s))."
            )
        }
        return ReverificationCheck(
            name: "integrity.recompute", status: .fail,
            detail: "Stored integrity differs from the recomputed one: " + differences.joined(separator: "; ") + "."
        )
    }

    private struct LedgerFailure: Error {
        let error: ResultLedger<MutationResult>.InsertError
        let mutationID: String
    }

    /// The one place a report's stored results become a ledger; a duplicate
    /// result is a contradiction wherever it is found.
    private static func buildLedger(_ report: RunReport) -> Result<ResultLedger<MutationResult>, LedgerFailure> {
        var ledger = ResultLedger<MutationResult>()
        for result in report.results {
            do {
                try ledger.insert(result)
            } catch let error as ResultLedger<MutationResult>.InsertError {
                return .failure(LedgerFailure(error: error, mutationID: result.id.rawValue))
            } catch {
                preconditionFailure("ResultLedger.insert throws only InsertError")
            }
        }
        return .success(ledger)
    }

    private static func integrityDifferences(stored: IntegrityReport, recomputed: IntegrityReport) -> [String] {
        var differences: [String] = []
        func compare(_ name: String, _ lhs: Int, _ rhs: Int) {
            if lhs != rhs { differences.append("\(name) stored \(lhs), recomputed \(rhs)") }
        }
        compare("discovered", stored.discovered, recomputed.discovered)
        compare("planned", stored.planned, recomputed.planned)
        compare("sourceApplied", stored.sourceApplied, recomputed.sourceApplied)
        compare("buildObserved", stored.buildObserved, recomputed.buildObserved)
        compare("buildFailures", stored.buildFailures, recomputed.buildFailures)
        compare("executed", stored.executed, recomputed.executed)
        compare("classified", stored.classified, recomputed.classified)
        compare("reported", stored.reported, recomputed.reported)
        compare("explicitlySkipped", stored.explicitlySkipped, recomputed.explicitlySkipped)
        if stored.skippedByReason != recomputed.skippedByReason {
            differences.append("skippedByReason differs")
        }
        // A baseline violation's detail quotes the run's own diagnosis (the failing tests), which the
        // recompute cannot know; the kind is what the report must agree on.
        func comparable(_ violations: [IntegrityViolation]) -> [IntegrityViolation] {
            violations.map { $0.kind == .baselineMismatch ? IntegrityViolation(kind: .baselineMismatch, detail: "") : $0 }
        }
        let (storedViolations, recomputedViolations) = (comparable(stored.violations), comparable(recomputed.violations))
        if Set(storedViolations) != Set(recomputedViolations) || storedViolations.count != recomputedViolations.count {
            differences.append("violations stored \(stored.violations.count), recomputed \(recomputed.violations.count)")
        }
        return differences
    }

    private static func scoreCheck(_ report: RunReport) -> ReverificationCheck {
        let recomputed = MutationScore.tally(report.results.map(\.outcome))
        switch (report.score, report.integrity.passed) {
        case let (stored?, true):
            if stored == recomputed {
                return ReverificationCheck(
                    name: "score.recompute", status: .pass,
                    detail: """
                    Stored score equals MutationScore.tally over the stored outcomes (\(recomputed.killed) killed, \
                    \(recomputed.survived) survived, \(recomputed.noCoverage) no coverage).
                    """
                )
            }
            return ReverificationCheck(
                name: "score.recompute", status: .fail,
                detail: """
                Stored score (\(stored.killed) killed, \(stored.survived) survived, \(stored.noCoverage) no coverage) \
                differs from the recomputed one (\(recomputed.killed), \(recomputed.survived), \(recomputed.noCoverage)).
                """
            )
        case (_?, false):
            return ReverificationCheck(
                name: "score.recompute", status: .fail,
                detail: "The report states a score although its integrity did not pass; a score may only exist when integrity passed."
            )
        case (nil, false):
            return ReverificationCheck(
                name: "score.recompute", status: .pass,
                detail: "No score is stored and the stored integrity did not pass, so withholding the score is expected."
            )
        case (nil, true):
            return ReverificationCheck(
                name: "score.recompute", status: .notVerifiable,
                detail: "The report stores no score although its integrity passed; there is nothing to compare."
            )
        }
    }
}

// MARK: - Per-result checks

extension ReportReverifier {
    private static func resultChecks(report: RunReport, plan: MutationPlan?) -> [ReverificationCheck] {
        let planDigests: [MutationID: String]? = plan.map { plan in
            Dictionary(plan.mutations.map { ($0.id, PlannedMutationRef.pointDigest(for: $0)) }, uniquingKeysWith: { first, _ in first })
        }

        var findings: [Finding] = []
        for result in report.results {
            findings += identityFindings(result, report: report, planDigests: planDigests)
            findings += provenanceFindings(result)
            findings += sourceApplicationFindings(result)
            findings += activationFindings(result)
            findings += buildProductFindings(result, baselineHash: report.baseline.buildProductHash)
            findings += sourceDiffFindings(result)
            findings += confirmationFindings(result)
            findings += killEvidenceFindings(result)
        }
        return aggregate(findings)
    }

    private static func identityFindings(
        _ result: MutationResult, report: RunReport, planDigests: [MutationID: String]?
    ) -> [Finding] {
        let id = result.id.rawValue
        let name = "result.identity"
        if result.point.recomputedID(under: .current) != result.point.id {
            return [Finding(name: name, status: .fail, mutationID: id, reason: "its ID does not recompute from its own components")]
        }
        if result.mutationRef.mutationID != result.point.id {
            return [Finding(name: name, status: .fail, mutationID: id, reason: "its mutationRef names a different mutation")]
        }
        if result.mutationRef.pointDigest != PlannedMutationRef.pointDigest(for: result.point) {
            return [Finding(
                name: name, status: .fail, mutationID: id,
                reason: "its point content does not match the digest in its mutationRef"
            )]
        }
        if let planDigests {
            guard let planned = planDigests[result.id] else {
                return [Finding(name: name, status: .fail, mutationID: id, reason: "it is not in the supplied plan")]
            }
            if planned != PlannedMutationRef.pointDigest(for: result.point) {
                return [Finding(
                    name: name, status: .fail, mutationID: id,
                    reason: "its point differs from the plan's point with the same ID"
                )]
            }
        }
        if result.mutationRef.planID != report.planID {
            return [Finding(
                name: name, status: .notVerifiable, mutationID: id,
                reason: "its mutationRef carries a different plan identity (a report written before per-result identity was recorded)"
            )]
        }
        if let admissible = report.resultWorkUnitIDs {
            if !admissible.contains(result.mutationRef.workUnitID) {
                return [Finding(
                    name: name, status: .fail, mutationID: id,
                    reason: "its mutationRef names work unit \(result.mutationRef.workUnitID), which the report does not record"
                )]
            }
        } else {
            return [Finding(
                name: name, status: .notVerifiable, mutationID: id,
                reason: "the report records no admissible work units (written before they were recorded)"
            )]
        }
        return [Finding(name: name, status: .pass, mutationID: id, reason: "")]
    }

    private static func provenanceFindings(_ result: MutationResult) -> [Finding] {
        let id = result.id.rawValue
        let name = "result.provenance"
        let current = MutationVerdictVerifier.currentVersion
        if result.verificationVersion != current {
            switch result.origin {
            case .fresh:
                return [Finding(
                    name: name, status: .notVerifiable, mutationID: id,
                    reason: """
                    verified under verifier version \(result.verificationVersion), current is \(current); \
                    a report cannot be re-judged without its observations
                    """
                )]
            case .checkpoint, .crossRunCache:
                return [Finding(
                    name: name, status: .fail, mutationID: id,
                    reason: """
                    reused (\(result.origin.rawValue)) from verifier version \(result.verificationVersion), \
                    current is \(current); such a result is not reusable
                    """
                )]
            }
        }
        if result.origin == .crossRunCache,
           !(result.outcome.isCacheableResult && result.evidence?.provesSourceApplication == true) {
            return [Finding(
                name: name, status: .fail, mutationID: id,
                reason: "a cache-reused result whose outcome or evidence is not reusable"
            )]
        }
        return [Finding(name: name, status: .pass, mutationID: id, reason: "")]
    }

    /// Outcomes the verifier reaches only after a source edit was proven, and
    /// therefore always stores real application evidence for.
    public static func requiresSourceApplication(_ outcome: MutationOutcome) -> Bool {
        switch outcome {
        case .killedByAssertion, .killedByCrash, .verifiedTimeout, .survived, .noCoverage, .unviable, .timedOut, .flaky, .notMaterialized:
            true
        case .notApplied, .baselineMismatch, .infrastructureFailure, .skipped:
            false
        }
    }

    private static func sourceApplicationFindings(_ result: MutationResult) -> [Finding] {
        guard requiresSourceApplication(result.outcome) else { return [] }
        let id = result.id.rawValue
        let name = "evidence.sourceApplication"
        guard let evidence = result.evidence else {
            return [Finding(name: name, status: .fail, mutationID: id, reason: "\(result.outcome.rawValue) with no evidence recorded")]
        }
        guard evidence.provesSourceApplication else {
            return [Finding(
                name: name, status: .fail, mutationID: id,
                reason: "\(result.outcome.rawValue) but the before/after hashes and diff do not prove an edit"
            )]
        }
        guard evidence.sourceBeforeHash == result.point.sourceFileHash else {
            return [Finding(
                name: name, status: .fail, mutationID: id,
                reason: "the edited file's before-hash is not the file hash the plan anchored to"
            )]
        }
        return [Finding(name: name, status: .pass, mutationID: id, reason: "")]
    }

    private static func activationFindings(_ result: MutationResult) -> [Finding] {
        switch result.outcome {
        case .killedByAssertion, .killedByCrash, .survived:
            break
        default:
            return []
        }
        let id = result.id.rawValue
        let name = "evidence.activation"
        switch result.evidence?.applicationEvidence {
        case let .isolated(activation)?:
            if activation.provesActivation {
                return [Finding(name: name, status: .pass, mutationID: id, reason: "")]
            }
            return [Finding(
                name: name, status: .fail, mutationID: id,
                reason: "\(result.outcome.rawValue) without proven build-product activation"
            )]
        case .schemata?:
            return [Finding(
                name: name, status: .notVerifiable, mutationID: id,
                reason: "schemata activation chain needs the run's raw observations, which a report does not store"
            )]
        case nil:
            return [Finding(
                name: name, status: .fail, mutationID: id,
                reason: "\(result.outcome.rawValue) with no activation evidence recorded"
            )]
        }
    }

    private static func confirmationFindings(_ result: MutationResult) -> [Finding] {
        let id = result.id.rawValue
        switch result.outcome {
        case .killedByAssertion:
            return [assertionConfirmationFinding(result, id: id)]
        case .killedByCrash:
            let name = "evidence.crashConfirmation"
            guard let confirmation = result.evidence?.crashConfirmation else {
                return [Finding(
                    name: name, status: .notVerifiable, mutationID: id,
                    reason: "no crash confirmation recorded (the run may not have required one)"
                )]
            }
            guard confirmation.crashedAgain else {
                return [Finding(
                    name: name, status: .fail, mutationID: id,
                    reason: "killedByCrash but its confirmation did not crash again"
                )]
            }
            return [Finding(name: name, status: .pass, mutationID: id, reason: "")]
        case .verifiedTimeout:
            let name = "evidence.timeoutConfirmation"
            guard let confirmation = result.evidence?.timeoutConfirmation, confirmation.timedOutAgain else {
                return [Finding(
                    name: name, status: .fail, mutationID: id,
                    reason: "verifiedTimeout without a recorded confirmation that timed out again"
                )]
            }
            guard let basis = result.evidence?.confirmationChain
                .last(where: { $0.kind == "timeout" && $0.outcomeAfter == .verifiedTimeout })?.timeoutBasis
            else {
                // A verifier that records the basis always writes it, so its absence at the current version is
                // a stripped record; only a result judged before the basis existed is merely not verifiable.
                let stripped = result.verificationVersion == MutationVerdictVerifier.currentVersion
                return [Finding(
                    name: name, status: stripped ? .fail : .notVerifiable, mutationID: id,
                    reason: "verifiedTimeout whose report records no origin and limit for the primary and confirming runs"
                )]
            }
            if let mismatch = basis.mismatch {
                return [Finding(
                    name: name, status: .fail, mutationID: id,
                    reason: "verifiedTimeout although \(mismatch)"
                )]
            }
            return [Finding(name: name, status: .pass, mutationID: id, reason: "")]
        default:
            return []
        }
    }

    private static func assertionConfirmationFinding(_ result: MutationResult, id: String) -> Finding {
        let name = "evidence.assertionConfirmation"
        guard let confirmation = result.evidence?.assertionKillConfirmation else {
            return Finding(
                name: name, status: .notVerifiable, mutationID: id,
                reason: "no confirmation recorded; this kill is not shown to have been independently confirmed"
            )
        }
        guard confirmation.disposition.isConfirmed else {
            return Finding(
                name: name, status: .fail, mutationID: id,
                reason: "killedByAssertion although its confirmation is \(confirmation.disposition.rawValue)"
            )
        }
        guard
            confirmation.confirmingStatus == "failed",
            let primary = confirmation.primaryFailingTests,
            let confirming = confirmation.confirmingFailingTests,
            Set(primary) == Set(confirming)
        else {
            return Finding(
                name: name, status: .fail, mutationID: id,
                reason: "marked confirmed but the recorded failing-test sets do not support it"
            )
        }
        guard let control = confirmation.control else {
            // A kill judged by the current verifier is confirmed only with a
            // baseline control; a record without one is stripped. One judged
            // before controls existed is reported as not verifiable, never as
            // controlled.
            if result.verificationVersion == MutationVerdictVerifier.currentVersion {
                return Finding(
                    name: name, status: .fail, mutationID: id,
                    reason: "marked confirmed under the current rules but no baseline control is recorded"
                )
            }
            return Finding(
                name: name, status: .notVerifiable, mutationID: id,
                reason: """
                no baseline control recorded (a kill verified before controls existed); the unmutated build is not \
                shown to pass these tests
                """
            )
        }
        guard control.status == .passedOnBaseline else {
            return Finding(
                name: name, status: .fail, mutationID: id,
                reason: "marked confirmed but its baseline control is \(control.status.rawValue)"
            )
        }
        return Finding(name: name, status: .pass, mutationID: id, reason: "")
    }

    /// Folds per-mutation findings into one check per (name, status), so a
    /// report with thousands of results yields a short, readable list.
    static func aggregate(_ findings: [Finding]) -> [ReverificationCheck] {
        var order: [String] = []
        var grouped: [String: [Finding]] = [:]
        for finding in findings {
            if grouped[finding.name] == nil { order.append(finding.name) }
            grouped[finding.name, default: []].append(finding)
        }

        var checks: [ReverificationCheck] = []
        for name in order {
            let group = grouped[name] ?? []
            for status in [ReverificationCheck.Status.fail, .notVerifiable, .pass] {
                let matching = group.filter { $0.status == status }
                guard !matching.isEmpty else { continue }
                checks.append(ReverificationCheck(
                    name: name, status: status,
                    detail: summary(matching, status: status),
                    mutationIDs: status == .pass ? [] : matching.map(\.mutationID).sorted()
                ))
            }
        }
        return checks
    }

    private static func summary(_ findings: [Finding], status: ReverificationCheck.Status) -> String {
        guard status != .pass else { return "\(findings.count) result(s) consistent." }
        var reasons: [String] = []
        for finding in findings where !reasons.contains(finding.reason) {
            reasons.append(finding.reason)
        }
        let shown = reasons.prefix(3).joined(separator: "; ")
        let more = reasons.count > 3 ? "; and \(reasons.count - 3) other reason(s)" : ""
        return "\(findings.count) result(s): \(shown)\(more)."
    }
}
