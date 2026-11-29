@testable import CLI
import Foundation
import MutationExecution

extension RunInputState {
    /// The input state of `root` as a project with no local packages
    /// outside it.
    static func forProject(_ root: URL) async throws -> RunInputState {
        try await compute(projectRoot: root, closure: SandboxInputClosure.capture(layout: .projectOnly(root)))
    }

    /// A state that needs no git and no files, for tests that exercise only
    /// what an identity does with its other inputs.
    static let placeholder = RunInputState(
        worktreeContentState: "placeholder", workspaceRelativePath: "", sandboxInputDigest: "placeholder"
    )
}

/// An empty, canonical project directory and its captured closure, for tests
/// that need a closure but not its content.
func emptyProject() throws -> (root: URL, closure: SandboxInputClosure) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("MutantKit-EmptyProject-\(UUID().uuidString)", isDirectory: true)
        .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (root, try SandboxInputClosure.capture(layout: .projectOnly(root)))
}
