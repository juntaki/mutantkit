import Foundation
import MutationExecution
import MutationModel

//
// Extracted from `XcodeBuildAdapter.swift` as part of the execution-engine
// restructuring.
// `build(in:enableCoverage:extraArguments:)` moves here in full, unchanged
// body, becoming this type's own `build`.
//
// This is the structural enforcement of Structural Invariant 1 ("a build
// never leases a simulator"), not just a relocation: `BuildDriver`'s own
// stored-property list has no `SimulatorPool`, no `SimulatorLeaseCoordinator`,
// and no `resolvedDestination` field at all — a future editor who wanted this
// type to lease a device would have to add a stored property to a type whose
// entire reason for existing is not having one, a visible, reviewable diff
// rather than a silent one. `destination()` — a plain `String`, never a
// lease — stays a value the adapter computes and passes in as
// `buildDestination`, exactly as plan §6.6 describes.
//
// `schemeDiscoveryLogPath` is threaded through per call, not stored, for the
// same reason `XcodeSchemeResolver` and the adapter's own `resolveScheme`/
// `discoverSchemes` forwarders do: it is a mutable `var` on the adapter that
// tests set *after* construction (see `SchemeDiscoveryObservationLogTests`),
// so capturing its value at `BuildDriver`'s own construction time would stop
// observing later mutations.
//
// `projectArguments(in:)`/`derivedDataPath(in:)`/`productsDirectory(in:)` come from the one
// `XcodeInvocationShape` the adapter owns (it also feeds `XcodeSchemeResolver`).
//
// No behavior change: every argument, flag, and diagnosis string below is
// identical to the code this replaced. No unit test reaches `build(in:...)`
// directly — it was `private`, and remains reachable only through the
// adapter's own `build(in:enableCoverage:extraArguments:)` forwarder, which
// every one of its three original callers (`buildBaseline`/`buildMutant`,
// `buildSchemataChunk`, `readCoverage`) keeps calling unchanged — so this was
// verified by a manual side-by-side diff against the pre-extraction body,
// backed by `swift build --build-tests` (plan §7 Step 6's stated bar; no
// fast unit test reaches this code, same coverage gap as Steps 3-5).
//

/// Builds a scheme via `xcodebuild build-for-testing`. Never leases a
/// simulator — see this file's own header comment for how that is made a
/// structural fact, not an incidental one.
struct BuildDriver: Sendable {
    let shape: XcodeInvocationShape
    let configuration: Configuration
    /// Step 1's collaborator — build needs scheme resolution too. The same
    /// instance the adapter holds as `schemeResolver`, not a copy: unlike
    /// `projectArguments`/`derivedDataPath`, scheme resolution is a whole
    /// collaborator already, so there is no "duplicate the logic" choice to
    /// make here.
    let scheme: XcodeSchemeResolver
    /// The host's core count the job budget splits; a test injects its own.
    var cores: Int = ProcessInfo.processInfo.activeProcessorCount

    /// The `xcodebuild build-for-testing` command line, `-jobs` included.
    func buildForTestingArguments(
        in workspace: URL, scheme resolvedScheme: String, buildDestination: String, derivedData: URL,
        enableCoverage: Bool, extraArguments: [String]
    ) -> [String] {
        // `build-for-testing`, not `build`: it produces the test bundles *and* the
        // `.xctestrun` that `test-without-building` needs, which is what lets the
        // build and test phases be timed and classified separately.
        var arguments = shape.projectArguments(in: workspace) + [
            "build-for-testing",
            "-scheme", resolvedScheme,
            "-destination", buildDestination,
            "-derivedDataPath", derivedData.path
        ] + JobBudget(execution: configuration.execution, cores: cores).xcodebuildArguments(coverage: enableCoverage)
        // Build-setting overrides (e.g. XcodeLinkerInjector's OTHER_LDFLAGS/
        // LIBRARY_SEARCH_PATHS) go last, matching xcodebuild's own
        // convention of trailing NAME=value pairs after every flag.
        arguments.append(contentsOf: extraArguments)
        if enableCoverage {
            arguments.append(contentsOf: ["-enableCodeCoverage", "YES"])
        }
        return arguments
    }

    /// - Parameter enableCoverage: adds `-enableCodeCoverage YES` to
    ///   `build-for-testing` itself. Confirmed necessary, not just the test
    ///   invocation's own `-enableCodeCoverage YES`, on a real Xcode
    ///   project (a hand-authored `.xcodeproj`, not an auto-generated
    ///   SwiftPM scheme): source-based coverage is compiled in, and a
    ///   binary `build-for-testing` produced without the flag has no
    ///   instrumentation for `test-without-building` to retroactively turn
    ///   on — confirmed by a bundle whose `content-availability` reported
    ///   `hasCoverage: false` despite the test-time flag. Only ever used
    ///   for the dedicated coverage rebuild in `readCoverage`/
    ///   `measurePerTestCoverage`, never for `buildBaseline`/`buildMutant`:
    ///   an instrumented baseline's product hash would differ from every
    ///   mutant's uninstrumented one purely from the added profiling
    ///   counters, making every mutant look "activated" whether or not its
    ///   own edit actually reached the binary — the same reason
    ///   `SwiftPackageMacOSAdapter` captures its baseline's hash *before*
    ///   the coverage-instrumented test rebuild rather than after.
    func build(
        in workspace: URL,
        buildDestination: String,
        schemeDiscoveryLogPath: String?,
        enableCoverage: Bool = false,
        extraArguments: [String] = []
    ) async throws -> BuildArtifact {
        let resolvedScheme = try await scheme.resolve(in: workspace, logPath: schemeDiscoveryLogPath)
        let derivedData = shape.derivedDataPath(in: workspace)

        let arguments = buildForTestingArguments(
            in: workspace, scheme: resolvedScheme, buildDestination: buildDestination, derivedData: derivedData,
            enableCoverage: enableCoverage, extraArguments: extraArguments
        )

        let result: ProcessResult
        do {
            result = try await ProcessSupervisor.run(
                executable: ToolPaths.xcodebuild,
                arguments: arguments,
                workingDirectory: workspace,
                timeoutSeconds: configuration.timeouts.baselineSeconds,
                terminationGracePeriodSeconds: configuration.timeouts.terminationGracePeriodSeconds
            )
        } catch {
            throw BuildFailure(
                kind: .infrastructure,
                diagnosis: "Could not launch xcodebuild: \(error)",
                command: CommandRecording.record(
                    executable: ToolPaths.xcodebuild,
                    arguments: arguments,
                    workingDirectory: workspace,
                    result: nil
                ),
                output: ""
            )
        }

        let command = CommandRecording.record(
            executable: ToolPaths.xcodebuild,
            arguments: arguments,
            workingDirectory: workspace,
            result: result
        )

        guard result.succeeded else {
            throw BuildClassifier.failure(from: result, command: command)
        }

        let products = shape.productsDirectory(in: workspace)
        let xctestrun = try XCTestRunLocator.locate(in: products, command: command)

        let fingerprint = TestProductHasher.hash(productsDirectory: products, workspaceRoot: workspace)
        return BuildArtifact(
            productsDirectory: products,
            productHash: fingerprint?.content,
            productInventory: fingerprint?.inventory,
            xctestrunPath: xctestrun,
            command: command
        )
    }
}
