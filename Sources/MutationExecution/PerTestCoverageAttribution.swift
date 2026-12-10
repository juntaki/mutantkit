import MutationModel

/// The per-test coverage pass's shared machinery: the loop that turns one
/// isolated run per test into a reverse index, and the reporting of what that
/// loop could not prove.
///
/// Shared rather than written once per adapter because the policy here — how
/// many times a test is retried before it is given up on, and what happens to
/// a test that is given up on — is a correctness decision, not an adapter
/// detail. `XcodeBuildAdapter` and `SwiftPackageMacOSAdapter` differ only in
/// how one test is run and how its coverage is read; everything either of
/// them does with the result is identical, and two copies of it is exactly
/// how the two adapters would drift into disagreeing about what a partial
/// map means.
public enum PerTestCoverageAttribution {
    /// Runs `attempt` for each test in turn and inverts what it reports into
    /// `file -> line -> tests`. A test `attempt` cannot measure, after
    /// `attempts` tries, lands in `PerTestCoverageMap.unattributedTests`
    /// rather than invalidating every other test's measurement — see that
    /// type's own doc comment for why carrying it is what makes the result
    /// safe, and why dropping it silently would not be.
    ///
    /// `attempts` is 2, not 1, because the failures actually observed in the
    /// field are transient infrastructure ones — the first real-world
    /// instance was an `.xcresult` written without its `database.sqlite3`, at
    /// test 575 of 647 — while a genuinely order-dependent test fails the
    /// retry exactly as deterministically as the first attempt. The retry
    /// therefore only ever costs time for the failure class it cannot fix.
    ///
    /// `nil` when nothing at all could be attributed, which every caller
    /// already treats as "no per-test coverage": every mutant runs the full
    /// configured test list, the safe, unrestricted default.
    ///
    /// - Parameter attempt: runs one test in isolation with coverage enabled
    ///   and returns the lines it executed, or `nil` if that could not be
    ///   established. Called with the 1-based attempt number so a retry can
    ///   avoid reusing the failed attempt's own scratch paths — reading a
    ///   retry back out of the half-written state being retried past is
    ///   precisely the failure this retry exists to get past.
    public static func attribute(
        tests: [TestIdentifier],
        source: String,
        attempts: Int = 2,
        progress: MutationModel.ProgressReporter? = nil,
        scopeRestricted: Bool = false,
        attempt: (TestIdentifier, Int) async -> CoverageMap?
    ) async -> PerTestCoverageMap? {
        var coveringTests: [String: [Int: Set<TestIdentifier>]] = [:]
        var unattributedTests: Set<TestIdentifier> = []
        var mappedLines: [String: Set<Int>] = [:]

        for test in tests {
            let measured = await measureWithRetries(test, attempts: attempts, attempt: attempt)
            // A cancelled run (the user's signal) is not a failed measurement to move on from.
            if Task.isCancelled { return nil }
            if let measured {
                for (file, lines) in measured.mappedLines { mappedLines[file, default: []].formUnion(lines) }
                for (file, lines) in measured.executedLines {
                    // Kept even when empty, so `aggregate()` can say "never reached" for the file.
                    if lines.isEmpty { coveringTests[file, default: [:]] = coveringTests[file] ?? [:] }
                    for line in lines {
                        coveringTests[file, default: [:]][line, default: []].insert(test)
                    }
                }
            } else {
                unattributedTests.insert(test)
            }
            // Awaited in the loop body rather than deferred into a detached
            // task: this is the only signal a human has that an hour-plus
            // pass is progressing at all, so it has to arrive in order, as
            // each test finishes — not whenever a scheduler gets to it.
            await progress?.recordCompletion()
        }

        guard hasAttribution(coveringTests, mappedLines: mappedLines, scopeRestricted: scopeRestricted) else { return nil }
        return PerTestCoverageMap(
            coveringTests: coveringTests, source: source, unattributedTests: unattributedTests, mappedLines: mappedLines
        )
    }

