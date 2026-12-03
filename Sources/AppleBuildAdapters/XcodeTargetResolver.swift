import Foundation
import MutationExecution
import MutationModel
import MutationPlanner

/// Resolves which `.xcodeproj` native target/module/product each source
/// file belongs to — the Xcode counterpart to `SwiftPMTargetResolver`,
/// filling the gap that otherwise made schemata classification silently
/// degrade to 100% isolated mode for every pure Xcode project (no
/// `Package.swift` for `swift package describe` to read).
///
/// A project directory holds one `.xcodeproj` (`resolveTargetInfo(projectRoot:)`);
/// a workspace can span several, each with its own `project.pbxproj`
/// (`resolveWorkspaceTargetInfo(projectRoot:)`, the multi-image build receipt): the member projects are read from
/// `contents.xcworkspacedata`, each resolved exactly as a lone project is, and source paths
/// are re-rooted at the workspace directory. A target keeps its own project's identity, so
/// same-named targets in different member projects stay distinct.
///
/// Two data sources, combined:
///  1. `project.pbxproj` itself — parsed as an old-style ("OpenStep"/ASCII)
///     property list, which is the format real Xcode projects (including
///     this repo's own `Fixtures/XcodeAppWithUITests` and a real,
///     `objectVersion = 77` Xcode 16 project) are written in, not XML or
///     binary — for source-file-to-target membership: which
///     `PBXNativeTarget`s exist, and which files each one's
///     `PBXSourcesBuildPhase` compiles.
///  2. `xcodebuild -showBuildSettings -json -project <path> -target
///     <name>` per target, for `PRODUCT_MODULE_NAME`/`PRODUCT_NAME` — the
///     module/product half `SchemataTargetInfo` needs, which nothing in
///     `project.pbxproj` itself states directly (they can be overridden by
///     build settings, an xcconfig, or left at Xcode's own defaults).
public enum XcodeTargetResolver {
    public enum ResolutionError: Error, CustomStringConvertible {
        case projectNotFound(directory: String)
        case pbxprojUnreadable(path: String, underlying: String)
        case malformedPbxproj(path: String, detail: String)
        case showBuildSettingsFailed(target: String, diagnosis: String)
        case malformedBuildSettings(target: String, detail: String)
        case workspaceNotFound(directory: String)
        case workspaceUnreadable(path: String, underlying: String)
        case workspaceHasNoProjects(path: String)
        /// The workspace names a project through a location form (or a nested workspace) this resolver
        /// does not interpret, so which members it holds cannot be proven.
        case unsupportedWorkspaceLocation(path: String, detail: String)
        /// The run's scheme is unnamed or its definition cannot be read, so which targets it
        /// builds cannot be proven.
        case schemeNotProvable(scheme: String?, detail: String)

        public var description: String {
            switch self {
            case let .projectNotFound(directory):
                "no .xcodeproj found in \(directory)"
            case let .pbxprojUnreadable(path, underlying):
                "could not read \(path): \(underlying)"
            case let .malformedPbxproj(path, detail):
                "\(path) is not a property list this parser understands: \(detail)"
            case let .showBuildSettingsFailed(target, diagnosis):
                "`xcodebuild -showBuildSettings` failed for target \(target): \(diagnosis)"
            case let .malformedBuildSettings(target, detail):
                "`xcodebuild -showBuildSettings -json` output for target \(target) was not the shape expected: \(detail)"
            case let .workspaceNotFound(directory):
                "no .xcworkspace found in \(directory)"
            case let .workspaceUnreadable(path, underlying):
                "could not read the workspace at \(path): \(underlying)"
            case let .workspaceHasNoProjects(path):
                "the workspace at \(path) references no .xcodeproj"
            case let .unsupportedWorkspaceLocation(path, detail):
                "the workspace at \(path) uses a location this resolver does not support: \(detail)"
            case let .schemeNotProvable(scheme, detail):
                "the targets built by scheme \(scheme.map { "'\($0)'" } ?? "(none configured)") cannot be proven: \(detail)"
            }
        }
    }

