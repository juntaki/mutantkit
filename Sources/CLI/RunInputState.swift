import Foundation
import MutationExecution

/// Everything a run's sandboxes are built from: the project worktree, where
/// the project sits in the sandbox, and every file the sandboxes carry.
///
/// Computed once per run, from the run's one `SandboxInputClosure` (the same
/// value both `WorkspaceManager`s materialize from). The checkpoint
/// fingerprint, the result-cache digest and the coverage-cache digest all
/// hash this one value (`RunContextProbe.compute` and `.computeContextDigest`
/// take it rather than reading the worktree themselves), so none of them can
/// see a different set of inputs from the others, or from the tree the
/// sandboxes were built from.
struct RunInputState: Sendable, Equatable {
    /// `RunContextProbe.worktreeContentState` of the project root.
    let worktreeContentState: String
    /// `SandboxLayout.workspaceRelativePath`: the project's path inside each
    /// sandbox container, which reaches compiled paths.
    let workspaceRelativePath: String
    /// `SandboxInputClosure.digest(excludingProjectRelativePaths:)`: every
    /// file, link and directory the sandboxes carry, in the project and in
    /// each local package outside it, ignored generated files included, and
    /// the files absolute links point at.
    let sandboxInputDigest: String

    /// Bumped whenever what this state covers changes, so a digest computed
    /// under an older scheme is never mistaken for one computed under this.
    static let closureVersion = "v4"

    /// The components every identity derived from this state folds in.
    var identityComponents: [String] {
        [
            "inputClosure=\(Self.closureVersion)",
            "workspaceRelativePath=\(workspaceRelativePath)",
            "sandboxInputDigest=\(sandboxInputDigest)",
            "worktreeContentState=\(worktreeContentState)"
        ]
    }

    /// The state of `projectRoot` as `closure` captured it.
    ///
    /// `excludingProjectRelativePaths` are files the sandboxes copy but whose
    /// bytes cannot change what a cache or checkpoint holds (the
    /// configuration file, the plan file); both the worktree state and the
    /// closure digest leave them out.
    ///
    /// Throws when any input cannot be read. The caller then runs with no
    /// checkpoint resume and no cross-run cache: a partial digest could
    /// match a different set of inputs.
    static func compute(
        projectRoot: URL,
        closure: SandboxInputClosure,
        excludingProjectRelativePaths: Set<String> = [],
        processRunner: RunContextProbe.ProcessRunner = RunContextProbe.defaultProcessRunner
    ) async throws -> RunInputState {
        let worktree = try await RunContextProbe.worktreeContentState(
            in: projectRoot, excludingProjectRelativePaths: excludingProjectRelativePaths, processRunner: processRunner
        )
        return RunInputState(
            worktreeContentState: worktree,
            workspaceRelativePath: closure.layout.workspaceRelativePath,
            sandboxInputDigest: try closure.digest(excludingProjectRelativePaths: excludingProjectRelativePaths)
        )
    }
}
