/// How the test run behind one observation was executed: which tests it was
/// allowed to run, and whether the failure it reported was attributed to this
/// mutant by running it alone or by a shared batch invocation.
///
/// Raw runner observation, recorded from facts the runner already holds. It
/// decides nothing by itself: `AssertionKillAttribution.evaluate` is the one
/// judge of what it means for a kill, and the verifier is the only caller that
/// turns the result into evidence.
public struct TestExecutionRecord: Codable, Sendable, Hashable {
    /// Whether this run's failure was observed with only this mutant under
    /// test, or inside an invocation shared with other mutants and attributed
    /// to this one by the batch's per-configuration result.
    public enum Attribution: String, Codable, Sendable, Hashable {
        case standalone
        case batch
    }

    /// How far the run was narrowed.
    public enum Selection: String, Codable, Sendable, Hashable {
        /// The run executed the full configured test list.
        case wholeSuite
        /// The run was narrowed to `selectedTests`.
        case restricted
    }

    public let attribution: Attribution
    public let selection: Selection
    /// `-only-testing:`-style identifiers the run was narrowed to. Empty unless
    /// `selection == .restricted`.
    public let selectedTests: [String]

    public init(attribution: Attribution, selection: Selection, selectedTests: [String] = []) {
        self.attribution = attribution
        self.selection = selection
        self.selectedTests = selectedTests
    }

    /// A record from a runner's own optional selection: `nil` or empty means
    /// the full configured list ran (the same reading every runner already
    /// applies when it hands the selection to an adapter).
    public init(attribution: Attribution, selectedTests: [String]?) {
        if let selectedTests, !selectedTests.isEmpty {
            self.init(attribution: attribution, selection: .restricted, selectedTests: selectedTests.sorted())
        } else {
            self.init(attribution: attribution, selection: .wholeSuite)
        }
    }
}

/// What the verifier established about the tests that credited a
/// `killedByAssertion`: were they inside the selection the mutant was run
/// against, were they named at all, and how was the failure attributed.
///
/// Authored by `MutationVerdictVerifier` from the recorded observation, never
/// by the runner. `nil` on a result means only "no attribution was recorded"
/// (older report, cache or checkpoint entry); it is never evidence that the
/// kill was inside its selection, and nothing may read it as such.
public struct AssertionKillAttribution: Codable, Sendable, Hashable {
    public enum Disposition: String, Codable, Sendable, Hashable {
        /// Run narrowed to a selection, and every named failing test lies in it.
        case withinSelection
        /// The full configured list ran, so any failing test is in scope.
        case wholeSuiteRan
        /// The run reported no per-test breakdown. The kill stands on the
        /// run's status alone; this case exists to make that visible.
        case failingTestsUnnamed
        /// At least one failing test is not in the selection the run was
        /// narrowed to. The kill is not credited.
        case outsideSelection
        /// The observation carried no execution record. The kill is not
        /// credited: an unknown selection is never assumed to be fine.
        case executionNotRecorded

        /// Whether a kill with this disposition may stand.
        public var admitsKill: Bool {
            switch self {
            case .withinSelection, .wholeSuiteRan, .failingTestsUnnamed: true
            case .outsideSelection, .executionNotRecorded: false
            }
        }
    }

    public let disposition: Disposition
    /// `nil` only when the execution was not recorded.
    public let attribution: TestExecutionRecord.Attribution?
    /// Size of the selection the run was narrowed to; `nil` for a whole-suite
    /// run or an unrecorded execution.
    public let selectedTestCount: Int?
    /// The deciding run's full failing-test list; `nil` when it reported none.
    public let failingTests: [String]?
    /// The failing tests that matched nothing in the selection.
    public let unmatchedFailingTests: [String]

    public init(
        disposition: Disposition,
        attribution: TestExecutionRecord.Attribution?,
        selectedTestCount: Int?,
        failingTests: [String]?,
        unmatchedFailingTests: [String] = []
    ) {
        self.disposition = disposition
        self.attribution = attribution
        self.selectedTestCount = selectedTestCount
        self.failingTests = failingTests
        self.unmatchedFailingTests = unmatchedFailingTests
    }