    /// One native target's source membership, parsed from `project.pbxproj`
    /// alone — project-root-relative paths, before `xcodebuild` has been
    /// asked for module/product names. Exposed (rather than kept private)
    /// so the pbxproj-parsing half can be unit tested without spawning a
    /// process.
    struct TargetMembership: Equatable {
        let name: String
        /// Project-root-relative source paths this target's
        /// `PBXSourcesBuildPhase` compiles. `.swift` only — the common
        /// case this v1 handles; a `PBXBuildFile` whose `fileRef` is not a
        /// plain `PBXFileReference` to a `.swift` file (a `PBXVariantGroup`
        /// for localized files, a non-Swift source, an unresolvable
        /// `sourceTree`) is silently skipped rather than guessed at.
        let sources: [String]
        /// Targets Xcode builds first whenever this one is built: its declared `PBXTargetDependency`
        /// entries, in this or (through a `PBXContainerItemProxy`) another project.
        var dependencies: [TargetReference] = []
        /// Targets whose product this one links without declaring a dependency; followed only when the
        /// scheme builds implicit dependencies.
        var linkedDependencies: [TargetReference] = []
        /// Declared / linked edges that could not be resolved to a target (dangling object, proxy to a
        /// container this resolver cannot locate). A built target with one makes the scheme unprovable.
        var unresolvedDependencies: [String] = []
        var unresolvedLinkedDependencies: [String] = []
        /// False for aggregate/legacy targets: they carry dependencies but compile nothing and have no
        /// module to resolve.
        var compilesSources = true
    }

    /// A target named by a dependency edge. `projectIdentity` is the resolved path of the `.xcodeproj` it
    /// lives in, or nil for the project the edge was written in.
    struct TargetReference: Hashable, ExpressibleByStringLiteral {
        let name: String
        var projectIdentity: String?
        init(name: String, projectIdentity: String? = nil) {
            self.name = name
            self.projectIdentity = projectIdentity
        }

        init(stringLiteral value: String) { self.init(name: value) }
    }

    /// One project-root-relative source file → every `SchemataTargetInfo`
    /// it belongs to, mirroring `SwiftPMTargetResolver.resolveTargetInfo`'s
    /// own shape exactly so `SchemataChunkPlanner.plan` and
    /// `SchemataRunOrchestration.classify` can treat both backends
    /// identically.
    ///
    public static func resolveTargetInfo(
        projectRoot: URL, timeoutSeconds: Double = ToolBudgets.readOnlyToolSeconds
    ) async throws -> [String: [SchemataTargetInfo]] {
        let xcodeprojURL = try locateXcodeproj(in: projectRoot)
        return try await resolveMembership(
            xcodeprojURL: xcodeprojURL, relativeTo: projectRoot, scheme: nil, extraSchemeDirectories: [],
            tool: showBuildSettingsTool(baseSeconds: timeoutSeconds)
        ).targetInfo
    }

    /// What a run's scheme can reach: the memberships of the targets it builds, and the sources
    /// that belong only to targets it does not.
    public struct SchemeScopedResolution: Sendable {
        public let targetInfo: [String: [SchemataTargetInfo]]
        /// Sources compiled only by targets the scheme never builds: no test run can reach them,
        /// so they get a per-mutation isolated fallback rather than a chunk of their own.
        public let filesOutsideScheme: Set<String>
    }

    /// `resolveTargetInfo` restricted to the targets `scheme` builds (its Build/Test action
    /// entries plus their dependency closure). A source shared with a target the scheme never
    /// builds would otherwise be embedded for that target too, and that chunk could never be
    /// exercised. Fail-closed: a missing scheme name or definition throws `schemeNotProvable`
    /// instead of falling back to every target.
    public static func resolveSchemeScopedTargetInfo(
        in invocation: ResolvedInvocationContext, timeoutSeconds: Double = ToolBudgets.readOnlyToolSeconds
    ) async throws -> SchemeScopedResolution {
        guard let xcodeprojURL = invocation.detection.projectFile else {
            throw ResolutionError.projectNotFound(directory: invocation.projectRoot.path)
        }
        return try await resolveMembership(
            xcodeprojURL: xcodeprojURL, relativeTo: invocation.projectRoot, scheme: .required(invocation.scheme),
            extraSchemeDirectories: [], tool: Self.showBuildSettingsTool(baseSeconds: timeoutSeconds)
        )
    }

