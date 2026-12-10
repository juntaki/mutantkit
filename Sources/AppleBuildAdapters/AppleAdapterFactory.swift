import Foundation
import MutationExecution
import MutationModel
import SwiftPMToolchain

/// Chooses the adapter for a project.
///
/// The whole point of this type is that the choice is made once, from evidence,
/// and is explainable afterwards. Getting it wrong is not a loud failure: a
/// package for iOS pushed through `swift test` produces a wall of errors about
/// missing modules that look like the user's fault, and an unexplained choice
/// gives them nothing to argue with.
public enum AppleAdapterFactory {
    /// A project kind this host cannot build at all.
    public struct UnsupportedHostError: Error, CustomStringConvertible, Equatable {
        public let kind: ProjectKind

        public var description: String {
            "A project of kind `\(kind.rawValue)` needs Xcode (`xcodebuild`, simulators), which exists only on macOS. "
                + "On Linux only a Swift package built with `swift build` / `swift test` is supported "
                + "(`project.kind: swiftPackageMacOS`, or a package that declares a host platform)."
        }
    }

    /// Refuses, before anything is built, a kind that needs Xcode on a host without it.
    static func requireHostSupport(for kind: ProjectKind, platform: HostPlatform = .current) throws {
        switch (platform, kind) {
        case (.linux, .xcodeProject), (.linux, .xcodeWorkspace), (.linux, .swiftPackageApple):
            throw UnsupportedHostError(kind: kind)
        default:
            return
        }
    }

    /// The adapter, plus how the project was identified.
    public struct Resolution: Sendable {
        public let adapter: any ProjectAdapter
        /// The layout `adapter` was built with, once one is resolved (see
        /// `withSandboxLayout(_:resolution:configuration:)`).
        public let sandboxLayout: SandboxLayout?
        /// The invocation context `adapter` was built from; consumers read
        /// root, package directory, container, scheme and destination here.
        public let context: ResolvedInvocationContext

        public var detection: ProjectDetection { context.detection }

        public init(adapter: any ProjectAdapter, context: ResolvedInvocationContext, sandboxLayout: SandboxLayout? = nil) {
            self.adapter = adapter
            self.context = context
            self.sandboxLayout = sandboxLayout
        }
    }

    /// Resolves an adapter, detecting the project kind when configuration says `.auto`.
    ///
    /// `directory` is the real project root — detection reads what is on disk, so
    /// it cannot run against a sandbox copy that only holds sources.
    ///
    /// For any kind that builds through `xcodebuild`, this also resolves the
    /// destination to a concrete device exactly once here — see
    /// `DestinationResolver` — so every caller of `resolve` (`mutantkit run`,
    /// `reproduce`, `doctor`) gets the same one-time-resolved destination for
    /// free, rather than each needing its own copy of this step.
    ///
    /// `manifestDumps`, when given, keeps the package manifest evaluation
    /// detection makes for local-package discovery to reuse.
    public static func resolve(
        configuration: Configuration,
        in directory: URL,
        manifestDumps: SwiftPMManifestDumps? = nil
    ) async throws -> Resolution {
        try await resolve(
            configuration: configuration, in: directory, manifestDumps: manifestDumps, processRunner: defaultProcessRunner,
            schemeDiscoveryLogPath: ProcessInfo.processInfo.environment[SchemeDiscoveryObservationLog.environmentVariable]
        )
    }

