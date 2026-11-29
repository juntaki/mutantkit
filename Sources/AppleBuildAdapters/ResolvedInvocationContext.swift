import Foundation
import MutationModel

/// How an invocation's scheme was chosen. Reports (doctor, the run manifest)
/// say which, so an auto-resolved scheme is never presented as configured.
public enum SchemeSource: String, Codable, Sendable, Equatable {
    /// Named by the user (`project.scheme`, `--scheme` or the environment).
    case configured
    /// Not configured; the project's only scheme, found by one `xcodebuild -list`.
    case autoResolved

    /// How the choice was made, for a human-readable report.
    public var explanation: String {
        switch self {
        case .configured: "configured: project.scheme, --scheme or the environment"
        case .autoResolved: "auto-resolved: the project's only scheme, not set in mutantkit.yml"
        }
    }
}

/// What one invocation is about, resolved once.
///
/// Consumers that need the project root, the package location, the
/// container (workspace / project / manifest), the scheme or the destination
/// read it from here instead of re-deriving it from `Configuration` and the
/// file system. Independent re-derivation is how classification, planning and
/// build came to describe different projects. Existing consumers migrate to
/// this type one program step at a time; until migrated, a consumer still
/// derives its own copy.
///
/// Produced only by `AppleAdapterFactory.resolve`; fields are never mutated.
public struct ResolvedInvocationContext: Sendable {
    /// The real project root (`--project-root`), as given by the CLI layer.
    public let projectRoot: URL
    /// `project.path` as configured; `nil` when unset.
    public let projectPath: String?
    /// How the project was identified, including the container file.
    public let detection: ProjectDetection
    /// The scheme this invocation builds: the configured one, else the one the
    /// destination probe resolved (the project's only scheme). `nil` when none
    /// was configured or resolved; the baseline then reports the diagnosis.
    public let scheme: String?
    /// How `scheme` was chosen; `nil` exactly when `scheme` is `nil`.
    public let schemeSource: SchemeSource?
    /// The concrete destination, for kinds that build through `xcodebuild`.
    public let resolvedDestination: ResolvedDestination?

    public init(
        projectRoot: URL, projectPath: String?, detection: ProjectDetection,
        scheme: String?, schemeSource: SchemeSource? = nil, resolvedDestination: ResolvedDestination?
    ) {
        self.projectRoot = projectRoot
        self.projectPath = projectPath
        self.detection = detection
        self.scheme = scheme
        self.schemeSource = scheme == nil ? nil : (schemeSource ?? .configured)
        self.resolvedDestination = resolvedDestination
    }

    public var kind: ProjectKind { detection.kind }

    /// The destination as a contendable resource: the key for the run lock
    /// and for any preflight that must agree with it.
    public var destinationIdentity: DestinationIdentity { DestinationIdentity(resolvedDestination) }

    /// The directory the package under test lives in (`projectRoot` itself
    /// unless `project.path` names a subdirectory).
    public var packageDirectory: URL {
        ProjectPathResolution.packageDirectory(in: projectRoot, projectPath: projectPath)
    }
}