    /// Every member `.xcodeproj` of the workspace in `projectRoot`, resolved and merged. A member
    /// that cannot be resolved (unreadable pbxproj, `xcodebuild` failing for one of its targets)
    /// is skipped with a printed warning rather than failing the whole run: its files then have
    /// no target and fall back to isolated execution, which is safe; nothing is ever attributed
    /// to a guessed target.
    public static func resolveWorkspaceTargetInfo(
        projectRoot: URL, timeoutSeconds: Double = ToolBudgets.readOnlyToolSeconds
    ) async throws -> [String: [SchemataTargetInfo]] {
        try await resolveWorkspace(
            workspaceURL: try locateXcworkspace(in: projectRoot), projectRoot: projectRoot, scheme: nil,
            tool: showBuildSettingsTool(baseSeconds: timeoutSeconds)
        ).targetInfo
    }

    /// Workspace counterpart of `resolveSchemeScopedTargetInfo`; the scheme may live in the
    /// workspace's own `xcshareddata` or in any member project.
    public static func resolveSchemeScopedWorkspaceTargetInfo(
        in invocation: ResolvedInvocationContext, timeoutSeconds: Double = ToolBudgets.readOnlyToolSeconds
    ) async throws -> SchemeScopedResolution {
        guard let workspaceURL = invocation.detection.projectFile else {
            throw ResolutionError.workspaceNotFound(directory: invocation.projectRoot.path)
        }
        return try await resolveWorkspace(
            workspaceURL: workspaceURL, projectRoot: invocation.projectRoot, scheme: .required(invocation.scheme),
            tool: Self.showBuildSettingsTool(baseSeconds: timeoutSeconds)
        )
    }

    /// `xcodebuild -showBuildSettings` runs under the one load-scaled budget every
    /// read-only Xcode tool shares: a fixed budget killed it on a loaded host and the
    /// run silently degraded to isolated mode.
    static func showBuildSettingsTool(baseSeconds: Double) -> ScaledReadOnlyTool {
        .hostLoadScaled(name: "xcodebuild -showBuildSettings", baseSeconds: baseSeconds)
    }

    enum SchemeScope {
        case required(String?)
    }

    private static func resolveWorkspace(
        workspaceURL: URL, projectRoot: URL, scheme: SchemeScope?, tool: ScaledReadOnlyTool
    ) async throws -> SchemeScopedResolution {
        let dataURL = workspaceURL.appendingPathComponent("contents.xcworkspacedata")
        let data: Data
        do {
            data = try Data(contentsOf: dataURL)
        } catch {
            throw ResolutionError.workspaceUnreadable(path: dataURL.path, underlying: "\(error)")
        }
        let members = try Self.parseWorkspaceMemberProjects(
            workspaceData: data, workspaceContainer: workspaceURL.deletingLastPathComponent(), workspacePath: dataURL.path
        )
        guard !members.isEmpty else { throw ResolutionError.workspaceHasNoProjects(path: workspaceURL.path) }
        return try await resolveProjects(
            members, relativeTo: projectRoot, scheme: scheme, schemeContainers: [workspaceURL] + members,
            tolerateMemberFailures: true, tool: tool
        )
    }

    /// Resolves one `.xcodeproj`. Source paths are re-rooted from the project's own directory to
    /// `projectRoot` (a no-op when the project sits directly in it).
    static func resolveMembership(
        xcodeprojURL: URL, relativeTo projectRoot: URL, scheme: SchemeScope?, extraSchemeDirectories: [URL], tool: ScaledReadOnlyTool
    ) async throws -> SchemeScopedResolution {
        try await resolveProjects(
            [xcodeprojURL], relativeTo: projectRoot, scheme: scheme, schemeContainers: [xcodeprojURL] + extraSchemeDirectories,
            tolerateMemberFailures: false, tool: tool
        )
    }