    /// `resolve` with the `xcodebuild`/`simctl` runner injectable, so a test can
    /// drive the whole resolution against a fake tool.
    static func resolve(
        configuration: Configuration,
        in directory: URL,
        manifestDumps: SwiftPMManifestDumps? = nil,
        processRunner: @escaping ProcessRunner,
        schemeDiscoveryLogPath: String?
    ) async throws -> Resolution {
        let detection = try await detect(configuration: configuration, in: directory, manifestDumps: manifestDumps)
        try requireHostSupport(for: detection.kind)
        let (resolvedDestination, resolvedScheme) = try await resolveDestinationIfNeeded(
            for: detection, configuration: configuration, in: directory,
            processRunner: processRunner, schemeDiscoveryLogPath: schemeDiscoveryLogPath
        )
        let context = ResolvedInvocationContext(
            projectRoot: directory, projectPath: configuration.project.path, detection: detection,
            scheme: resolvedScheme ?? configuration.project.scheme,
            schemeSource: configuration.project.scheme == nil ? .autoResolved : .configured,
            resolvedDestination: resolvedDestination
        )
        return Resolution(adapter: adapter(for: context, configuration: configuration), context: context)
    }

    /// Resolves an adapter using a destination already resolved by an
    /// earlier run — see `RunManifest` — instead of resolving one fresh.
    ///
    /// `mutantkit reproduce --replay` is the caller: it wants the exact device
    /// the original run recorded, not whatever `DestinationResolver` would
    /// answer *now*, which can differ if the machine's simulator inventory
    /// changed since. `resolve(configuration:in:)`'s own resolution is
    /// skipped entirely, not merely overridden after the fact. The one `simctl`
    /// read left is for a main-format manifest that recorded no platform: the
    /// recorded UDID is looked up in the live catalog for its platform, and
    /// replay fails closed if that device is gone.
    public static func resolve(
        configuration: Configuration,
        in directory: URL,
        replaying resolvedDestination: ResolvedDestination
    ) async throws -> Resolution {
        let detection = try await detect(configuration: configuration, in: directory, manifestDumps: nil)
        try requireHostSupport(for: detection.kind)
        let completed = try await DestinationResolver.completingForReplay(
            resolvedDestination, using: SimulatorPool(workingDirectory: directory)
        )
        let context = ResolvedInvocationContext(
            projectRoot: directory, projectPath: configuration.project.path, detection: detection,
            scheme: configuration.project.scheme, resolvedDestination: completed
        )
        return Resolution(adapter: adapter(for: context, configuration: configuration), context: context)
    }

    /// Builds the adapter for an already-known kind.
    ///
    /// The adapter re-resolves `context`'s container against each sandbox
    /// (relative to `context.projectRoot`); without that, builds would read
    /// the user's unmutated sources.
    public static func adapter(
        for context: ResolvedInvocationContext,
        configuration: Configuration,
        workerDevicesByWorkspace: [String: SimulatorDevice]? = nil,
        sandboxLayout: SandboxLayout? = nil,
        simulators: SimulatorPool? = nil
    ) -> any ProjectAdapter {
        switch context.kind {
        case .swiftPackageMacOS:
            SwiftPackageMacOSProjectAdapter(configuration: configuration, sandboxLayout: sandboxLayout)

        case .swiftPackageApple, .xcodeProject, .xcodeWorkspace:
            XcodeBuildProjectAdapter(
                configuration: configuration.settingScheme(context.scheme),
                schemeSource: context.schemeSource,
                kind: context.kind,
                projectFile: context.detection.projectFile,
                projectRoot: context.projectRoot,
                resolvedDestination: context.resolvedDestination,
                workerDevicesByWorkspace: workerDevicesByWorkspace,
                sandboxLayout: sandboxLayout,
                simulators: simulators
            )

        case .auto:
            // Unreachable via `resolve`, which resolves `.auto` before it gets here.
            // The host adapter is the safe fallback: it fails loudly and cheaply
            // rather than launching a simulator against a guess.
            SwiftPackageMacOSProjectAdapter(configuration: configuration, sandboxLayout: sandboxLayout)
        }
    }