    /// `test`'s measurement, tried up to `attempts` times; no further try once the run is cancelled.
    private static func measureWithRetries(
        _ test: TestIdentifier, attempts: Int, attempt: (TestIdentifier, Int) async -> CoverageMap?
    ) async -> CoverageMap? {
        for attemptNumber in 1 ... attempts where !Task.isCancelled {
            if let measured = await attempt(test, attemptNumber) { return measured }
        }
        return nil
    }

    /// Whether a pass attributed anything. Normally that means some test reached some line. When the
    /// measurement is restricted to the files of one run (`scopeRestricted`), reaching none of them is an
    /// answer: the export still maps their lines, so a pass with a mapped line and no test reaching one
    /// states that the files are never reached.
    private static func hasAttribution(
        _ coveringTests: [String: [Int: Set<TestIdentifier>]], mappedLines: [String: Set<Int>], scopeRestricted: Bool
    ) -> Bool {
        if coveringTests.values.contains(where: { !$0.isEmpty }) { return true }
        return scopeRestricted && !coveringTests.isEmpty && mappedLines.values.contains(where: { !$0.isEmpty })
    }

    /// The attribution of `tests` for a run that mutates only `scope`, measured in two stages that
    /// answer what measuring every test alone would, for those files (a line a suite reaches that no
    /// test of it reaches alone keeps the suite's credit, and a test that reaches a line only alone,
    /// in a suite no stage-one run reached it in, is not seen).
    ///
    /// Stage one measures whole suites (`measure(tests, .suite)`: every test credited with its
    /// suite's lines). A suite that executed no line of a scope file has no test that did, so its
    /// tests need no run of their own. Stage two measures one by one (`measure(_, .test)`) only the
    /// tests of the suites that did reach one, and a test stage two cannot prove is unattributed,
    /// as in a pass over every test. A suite stage one could not measure has unattributed tests,
    /// which count as reaching a scope file, so it is measured test by test as well.
    ///
    /// - Parameters:
    ///   - suiteKey: the suite stage one measures `test` as part of, or `nil` for a test measured alone
    ///     in stage one (it has nothing left to refine).
    ///   - measure: one pass over the given tests at the given granularity; `nil` for no attribution.
    /// - Returns: `nil` when stage one attributes nothing, which every caller treats as no
    ///   per-test coverage. Otherwise a map answering only for `scope`.
    public static func attributeScoped(
        tests: [TestIdentifier],
        scope: Set<String>,
        suiteKey: (TestIdentifier) -> String?,
        measure: ([TestIdentifier], CoverageGranularity) async -> PerTestCoverageMap?
    ) async -> PerTestCoverageMap? {
        guard let coarse = await measure(tests, .suite), !Task.isCancelled else { return nil }
        let refined = coarse.testsCovering(anyOf: scope).filter { suiteKey($0) != nil }
        guard !refined.isEmpty else { return coarse.restricted(to: scope) }
        let detail = await measure(tests.filter(refined.contains), .test)
        if Task.isCancelled { return nil }
        return coarse.refined(replacing: refined, suiteKey: suiteKey, with: detail).restricted(to: scope)
    }