    static func loadMemberships(of xcodeprojURL: URL) throws -> [TargetMembership] {
        let pbxprojURL = xcodeprojURL.appendingPathComponent("project.pbxproj")
        let data: Data
        do {
            data = try Data(contentsOf: pbxprojURL)
        } catch {
            throw ResolutionError.pbxprojUnreadable(path: pbxprojURL.path, underlying: "\(error)")
        }
        return try parseTargetMemberships(pbxprojData: data, pbxprojPath: pbxprojURL.path)
    }

    /// Resolves `projects` as ONE graph: with a scheme, the built set is the closure over every project's
    /// declared and (when the scheme builds them) linked-product dependencies, including edges that leave
    /// a project, so same-named targets of different projects stay apart and a cross-project dependency is
    /// followed. A member that cannot be loaded or resolved is skipped with a warning when
    /// `tolerateMemberFailures` (its files then run isolated); a scheme closure that needs it still refuses.
    private static func resolveProjects(
        _ projects: [URL], relativeTo projectRoot: URL, scheme: SchemeScope?, schemeContainers: [URL],
        tolerateMemberFailures: Bool, tool: ScaledReadOnlyTool
    ) async throws -> SchemeScopedResolution {
        var graph = ProjectGraph(loader: Self.loadMemberships)
        for url in projects {
            do {
                try graph.add(url)
            } catch let error as ResolutionError where tolerateMemberFailures {
                print("! Schemata target resolution skipped \(url.lastPathComponent) in the workspace (\(error)); its files will run in isolated mode.")
            }
        }
        var built: [String: Set<String>]?
        if case let .required(schemeName) = scheme {
            built = try graph.builtTargets(scheme: schemeName, schemeContainers: schemeContainers)
        }

        var merged: [String: [SchemataTargetInfo]] = [:]
        var outside: Set<String> = []
        for identity in graph.order {
            guard let project = graph.projects[identity] else { continue }
            do {
                let resolution = try await projectTargetInfo(
                    project, identity: identity, builtNames: built.map { $0[identity] ?? [] },
                    projectRoot: projectRoot, tool: tool
                )
                for (source, targets) in resolution.targetInfo { merged[source, default: []].append(contentsOf: targets) }
                outside.formUnion(resolution.filesOutsideScheme)
            } catch let error as ResolutionError where tolerateMemberFailures {
                print("! Schemata target resolution skipped \(project.url.lastPathComponent) in the workspace (\(error)); its files will run in isolated mode.")
            }
        }
        return SchemeScopedResolution(targetInfo: merged, filesOutsideScheme: outside.subtracting(merged.keys))
    }

    /// One project's target info; `builtNames` nil means unscoped (every target), otherwise only those
    /// names are resolved and the rest contribute their sources to `filesOutsideScheme`.
    private static func projectTargetInfo(
        _ project: ProjectGraph.Project, identity: String, builtNames: Set<String>?, projectRoot: URL, tool: ScaledReadOnlyTool
    ) async throws -> SchemeScopedResolution {
        let projectDirectory = project.url.deletingLastPathComponent()
        var unbuiltSources: Set<String> = []
        var targetInfo: [String: [SchemataTargetInfo]] = [:]
        for membership in project.memberships {
            if let builtNames, !builtNames.contains(membership.name) {
                unbuiltSources.formUnion(membership.sources.map {
                    Self.rerooted($0, projectDirectory: projectDirectory, root: projectRoot)
                })
                continue
            }
            guard membership.compilesSources else { continue }
            let showBuildSettingsStart = GateTimingRecorder.shared.now()
            let settings = try await showBuildSettings(
                xcodeprojURL: project.url, target: membership.name, tool: tool
            )
            await GateTimingRecorder.shared.record(
                "targetResolver.showBuildSettings", chunkID: membership.name, start: showBuildSettingsStart
            )
            let info = SchemataTargetInfo(
                projectIdentity: identity, target: membership.name, module: settings.moduleName, product: settings.productName
            )
            for source in membership.sources {
                targetInfo[Self.rerooted(source, projectDirectory: projectDirectory, root: projectRoot), default: []].append(info)
            }
        }
        return SchemeScopedResolution(targetInfo: targetInfo, filesOutsideScheme: unbuiltSources.subtracting(targetInfo.keys))
    }

