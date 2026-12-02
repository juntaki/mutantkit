/// One test XCTest can be told to run alone: `-only-testing:<target>/<Class>/<method>`.
public struct TestIdentifier: Sendable, Hashable, Codable {
    /// The test target (bundle) this test belongs to, e.g. `"AppTests"`.
    public let target: String
    /// `"<Class>/<method>"`, e.g. `"AddTests/testAdd"`. Xcode enumeration
    /// leaves off the trailing `()`; SwiftPM's Swift Testing enumeration keeps it.
    public let qualifiedName: String

    public init(target: String, qualifiedName: String) {
        self.target = target
        self.qualifiedName = qualifiedName
    }

    /// The exact string `-only-testing:` accepts.
    ///
    /// The trailing `()` is required: confirmed by direct reproduction
    /// against a real Xcode/iOS-Simulator Swift Testing target —
    /// omitting it (this property's prior form) makes `xcodebuild` match
    /// **zero** tests for a Swift Testing `@Test` function, silently,
    /// with no error. XCTest tolerates the `()` either way (confirmed
    /// the same way, against a real XCTest target:
    /// `-only-testing:Target/Class/method()` and
    /// `-only-testing:Target/Class/method` both correctly select exactly
    /// one test), so appending it unconditionally is safe for both
    /// frameworks rather than needing to detect which one a given
    /// `TestIdentifier` came from.
    ///
    /// This was the root cause of a real, previously-unexplained gap:
    /// `selectCoveringTests: true` failed to narrow per-test coverage
    /// attribution for Xcode + Swift Testing schemes specifically —
    /// every one of `XcodeBuildAdapter.measurePerTestCoverage`'s
    /// per-test `-only-testing:`-filtered runs was silently selecting
    /// zero tests, so every single-test coverage measurement pass
    /// produced no coverage at all, and the whole per-test map came
    /// back empty, falling back to the safe-but-coarse "run every test"
    /// behavior. `qualifiedName` itself is left exactly as documented
    /// above (no trailing `()`) — `BatchXCTestRunBuilder`'s own
    /// `OnlyTestIdentifiers` construction reads `.qualifiedName`
    /// directly, not this property, and was not verified as part of
    /// this fix; see that type's own
    /// `resolvingTestRootPlaceholders`/`narrowed` construction if the
    /// identical Swift-Testing-matching question is ever raised for the
    /// batched-test-execution path specifically.
    ///
    /// A `qualifiedName` that already ends in `)` (SwiftPM spells a Swift
    /// Testing function with its parameter list, `method()` or
    /// `method(value:)`, in `swift test list` and in the event stream) is used
    /// as it is, not given a second `()`: `method(value:)()` names no test.
    public var onlyTestingArgument: String {
        qualifiedName.hasSuffix(")") ? "\(target)/\(qualifiedName)" : "\(target)/\(qualifiedName)()"
    }
}

