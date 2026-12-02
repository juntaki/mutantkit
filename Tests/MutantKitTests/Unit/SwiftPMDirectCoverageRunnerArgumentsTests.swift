@testable import AppleBuildAdapters
import Foundation
import MutationExecution
@testable import SwiftPMToolchain
import Testing

@Suite("The direct coverage run gives the helper the command line swift test gives it")
struct SwiftPMDirectCoverageRunnerArgumentsTests {
    private let test = TestIdentifier(target: "WidgetsTests", qualifiedName: "WidgetsTests/widgetAPasses()")
    private let bundle = URL(fileURLWithPath: "/p/.build/debug/WidgetsTests.xctest/Contents/MacOS/WidgetsTests")

    /// Observed by a test printing `CommandLine.arguments` under `swift test --skip-build
    /// --enable-code-coverage --filter F --xunit-output X`: code that reads its command line must
    /// see the same one in the direct run, or the lines it executes differ from the serial measurement.
    @Test("argv is swift test's own, with the bundle repeated and the library named last")
    func argumentsMatchSwiftTest() {
        let report = URL(fileURLWithPath: "/s/x-swift-testing.xml")
        let filter = test.swiftTestFilterArgument
        let arguments = SwiftPMDirectCoverageRunner.arguments(testBundleBinary: bundle, filter: filter, report: report)
        #expect(arguments == [
            "--test-bundle-path", bundle.path,
            "--enable-code-coverage", "--skip-build",
            "--xunit-output", "/s/x-swift-testing.xml",
            "--no-parallel", "--filter", test.swiftTestFilterArgument,
            bundle.path,
            "--testing-library", "swift-testing"
        ])
        #expect(!arguments.contains { $0.contains("event-stream") })

        // Observed with `swift test -j 3 ...`: the job count follows the bundle path, before the coverage flags.
        let withJobs = SwiftPMDirectCoverageRunner.arguments(
            testBundleBinary: bundle, filter: filter, report: report, leadingArguments: ["-j", "3"]
        )
        #expect(Array(withJobs.prefix(4)) == ["--test-bundle-path", bundle.path, "-j", "3"])
        #expect(withJobs.dropFirst(4).first == "--enable-code-coverage")
    }

    /// Observed with strace under `swift test -j 3 --build-system native --enable-code-coverage --skip-build
    /// --xunit-output X --filter F` on Linux (Swift 6.4.2): the test ELF is run with swift test's arguments as
    /// they were given, then `--testing-library swift-testing`; there is no helper and no bundle path.
    @Test("on Linux argv is swift test's own arguments plus the library, with no bundle path")
    func linuxArgumentsMatchSwiftTest() {
        let elf = URL(fileURLWithPath: "/p/.build/debug/WidgetsPackageTests.xctest")
        let arguments = SwiftPMDirectCoverageRunner.arguments(
            testBundleBinary: elf, filter: "^F$", report: URL(fileURLWithPath: "/s/x-swift-testing.xml"),
            leadingArguments: ["-j", "3", "--build-system", "native"], platform: .linux
        )
        #expect(arguments == [
            "-j", "3", "--build-system", "native", "--enable-code-coverage", "--skip-build",
            "--xunit-output", "/s/x-swift-testing.xml", "--no-parallel", "--filter", "^F$", "--testing-library", "swift-testing"
        ])
    }

    /// The tests of a suite, and the cases of one parameterized test, run concurrently by default; interleaved,
    /// the lines a unit executes differ from run to run (6 runs of one suite: 3-4 distinct line sets, serial: 1).
    @Test("Every unit's tests run one after another, right before --filter as runTests puts the parallelism flags")
    func everyUnitRunsSerially() throws {
        let report = URL(fileURLWithPath: "/s/x-swift-testing.xml")
        for platform in [HostPlatform.macOS, .linux] {
            let arguments = SwiftPMDirectCoverageRunner.arguments(
                testBundleBinary: bundle, filter: test.swiftTestFilterArgument, report: report, platform: platform
            )
            let filterIndex = try #require(arguments.firstIndex(of: "--filter"))
            #expect(arguments[filterIndex - 1] == "--no-parallel")
            #expect(arguments.filter { $0 == "--no-parallel" }.count == 1)
        }
    }

    @Test("A measured test's lines are unioned with what every swift test run executes")
    func ambientIsUnioned() {
        let measured = CoverageMap(executedLines: ["A.swift": [1]], source: "s", mappedLines: ["A.swift": [1, 2]])
        let ambient = CoverageMap(executedLines: ["A.swift": [2], "B.swift": [5]], source: "s", mappedLines: ["B.swift": [5, 6]])
        let merged = SwiftPackageMacOSAdapter.merged(measured, with: ambient)
        #expect(merged.executedLines == ["A.swift": [1, 2], "B.swift": [5]])
        #expect(merged.mappedLines == ["A.swift": [1, 2], "B.swift": [5, 6]])
    }

    private func report(total: Int = 1, failed: Int = 0, skipped: Int = 0, cases: Int = 1) -> XUnitParser.Report {
        var report = XUnitParser.Report()
        report.total = total
        report.failed = failed
        report.skipped = skipped
        report.testcaseCount = cases
        if failed > 0 { report.failingTests = ["x"] }
        return report
    }

    @Test("Only a report of exactly one passed, unskipped test is accepted")
    func evidence() {
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 1, report: report()) == nil)
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 1, report: nil) != nil)
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 1, report: report(total: 0, cases: 0)) != nil)
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 1, report: report(total: 2, cases: 2)) != nil)
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 2, report: report(total: 2, cases: 2)) == nil)
        let twoReported = report(total: 2, cases: 2)
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 3, report: twoReported) != nil)
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 1, report: report(failed: 1)) != nil)
        #expect(SwiftPMDirectCoverageRunner.disqualifyingReason(expectedTestCount: 1, report: report(skipped: 1)) != nil)
    }

    @Test("The export is restricted to the mutated sources when given, and to nothing else when not")
    func exportSources() {
        let profile = URL(fileURLWithPath: "/p.profdata")
        let binaries = [URL(fileURLWithPath: "/one"), URL(fileURLWithPath: "/two")]
        let scoped = LLVMCoverageExporter.exportArguments(
            profileData: profile, binaries: binaries, sources: [URL(fileURLWithPath: "/src/A.swift")]
        )
        #expect(scoped == ["export", "-skip-functions", "-instr-profile=/p.profdata", "/one", "-object", "/two", "/src/A.swift"])
        #expect(LLVMCoverageExporter.exportArguments(profileData: profile, binaries: binaries).last == "/two")
    }
}

@Suite("The direct coverage export binaries")
struct SwiftPMCoverageExportBinariesTests {
    @Test("On Linux the profile is exported against the one test image, without a bundle inventory")
    func linuxExportsAgainstTheImage() {
        let image = URL(fileURLWithPath: "/p/.build/debug/PPackageTests.xctest")
        #expect(SwiftPackageMacOSAdapter.coverageExportBinaries(
            testBinary: image, products: URL(fileURLWithPath: "/nonexistent"), platform: .linux
        ) == [image])
    }
}
