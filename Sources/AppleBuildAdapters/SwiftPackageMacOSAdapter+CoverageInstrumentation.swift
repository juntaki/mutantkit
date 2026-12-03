import Foundation
import MutationExecution
import MutationModel

extension SwiftPackageMacOSAdapter {
    /// Wraps the initializer of every `static let` and global in a closure so the instrumented build
    /// records the lines no test could otherwise be shown to have run (see
    /// `StaticInitializerCoverageWrapper`). Returns `nil`, with the sources untouched, when there is
    /// nothing to wrap or the rewritten package does not build with coverage: the measurement then
    /// proceeds exactly as it did without this step.
    func instrumentStaticInitializers(in workspace: URL, timeoutSeconds: Double) async -> StaticInitializerInstrumentation? {
        let package = resolvedWorkspace(workspace)
        let sources = package.appendingPathComponent("Sources", isDirectory: true)
        guard let paths = try? FileManager.default.subpathsOfDirectory(atPath: sources.path) else { return nil }

        let urls = paths.filter { $0.hasSuffix(".swift") }.sorted().map { sources.appendingPathComponent($0) }
        guard let instrumentation = StaticInitializerInstrumentation.rewrite(urls) else { return nil }
        let built = try? await ProcessSupervisor.run(
            executable: ToolPaths.swift.executable,
            arguments: ToolPaths.swiftBuilding(
                ["build", "--build-tests", "--enable-code-coverage"] + jobBudget.swiftArguments(coverage: true)
            ),
            workingDirectory: package,
            timeoutSeconds: timeoutSeconds,
            terminationGracePeriodSeconds: configuration.timeouts.terminationGracePeriodSeconds
        )
        guard built?.succeeded == true else {
            instrumentation.restoreReportingFailures()
            return nil
        }
        return instrumentation
    }
}
