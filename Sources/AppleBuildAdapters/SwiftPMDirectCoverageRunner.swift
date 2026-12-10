import Foundation
import MutationExecution
import SwiftPMToolchain

/// Runs one Swift Testing test directly through SwiftPM's own `swiftpm-testing-helper`, bypassing
/// `swift test`'s CLI and package-graph layer, with a per-test `LLVM_PROFILE_FILE`, so per-test
/// coverage attribution does not need a `swift test --skip-build --filter <id>` process per test.
///
/// The helper is launched with the command line `swift test` itself gives it (confirmed by a test
/// that prints `CommandLine.arguments` under both launches): `--test-bundle-path <bundle>`, then
/// swift test's own arguments in the order `runTests` gives them (`--enable-code-coverage --skip-build
/// --xunit-output <report> --filter <f>`), then the bundle again and `--testing-library swift-testing`.
/// On Linux there is no helper: the test ELF is run with those arguments and the library selector. A test whose code reads
/// the command line therefore runs the same lines here as in a serial measurement; extra flags of
/// our own (an event-stream path, say) would break that, so evidence is the xunit report, the same
/// one the serial path's shortfall check reads.
///
/// Every unit runs with `--no-parallel`: the tests of a suite, and the cases of one parameterized test, must not interleave, or
/// the lines a unit executes vary from run to run and so would the covering sets built from them. A mutant run still gives
/// Swift Testing its default parallelism: a line reached only through interleaving is deliberately not credited,
/// because interleaving is not reproducible, and crediting it only sometimes made the covering set vary per run.
///
/// Paths and mechanisms were confirmed against the real toolchain:
/// - `swiftpm-testing-helper` lives under `xcode-select -p`'s `Toolchains/XcodeDefault.xctoolchain`.
/// - It needs `Testing.framework`, `XCTestCore.framework`/`XCTestSupport.framework` and
///   `libXCTestSwiftSupport.dylib` on `DYLD_FRAMEWORK_PATH`/`DYLD_LIBRARY_PATH` to load the bundle.
/// - A direct run of an LLVM-instrumented binary honors `LLVM_PROFILE_FILE` as a literal path, one
///   process, one profile (`xcodebuild -enableCodeCoverage` does not).
enum SwiftPMDirectCoverageRunner {
    struct Outcome: Sendable, Equatable {
        /// Where this one test's raw LLVM profile was written; confirmed to exist before returning.
        let profileURL: URL
    }

    enum RunResult: Sendable, Equatable {
        case succeeded(Outcome)
        /// Anything short of "exactly this test ran, passed, and left a profile": a launch failure, a
        /// timeout, a missing or unexpected report, a skipped test, or a missing profile. Never partial;
        /// the caller measures the unit the ordinary way instead.
        case unavailable(reason: String)
    }

    /// - Parameters:
    ///   - testBundleBinary: the Mach-O binary inside the `.xctest` bundle (`dlopen` needs a file).
    ///   - filter: the anchored `swift test --filter` regex selecting exactly the tests to run.
    ///   - expectedTestCount: how many tests that filter selects; the report must account for exactly that many.
    ///   - leadingArguments: what the serial measurement's `swift test` is given before its coverage flags (the
    ///     job count, the host's build-system flags): `swift test` forwards them to the helper, so they are part
    ///     of the command line the tests can read.
    ///   - scratchDirectory: where this run's report and `.profraw` are written; caller-owned.
    ///   - developerRoot: `xcode-select -p`'s output, injectable for tests; `nil` discovers it.
    static func run(
        testBundleBinary: URL,
        filter: String,
        expectedTestCount: Int,
        leadingArguments: [String] = [],
        workingDirectory: URL,
        scratchDirectory: URL,
        timeoutSeconds: Double,
        developerRoot: URL? = nil,
        processRunner: ProcessRunner = defaultProcessRunner
    ) async -> RunResult {
        let launch: SwiftPMTestingHelper.Launch
        switch await SwiftPMTestingHelper.locate(
            testBundleBinary: testBundleBinary, developerRoot: developerRoot, processRunner: processRunner
        ) {
        case let .unavailable(reason): return .unavailable(reason: reason)
        case let .found(found): launch = found
        }

        let runID = UUID().uuidString
        // swift test hands the helper `<requested stem>-swift-testing.xml`; the same name here.
        let requestedReport = scratchDirectory.appendingPathComponent("mutantkit-xunit-\(runID).xml")
        let report = XUnitParser.swiftTestingSiblingPath(for: requestedReport)
        let profileURL = scratchDirectory.appendingPathComponent("profile-\(runID).profraw")
        try? FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)

        let environment = launch.environment.merging(["LLVM_PROFILE_FILE": profileURL.path]) { _, new in new }

        let result: ProcessResult
        do {
            result = try await ProcessSupervisor.run(
                executable: launch.helper.path,
                arguments: arguments(
                    testBundleBinary: testBundleBinary, filter: filter, report: report, leadingArguments: leadingArguments
                ),
                workingDirectory: workingDirectory,
                environment: environment,
                timeoutSeconds: timeoutSeconds
            )
        } catch {
            return .unavailable(reason: "could not launch swiftpm-testing-helper: \(error)")
        }
        defer { try? FileManager.default.removeItem(at: report) }

        // Exit status is authority on its own, independent of what the report claims.
        guard result.succeeded else {
            return .unavailable(reason: "swiftpm-testing-helper did not exit successfully (exit \(result.exitStatusDescription))")
        }
        guard result.outputComplete else {
            return .unavailable(reason: "swiftpm-testing-helper's own output could not be fully captured")
        }
        if let reason = disqualifyingReason(expectedTestCount: expectedTestCount, report: XUnitParser.readSwiftTesting(report).report) {
            return .unavailable(reason: reason)
        }
        guard FileManager.default.fileExists(atPath: profileURL.path) else {
            return .unavailable(reason: "no coverage profile was written to \(profileURL.path)")
        }
        return .succeeded(Outcome(profileURL: profileURL))
    }

    /// The helper's command line as `swift test --enable-code-coverage --skip-build --xunit-output <x>
    /// --filter <f>` gives it (see the type's doc comment).
    static func arguments(
        testBundleBinary: URL, filter: String, report: URL, leadingArguments: [String] = [],
        platform: HostPlatform = .current
    ) -> [String] {
        SwiftPMTestingHelper.commandLine(
            testBundleBinary: testBundleBinary,
            swiftTestArguments: leadingArguments + [
                "--enable-code-coverage", "--skip-build", "--xunit-output", report.path,
                "--no-parallel", "--filter", filter
            ],
            platform: platform
        )
    }

    /// `nil` when `report` proves exactly `expectedTestCount` tests ran and all passed; otherwise the reason
    /// it does not. A filter that selected nothing exits non-zero (caught earlier) and one that selected
    /// more or fewer reports another count; a skipped test executed nothing and is left to the ordinary path.
    static func disqualifyingReason(expectedTestCount: Int, report: XUnitParser.Report?) -> String? {
        guard let report else { return "no Swift Testing report was written" }
        guard report.total == expectedTestCount, report.testcaseCount <= expectedTestCount else {
            return "the isolated run reported \(report.total) tests, not the \(expectedTestCount) selected"
        }
        guard report.skipped == 0 else { return "the isolated run reported a skipped test" }
        guard report.failed == 0, report.failingTests.isEmpty else {
            return "the isolated run reported a failure (parity with the serial oracle)"
        }
        return nil
    }
}
