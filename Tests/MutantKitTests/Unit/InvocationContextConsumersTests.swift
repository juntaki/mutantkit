@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// Consumers read the package location and container from `ResolvedInvocationContext` rather than
/// re-deriving them from the project root.
@Suite("Consumers of the resolved invocation context")
struct InvocationContextConsumersTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctx-consumers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func invocation(
        root: URL, projectPath: String?, kind: ProjectKind = .swiftPackageMacOS, container: URL? = nil, scheme: String? = nil
    ) -> ResolvedInvocationContext {
        ResolvedInvocationContext(
            projectRoot: root, projectPath: projectPath,
            detection: ProjectDetection(kind: kind, reason: "test", projectFile: container),
            scheme: scheme, resolvedDestination: nil
        )
    }

    @Test("SwiftPM target info for a nested package keeps project-root-relative keys")
    func nestedPackageKeysAreProjectRootRelative() throws {
        let json = """
        {"targets": [{"name": "Core", "path": "Sources/Core", "sources": ["A.swift"], "type": "library"}], "products": []}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(SwiftPMTargetResolver.DescribeOutput.self, from: Data(json.utf8))
        let nested = SwiftPMTargetResolver.targetInfo(
            from: decoded, projectRoot: URL(fileURLWithPath: "/tmp/r/Packages/Core"), packageRelativePath: "Packages/Core"
        )
        #expect(Set(nested.keys) == ["Packages/Core/Sources/Core/A.swift"])
        let rooted = SwiftPMTargetResolver.targetInfo(from: decoded, projectRoot: URL(fileURLWithPath: "/tmp/r"))
        #expect(Set(rooted.keys) == ["Sources/Core/A.swift"])
    }

    @Test("A nested-only package (no root manifest) resolves through the context")
    func nestedOnlyPackageResolves() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("Packages/Core")
        try FileManager.default.createDirectory(
            at: package.appendingPathComponent("Sources/Core"), withIntermediateDirectories: true
        )
        try Data("""
        // swift-tools-version:5.9
        import PackageDescription
        let package = Package(name: "Core", targets: [.target(name: "Core")])
        """.utf8).write(to: package.appendingPathComponent("Package.swift"))
        try Data("public func f() -> Int { 1 }\n".utf8).write(to: package.appendingPathComponent("Sources/Core/A.swift"))

        let info = try await SwiftPMTargetResolver.resolveTargetInfo(in: invocation(root: root, projectPath: "Packages/Core"))
        #expect(Set(info.keys) == ["Packages/Core/Sources/Core/A.swift"], "\(info.keys)")
    }

    @Test("Scheme-scoped Xcode resolution without a resolved container fails typed, never by looking again")
    func xcodeResolutionNeedsTheResolvedContainer() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // A project sits in the root, but the context names none: nothing may be found by re-scanning.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Other.xcodeproj"), withIntermediateDirectories: true)
        let context = invocation(root: root, projectPath: nil, kind: .xcodeProject, scheme: "App")
        await #expect(throws: XcodeTargetResolver.ResolutionError.self) {
            _ = try await XcodeTargetResolver.resolveSchemeScopedTargetInfo(in: context)
        }
        let workspace = invocation(root: root, projectPath: nil, kind: .xcodeWorkspace, scheme: "App")
        await #expect(throws: XcodeTargetResolver.ResolutionError.self) {
            _ = try await XcodeTargetResolver.resolveSchemeScopedWorkspaceTargetInfo(in: workspace)
        }
    }

    @Test("Container arguments and DerivedData come from one shape")
    func shapeArguments() {
        let root = URL(fileURLWithPath: "/tmp/proj")
        let workspace = URL(fileURLWithPath: "/tmp/sandbox")
        let project = XcodeInvocationShape(
            kind: .xcodeProject, container: root.appendingPathComponent("App/App.xcodeproj"), projectRoot: root,
            configuredDerivedDataPath: nil
        )
        #expect(project.projectArguments(in: workspace) == ["-project", "/tmp/sandbox/App/App.xcodeproj"])
        #expect(project.derivedDataPath(in: workspace).path == "/tmp/sandbox/.mutantkit/DerivedData")
        #expect(project.productsDirectory(in: workspace).path == "/tmp/sandbox/.mutantkit/DerivedData/Build/Products")
        let ws = XcodeInvocationShape(
            kind: .xcodeWorkspace, container: root.appendingPathComponent("A.xcworkspace"), projectRoot: root,
            configuredDerivedDataPath: "Build/DD"
        )
        #expect(ws.projectArguments(in: workspace) == ["-workspace", "/tmp/sandbox/A.xcworkspace"])
        #expect(ws.derivedDataPath(in: workspace).path == "/tmp/sandbox/Build/DD")
        let package = XcodeInvocationShape(kind: .swiftPackageApple, container: nil, projectRoot: root, configuredDerivedDataPath: nil)
        #expect(package.projectArguments(in: workspace).isEmpty)
    }
}
