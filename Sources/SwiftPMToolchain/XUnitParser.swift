import Foundation
import MutationModel
#if canImport(FoundationXML)
    import FoundationXML
#endif

/// Reads the JUnit XML that `swift test --xunit-output` produces.
///
/// A Swift package has no `.xcresult`, so this is its structured source of
/// truth. The alternative — scraping `swift test` stdout — is what makes a tool
/// misread a framework's output change as a crash, and it is not done here.
///
/// SwiftPM splits its output by framework: asking for `xunit.xml` yields
/// `xunit.xml` for XCTest and `xunit-swift-testing.xml` for Swift Testing. A
/// package may use either or both, so both are read and merged; reading only the
/// requested path silently reports zero tests for a Swift Testing suite.
public enum XUnitParser {
    /// The paths SwiftPM may write, given the `--xunit-output` value it was passed.
    public static func candidatePaths(for requested: URL) -> [URL] {
        [requested, swiftTestingSiblingPath(for: requested)]
    }

    /// The Swift Testing sibling SwiftPM derives from `--xunit-output`'s own
    /// requested path — `<stem>-swift-testing.<ext>` alongside it.
    public static func swiftTestingSiblingPath(for requested: URL) -> URL {
        let directory = requested.deletingLastPathComponent()
        let stem = requested.deletingPathExtension().lastPathComponent
        let ext = requested.pathExtension.isEmpty ? "xml" : requested.pathExtension
        return directory.appendingPathComponent("\(stem)-swift-testing").appendingPathExtension(ext)
    }

    /// Merges every report SwiftPM actually wrote.
    ///
    /// Returns `nil` when no report exists at all, which the caller must treat as
    /// "no verdict" rather than as a suite of zero passing tests.
    public static func summary(forRequestedOutput requested: URL) -> TestOutcomeSummary? {
        let suites = candidatePaths(for: requested).compactMap { parse(contentsOf: $0) }
        guard !suites.isEmpty else { return nil }

        let merged = suites.reduce(into: Report()) { accumulated, report in
            accumulated.total += report.total
            accumulated.failed += report.failed
            accumulated.skipped += report.skipped
            accumulated.duration += report.duration
            accumulated.failingTests.append(contentsOf: report.failingTests)
        }

        // A report naming no tests is the absence of a measurement, not a
        // measurement of zero. SwiftPM emits exactly that: it only writes the
        // XCTest report when `--parallel` is passed, so a serial run of an
        // XCTest suite leaves behind an empty Swift Testing report claiming
        // `tests="0"` — while XCTest really did run and really did fail.
        // Returning that verbatim would report "0 tests, 0 failed" for a suite
        // that caught the mutant.
        guard merged.total > 0 else { return nil }

        return TestOutcomeSummary(
            total: merged.total,
            // Skipped tests neither passed nor failed. Counting them as passing
            // would let a mutant that disables a test look like a mutant the
            // suite tolerated.
            passed: max(0, merged.total - merged.failed - merged.skipped),
            failed: merged.failed,
            failingTests: merged.failingTests.sorted(),
            durationSeconds: merged.duration
        )
    }

    /// Each test's share of the run's wall time, `classname/name` -> seconds (`Report.testDurations`), merged
    /// over every report SwiftPM wrote; `nil` when none was written. Measured by the test framework around the
    /// test body only, so a caller that bounds a process adds the cost of starting one.
    public static func testDurations(forRequestedOutput requested: URL) -> [String: Double]? {
        let suites = candidatePaths(for: requested).compactMap { parse(contentsOf: $0) }
        guard !suites.isEmpty else { return nil }
        var merged: [String: Double] = [:]
        for report in suites {
            for (name, seconds) in report.testDurations { merged[name, default: 0] += seconds }
        }
        return merged
    }

    /// The merged *executed* count — `total` minus `skipped` — without
    /// `summary`'s "an all-zero merge means no measurement" collapse: the
    /// opposite fact a selected-test shortfall check needs, proof that a
    /// real zero was recorded rather than proof that a nonzero one was.
    /// `nil` only when *neither* candidate path parsed at all (no report of
    /// any kind was written), which stays genuinely unknown; a parsed report
    /// claiming zero is a real, structured zero.
    ///
    /// `total` alone is not enough (codex review, P12-B Phase B3): a
    /// disabled or conditionally-skipped Swift Testing test still reports
    /// `tests="1" skipped="1"`, so counting it as executed would let a
    /// selected test that never actually ran satisfy the shortfall check —
    /// exactly the false pass this check exists to prevent.
    public static func rawExecutedCount(forRequestedOutput requested: URL) -> Int? {
        let suites = candidatePaths(for: requested).compactMap { parse(contentsOf: $0) }
        guard !suites.isEmpty else { return nil }
        return suites.reduce(0) { $0 + $1.total - $1.skipped }
    }

    /// The Swift Testing report's own executed count — `total` minus
    /// `skipped` — reading *only* the `-swift-testing` sibling, never the
    /// requested (XCTest) path `rawExecutedCount` also merges in.
    ///
    /// A claim that a narrowed, all-Swift-Testing selection really executed
    /// is a claim about the Swift Testing report specifically: summing in
    /// the XCTest report (as `rawExecutedCount` does, correctly, for its own
    /// "did anything run at all" purpose) would let an unrelated XCTest
    /// count satisfy a check that is supposed to be evidence the requested
    /// Swift Testing test(s) themselves ran — the exact substitution a
    /// selected-test shortfall check exists to rule out. `nil` when the
    /// Swift Testing sibling itself was not written or did not parse, the
    /// same "genuinely unknown" contract `rawExecutedCount` uses, scoped to
    /// the one report this claim is actually about.
    public static func swiftTestingExecutedCount(forRequestedOutput requested: URL) -> Int? {
        guard let report = parse(contentsOf: swiftTestingSiblingPath(for: requested)) else { return nil }
        return report.total - report.skipped
    }