    /// `attribute`, with up to `workers` tests being measured at once.
    ///
    /// The policy is `attribute`'s, unchanged: each test gets `attempts` tries and one that cannot be
    /// measured is carried as unattributed. What this adds is only scheduling, so the result is the
    /// same map whatever the interleaving (the merge is order-independent).
    ///
    /// Tests are scheduled by `groupKey`: every test of a group runs one after another on the same
    /// slot, so a group that shares one measurement (a suite measured once for all its tests) is never
    /// measured twice at the same time.
    ///
    /// The first group runs alone on slot 0 before anything else. The first measurement is the one
    /// that builds what every later one reuses, so only after it can the other slots be set up.
    /// `prepareSlot` is then called once per slot `1..<workers`, with nothing else running, and
    /// answers whether that slot can take part; a slot it declines is simply not used, and when none
    /// is available the rest runs on slot 0 alone, exactly as `attribute` would.
    public static func attributeConcurrently(
        tests: [TestIdentifier],
        source: String,
        attempts: Int = 2,
        workers: Int,
        progress: MutationModel.ProgressReporter? = nil,
        scopeRestricted: Bool = false,
        baselineTestDurations: [String: Double]? = nil,
        groupKey: @Sendable (TestIdentifier) -> String,
        prepareSlot: @Sendable (Int) async -> Bool,
        attempt: @Sendable @escaping (TestIdentifier, Int, Int) async -> CoverageMap?
    ) async -> PerTestCoverageMap? {
        let groups = dispatchOrder(grouped(tests, by: groupKey), baselineTestDurations: baselineTestDurations)

        let measure: @Sendable ([TestIdentifier], Int) async -> [(TestIdentifier, CoverageMap?)] = { group, slot in
            var results: [(TestIdentifier, CoverageMap?)] = []
            for test in group {
                var measured: CoverageMap?
                for attemptNumber in 1 ... attempts {
                    if Task.isCancelled { return results }
                    measured = await attempt(test, attemptNumber, slot)
                    if measured != nil { break }
                }
                results.append((test, measured))
                await progress?.recordCompletion()
            }
            return results
        }

        var results: [(TestIdentifier, CoverageMap?)] = []
        if let first = groups.first {
            results += await measure(first, 0)
        }
        let rest = Array(groups.dropFirst())
        var slots = [0]
        if workers > 1, !rest.isEmpty {
            for slot in 1 ..< workers where await prepareSlot(slot) { slots.append(slot) }
        }

        if slots.count == 1 {
            for group in rest { results += await measure(group, 0) }
        } else {
            let queue = GroupQueue(count: rest.count)
            await withTaskGroup(of: [(TestIdentifier, CoverageMap?)].self) { taskGroup in
                for slot in slots {
                    taskGroup.addTask {
                        var local: [(TestIdentifier, CoverageMap?)] = []
                        while let index = await queue.next() {
                            local += await measure(rest[index], slot)
                        }
                        return local
                    }
                }
                for await local in taskGroup { results += local }
            }
        }

        return merge(results, source: source, scopeRestricted: scopeRestricted)
    }

    /// The order groups are handed to the workers: longest first, so the last groups to start are the short
    /// ones and the workers finish together (alphabetical order left the longest suites for the end, and
    /// 23% of the worker time idle). A group's length is its tests' baseline durations (the wall-share
    /// durations of `XUnitParser.Report.testDurations`; a test without one adds nothing); a group none of
    /// whose tests has one cannot be ranked and goes after every ranked group, in its given order, as do
    /// ties. The group measured first runs alone and builds what every later one reuses, so it is the
    /// shortest ranked group, not the longest. Order only: the merged map is order-independent.
    static func dispatchOrder(_ groups: [[TestIdentifier]], baselineTestDurations: [String: Double]?) -> [[TestIdentifier]] {
        guard let durations = baselineTestDurations, groups.count > 1 else { return groups }
        let index = BaselineDurationIndex(durations)
        let seconds: [Double?] = groups.map { group in
            let known = group.compactMap { index.seconds(of: $0) }
            // A group that took no measurable time (skipped tests) says nothing about its length, and must not
            // be the one measured first: it may never build what the other slots wait for.
            let total = known.reduce(0, +)
            return total.isFinite && total > 0 ? total : nil
        }
        let ranked = groups.indices.filter { seconds[$0] != nil }
        guard let warmUp = ranked.min(by: { (seconds[$0] ?? 0, $0) < (seconds[$1] ?? 0, $1) }) else { return groups }
        let longestFirst = ranked.filter { $0 != warmUp }.sorted { (seconds[$1] ?? 0, $0) < (seconds[$0] ?? 0, $1) }
        let unranked = groups.indices.filter { seconds[$0] == nil }
        return ([warmUp] + longestFirst + unranked).map { groups[$0] }
    }

    /// `tests` split into groups by `key`, in order of first appearance.
    private static func grouped(_ tests: [TestIdentifier], by key: (TestIdentifier) -> String) -> [[TestIdentifier]] {
        var groups: [[TestIdentifier]] = []
        var index: [String: Int] = [:]
        for test in tests {
            let groupKey = key(test)
            if let existing = index[groupKey] {
                groups[existing].append(test)
            } else {
                index[groupKey] = groups.count
                groups.append([test])
            }
        }
        return groups
    }

