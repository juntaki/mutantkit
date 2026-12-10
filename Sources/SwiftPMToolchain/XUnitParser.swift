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

    /// Reads both candidate reports, once each.
    public static func observe(requestedOutput requested: URL) -> XUnitObservation {
        XUnitObservation(xctest: read(requested) { $0 }, swiftTesting: readSwiftTesting(swiftTestingSiblingPath(for: requested)))
    }

    /// Reads a Swift Testing report, which can hold characters XML 1.0 forbids (see `replacingIllegalXMLCharacters`).
    public static func readSwiftTesting(_ url: URL) -> XUnitObservation.Slot {
        read(url, repair: replacingIllegalXMLCharacters)
    }

    /// Reads one report into its explicit state.
    private static func read(_ url: URL, repair: (Data) -> Data) -> XUnitObservation.Slot {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
            return .unreadable("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        switch parse(repair(data)) {
        case let .success(report): return .valid(report)
        case let .failure(defect): return .malformed("\(url.lastPathComponent): \(defect.reason)")
        }
    }

    /// Swift Testing copies a failure message's control characters into the report, raw or as character
    /// references, which makes an otherwise complete report unparsable. Only those are replaced.
    private static func replacingIllegalXMLCharacters(in data: Data) -> Data {
        // Bytes below 0x20 only ever encode themselves in UTF-8. A raw NUL is left to fail the parse: a zeroed
        // block is how a damaged file looks.
        let bytes = data.map { $0 > 0x00 && $0 < 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D ? UInt8(ascii: "?") : $0 }
        let text = String(decoding: bytes, as: UTF8.self)
        let illegalReference = "&#(?:0*(?:[0-8]|1[124-9]|2[0-9]|3[01])|x0*(?:[0-8bBcCeEfF]|1[0-9a-fA-F]));"
        return Data(text.replacingOccurrences(of: illegalReference, with: "?", options: .regularExpression).utf8)
    }

    public struct Report: Equatable, Sendable {
        /// The outermost suites' `tests`. XCTest counts a skipped test here; Swift Testing does not.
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

    public struct Defect: Error, Equatable {
        public let reason: String
    }

    /// Anything that is not a complete, self-consistent JUnit report is a `Defect`. The same test identity
    /// may appear twice: overloads and file-private tests of one name are legal and reported that way.
    public static func parse(_ data: Data) -> Result<Report, Defect> {
        guard !data.isEmpty else { return .failure(Defect(reason: "empty report")) }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        let wellFormed = parser.parse()
        if let defect = delegate.defect { return .failure(defect) }
        guard wellFormed else { return .failure(Defect(reason: "not well-formed XML (truncated or corrupt)")) }
        if let reason = delegate.contradiction { return .failure(Defect(reason: reason)) }
        return .success(delegate.report)
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var report = Report()
        var defect: XUnitParser.Defect?
        private var sawSuite = false
        private var depth = 0
        private var suiteDepth = 0
        /// The outermost suites' `failures` + `errors`; `nil` when no suite states either.
        private var declaredFailures: Int?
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

        /// Why the suites' own counts disagree with the test cases they list, if they do.
        var contradiction: String? {
            guard sawSuite else { return "no testsuite element" }
            // Swift Testing leaves skipped tests out of `tests`; XCTest does not. Either way no more cases
            // can be listed than the two counts together.
            if report.testcaseCount > report.total + report.skipped {
                return "\(report.testcaseCount) test cases listed for \(report.total) tests and \(report.skipped) skipped"
            }
            // Only zero against non-zero: Swift Testing counts issues, XCTest counts failed tests.
            if let declaredFailures, (declaredFailures == 0) != (report.failed == 0) {
                return "suites declare \(declaredFailures) failure(s) but \(report.failed) test case(s) record one"
            }
            return nil
        }

        private func reject(_ reason: String, _ parser: XMLParser) {
            defect = XUnitParser.Defect(reason: reason)
            parser.abortParsing()
        }

        private func openSuite(_ attributes: [String: String], _ parser: XMLParser) {
            var counts: [String: Int] = [:]
            for key in ["tests", "skipped", "failures", "errors"] {
                guard let raw = attributes[key] else { continue }
                // Bounded so that no sum of them can overflow.
                guard let value = Int32(raw), value >= 0 else {
                    return reject("testsuite \(key)=\"\(raw)\" is not a plausible count", parser)
                }
                counts[key] = Int(value)
            }
            guard let tests = counts["tests"] else { return reject("testsuite lacks a tests count", parser) }
            let time = attributes["time"].flatMap(Double.init)
            if let raw = attributes["time"], time.map({ !$0.isFinite || $0 < 0 }) ?? true {
                return reject("testsuite time=\"\(raw)\" is not a duration", parser)
            }
            sawSuite = true
            suiteDepth += 1
            suites.append((time, [:]))
            // A parent suite's counts already include its nested suites'.
            guard suiteDepth == 1 else { return }
            report.total += tests
            report.skipped += counts["skipped"] ?? 0
            report.duration += time ?? 0
            if counts["failures"] != nil || counts["errors"] != nil {
                declaredFailures = (declaredFailures ?? 0) + (counts["failures"] ?? 0) + (counts["errors"] ?? 0)
            }
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            if depth == 0, elementName != "testsuites", elementName != "testsuite" {
                return reject("root element <\(elementName)> is not a JUnit report", parser)
            }
            depth += 1
            switch elementName {
            case "testsuite":
                openSuite(attributes, parser)

            case "testcase":
                guard let suite = attributes["classname"], !suite.isEmpty,
                      let name = attributes["name"], !name.isEmpty
                else { return reject("testcase without a classname and name", parser) }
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
            depth -= 1
            if elementName == "testsuite", suites.count > 1 {
                suiteDepth -= 1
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

/// What one run left behind: the XCTest report and its Swift Testing sibling, each in an explicit state.
/// An `absent` report is legitimate (SwiftPM writes the XCTest one only in parallel mode); one that exists
/// but cannot be read or parsed is a `defect` of the observation, which rules out any claim that all passed.
public struct XUnitObservation: Equatable, Sendable {
    public enum Slot: Equatable, Sendable {
        case absent
        case unreadable(String)
        case malformed(String)
        case valid(XUnitParser.Report)

        public var report: XUnitParser.Report? {
            if case let .valid(report) = self { report } else { nil }
        }

        var defect: String? {
            switch self {
            case let .unreadable(reason): "unreadable xunit report \(reason)"
            case let .malformed(reason): "malformed xunit report \(reason)"
            case .absent, .valid: nil
            }
        }
    }

    public let xctest: Slot
    public let swiftTesting: Slot

    public var defect: String? { xctest.defect ?? swiftTesting.defect }

    private var readableReports: [XUnitParser.Report] { [xctest.report, swiftTesting.report].compactMap(\.self) }

    /// The merged counts of the readable reports, or `nil` when they record no test run. With a `defect` these
    /// are a lower bound: enough to show a recorded failure, never that everything passed.
    /// SwiftPM leaves an empty Swift Testing report beside a serial XCTest run, and returning that verbatim
    /// would claim "0 tests, 0 failed" for a suite that really ran.
    public var summary: TestOutcomeSummary? {
        let reports = readableReports
        guard reports.reduce(0, { $0 + $1.total }) > 0 else { return nil }
        // Swift Testing's `tests` leaves skipped tests out; XCTest's includes them. Skipped tests are
        // part of the total and never of the passed count.
        let total = reports.reduce(0) { $0 + $1.total } + (swiftTesting.report?.skipped ?? 0)
        let skipped = reports.reduce(0) { $0 + $1.skipped }
        let failed = reports.reduce(0) { $0 + $1.failed }
        return TestOutcomeSummary(
            total: total,
            passed: max(0, total - failed - skipped),
            failed: failed,
            failingTests: reports.flatMap(\.failingTests).sorted(),
            durationSeconds: reports.reduce(0) { $0 + $1.duration }
        )
    }

    /// Each test's share of the run's wall time (`Report.testDurations`) over both reports; `nil` without a
    /// readable report. Measured around the test body only, so a caller bounding a process adds its start cost.
    public var testDurations: [String: Double]? {
        let reports = readableReports
        guard !reports.isEmpty else { return nil }
        return reports.reduce(into: [:]) { merged, report in
            merged.merge(report.testDurations, uniquingKeysWith: +)
        }
    }

    /// How many selected Swift Testing tests the report accounts for, run or skipped: its `testcase`
    /// elements, or `tests - skipped` for a report that lists none. `nil` without a readable report.
    public var swiftTestingAccountedCount: Int? {
        guard let report = swiftTesting.report else { return nil }
        return report.testcaseCount > 0 ? report.testcaseCount : report.total - report.skipped
    }

    /// How many tests the Swift Testing report records as skipped.
    public var swiftTestingSkippedCount: Int? {
        swiftTesting.report?.skipped
    }
}