    /// How many selected Swift Testing tests the report accounts for: every `testcase` it records,
    /// whether the test ran or was recorded as skipped. A skipped test is explained in the report
    /// itself (a `skipped` child), so it is not the silent shortfall the narrowed-selection check
    /// exists to catch, whereas a selected test with no record at all is.
    ///
    /// The suite's `tests` attribute is not used when `testcase` elements exist: SwiftPM leaves
    /// skipped tests out of it (`tests="3" skipped="1"` for four test cases), so subtracting
    /// `skipped` from it counts a skipped test twice. A report with suite attributes only falls back
    /// to `total - skipped`.
    public static func swiftTestingAccountedCount(forRequestedOutput requested: URL) -> Int? {
        guard let report = parse(contentsOf: swiftTestingSiblingPath(for: requested)) else { return nil }
        return report.testcaseCount > 0 ? report.testcaseCount : report.total - report.skipped
    }

    /// How many tests the Swift Testing report records as skipped. A skipped test is reported as a
    /// `testcase` with a `skipped` child under a suite that counts `tests="0"`, which is why the
    /// merged summary of such a run is empty; this reads the count the report states.
    public static func swiftTestingSkippedCount(forRequestedOutput requested: URL) -> Int? {
        parse(contentsOf: swiftTestingSiblingPath(for: requested))?.skipped
    }

    public struct Report {
        public var total = 0
        public var failed = 0
        public var skipped = 0
        /// `testcase` elements, skipped ones included.
        public var testcaseCount = 0
        public var duration: Double = 0
        public var failingTests: [String] = []
        /// Each `testcase`'s share of its `testsuite`'s wall time, keyed `classname/name` as `failingTests` is.
        /// A test named twice keeps the sum of its entries.
        ///
        /// A testcase's own `time` is the wall time from its start to its end. Swift Testing runs the tests of
        /// one process concurrently, so that span includes the time the test waited for its siblings: the
        /// testcase times of a full suite add up to far more than the run took (48720 s for a 328 s run, about
        /// 150x), and a few tests' times would bound a run of just those tests at the whole-suite limit. So
        /// when a suite's testcase times add up to more than the suite's own `time`, each is scaled by
        /// `time / sum`, which makes them add up to the run's wall time. A suite that ran its tests one after
        /// another (an XCTest report) adds up to no more than its `time` and keeps the measured values, as
        /// does a suite that states no `time`. The share is an estimate of what the test costs a run, not a
        /// bound on it: a test that is long on its own gets the same share as one that only waited, so a
        /// limit derived from it can be too short; `NarrowedLimitGuard` is what makes such a limit harmless.
        public var testDurations: [String: Double] = [:]

        public init() {}
    }

    public static func parse(contentsOf url: URL) -> Report? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return parse(data)
    }

    public static func parse(_ data: Data) -> Report? {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.report
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var report = Report()
        private var currentTest: String?
        /// One test case can emit several `<failure>` elements — Swift Testing
        /// writes one per failed expectation. Counting elements would report a
        /// test with three bad `#expect`s as three failed tests, which inflates
        /// `failed`, deflates `passed = total - failed - skipped`, and lists the
        /// same test three times as having caught the mutant.
        private var currentTestFailed = false
        /// Each open `testsuite`'s `time` and its own testcases' times, innermost last, folded into
        /// `report.testDurations` when it closes. The first frame holds testcases outside any suite.
        private var suites: [(time: Double?, durations: [String: Double])] = [(nil, [:])]

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            switch elementName {
            case "testsuite":
                // Suite-level attributes are authoritative for counts: a suite can
                // report more tests than it emits `<testcase>` elements for.
                report.total += attributes["tests"].flatMap(Int.init) ?? 0
                report.skipped += attributes["skipped"].flatMap(Int.init) ?? 0
                report.duration += attributes["time"].flatMap(Double.init) ?? 0
                suites.append((attributes["time"].flatMap(Double.init), [:]))

            case "testcase":
                let suite = attributes["classname"] ?? "?"
                let name = attributes["name"] ?? "?"
                currentTest = "\(suite)/\(name)"
                currentTestFailed = false
                report.testcaseCount += 1
                // A testcase that states no time (a skipped one) has no duration, never a zero one.
                if let seconds = attributes["time"].flatMap(Double.init) {
                    suites[suites.count - 1].durations["\(suite)/\(name)", default: 0] += seconds
                }

            case "failure", "error":
                // Derived from the elements rather than the suite's `failures`
                // attribute so the count and the named tests can never disagree,
                // but attributed per test case rather than per element.
                currentTestFailed = true

            default:
                break
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName: String?
        ) {
            if elementName == "testsuite", suites.count > 1 {
                fold(suites.removeLast())
                return
            }
            guard elementName == "testcase" else { return }
            if currentTestFailed {
                report.failed += 1
                if let currentTest {
                    report.failingTests.append(currentTest)
                }
            }
            currentTest = nil
            currentTestFailed = false
        }

        func parserDidEndDocument(_ parser: XMLParser) {
            // Testcases outside any `testsuite` keep their own times.
            for frame in suites { fold(frame) }
            suites = []
        }

        /// Adds a closed suite's own testcase times to the report as their share of the suite's wall time (see
        /// `Report.testDurations`).
        private func fold(_ frame: (time: Double?, durations: [String: Double])) {
            let sum = frame.durations.values.reduce(0, +)
            let scale = frame.time.map { time in time > 0 && sum > time ? time / sum : 1 } ?? 1
            for (name, seconds) in frame.durations { report.testDurations[name, default: 0] += seconds * scale }
        }
    }
}
