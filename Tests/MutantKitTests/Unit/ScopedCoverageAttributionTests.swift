@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// A run that mutates only some files measures suites first and tests one by one only where a suite
/// reaches those files. For those files it must answer exactly what measuring every test alone does.
@Suite("Scoped per-test coverage attribution")
struct ScopedCoverageAttributionTests {
    private static let mutated = "Sources/Mutated.swift"
    private static let other = "Sources/Other.swift"
    private let tests = (0 ..< 12).map { TestIdentifier(target: "T", qualifiedName: "S\($0 / 3)/t\($0)") }

    private func suite(of test: TestIdentifier) -> String {
        String(test.qualifiedName.split(separator: "/").first ?? "")
    }

    /// The tests that execute a line of `Mutated` when run alone, with the line each one executes.
    private static let reaching = ["S1/t4": 10, "S1/t5": 11]

    /// What one test executes alone: `Other` always, `Mutated` only for the tests in `reaching`.
    private func truth(_ test: TestIdentifier, reaching: [String: Int]) -> CoverageMap {
        let lines: Set<Int> = reaching[test.qualifiedName].map { [$0] } ?? []
        return CoverageMap(
            executedLines: [Self.other: [1], Self.mutated: lines], source: "test", mappedLines: [Self.mutated: [10, 11, 12]]
        )
    }

    /// What a pass over `tests` reports: each test alone, or each credited with its whole suite's lines.
    /// A test or suite named in `failing` could not be measured.
    private func measure(
        _ tests: [TestIdentifier], _ granularity: CoverageGranularity, singles: Recorder,
        reaching: [String: Int] = ScopedCoverageAttributionTests.reaching, failing: Set<String> = []
    ) async -> PerTestCoverageMap? {
        await PerTestCoverageAttribution.attribute(tests: tests, source: "test", scopeRestricted: true) { test, _ in
            let unit = granularity == .suite ? suite(of: test) : test.qualifiedName
            if failing.contains(unit) { return nil }
            if granularity == .test { singles.record(test) }
            let members = granularity == .suite ? self.tests.filter { suite(of: $0) == suite(of: test) } : [test]
            var executed: [String: Set<Int>] = [:]
            for member in members {
                for (file, lines) in truth(member, reaching: reaching).executedLines { executed[file, default: []].formUnion(lines) }
            }
            return CoverageMap(executedLines: executed, source: "test", mappedLines: [Self.mutated: [10, 11, 12]])
        }
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var tests: [TestIdentifier] = []
        func record(_ test: TestIdentifier) {
            lock.lock()
            defer { lock.unlock() }
            tests.append(test)
        }

        var names: Set<String> {
            lock.lock()
            defer { lock.unlock() }
            return Set(tests.map(\.qualifiedName))
        }
    }