    /// The targets of ONE project that `scheme` builds for testing (see `ProjectGraph.builtTargets`);
    /// `schemeContainers[0]` is that project. Throws `schemeNotProvable` rather than answering "all targets".
    static func schemeBuiltTargets(
        scheme: String?, schemeContainers: [URL], memberships: [TargetMembership]
    ) throws -> Set<String> {
        guard let project = schemeContainers.first else {
            throw ResolutionError.schemeNotProvable(scheme: scheme, detail: "no scheme container")
        }
        var graph = ProjectGraph { url in
            throw ResolutionError.projectNotFound(directory: url.path)
        }
        let identity = try graph.add(project, memberships: memberships)
        return try graph.builtTargets(scheme: scheme, schemeContainers: schemeContainers)[identity] ?? []
    }

    /// `path` (relative to `projectDirectory`) expressed relative to `root`.
    static func rerooted(_ path: String, projectDirectory: URL, root: URL) -> String {
        let rootComponents = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let directoryComponents = projectDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard directoryComponents.starts(with: rootComponents), directoryComponents.count > rootComponents.count else { return path }
        return (directoryComponents.dropFirst(rootComponents.count) + [path]).joined(separator: "/")
    }

    private static func locateXcworkspace(in projectRoot: URL) throws -> URL {
        guard let found = try ProjectContainerLocator.workspace(in: projectRoot) else {
            throw ResolutionError.workspaceNotFound(directory: projectRoot.path)
        }
        return found
    }

    private static func locateXcodeproj(in projectRoot: URL) throws -> URL {
        guard let found = try ProjectContainerLocator.project(in: projectRoot) else {
            throw ResolutionError.projectNotFound(directory: projectRoot.path)
        }
        return found
    }

    // MARK: - xcodebuild -showBuildSettings

    struct ResolvedSettings {
        let moduleName: String
        let productName: String
    }

    /// Per-target `PRODUCT_MODULE_NAME`/`PRODUCT_NAME`, via `-target`
    /// rather than `-scheme`: a scheme can build more than one target
    /// (an app plus its test targets), and `-showBuildSettings` against a
    /// scheme reports settings for the scheme's primary target only. No
    /// `-destination` is passed — module/product naming does not depend on
    /// which simulator would run it, and resolving one is the slow part of
    /// an `xcodebuild` invocation this classification-only step has no
    /// need to pay for.
    private static func showBuildSettings(
        xcodeprojURL: URL, target: String, tool: ScaledReadOnlyTool
    ) async throws -> ResolvedSettings {
        let result: ProcessResult
        let budget: LoadScaledBudget
        do {
            (result, budget) = try await tool.runBudgeted(
                ToolPaths.xcodebuild,
                ["-showBuildSettings", "-json", "-project", xcodeprojURL.path, "-target", target],
                in: xcodeprojURL.deletingLastPathComponent()
            )
        } catch {
            throw ResolutionError.showBuildSettingsFailed(target: target, diagnosis: "\(error)")
        }
        guard result.succeededWithCompleteOutput else {
            throw ResolutionError.showBuildSettingsFailed(
                target: target, diagnosis: result.failureDiagnosis(budgetSeconds: budget.seconds)
            )
        }
        return try Self.parseBuildSettings(result.standardOutput, target: target)
    }

    static func parseBuildSettings(_ data: Data, target: String) throws -> ResolvedSettings {
        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ResolutionError.malformedBuildSettings(target: target, detail: "\(error)")
        }
        guard let array = decoded as? [[String: Any]], let first = array.first,
              let buildSettings = first["buildSettings"] as? [String: Any]
        else {
            throw ResolutionError.malformedBuildSettings(target: target, detail: "no [{\"buildSettings\": {...}}] entry")
        }
        guard let moduleName = buildSettings["PRODUCT_MODULE_NAME"] as? String else {
            throw ResolutionError.malformedBuildSettings(target: target, detail: "no PRODUCT_MODULE_NAME")
        }
        let productName = buildSettings["PRODUCT_NAME"] as? String ?? moduleName
        return ResolvedSettings(moduleName: moduleName, productName: productName)
    }
}