    /// The single rule. `failingTests` is the deciding run's own list (`nil`
    /// when the run reported no per-test breakdown); an empty list is treated
    /// the same way, never as "no failing test is outside the selection".
    public static func evaluate(execution: TestExecutionRecord?, failingTests: [String]?) -> AssertionKillAttribution {
        guard let execution else {
            return AssertionKillAttribution(
                disposition: .executionNotRecorded, attribution: nil, selectedTestCount: nil, failingTests: failingTests
            )
        }
        let (disposition, unmatched) = judge(execution, failingTests: failingTests)
        return AssertionKillAttribution(
            disposition: disposition, attribution: execution.attribution,
            selectedTestCount: execution.selection == .restricted ? execution.selectedTests.count : nil,
            failingTests: failingTests, unmatchedFailingTests: unmatched
        )
    }

    private static func judge(_ execution: TestExecutionRecord, failingTests: [String]?) -> (Disposition, [String]) {
        if execution.selection == .restricted, execution.selectedTests.isEmpty {
            return (.outsideSelection, [])
        }
        guard let failingTests, !failingTests.isEmpty else { return (.failingTestsUnnamed, []) }
        guard execution.selection == .restricted else { return (.wholeSuiteRan, []) }
        let selected = execution.selectedTests.map(TestIdentifier.init)
        let unmatched = failingTests.filter { !isSelected($0, by: selected) }
        return unmatched.isEmpty ? (.withinSelection, []) : (.outsideSelection, unmatched)
    }

    /// Why this record contradicts itself or the deciding run's recorded
    /// failing tests (`resultFailingTests`, the result's own test summary), or
    /// `nil` when it is coherent. Used to re-check a stored record without
    /// re-running anything; it never upgrades a record.
    public func inconsistency(resultFailingTests: [String]?) -> String? {
        let named = failingTests ?? []
        if Set(named) != Set(resultFailingTests ?? []) {
            return "its recorded failing tests differ from the result's own test summary"
        }
        if !disposition.admitsKill { return "\(disposition.rawValue): the kill is not admitted" }
        if attribution == nil { return "\(disposition.rawValue) with no attribution recorded" }
        return dispositionProblem(named: named)
    }

    private func dispositionProblem(named: [String]) -> String? {
        switch disposition {
        case .withinSelection:
            if (selectedTestCount ?? 0) == 0 { return "within a selection that has no tests" }
            if named.isEmpty { return "within selection but no failing test is named" }
            if !unmatchedFailingTests.isEmpty { return "within selection but names unmatched failing tests" }
        case .wholeSuiteRan:
            if selectedTestCount != nil { return "whole suite ran but a selection size is recorded" }
            if named.isEmpty { return "whole suite ran but no failing test is named" }
        case .failingTestsUnnamed:
            if !named.isEmpty { return "marked unnamed although failing tests are recorded" }
        case .outsideSelection, .executionNotRecorded:
            return "the kill is not admitted"
        }
        return nil
    }

    /// A deliberately loose key: the last two path components, without a
    /// module prefix on the type name or anything from the argument list on.
    /// Two tests that share it may still be different tests, so it is only for
    /// questions where over-matching is the safe direction (a failure on the
    /// unmutated build that may be the same test as the killed one). Whether a
    /// failing test is inside a selection uses `TestIdentifier` instead.
    static func testKey(_ identifier: String) -> String {
        var components = identifier.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard var last = components.popLast() else { return identifier }
        if let paren = last.firstIndex(of: "(") { last = String(last[..<paren]) }
        guard var owner = components.popLast() else { return last }
        if let dot = owner.lastIndex(of: ".") { owner = String(owner[owner.index(after: dot)...]) }
        return owner + "/" + last
    }
}