/// Which individual tests exercised which lines, at baseline.
///
/// Built once, by running every test in isolation with coverage enabled
/// against the artifact already built for the baseline — see
/// `TestSelecting.measurePerTestCoverage`. A mutant then only needs the
/// handful of tests whose baseline run actually touched its line, instead of
/// the whole configured test list, which is the dominant per-mutant cost on
/// a real project: rebuilding is comparatively cheap, but re-running an
/// entire suite that mostly has nothing to do with the one line that
/// changed is not.
///
/// The map only ever narrows a mutant's test invocation, never widens or
/// substitutes it: `testsCovering` returns `nil` for anything it was not
/// able to attribute (a file it never profiled, a line profiling did not
/// reach), and every caller must treat `nil` as "run everything" — the exact
/// behaviour a coverage-blind run already has.
///
/// ## Partial attribution
///
/// A profiling pass over a real suite is a few hundred separate test runs,
/// and an individual one can fail to be *provable* — order-dependent and
/// failing alone, crashed, timed out, or its coverage export unreadable.
/// This type models that directly: such a test lands in `unattributedTests`
/// instead of invalidating every other test's successfully measured
/// attribution.
///
/// Carrying the unprovable tests is what makes a partial map safe to use at
/// all, and it is the *only* thing that does. An unattributed test's
/// coverage is unknown, so it could cover any line — which means every
/// selection has to include it. `testsCovering` therefore returns
/// `attributed(line) ∪ unattributedTests`, never the attributed set alone.
/// That selection is provably no narrower than the truth: every *attributed*
/// test's coverage was read in full, so a line none of them recorded is a
/// line none of them execute, and the only tests that could still reach it
/// are exactly the ones in `unattributedTests`.
///
/// The predecessor of this type had no such set and instead discarded the
/// entire map the moment one test could not be proven (the earlier remedy, in each
/// adapter's `measurePerTestCoverageSerial`). That was sound
/// — and was itself the fix for the genuinely unsafe shape, which was
/// confirmed live: a version that simply dropped the unprovable test's entry
/// and kept the rest, yielding a map that looks complete while silently
/// missing that test's real coverage, which turns a mutant only that test
/// would have killed into a false survivor. That shape must never come back,
/// and carrying the test rather than dropping it is what keeps it away.
///
/// What the all-or-nothing remedy cost, though, was the whole pass: measured
/// on a 647-test iOS project, two consecutive runs each paid ~100 minutes of
/// profiling, each returned `nil` over one flaky simulator run, each narrowed
/// nothing (every mutant ran all 647 tests) and each cached nothing — so the
/// next run paid it again. `unattributedTests` keeps Finding D's soundness
/// without its bet.
///
/// `Codable` so a baseline pass's attribution can be persisted across runs
/// by `CoverageProfileCache`: re-running the same source/test/toolchain
/// combination reuses the measured map instead of paying the profiling cost
/// again.
///
/// ## The on-disk form interns the test identifiers
///
/// The obvious encoding — write each `TestIdentifier` wherever it appears —
/// writes it once per *covered line*, not once per test. Measured on a real
/// 647-test iOS project: 117 files, 19,690 covered lines, **976,184
/// `(file, line, test)` entries over 642 distinct tests**, at ~80 characters
/// of identifier text each. The resulting cache entry was 106 MB, of which
/// roughly 75 MB was the same few hundred strings written back out nearly a
/// million times.
///
/// So the identifiers are written once, in `tests`, and every occurrence
/// below is an index into it — about 20x smaller on that project, for a
/// file the run reads and writes whole. The order of `tests` is sorted, so
/// two encodings of the same map are byte-identical.
///
/// A structural change like this one invalidates existing entries by failing
/// to decode, which is the safe direction and the reason no legacy reader is
/// kept here. `unattributedTests` is decoded permissively for the opposite
/// reason, and it is safe in exactly this one direction: an entry written
/// before that field existed came from the all-or-nothing era, where a
/// stored map was by construction complete, so the empty default it decodes
/// to is that entry's own true value.
public struct PerTestCoverageMap: Sendable, Hashable, Codable {
    /// Repository-relative file → 1-based line → the tests whose baseline
    /// run executed it.
    public let coveringTests: [String: [Int: Set<TestIdentifier>]]
    /// Tests whose isolated baseline run could not be proven, so nothing is
    /// known about what they cover. Empty for a complete pass.
    public let unattributedTests: Set<TestIdentifier>
    /// Where the claim came from, so a wrong one can be traced back to its source.
    public let source: String
    /// Repository-relative file → the 1-based lines the measurement has any coverage information
    /// for (see `CoverageMap.mappedLines`), whatever test ran them. A line outside this set was not
    /// measured, which says nothing about whether any test reaches it, so `testsCovering` makes no
    /// claim about it. A file absent here has no such information, and is judged as it always was.
    public let mappedLines: [String: Set<Int>]
    /// Whether this map answers only for the files of one run, from suites measured whole (see
    /// `PerTestCoverageAttribution.attributeScoped`). A suite that reached none of those files was not
    /// run test by test. A line no suite reached is therefore stated never reached (`aggregate()`),
    /// although a test that depends on what ran before it, or on nothing a whole-suite run repeats,
    /// could reach it alone: the one case this map does not measure. A line a suite reached but no test
    /// of it is credited with alone keeps the suite's own credit (`refined`), so it runs that suite's tests.
    /// A suite stage one could not measure whole is measured test by test only, so there it is the alone
    /// measurement that decides, as when every test is measured alone.
    public let isScopedFromSuites: Bool

    public init(
        coveringTests: [String: [Int: Set<TestIdentifier>]],
        source: String,
        unattributedTests: Set<TestIdentifier> = [],
        mappedLines: [String: Set<Int>] = [:],
        isScopedFromSuites: Bool = false
    ) {
        self.coveringTests = coveringTests
        self.unattributedTests = unattributedTests
        self.source = source
        self.mappedLines = mappedLines
        self.isScopedFromSuites = isScopedFromSuites
    }

    private enum CodingKeys: String, CodingKey {
        case coveringTests, source, unattributedTests, tests, mappedLines, isScopedFromSuites
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tests = try container.decode([TestIdentifier].self, forKey: .tests)
        source = try container.decode(String.self, forKey: .source)

