@testable import AppleBuildAdapters
import Foundation
import SwiftPMToolchain
import Testing

/// An empty report is missing data, not a measurement of zero.
///
/// SwiftPM writes the XCTest half of `--xunit-output` only when tests run in
/// parallel. A serial run of an XCTest package therefore leaves behind *only* a
/// Swift Testing report claiming `tests="0" failures="0"` — while XCTest really
/// did run, and really may have caught the mutant.
///
/// Returning that verbatim would report "0 tests, 0 passed, 0 failed" for a
/// suite that ran and failed. The count is not merely wrong: it is fabricated,
/// and it looks exactly like a measured one to everything downstream. `nil` says
/// "no data", which is the truth.
@Suite("Regression: xunit counts are never fabricated")
struct XUnitFabricationTests {
    private func write(_ contents: [String: String]) throws -> URL {
        let directory = TestTemp.root
            .appendingPathComponent("xunit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, xml) in contents {
            try Data(xml.utf8).write(to: directory.appendingPathComponent(name))
        }
        return directory.appendingPathComponent("report.xml")
    }

    /// Exactly what SwiftPM leaves behind for a serial XCTest run.
    @Test("An all-zero report reads as no data, not as zero tests")
    func allZeroReportIsNotAMeasurement() throws {
        let requested = try write([
            "report-swift-testing.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="TestResults" errors="0" tests="0" failures="0" skipped="0" time="0.0001" />
            </testsuites>
            """
        ])

        #expect(XUnitParser.observe(requestedOutput: requested).summary == nil)
    }

    @Test("A missing report reads as no data")
    func missingReportIsNotAMeasurement() throws {
        let requested = try write([:])
        #expect(XUnitParser.observe(requestedOutput: requested).summary == nil)
    }

    /// Both frameworks in one package: the counts must come from both files.
    @Test("XCTest and Swift Testing reports are merged")
    func bothFrameworksAreCounted() throws {
        let requested = try write([
            "report.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="LibTests" tests="2" failures="1" skipped="0" time="0.06">
                <testcase classname="LibTests" name="testA" time="0.03" />
                <testcase classname="LibTests" name="testB" time="0.03">
                  <failure message="XCTAssertTrue failed" />
                </testcase>
              </testsuite>
            </testsuites>
            """,
            "report-swift-testing.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="TestResults" tests="2" failures="1" skipped="0" time="0.001">
                <testcase classname="Suite" name="passing()" time="0.0005" />
                <testcase classname="Suite" name="failing()" time="0.0005">
                  <failure message="Expectation failed" />
                </testcase>
              </testsuite>
            </testsuites>
            """
        ])

        let summary = try #require(XUnitParser.observe(requestedOutput: requested).summary)
        #expect(summary.total == 4)
        #expect(summary.failed == 2)
        #expect(summary.passed == 2)
        #expect(summary.failingTests == ["LibTests/testB", "Suite/failing()"])
    }

    /// Swift Testing writes one `<failure>` per failed expectation, so counting
    /// elements would turn one test with three bad `#expect`s into three failed
    /// tests — inflating `failed`, driving `passed` negative, and naming the same
    /// test three times as having caught the mutant.
    @Test("Several failed expectations in one test count as one failed test")
    func multipleFailuresInOneTestCountOnce() throws {
        let requested = try write([
            "report.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="S" tests="2" failures="3" skipped="0" time="0.01">
                <testcase classname="S" name="ok" time="0.001" />
                <testcase classname="S" name="bad" time="0.001">
                  <failure message="one" />
                  <failure message="two" />
                  <failure message="three" />
                </testcase>
              </testsuite>
            </testsuites>
            """
        ])

        let summary = try #require(XUnitParser.observe(requestedOutput: requested).summary)
        #expect(summary.total == 2)
        #expect(summary.failed == 1)
        #expect(summary.passed == 1)
        #expect(summary.failingTests == ["S/bad"])
    }
}

/// The accounted count is the evidence a narrowed, all-Swift-Testing selection's shortfall check needs: it
/// comes from the Swift Testing report alone, never from the XCTest report at the requested path.
@Suite("Regression: the accounted selection never borrows from XCTest's report")
struct XUnitSwiftTestingAccountedCountTests {
    private func write(_ contents: [String: String]) throws -> URL {
        let directory = TestTemp.root
            .appendingPathComponent("xunit-swift-testing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, xml) in contents {
            try Data(xml.utf8).write(to: directory.appendingPathComponent(name))
        }
        return directory.appendingPathComponent("report.xml")
    }

    /// Real SwiftPM output for a four-test suite where one test is `.enabled(if:)`-skipped: the suite
    /// says `tests="3" skipped="1"`, so `total - skipped` undercounts and a skipped selected test would
    /// read as a silent shortfall.
    @Test("A skipped test the report records is accounted for; a test with no record is not")
    func skippedTestcaseIsAccountedFor() throws {
        let requested = try write([
            "report-swift-testing.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="TestResults" errors="0" tests="3" failures="0" skipped="1" time="0.5">
                <testcase classname="T.S" name="a()" time="0.1" />
                <testcase classname="T.S" name="b()" time="0.1" />
                <testcase classname="T.S" name="skipped()" >
                  <skipped />
                </testcase>
                <testcase classname="T.S" name="c()" time="0.1" />
              </testsuite>
            </testsuites>
            """
        ])

        #expect(XUnitParser.observe(requestedOutput: requested).swiftTestingAccountedCount == 4)
    }

    @Test("Without testcase elements the accounted count falls back to the suite attributes")
    func accountedCountFallsBackToSuiteAttributes() throws {
        let requested = try write([
            "report-swift-testing.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="TestResults" tests="2" failures="0" skipped="1" time="0.001" />
            </testsuites>
            """
        ])

        #expect(XUnitParser.observe(requestedOutput: requested).swiftTestingAccountedCount == 1)
    }

    @Test("A missing Swift Testing sibling stays unknown, even if the requested path has a report")
    func missingSwiftTestingSiblingStaysUnknown() throws {
        let requested = try write([
            "report.xml": """
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuites>
              <testsuite name="LibTests" tests="1" failures="0" skipped="0" time="0.03" />
            </testsuites>
            """
        ])

        #expect(XUnitParser.observe(requestedOutput: requested).swiftTestingAccountedCount == nil)
    }
}