/// One confirmation round the verifier folded into a result, in the order it
/// was folded. A cascade (a batch-attributed timeout whose confirming rebuild
/// is itself a kill needing its own confirmation) leaves more than one step;
/// recording only the last would hide how the verdict was reached.
public struct ConfirmationStep: Codable, Sendable, Hashable {
    /// `kill`, `crash` or `timeout`.
    public let kind: String
    public let outcomeBefore: MutationOutcome
    public let outcomeAfter: MutationOutcome
    /// The confirming run's `TestRunStatus` raw value.
    public let confirmingStatus: String
    /// For a `timeout` step the verifier credited: the origin and limit of both runs it compared. Written
    /// only by the verifier, so a report can be re-judged without the raw artifacts.
    public let timeoutBasis: TimeoutConfirmationBasis?

    public init(
        kind: String, outcomeBefore: MutationOutcome, outcomeAfter: MutationOutcome, confirmingStatus: String,
        timeoutBasis: TimeoutConfirmationBasis? = nil
    ) {
        self.kind = kind
        self.outcomeBefore = outcomeBefore
        self.outcomeAfter = outcomeAfter
        self.confirmingStatus = confirmingStatus
        self.timeoutBasis = timeoutBasis
    }
}

/// What a verified timeout rests on: the origin and recorded limit of the primary run and of the confirming
/// run. The one comparison (`mismatch`) is shared by the verifier and by report-only reverification.
public struct TimeoutConfirmationBasis: Codable, Sendable, Hashable {
    public let primaryOrigin: TimeoutOrigin?
    public let primaryLimitSeconds: Double?
    public let confirmingOrigin: TimeoutOrigin?
    public let confirmingLimitSeconds: Double?

    public init(
        primaryOrigin: TimeoutOrigin?, primaryLimitSeconds: Double?,
        confirmingOrigin: TimeoutOrigin?, confirmingLimitSeconds: Double?
    ) {
        self.primaryOrigin = primaryOrigin
        self.primaryLimitSeconds = primaryLimitSeconds
        self.confirmingOrigin = confirmingOrigin
        self.confirmingLimitSeconds = confirmingLimitSeconds
    }

    public init(primary: TestRunResult?, confirming: TestRunResult) {
        self.init(
            primaryOrigin: primary?.timeoutOrigin, primaryLimitSeconds: primary?.timeoutLimitSeconds,
            confirmingOrigin: confirming.timeoutOrigin, confirmingLimitSeconds: confirming.timeoutLimitSeconds
        )
    }

    /// Why two timeouts cannot be compared on one basis, or `nil` when they can. Both must be observed
    /// timeouts. The confirming run must record the limit its process ran under. A `.process` primary must
    /// have timed out under that very limit: a confirmation under a different limit says nothing about
    /// whether the primary limit was enough. A `.sharedBatch` primary ran under a batch limit that belongs
    /// to no one mutant, so only the confirming run's own recorded limit is required.
    /// The origin checks are redundant for the verifier, which tests them first; they exist for reverification
    /// of a report. Keep them.
    public var mismatch: String? {
        guard primaryOrigin?.isObservedTimeout == true else { return "the primary timeout was not an observed test-process timeout" }
        guard confirmingOrigin?.isObservedTimeout == true else { return "the confirming timeout was not an observed test-process timeout" }
        return limitMismatch
    }

    /// The limit half of `mismatch`, for a confirming run of any status: a confirmation that passed under a
    /// different limit than a `.process` primary timed out under is no more comparable than one that timed out.
    /// The numbers are compared as recorded; a per-test native allowance and a whole-process wall clock of the
    /// same number are not told apart.
    public var limitMismatch: String? {
        guard let confirmingLimit = confirmingLimitSeconds, confirmingLimit > 0 else {
            return "the confirming run recorded no limit it ran under"
        }
        guard primaryOrigin == .process else { return nil }
        guard let primaryLimit = primaryLimitSeconds, primaryLimit > 0 else {
            return "the primary run recorded no limit it timed out under"
        }
        guard abs(primaryLimit - confirmingLimit) <= 0.001 else {
            return "the primary run timed out under \(primaryLimit)s and the confirmation ran under \(confirmingLimit)s"
        }
        return nil
    }
}
