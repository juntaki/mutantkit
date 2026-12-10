import Foundation
import SwiftPMToolchain
import Testing

@Suite("Regression: xunit reports are parsed once into one typed observation")
struct XUnitObservationTests {
    private func suite(_ attributes: String, cases: String = "") -> String {
        "<?xml version=\"1.0\"?><testsuites><testsuite name=\"S\" \(attributes)>\(cases)</testsuite></testsuites>"
    }

    private func write(_ contents: [String: String]) throws -> URL {
        let directory = TestTemp.root.appendingPathComponent("xunit-observation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, xml) in contents {
            try Data(xml.utf8).write(to: directory.appendingPathComponent(name))
        }
        return directory.appendingPathComponent("report.xml")
    }

    @Test("An absent report is legitimate; an empty file is malformed")
    func absentAndEmpty() throws {
        let absent = XUnitParser.observe(requestedOutput: try write([:]))
        #expect(absent.xctest == .absent)
        #expect(absent.defect == nil)
        #expect(XUnitParser.observe(requestedOutput: try write(["report.xml": ""])).defect != nil)
    }

    @Test("Incomplete or self-contradictory reports are rejected")
    func rejectedShapes() {
        let testCase = "<testcase classname=\"A\" name=\"x\"/>"
        let failedCase = "<testcase classname=\"A\" name=\"x\"><failure/></testcase>"
        let bad: [String: String] = [
            "foreign root": "<html><body/></html>",
            "no suite": "<testsuites/>",
            "missing tests": suite("failures=\"0\""),
            "non-numeric": suite("tests=\"many\""),
            "negative": suite("tests=\"-1\""),
            "huge": suite("tests=\"99999999999999999999\""),
            "bad time": suite("tests=\"0\" time=\"-1\""),
            "no identity": suite("tests=\"1\"", cases: "<testcase time=\"1\"/>"),
            "more cases than counted": suite("tests=\"0\"", cases: testCase),
            "suite-only failures": suite("tests=\"1\" failures=\"1\"", cases: testCase),
            "unclaimed failure": suite("tests=\"1\" failures=\"0\"", cases: failedCase)
        ]
        for (label, xml) in bad {
            if case .success = XUnitParser.parse(Data(xml.utf8)) { Issue.record("\(label) parsed as valid") }
        }
    }

    @Test("Same-named tests are legal and counted separately")
    func duplicateIdentities() throws {
        let cases = "<testcase classname=\"A\" name=\"over(_:)\"/><testcase classname=\"A\" name=\"over(_:)\"/>"
        let report = try XUnitParser.parse(Data(suite("tests=\"2\"", cases: cases).utf8)).get()
        #expect(report.testcaseCount == 2)
    }

    @Test("Nested suites are not double counted")
    func nestedSuites() throws {
        let xml = """
        <testsuites><testsuite name="outer" tests="2" failures="1">
          <testsuite name="inner" tests="2" failures="1">
            <testcase classname="A" name="ok"/>
            <testcase classname="A" name="bad"><failure/><failure/></testcase>
          </testsuite>
        </testsuite></testsuites>
        """
        let report = try XUnitParser.parse(Data(xml.utf8)).get()
        #expect(report.total == 2)
        #expect(report.failed == 1)
    }

    @Test("Swift Testing's skipped tests are added to the total, not taken from the passed count")
    func mixedPackageCounts() throws {
        let observation = XUnitParser.observe(requestedOutput: try write([
            "report.xml": suite("tests=\"2\" failures=\"0\""),
            "report-swift-testing.xml": suite("tests=\"3\" failures=\"0\" skipped=\"2\"")
        ]))
        #expect(observation.summary?.total == 7)
        #expect(observation.summary?.passed == 5)
    }
}
