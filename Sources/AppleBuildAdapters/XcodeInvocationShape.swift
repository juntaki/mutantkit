import Foundation
import MutationModel

/// How an `xcodebuild` invocation names the container and where it puts
/// DerivedData, decided once from the resolved container and configuration.
///
/// The adapter, its build driver and its scheme resolver all construct the
/// same `-workspace`/`-project` arguments and the same DerivedData path; they
/// read them from here instead of each deriving its own copy.
struct XcodeInvocationShape: Sendable {
    let kind: ProjectKind
    /// The `.xcodeproj`/`.xcworkspace`, relative to the project root. `nil` for a
    /// package, where `xcodebuild` reads the manifest from the working directory.
    ///
    /// Stored relative rather than absolute so it can be re-resolved against each
    /// sandbox. Passing the original absolute path would build the user's real,
    /// unmutated sources while the mutated copy sat unread in the sandbox — every
    /// mutant would then produce a binary identical to the baseline's and the run
    /// would report a confident, meaningless score.
    let containerRelativePath: String?
    /// `project.derivedDataPath` as configured.
    let configuredDerivedDataPath: String?

    init(kind: ProjectKind, container: URL?, projectRoot: URL, configuredDerivedDataPath: String?) {
        self.kind = kind
        containerRelativePath = container.flatMap { Self.relativePath(of: $0, under: projectRoot) }
        self.configuredDerivedDataPath = configuredDerivedDataPath
    }

    static func relativePath(of file: URL, under root: URL) -> String? {
        let filePath = file.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard filePath.hasPrefix(rootPath + "/") else { return nil }
        return String(filePath.dropFirst(rootPath.count + 1))
    }

    /// `-workspace`/`-project` resolved inside `workspace`, or nothing for a package.
    func projectArguments(in workspace: URL) -> [String] {
        guard let containerRelativePath else { return [] }
        let path = workspace.appendingPathComponent(containerRelativePath).path
        switch kind {
        case .xcodeWorkspace: return ["-workspace", path]
        case .xcodeProject: return ["-project", path]
        case .swiftPackageApple, .swiftPackageMacOS, .auto: return []
        }
    }

    /// Where DerivedData goes for this workspace.
    ///
    /// Always explicit, and meant to always stay inside the sandbox. Xcode's
    /// default is a shared path keyed by project name, so every concurrent
    /// mutant — each a copy of the same project, and therefore sharing that
    /// name — would build into one directory and overwrite the binaries the
    /// others are about to test. Mutants would then be scored against each
    /// other's products.
    ///
    /// The primary guarantee against that is upstream: `ConfigurationValidator`
    /// rejects an absolute `project.derivedDataPath`, and a symlinked component
    /// that resolves outside the project, before a run ever starts. The
    /// `hasPrefix("/")` branch is a defensive fallback for an adapter constructed
    /// directly (e.g. in tests) without that validation; it is checked on the
    /// configured string itself, because `URL(fileURLWithPath:)` always yields an
    /// absolute path and would make the check vacuous.
    func derivedDataPath(in workspace: URL) -> URL {
        if let configured = configuredDerivedDataPath {
            guard configured.hasPrefix("/") else {
                return workspace.appendingPathComponent(configured)
            }
            return URL(fileURLWithPath: configured)
        }
        return workspace.appendingPathComponent(".mutantkit/DerivedData", isDirectory: true)
    }

    func productsDirectory(in workspace: URL) -> URL {
        derivedDataPath(in: workspace).appendingPathComponent("Build/Products", isDirectory: true)
    }
}