    /// The destination an `xcodebuild`-based kind will build and test
    /// against, resolved once — `nil` for a kind that never launches a
    /// simulator at all.
    ///
    /// Shares `XcodeBuildAdapter.defaultDestination(for:)`'s last-resort
    /// guess (not a separate copy of it — the two drifted apart once
    /// before, a real cross-entry-point inconsistency; see that function's
    /// own doc comment) so the destination this resolves is the same one an
    /// adapter constructed without a `resolvedDestination` would have
    /// derived on its own — resolution changes *when* the answer is
    /// computed and how many times, not what the answer is.
    ///
    /// Also returns the scheme resolved on the way (nil when none was needed
    /// or none could be named): one listing per invocation, reused by the
    /// destination probe and, through the adapter built from the context
    /// (`adapter(for:configuration:)`), by the baseline.
    static func resolveDestinationIfNeeded(
        for detection: ProjectDetection,
        configuration: Configuration,
        in directory: URL,
        processRunner: @escaping ProcessRunner = defaultProcessRunner,
        schemeDiscoveryLogPath: String? =
            ProcessInfo.processInfo.environment[SchemeDiscoveryObservationLog.environmentVariable]
    ) async throws -> (destination: ResolvedDestination?, scheme: String?) {
        let kind = detection.kind
        switch kind {
        case .swiftPackageMacOS, .auto:
            return (nil, nil)
        case .swiftPackageApple, .xcodeProject, .xcodeWorkspace:
            let configured = configuration.project.destination
            let requested = configured ?? DestinationResolver.defaultDestination(for: kind)
            let pool = SimulatorPool(workingDirectory: directory, processRunner: processRunner)
            var schemeDestinations: SchemeDestinations?
            var resolvedScheme: String?
            if DestinationResolver.isSimulatorDestination(requested) {
                (resolvedScheme, schemeDestinations) = try await probeScheme(
                    detection: detection, configuration: configuration, in: directory,
                    processRunner: processRunner, schemeDiscoveryLogPath: schemeDiscoveryLogPath
                )
            }
            let destination = try await DestinationResolver.resolve(
                requested, using: pool, schemeDestinations: schemeDestinations, isBuiltInDefault: configured == nil
            )
            return (destination, resolvedScheme)
        }
    }

    /// Resolves the invocation's scheme with ONE `xcodebuild -list` (logged to
    /// the scheme-discovery log like every other listing) and probes that
    /// scheme's destinations; the probe runs no listing of its own.
    static func probeScheme(
        detection: ProjectDetection,
        configuration: Configuration,
        in directory: URL,
        processRunner: @escaping ProcessRunner = defaultProcessRunner,
        schemeDiscoveryLogPath: String? =
            ProcessInfo.processInfo.environment[SchemeDiscoveryObservationLog.environmentVariable]
    ) async throws -> (scheme: String?, destinations: SchemeDestinations?) {
        let shape = XcodeInvocationShape(
            kind: detection.kind, container: detection.projectFile, projectRoot: directory,
            configuredDerivedDataPath: configuration.project.derivedDataPath
        )
        let scheme = try await XcodeSchemeResolver(
            configuredScheme: configuration.project.scheme, shape: shape, processRunner: processRunner
        ).uniqueScheme(in: directory, logPath: schemeDiscoveryLogPath)
        let destinations = try await SchemeDestinations.probe(
            scheme: scheme, shape: shape, extraArguments: configuration.tests.extraArguments,
            in: directory, processRunner: processRunner
        )
        return (scheme, destinations)
    }

    /// Honours an explicit `project.kind`, and detects only when asked to.
    ///
    /// A configured kind is never second-guessed. Detection exists to spare users
    /// the decision, not to overrule one they have already made — someone who
    /// writes `kind: swiftPackageApple` may be describing a layout this tool has
    /// not seen, and overriding them there is unfixable from their side.
    private static func detect(
        configuration: Configuration,
        in directory: URL,
        manifestDumps: SwiftPMManifestDumps?
    ) async throws -> ProjectDetection {
        guard configuration.project.kind == .auto else {
            return ProjectDetection(
                kind: configuration.project.kind,
                reason: "mutantkit.yml sets project.kind to \(configuration.project.kind.rawValue).",
                projectFile: try locateProjectFile(for: configuration.project.kind, in: directory)
            )
        }
        return try await ProjectDetector.detect(in: directory, manifestDumps: manifestDumps)
    }

