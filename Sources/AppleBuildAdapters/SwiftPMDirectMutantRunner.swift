import Foundation
import MutationExecution
import SwiftPMToolchain

/// Runs one mutant's selected Swift Testing tests through `swiftpm-testing-helper` directly, with the command
/// line `swift test --skip-build --parallel --num-workers 1 --filter <f>… --xunit-output <x>` hands it, so the
/// tests see the same arguments and working directory and write the same xunit report as under `swift test`,
/// without paying for `swift test`'s own start-up (package graph load, build-system checks, listing XCTest).
///
/// Only a run whose outcome `swift test` would have reported identically is accepted (`isAuthoritative`); the
/// caller repeats anything else with `swift test`, which stays the authority for crashes in particular
/// (its own crash diagnostic is the provenance the crash confirmation needs).
enum SwiftPMDirectMutantRunner {
    struct Launched {
        let result: ProcessResult
        let executable: String
        let arguments: [String]
        /// The path `swift test --xunit-output` would have been given; the helper writes its `-swift-testing` sibling.
        let requestedReport: URL
    }

    /// The helper's command line as `swift test` gives it: the bundle, `swift test`'s own flags in its own
    /// order, the bundle again, and the library selector.
    static func arguments(
        testBundleBinary: URL, leadingArguments: [String], parallelismFlags: [String], filters: [String], report: URL,
        platform: HostPlatform = .current
    ) -> [String] {
        SwiftPMTestingHelper.commandLine(
            testBundleBinary: testBundleBinary,
            swiftTestArguments: leadingArguments + ["--skip-build", "--xunit-output", report.path] + parallelismFlags
                + filters.flatMap { ["--filter", $0] },
            platform: platform
        )
    }

    /// What `swift test --xunit-output <requested>` hands the helper: the Swift Testing sibling of the requested
    /// path. Handing it `requested` itself would leave the report where `classify` does not look.
    static func helperReportPath(requested: URL) -> URL {
        XUnitParser.swiftTestingSiblingPath(for: requested)
    }

    /// What to run and where; the helper's own command line is derived from it.
    struct Request {
        let testBundleBinary: URL
        let leadingArguments: [String]
        let parallelismFlags: [String]
        let filters: [String]
        let extraEnvironment: [String: String]
        let workingDirectory: URL
        let reportDirectory: URL
        let timeoutSeconds: Double
        let terminationGracePeriodSeconds: Double
    }

    /// `nil` when the helper could not be found or launched (nothing ran).
    static func launch(
        _ request: Request, developerRoot: URL? = nil, processRunner: ProcessRunner = defaultProcessRunner
    ) async -> Launched? {
        guard case let .found(helper) = await SwiftPMTestingHelper.locate(
            testBundleBinary: request.testBundleBinary, developerRoot: developerRoot, processRunner: processRunner
        ) else { return nil }
        let requestedReport = request.reportDirectory.appendingPathComponent("mutantkit-xunit-\(UUID().uuidString).xml")
        let arguments = arguments(
            testBundleBinary: request.testBundleBinary, leadingArguments: request.leadingArguments,
            parallelismFlags: request.parallelismFlags, filters: request.filters,
            report: helperReportPath(requested: requestedReport)
        )
        let environment = helper.environment.merging(request.extraEnvironment) { _, new in new }
        guard let result = try? await ProcessSupervisor.run(
            executable: helper.helper.path, arguments: arguments, workingDirectory: request.workingDirectory,
            environment: environment, timeoutSeconds: request.timeoutSeconds,
            terminationGracePeriodSeconds: request.terminationGracePeriodSeconds
        ) else { return nil }
        return Launched(result: result, executable: helper.helper.path, arguments: arguments, requestedReport: requestedReport)
    }

    /// Whether `swift test` would have classified this process outcome the same way: a timeout, or an exit
    /// status of 0 or 1 that was fully observed. A signal (`swift test` reports it through its own diagnostic),
    /// any other status, or output that may be incomplete is left to `swift test`.
    static func isAuthoritative(_ result: ProcessResult) -> Bool {
        if result.timedOut { return true }
        guard result.terminatingSignal == nil, result.exitStatusAvailable, result.outputComplete else { return false }
        return result.exitCode == 0 || result.exitCode == 1
    }
}