    /// Inverts what each test's measurement reported into `file -> line -> tests`, carrying a test
    /// that could not be measured as unattributed. Order-independent.
    private static func merge(
        _ results: [(TestIdentifier, CoverageMap?)], source: String, scopeRestricted: Bool
    ) -> PerTestCoverageMap? {
        // A cancelled pass has measured only part of the suite: no map, never a partial one.
        guard !Task.isCancelled else { return nil }
        var coveringTests: [String: [Int: Set<TestIdentifier>]] = [:]
        var unattributedTests: Set<TestIdentifier> = []
        var mappedLines: [String: Set<Int>] = [:]
        for (test, measured) in results {
            guard let measured else {
                unattributedTests.insert(test)
                continue
            }
            for (file, lines) in measured.mappedLines { mappedLines[file, default: []].formUnion(lines) }
            for (file, lines) in measured.executedLines {
                // Kept even when empty, so `aggregate()` can say "never reached" for the file.
                if lines.isEmpty { coveringTests[file, default: [:]] = coveringTests[file] ?? [:] }
                for line in lines {
                    coveringTests[file, default: [:]][line, default: []].insert(test)
                }
            }
        }

        guard hasAttribution(coveringTests, mappedLines: mappedLines, scopeRestricted: scopeRestricted) else { return nil }
        return PerTestCoverageMap(
            coveringTests: coveringTests, source: source, unattributedTests: unattributedTests, mappedLines: mappedLines
        )
    }

    /// Hands out group indices, each exactly once, to whichever slot asks next.
    private actor GroupQueue {
        private var cursor = 0
        private let count: Int

        init(count: Int) { self.count = count }

        func next() -> Int? {
            guard cursor < count else { return nil }
            defer { cursor += 1 }
            return cursor
        }
    }

    /// Reports a pass that finished without being able to prove every test,
    /// to stderr (for a human watching the run live) and to
    /// `RunReport.operationalIssues` (for a reader of `report.json`
    /// afterward) — the same two places every other best-effort fact in this
    /// tool is recorded, and for the same reason: the run's score does not
    /// depend on it, but it must not silently vanish.
    ///
    /// Worth reporting rather than passing over in silence, because the
    /// alternative was measured in the field. The pass is the single most
    /// expensive thing a baseline does (~100 minutes on a real 647-test iOS
    /// project), the run still charges for it in
    /// `BaselineRecord.profilingDurationSeconds`, and the all-or-nothing
    /// predecessor said nothing at all when one unprovable test made it throw
    /// the entire measurement away. That silence is exactly how that project
    /// came to pay the full pass on two consecutive runs while every mutant
    /// still ran the whole suite and nothing was ever cached — a fact its
    /// owner could only discover by watching `-only-testing:` invocations go
    /// by in `ps`.
    ///
    /// A complete pass reports nothing: this is a degradation notice, not a
    /// progress line.
    public static func report(_ coverage: PerTestCoverageMap, to log: OperationalIssueLog?) async {
        guard !coverage.isComplete else { return }
        let named = coverage.unattributedTests.map(\.onlyTestingArgument).sorted()
        let diagnosis = """
        Per-test coverage attribution is incomplete: \(named.count) test(s) could not be proven in isolation, so \
        nothing is known about what they cover. Every mutant's test selection includes those tests, and no mutant \
        is classified noCoverage from this map, so score and integrity are unaffected — the run is only slower \
        than a complete attribution would have made it. Unproven: \
        \(named.prefix(unprovenTestsNamed).joined(separator: ", "))\
        \(named.count > unprovenTestsNamed ? " (+\(named.count - unprovenTestsNamed) more)" : "").
        """
        StderrDiagnostics.warning("\(diagnosis)")
        await log?.append(
            OperationalIssue(severity: .warning, kind: .perTestCoverageIncomplete, mutationID: nil, diagnosis: diagnosis)
        )
    }

    /// How many unproven tests the diagnosis names before summarising the
    /// rest as a count. Enough to act on (a cluster in one suite is visible
    /// immediately) without turning a systemic failure — where hundreds of
    /// tests are unproven — into a report field megabytes long.
    private static let unprovenTestsNamed = 10
}