    /// Finds the file a configured kind implies, so an explicit kind still gets
    /// the `-workspace`/`-project` argument it needs.
    private static func locateProjectFile(for kind: ProjectKind, in directory: URL) throws -> URL? {
        switch kind {
        case .xcodeWorkspace:
            return try ProjectContainerLocator.workspace(in: directory)
        case .xcodeProject:
            return try ProjectContainerLocator.project(in: directory)
        case .swiftPackageApple, .swiftPackageMacOS:
            let manifest = directory.appendingPathComponent("Package.swift")
            return FileManager.default.fileExists(atPath: manifest.path) ? manifest : nil
        case .auto:
            return nil
        }
    }
}

// MARK: - Sandbox layout

public extension AppleAdapterFactory {
    /// How the project at `directory` is identified, without resolving an
    /// adapter or a destination: for a caller that needs only the kind.
    static func detection(
        configuration: Configuration, in directory: URL, manifestDumps: SwiftPMManifestDumps? = nil
    ) async throws -> ProjectDetection {
        try await detect(configuration: configuration, in: directory, manifestDumps: manifestDumps)
    }

    /// Where the project and the local packages its build reads sit in
    /// every sandbox, resolved once per run before any sandbox exists.
    ///
    /// A host Swift package gets its local path dependencies discovered and
    /// laid out beside it. Every other kind is project-only: local packages
    /// an Xcode project references are not analysed yet.
    static func sandboxLayout(
        for kind: ProjectKind,
        projectRoot: URL,
        projectPath: String?,
        scratchRoot: URL,
        excludes: [String] = WorkspaceManager.defaultExcludes,
        manifestDumps: SwiftPMManifestDumps = SwiftPMManifestDumps()
    ) async throws -> SandboxLayout {
        guard kind == .swiftPackageMacOS else { return .projectOnly(projectRoot) }
        // Discovery starts at the package, which is below `projectRoot` when
        // `project.path` says so; the layout is still of `projectRoot`, the
        // directory every sandbox copies.
        let packages = try await SwiftPMLocalDependencyResolver(manifestDumps: manifestDumps).localPackageClosure(
            of: ProjectPathResolution.packageDirectory(in: projectRoot, projectPath: projectPath)
        )
        let layout = SandboxLayout.make(
            canonicalProjectRoot: CanonicalPath.resolve(projectRoot.path) ?? CanonicalPath.lexical(projectRoot.path),
            localPackages: packages
        )
        try SandboxExternalRootValidator.validate(layout: layout, excludes: excludes, scratchRoot: scratchRoot)
        return layout
    }

    /// The check each `WorkspaceManager` runs on its first sandbox: the same
    /// discovery as `sandboxLayout(for:...)`, evaluated inside the sandbox.
    /// It applies to project-only layouts too, which is what catches an
    /// absolute package path in a project that looks dependency-free.
    static func containmentProof(for kind: ProjectKind, projectPath: String?) -> (any SandboxContainmentProving)? {
        kind == .swiftPackageMacOS ? SwiftPMSandboxContainmentProof(projectPath: projectPath) : nil
    }

    /// `resolution` with its adapter rebuilt for `layout`, keeping the
    /// destination it already resolved.
    static func withSandboxLayout(
        _ layout: SandboxLayout, resolution: Resolution, configuration: Configuration
    ) -> Resolution {
        Resolution(
            adapter: adapter(for: resolution.context, configuration: configuration, sandboxLayout: layout),
            context: resolution.context,
            sandboxLayout: layout
        )
    }
}

extension Configuration {
    /// The configuration the adapter is built from: its scheme is the one the
    /// invocation context resolved, so the baseline does not list again.
    func settingScheme(_ scheme: String?) -> Configuration {
        guard let scheme else { return self }
        var copy = self
        copy.project.scheme = scheme
        return copy
    }
}
