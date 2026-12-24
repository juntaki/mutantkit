@testable import CLI
import Foundation
@testable import MutationExecution
import MutationModel
import Testing

@Suite("LocalPackageLayout")
struct LocalPackageLayoutTests {
    private func manager(kind: ProjectKind, projectPath: String?) throws -> (WorkspaceManager, URL) {
        let root = TestTemp.root
            .appendingPathComponent("local-package-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let layout = SandboxLayout.projectOnly(canonicalProjectRoot: root.path)
        let workspaces = try LocalPackageLayout.workspaceManager(
            layout: layout, kind: kind, projectPath: projectPath, scratchRoot: root.appendingPathComponent("scratch")
        )
        return (workspaces, root)
    }

    @Test("A SwiftPM project's package directory is carried into the sandbox")
    func swiftPackageKeepsItsRelativePath() async throws {
        let (workspaces, root) = try manager(kind: .swiftPackageMacOS, projectPath: "Packages/App")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await workspaces.packageRelativePath == "Packages/App")
    }

    @Test("An Xcode project's project.path names the bundle, so it is never a package directory")
    func xcodeProjectHasNoPackagePath() async throws {
        let (workspaces, root) = try manager(kind: .xcodeProject, projectPath: "App/App.xcodeproj")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await workspaces.packageRelativePath.isEmpty)
    }
}