    @Test("It answers for the mutated file exactly what measuring every test alone answers")
    func sameAnswerForTheMutatedFile() async throws {
        let singles = Recorder()
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { await measure($0, $1, singles: singles) }
        ))
        let everyTest = try #require(await measure(tests, .test, singles: Recorder()))

        for line in [10, 11, 12] {
            #expect(scoped.testsCovering(file: Self.mutated, line: line) == everyTest.testsCovering(file: Self.mutated, line: line))
        }
        #expect(scoped.coveringTests[Self.other] == nil, "a file nothing asks about is not kept")
        #expect(
            scoped.aggregate()?.executedLines[Self.mutated] == everyTest.aggregate()?.executedLines[Self.mutated],
            "a line no suite reaches reads as never reached, as it does when every test is measured alone"
        )
    }

    @Test("Only the tests of the suites that reach the mutated file are measured one by one")
    func measuresOnlyCoveringSuitesOneByOne() async throws {
        let singles = Recorder()
        _ = await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { await measure($0, $1, singles: singles) }
        )
        #expect(singles.names == ["S1/t3", "S1/t4", "S1/t5"])
    }

    @Test("A suite that could not be measured is measured test by test, and a test that still fails stays unattributed")
    func unmeasuredSuiteFailsClosed() async throws {
        let singles = Recorder()
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { await measure($0, $1, singles: singles, failing: ["S2", "S1/t3"]) }
        ))
        #expect(singles.names.isSuperset(of: ["S2/t6", "S2/t7", "S2/t8", "S1/t4", "S1/t5"]))
        #expect(scoped.unattributedTests.map(\.qualifiedName) == ["S1/t3"])
        #expect(scoped.aggregate() == nil, "an incomplete map must not answer 'never reached'")
        #expect(scoped.testsCovering(file: Self.mutated, line: 12) == nil, "an unreached line of a scoped map runs everything")
        #expect(scoped.testsCovering(file: Self.mutated, line: 11)?.map(\.qualifiedName).sorted() == ["S1/t3", "S1/t5"])
    }

    @Test("When no suite reaches the mutated file nothing is measured one by one and the file reads as never reached")
    func nothingReachesTheFile() async throws {
        let singles = Recorder()
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { await measure($0, $1, singles: singles, reaching: [:]) }
        ))
        #expect(singles.names.isEmpty)
        #expect(scoped.aggregate()?.executedLines[Self.mutated] == [], "the file is stated never reached: its mutants are noCoverage")
        #expect(scoped.testsCovering(file: Self.mutated, line: 10) == nil, "and the map names no test for it")
    }

    @Test("A test measured alone in the first stage is not measured again")
    func ungroupedTestsAreNotRefined() async throws {
        let singles = Recorder()
        _ = await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { $0.qualifiedName == "S1/t4" ? nil : self.suite(of: $0) },
            measure: { await measure($0, $1, singles: singles) }
        )
        #expect(singles.names == ["S1/t3", "S1/t5"])
    }

    @Test("When the second stage attributes nothing, the tests it was to refine are unattributed")
    func failedSecondStageIsNotTheSuiteCredit() async throws {
        let singles = Recorder()
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { await measure($0, $1, singles: singles, failing: ["S1/t3", "S1/t4", "S1/t5"]) }
        ))
        #expect(scoped.unattributedTests.map(\.qualifiedName).sorted() == ["S1/t3", "S1/t4", "S1/t5"])
    }

    @Test("A line no suite reaches stays never reached, even for a test that reaches it only when run alone")
    func lineNoSuiteReachesStaysNoCoverage() async throws {
        // `S0/t1` would execute line 12 only alone; no whole-suite run reaches it, and S0 is not run test by test.
        let alone = "S0/t1"
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { tests, granularity in
                await PerTestCoverageAttribution.attribute(tests: tests, source: "test", scopeRestricted: true) { test, _ in
                    let reaches = granularity == .test && test.qualifiedName == alone
                    let lines: Set<Int> = reaches ? [12] : (self.suite(of: test) == "S1" ? [10] : [])
                    return CoverageMap(
                        executedLines: [Self.mutated: lines], source: "test", mappedLines: [Self.mutated: [10, 11, 12]]
                    )
                }
            }
        ))
        #expect(scoped.aggregate()?.executedLines[Self.mutated] == [10], "line 12 is reached by no suite: noCoverage")
    }

    @Test("A line a suite reached but no test of it is credited with alone runs that suite's tests, not everything")
    func suiteReachedLineFallsBackToItsSuite() async throws {
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { tests, granularity in
                await PerTestCoverageAttribution.attribute(tests: tests, source: "test", scopeRestricted: true) { test, _ in
                    // S1 reaches lines 10 and 11 as a suite; alone its tests reach line 11 only (t4 and t5), line 10 never.
                    let inS1 = self.suite(of: test) == "S1"
                    var lines: Set<Int> = []
                    if inS1, granularity == .suite { lines = [10, 11] }
                    if inS1, granularity == .test, test.qualifiedName != "S1/t3" { lines = [11] }
                    return CoverageMap(
                        executedLines: [Self.mutated: lines], source: "test", mappedLines: [Self.mutated: [10, 11, 12]]
                    )
                }
            }
        ))
        let suiteTests = ["S1/t3", "S1/t4", "S1/t5"]
        #expect(scoped.testsCovering(file: Self.mutated, line: 10)?.map(\.qualifiedName).sorted() == suiteTests)
        #expect(scoped.testsCovering(file: Self.mutated, line: 11)?.map(\.qualifiedName).sorted() == ["S1/t4", "S1/t5"])
        #expect(scoped.aggregate()?.executedLines[Self.mutated] == [10, 11])
    }

    /// An export restricted to the mutated file: only that file, mapped, with whatever each unit reached in it.
    private func restrictedExport(_ lines: Set<Int>) -> CoverageMap {
        CoverageMap(executedLines: [Self.mutated: lines], source: "test", mappedLines: [Self.mutated: [10, 11, 12]])
    }

    @Test("When no suite reaches any line of the restricted export, the file is stated never reached, not unattributed")
    func restrictedExportReachingNothingIsAnAnswer() async throws {
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { tests, _ in
                await PerTestCoverageAttribution.attribute(tests: tests, source: "test", scopeRestricted: true) { _, _ in
                    self.restrictedExport([])
                }
            }
        ))
        #expect(scoped.aggregate()?.executedLines[Self.mutated] == [])
        #expect(await PerTestCoverageAttribution.attribute(tests: tests, source: "test") { _, _ in self.restrictedExport([]) } == nil,
                "an unrestricted pass that reached nothing is still no attribution")
    }

    @Test("When suites reach lines but every test measured alone reaches none, those lines keep the suites' tests")
    func testsMeasuredAloneReachingNothingKeepTheirSuites() async throws {
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { tests, granularity in
                await PerTestCoverageAttribution.attribute(tests: tests, source: "test", scopeRestricted: true) { test, _ in
                    self.restrictedExport(granularity == .suite && self.suite(of: test) == "S1" ? [10] : [])
                }
            }
        ))
        #expect(scoped.testsCovering(file: Self.mutated, line: 10)?.map(\.qualifiedName).sorted() == ["S1/t3", "S1/t4", "S1/t5"])
        #expect(scoped.aggregate()?.executedLines[Self.mutated] == [10])
    }

    @Test("Two suites reach a line and only one has a test credited alone: the other keeps all its tests")
    func oneSuiteCreditedTheOtherKeepsItsTests() async throws {
        let scoped = try #require(await PerTestCoverageAttribution.attributeScoped(
            tests: tests, scope: [Self.mutated], suiteKey: { self.suite(of: $0) },
            measure: { tests, granularity in
                await PerTestCoverageAttribution.attribute(tests: tests, source: "test", scopeRestricted: true) { test, _ in
                    let suite = self.suite(of: test)
                    let suiteReaches = suite == "S1" || suite == "S2"
                    if granularity == .suite { return self.restrictedExport(suiteReaches ? [10] : []) }
                    return self.restrictedExport(test.qualifiedName == "S1/t4" ? [10] : [])
                }
            }
        ))
        #expect(scoped.testsCovering(file: Self.mutated, line: 10)?.map(\.qualifiedName).sorted() == ["S1/t4", "S2/t6", "S2/t7", "S2/t8"])
    }

    @Test("An unreached line of a scoped map runs everything even when some test could not be measured")
    func unreachedLineWithUnattributedTests() throws {
        let unmeasured = tests[3]
        let map = PerTestCoverageMap(
            coveringTests: [Self.mutated: [10: [tests[4]]]], source: "t", unattributedTests: [unmeasured],
            mappedLines: [Self.mutated: [10, 12]], isScopedFromSuites: true
        )
        #expect(map.testsCovering(file: Self.mutated, line: 12) == nil)
        #expect(map.testsCovering(file: Self.mutated, line: 10) == [tests[4], unmeasured])
    }

    @Test("A scoped map keeps being scoped through the cache")
    func scopedFlagSurvivesEncoding() throws {
        let map = PerTestCoverageMap(coveringTests: [:], source: "t", mappedLines: [Self.mutated: [1]], isScopedFromSuites: true)
        let decoded = try JSONDecoder().decode(PerTestCoverageMap.self, from: JSONEncoder().encode(map))
        #expect(decoded.isScopedFromSuites)
        #expect(try JSONDecoder().decode(PerTestCoverageMap.self, from: JSONEncoder().encode(
            PerTestCoverageMap(coveringTests: [:], source: "t")
        )).isScopedFromSuites == false)
    }

    @Test("A file the first stage saw no information about stays absent rather than reading as never reached")
    func restrictedKeepsOnlyMeasuredScopeFiles() {
        let test = tests[0]
        let map = PerTestCoverageMap(
            coveringTests: [Self.other: [1: [test]], Self.mutated: [10: [test]]], source: "test",
            mappedLines: [Self.other: [1], Self.mutated: [10]]
        )
        let restricted = map.restricted(to: [Self.mutated, "Sources/Never.swift"])
        #expect(restricted.coveringTests.keys.sorted() == [Self.mutated])
        #expect(restricted.mappedLines.keys.sorted() == [Self.mutated])
    }

    @Test("A coverage-cache entry belongs to its scope")
    func cacheKeyCarriesTheScope() {
        let key = CoverageProfileCache.Key(contextDigest: "digest")
        #expect(key.scoped(to: nil) == key)
        #expect(key.scoped(to: ["a", "b"]) == key.scoped(to: ["b", "a"]))
        #expect(key.scoped(to: ["a", "b"]) != key.scoped(to: ["a"]))
        #expect(key.scoped(to: ["a"]) != key)
    }

    @Test("A plan's scope is the files its mutations are in")
    func planScope() throws {
        let files = ["Sources/A.swift", "Sources/B.swift", "Sources/A.swift"]
        let plan = try makePlan(mutations: files.map { try makeAnchoredPoint(file: $0) })
        #expect(plan.mutatedFiles == ["Sources/A.swift", "Sources/B.swift"])
    }

    @Test("The default number of coverage workers is half the processors, from one to eight")
    func defaultWorkers() {
        let counts = [1, 3, 4, 8, 12, 16, 64]
        #expect(counts.map { SwiftPackageMacOSAdapter.defaultCoverageWorkers(processorCount: $0) } == [1, 1, 2, 4, 6, 8, 8])
    }
}