        func resolve(_ indices: [Int]) throws -> Set<TestIdentifier> {
            try Set(indices.map { index in
                guard tests.indices.contains(index) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .coveringTests, in: container,
                        debugDescription: "test index \(index) is outside the \(tests.count)-entry table"
                    )
                }
                return tests[index]
            })
        }

        let encoded = try container.decode([String: [Int: [Int]]].self, forKey: .coveringTests)
        coveringTests = try encoded.mapValues { try $0.mapValues(resolve) }
        unattributedTests = try resolve(container.decodeIfPresent([Int].self, forKey: .unattributedTests) ?? [])
        mappedLines = try (container.decodeIfPresent([String: [Int]].self, forKey: .mappedLines) ?? [:])
            .mapValues(Set.init)
        isScopedFromSuites = try container.decodeIfPresent(Bool.self, forKey: .isScopedFromSuites) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        var everyTest = unattributedTests
        for lines in coveringTests.values {
            for tests in lines.values { everyTest.formUnion(tests) }
        }
        // Sorted, so the same map always encodes to the same bytes rather
        // than to whatever order a `Set` happened to iterate in.
        let table = everyTest.sorted {
            ($0.target, $0.qualifiedName) < ($1.target, $1.qualifiedName)
        }
        let index = Dictionary(uniqueKeysWithValues: table.enumerated().map { ($1, $0) })

        try container.encode(table, forKey: .tests)
        try container.encode(source, forKey: .source)
        try container.encode(
            coveringTests.mapValues { $0.mapValues { $0.map { index[$0]! }.sorted() } }, forKey: .coveringTests
        )
        if !unattributedTests.isEmpty {
            try container.encode(unattributedTests.map { index[$0]! }.sorted(), forKey: .unattributedTests)
        }
        if !mappedLines.isEmpty {
            try container.encode(mappedLines.mapValues { $0.sorted() }, forKey: .mappedLines)
        }
        if isScopedFromSuites { try container.encode(true, forKey: .isScopedFromSuites) }
    }

    public var isEmpty: Bool { coveringTests.isEmpty }

    /// Whether every test in the suite was successfully attributed. Only a
    /// complete map can answer "which lines did the suite never reach at
    /// all" — see `aggregate()`.
    public var isComplete: Bool { unattributedTests.isEmpty }

    /// The tests that must run for this site, or `nil` when the map has
    /// nothing to say about it.
    ///
    /// The union with `unattributedTests` is the whole safety argument for a
    /// partial map — see the type's own doc comment. Never an empty set for
    /// a complete map: a line no profiled test touched is, by construction,
    /// a line the union in `aggregate()` also never reached, which the
    /// `.noCoverage` fast path already classifies before a mutant reaches
    /// test selection.
    public func testsCovering(file: String, line: Int) -> Set<TestIdentifier>? {
        // A line nothing was measured on is not a line no test reaches. Narrowing it to the tests
        // that happen to be in the map (none, or only the unattributed ones) would let a test that
        // does reach it go unrun, and the mutant survive; the caller runs everything instead.
        if let mapped = mappedLines[file], !mapped.contains(line) { return nil }
        let attributed = coveringTests[file]?[line]
        // A scoped map names no test for a line no suite reached: the caller runs everything (the mutant is
        // noCoverage first when `aggregate()` can say so).
        if attributed == nil, isScopedFromSuites { return nil }
        guard !unattributedTests.isEmpty else { return attributed }
        return (attributed ?? []).union(unattributedTests)
    }

    /// Whether the map measured the file but has no coverage region for `line` — a line it can say
    /// nothing about, as opposed to one it saw no test reach.
    public func isUnmeasured(file: String, line: Int) -> Bool {
        guard let mapped = mappedLines[file] else { return false }
        return !mapped.contains(line)
    }

    /// The tests that ran any line in `lines` of `file`, with the unattributed ones, or `nil` when no
    /// attributed test ran any of them — nothing then anchors a narrower selection than everything.
    public func testsCovering(file: String, lines: ClosedRange<Int>) -> Set<TestIdentifier>? {
        guard let byLine = coveringTests[file] else { return nil }
        var selected: Set<TestIdentifier> = []
        for (line, tests) in byLine where lines.contains(line) { selected.formUnion(tests) }
        guard !selected.isEmpty else { return nil }
        return selected.union(unattributedTests)
    }

    /// The union of every line any test covered — the same fact a
    /// whole-suite `CoverageMap` measures directly, derived here for free
    /// instead of reading a separate whole-run report a second time.
    ///
    /// `nil` for a partial map, and this is the load-bearing half of what
    /// makes a partial map safe. A `CoverageMap` is consumed by
    /// `isKnownUncovered`, whose whole job is to assert a *negative* — "the
    /// suite never reached this line" — and turn it into a `.noCoverage`
    /// verdict with no build and no test run at all. That negative is
    /// exactly what an unattributed test's unknown coverage can falsify: a
    /// line only that one test reaches would look unreached here, and the
    /// mutant on it would be scored `.noCoverage` — laundering missing data
    /// into a claim about the suite, which is the one thing this tool must
    /// never do. Callers already treat a `nil` coverage map as
    /// coverage-blind (every mutant built and tested, or the separately
    /// measured whole-suite `readCoverage` used instead), so the fallback
    /// costs time and never correctness.
    public func aggregate() -> CoverageMap? {
        guard isComplete else { return nil }
        var executedLines: [String: Set<Int>] = [:]
        for (file, lines) in coveringTests {
            executedLines[file] = Set(lines.keys)
        }
        return CoverageMap(executedLines: executedLines, source: source, mappedLines: mappedLines)
    }
}

