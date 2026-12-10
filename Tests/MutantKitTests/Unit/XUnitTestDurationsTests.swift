@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
@testable import SwiftPMToolchain
import Testing

@Suite("xunit per-test durations")
struct XUnitTestDurationsTests {
    private let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
      <testsuite name="Suite" tests="3" failures="0" skipped="1" time="3.5">
        <testcase classname="FooTests.AddTests" name="testAdd" time="0.5"/>
        <testcase classname="FooTests.AddTests" name="testAdd" time="0.25"/>
        <testcase classname="FooTests.SubTests" name="testSub()" time="2.75"/>
        <testcase classname="FooTests.SubTests" name="testSkipped()"><skipped/></testcase>
      </testsuite>
    </testsuites>
    """

    @Test("Each testcase's time is kept under classname/name, and a repeated test sums")
    func durationsPerTestCase() throws {
        let report = try XUnitParser.parse(Data(xml.utf8)).get()
        #expect(
            report.testDurations == ["FooTests.AddTests/testAdd": 0.75, "FooTests.SubTests/testSub()": 2.75],
            "a testcase with no time has no duration"
        )
    }

    /// Swift Testing runs a process's tests concurrently: three tests that each spanned the whole 2 s run
    /// report 2 s apiece, 6 s in all.
    private let concurrentXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <testsuites>
      <testsuite name="TestResults" tests="3" failures="0" time="2">
        <testcase classname="FooTests.A" name="a()" time="2"/>
        <testcase classname="FooTests.A" name="b()" time="2"/>
        <testcase classname="FooTests.B" name="c()" time="2"/>
      </testsuite>
      <testsuite name="Untimed" tests="1" failures="0">
        <testcase classname="FooTests.C" name="d()" time="5"/>
      </testsuite>
      <testsuite name="Serial" tests="4" failures="0" time="4">
        <testcase classname="FooTests.E" name="e()" time="1"/>
        <testsuite name="Nested" tests="2" time="1">
          <testcase classname="FooTests.N" name="n()" time="1"/>
          <testcase classname="FooTests.N" name="m()" time="1"/>
        </testsuite>
        <testcase classname="FooTests.E" name="f()" time="2"/>
      </testsuite>
    </testsuites>
    """

    @Test("A suite whose testcase times add up to more than its own time gives each test its share of the run")
    func concurrentSuiteIsScaledToItsWallTime() throws {
        let report = try XUnitParser.parse(Data(concurrentXML.utf8)).get()
        let durations = report.testDurations
        #expect(durations.count == 8)
        for name in ["FooTests.A/a()", "FooTests.A/b()", "FooTests.B/c()"] {
            #expect(abs((durations[name] ?? 0) - 2.0 / 3) < 1e-9, "\(name): \(durations[name] as Any)")
        }
        #expect(durations["FooTests.C/d()"] == 5, "a suite that states no time keeps the measured value")
        #expect(
            durations["FooTests.E/e()"] == 1 && durations["FooTests.E/f()"] == 2, "a suite whose tests ran one after another keeps them"
        )
        #expect(durations["FooTests.N/n()"] == 0.5 && durations["FooTests.N/m()"] == 0.5, "a nested suite is scaled by its own time")
    }

    /// The limit path end to end: a 10 s baseline of 100 concurrent tests, each spanning the whole run. One
    /// of them, run alone, is bounded from its share (0.1 s), not from the 10 s it spent waiting.
    @Test("A test of a concurrent baseline narrows its limit below the whole-suite one")
    func concurrentBaselineNarrowsTheLimit() throws {
        let cases = (0 ..< 100).map { #"<testcase classname="FooTests.S" name="t\#($0)()" time="10"/>"# }.joined()
        let xml = #"<testsuites><testsuite name="TestResults" tests="100" time="10">\#(cases)</testsuite></testsuites>"#
        let durations = try XUnitParser.parse(Data(xml.utf8)).get().testDurations
        let timeouts = TimeoutController(settings: TimeoutSettings()).recordingBaseline(durationSeconds: 10, testDurations: durations)
        let one: Set = [TestIdentifier(target: "FooTests", qualifiedName: "S/t0()")]
        #expect(timeouts.mutantLimitSeconds == 90)
        #expect(abs(timeouts.mutantLimitSeconds(selectedTests: one) - 60.3) < 1e-6, "\(timeouts.mutantLimitSeconds(selectedTests: one))")
        #expect(timeouts.isNarrowed(limit: timeouts.mutantLimitSeconds(selectedTests: one), selectedTests: one))
    }

    @Test("The durations of every report SwiftPM wrote are merged, and none written is nil")
    func mergedAcrossReports() throws {
        let directory = TestTemp.root.appendingPathComponent("xunit-durations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = directory.appendingPathComponent("out.xml")
        #expect(XUnitParser.observe(requestedOutput: requested).testDurations == nil)
        try Data(xml.utf8).write(to: requested)
        try Data(xml.utf8).write(to: XUnitParser.swiftTestingSiblingPath(for: requested))
        #expect(XUnitParser.observe(requestedOutput: requested).testDurations?["FooTests.SubTests/testSub()"] == 5.5)
    }

    @Test("A test run's durations are not part of its record")
    func durationsAreNotEncoded() throws {
        var result = TestRunResult(
            status: .passed, summary: nil,
            command: CommandRecord(executable: "/usr/bin/true", arguments: [], workingDirectory: "/"),
            resultArtifactPath: nil, diagnosis: "ok", cleanupVerified: true
        )
        result.testDurations = ["A/b": 1]
        let data = try JSONEncoder().encode(result)
        #expect(!String(decoding: data, as: UTF8.self).contains("testDurations"))
        #expect(try JSONDecoder().decode(TestRunResult.self, from: data).testDurations == nil)
    }

    @Test("A passing SwiftPM run carries the durations of the Swift Testing report it wrote")
    func passingClassificationCarriesDurations() throws {
        let directory = TestTemp.root.appendingPathComponent("classify-durations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = directory.appendingPathComponent("out.xml")
        try Data(xml.utf8).write(to: XUnitParser.swiftTestingSiblingPath(for: requested))
        let process = ProcessResult(
            exitCode: 0, standardOutput: Data(), standardError: Data(),
            durationSeconds: 0.01, timedOut: false, terminatingSignal: nil, outputComplete: true
        )
        let command = CommandRecording.record(
            executable: "/usr/bin/swift", arguments: ["test"], workingDirectory: directory, result: nil
        )
        let run = SwiftPackageMacOSAdapter.classify(result: process, command: command, xunitOutput: requested)
        #expect(run.status == .passed)
        #expect(run.testDurations?["FooTests.SubTests/testSub()"] == 2.75)
    }
}
