import AppleBuildAdapters
import ArgumentParser
import Foundation
import MutationModel

extension RunCommand {
    /// After the reports are written (the summary leads with the same line): a run dominated by
    /// infrastructure results must not exit 0.
    static func enforceInfrastructurePolicy(_ report: RunReport) throws {
        let policy = InfrastructureResultPolicy(report: report)
        guard policy.exceedsThreshold, let headline = policy.headline else { return }
        StderrDiagnostics.error(
            headline + " Check the infrastructure diagnoses in the report (and `mutantkit doctor`), fix the environment, and rerun."
        )
        throw ExitCode(MutantKitExit.infrastructureDominated)
    }

    /// Before any sandbox, build or mutant: `--strategy schemata` without a usable runtime would
    /// otherwise run every mutant into an instant infrastructure failure. Checks the one platform the
    /// build will link (the same resolution `buildSchemataChunk` does); a destination with no runtime
    /// platform is left to that build's own `unsupportedDestination` error.
    static func requireSchemataRuntime(
        destination: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableURL: URL? = MutantKitInstallLocation.executableURL()
    ) throws {
        let platform: SchemataRuntimePlatform
        if let destination {
            guard let resolved = SchemataRuntimePlatform.resolve(destination: destination) else { return }
            platform = resolved
        } else {
            platform = .host
        }
        do {
            _ = try SchemataRuntimeLibraryLocator.locate(for: platform, environment: environment, executableURL: executableURL)
        } catch {
            StderrDiagnostics.error(
                "schemata execution was requested but its \(platform.rawValue) runtime is not usable, so no mutant was attempted: "
                    + "\(error)\nUse a released mutantkit install (it bundles the runtime), or set "
                    + "\(SchemataRuntimeLibraryLocator.overrideEnvironmentVariable) to a directory containing "
                    + "\(SchemataRuntimeLibraryLocator.libraryFileName) (local builds: `swift build --product MutantKitSchemataRuntime`). "
                    + "Or run with the isolated strategy, which needs no runtime."
            )
            throw ExitCode(MutantKitExit.operationalError)
        }
    }
}