// MARK: - Two-stage scoping

public extension PerTestCoverageMap {
    /// The tests a mutant in any of `files` could need: every test credited with a line of one of
    /// them, and every test that could not be proven (it may cover them too).
    func testsCovering(anyOf files: Set<String>) -> Set<TestIdentifier> {
        var selected = unattributedTests
        for file in files {
            for tests in (coveringTests[file] ?? [:]).values { selected.formUnion(tests) }
        }
        return selected
    }

    /// This map with the attribution of `tests` taken from `detail` instead.
    ///
    /// `self` credits a suite's lines to every test in it; `detail` measured `tests` one by one, so
    /// each one's lines are its own and a subset of what `self` credits. A line `self` credits to a
    /// suite (`suiteKey`) that `detail` credits to none of that suite's tests (the suite reached it,
    /// no test alone does) keeps the suite's credit: those are the tests that may reach it. A test
    /// `detail` could not measure (or all of them, when `detail` is `nil`) is unattributed, never left
    /// with the coarser credit.
    func refined(
        replacing tests: Set<TestIdentifier>, suiteKey: (TestIdentifier) -> String?, with detail: PerTestCoverageMap?
    ) -> PerTestCoverageMap {
        var covering: [String: [Int: Set<TestIdentifier>]] = [:]
        for (file, lines) in coveringTests {
            // Kept even when empty, so `aggregate()` can still say "never reached" for the file.
            covering[file] = lines.mapValues { $0.subtracting(tests) }
        }
        var mapped = mappedLines
        let suites = Dictionary(uniqueKeysWithValues: tests.map { ($0, suiteKey($0) ?? "") })
        if let detail {
            for (file, lines) in detail.coveringTests {
                for (line, byTest) in lines { covering[file, default: [:]][line, default: []].formUnion(byTest) }
            }
            for (file, lines) in detail.mappedLines { mapped[file, default: []].formUnion(lines) }
            for (file, lines) in coveringTests {
                for (line, suiteCredit) in lines {
                    let credited = detail.coveringTests[file]?[line] ?? []
                    let reachedBySuite = Dictionary(grouping: suiteCredit.intersection(tests)) { suites[$0] ?? "" }
                    for members in reachedBySuite.values where members.allSatisfy({ !credited.contains($0) }) {
                        covering[file, default: [:]][line, default: []].formUnion(members)
                    }
                }
            }
        }
        let unmeasured = detail?.unattributedTests ?? tests
        return PerTestCoverageMap(
            coveringTests: covering.mapValues { $0.filter { !$0.value.isEmpty } },
            source: source,
            unattributedTests: unattributedTests.subtracting(tests).union(unmeasured),
            mappedLines: mapped,
            isScopedFromSuites: isScopedFromSuites
        )
    }

    /// Only what is known about `files`. A file with no coverage entry stays absent (a file this
    /// map has no information about is judged as it always was), and a test credited with no line
    /// of any of them drops out, so the cache entry holds only what a mutant can ask about.
    func restricted(to files: Set<String>) -> PerTestCoverageMap {
        PerTestCoverageMap(
            coveringTests: coveringTests.filter { files.contains($0.key) },
            source: source,
            unattributedTests: unattributedTests,
            mappedLines: mappedLines.filter { files.contains($0.key) },
            isScopedFromSuites: true
        )
    }
}
