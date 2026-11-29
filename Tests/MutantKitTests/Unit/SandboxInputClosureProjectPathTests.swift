@testable import AppleBuildAdapters
import Foundation
@testable import MutationExecution
import MutationModel
import Testing

@Suite("SandboxInputClosure: project.path subdirectory retention and digest exclusions")
struct SandboxInputClosureProjectPathTests {
    private let root: URL
    private let scratch: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("SandboxInputClosurePP-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let canonical = try #require(CanonicalPath.resolve(base.path))
        root = URL(fileURLWithPath: canonical + "/Project")
        scratch = URL(fileURLWithPath: canonical + "/scratch")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func write(_ relative: String, _ text: String) throws {
        let file = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    @Test("With project.path naming a subdirectory, resolution state is retained there, not at the project root",
          arguments: [false, true])
    func retentionFollowsTheProjectPathSubdirectory(cleanSubtreeCloning: Bool) async throws {
        try write("pkg/Package.swift", "// manifest")
        try write("pkg/Sources/a.swift", "a")
        try write("Package.resolved", "root-committed")
        let workspaces = try WorkspaceManager(
            layout: .projectOnly(canonicalProjectRoot: root.path), scratchRoot: scratch,
            cleanSubtreeCloning: cleanSubtreeCloning, packageRelativePath: "pkg"
        )
        let first = try await workspaces.createSandbox(id: "one")
        let outputs = ["pkg/Package.resolved", "pkg/.swiftpm/xcode/contents.xcworkspacedata", "pkg/.build/debug/x.o"]
        for output in outputs {
            let url = first.workspaceRoot.appendingPathComponent(output)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("out".utf8).write(to: url)
        }
        let stray = first.workspaceRoot.appendingPathComponent("pkg/Sources/Package.resolved")
        try Data("stray".utf8).write(to: stray)

        let again = try await workspaces.createSandbox(id: "one")
        for output in outputs {
            #expect(FileManager.default.fileExists(atPath: again.workspaceRoot.appendingPathComponent(output).path), "\(output)")
        }
        let strayAgain = stray.path.replacingOccurrences(of: first.workspaceRoot.path, with: again.workspaceRoot.path)
        #expect(!FileManager.default.fileExists(atPath: strayAgain))
    }

    @Test("A project.path spelled ./pkg/ or reaching up and back resolves to the same directory; an escape resolves to the root")
    func packageRelativePathNormalizes() {
        #expect(ProjectPathResolution.packageRelativePath(projectPath: nil) == "")
        #expect(ProjectPathResolution.packageRelativePath(projectPath: ".") == "")
        #expect(ProjectPathResolution.packageRelativePath(projectPath: "./pkg/") == "pkg")
        #expect(ProjectPathResolution.packageRelativePath(projectPath: "a/../pkg/inner") == "pkg/inner")
        #expect(ProjectPathResolution.packageRelativePath(projectPath: "../out") == "")
        #expect(ProjectPathResolution.packageRelativePath(projectPath: "/abs/pkg") == "")
    }

    @Test("The closure digest leaves out only the named project files, and the whole digest sees them")
    func digestExcludesOnlyTheNamedProjectFiles() throws {
        try write("mutantkit.yml", "workers: 1")
        try write("Sources/a.swift", "a")
        let layout = SandboxLayout.projectOnly(canonicalProjectRoot: root.path)
        let before = try SandboxInputClosure.capture(layout: layout)
        try write("mutantkit.yml", "workers: 4")
        let afterConfig = try SandboxInputClosure.capture(layout: layout)
        #expect(before.digest != afterConfig.digest)
        #expect(before.digest(excludingProjectRelativePaths: ["mutantkit.yml"])
            == afterConfig.digest(excludingProjectRelativePaths: ["mutantkit.yml"]))
        try write("Sources/a.swift", "b")
        let afterSource = try SandboxInputClosure.capture(layout: layout)
        #expect(before.digest(excludingProjectRelativePaths: ["mutantkit.yml"])
            != afterSource.digest(excludingProjectRelativePaths: ["mutantkit.yml"]))
    }
}
