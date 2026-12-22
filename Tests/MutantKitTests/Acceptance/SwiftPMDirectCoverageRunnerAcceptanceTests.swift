@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import SwiftPMToolchain
import Testing

/// Real-toolchain proof that the fast-profiler substrate
/// (`SwiftPMTestProductResolver`, `SwiftPMDirectCoverageRunner`,
/// `SwiftPMCoverageExporter`) actually work together end to end against a
/// real `swiftpm-testing-helper` invocation and real LLVM coverage tooling —
/// not just against hand-built fixtures. Component-level (`@testable`),
/// like `XcodePerTestProfilingFailClosedAcceptanceTests`: `measurePerTestCoverage`
/// reaches these types only through its fast path, so this suite drives them
/// directly.
///
/// Four widgets, one behavior each, matching the earlier F1-A1 spike
/// criteria: `widgetAPasses`/`widgetBPasses` (valid, disjoint coverage —
/// used to prove no cross-contamination between isolated runs, not merely
/// "each run got its own file path"), `widgetCAlwaysFails` (the serial
/// oracle's own all-or-nothing contract), `widgetDSkipped` (`.disabled`).
///
/// Off by default like every other acceptance suite: `MUTANTKIT_ACCEPTANCE=1 swift test`.
@Suite("Acceptance: SwiftPM direct coverage runner", .enabled(if: Acceptance.isEnabled))
struct SwiftPMDirectCoverageRunnerAcceptanceTests {
    private static let librarySource = """
    public enum Widgets {
        public static func widgetA() -> Int { 1 }
        public static func widgetB() -> Int { 2 }
        public static func widgetC() -> Int { 3 }
        public static func widgetD() -> Int { 4 }
    }

    """

    private static let testSource = """
    import Testing
    @testable import Widgets

    @Suite("Widgets")
    struct WidgetsTests {
        @Test("widget A passes")
        func widgetAPasses() {
            #expect(Widgets.widgetA() == 1)
        }

        @Test("widget B passes")
        func widgetBPasses() {
            #expect(Widgets.widgetB() == 2)
        }

        @Test("widget C always fails")
        func widgetCAlwaysFails() {
            _ = Widgets.widgetC()
            #expect(Bool(false), "deliberately unconditional failure")
        }

        @Test("widget D always skipped", .disabled("never runs"))
        func widgetDSkipped() {
            #expect(Bool(false), "must never execute")
        }
    }

    """

    private static func stagePackage() throws -> URL {
        let directory = TestTemp.root
            .appendingPathComponent("mutantkit-direct-coverage-\(UUID().uuidString)")
        let sourcesDirectory = directory.appendingPathComponent("Sources/Widgets")
        let testsDirectory = directory.appendingPathComponent("Tests/WidgetsTests")
        try FileManager.default.createDirectory(at: sourcesDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: testsDirectory, withIntermediateDirectories: true)

        let packageManifest = """
        // swift-tools-version:6.0
        import PackageDescription

        let package = Package(
            name: "Widgets",
            platforms: [.macOS(.v14)],
            targets: [
                .target(name: "Widgets"),
                .testTarget(name: "WidgetsTests", dependencies: ["Widgets"])
            ]
        )
        """
        try Data(packageManifest.utf8).write(to: directory.appendingPathComponent("Package.swift"))
        try Data(librarySource.utf8).write(to: sourcesDirectory.appendingPathComponent("Widgets.swift"))
        try Data(testSource.utf8).write(to: testsDirectory.appendingPathComponent("WidgetsTests.swift"))
        return directory
    }

    /// Built once and shared by every scenario below (coverage-instrumented,
    /// tests built), with the one product they all run against. Each scenario
    /// only reads the build and writes into a scratch directory of its own.
    private static let built = Task { () throws -> (workspace: URL, binary: URL) in
        let workspace = try stagePackage()
        let arguments = ["swift", "build", "--build-tests", "--enable-code-coverage"]
        let result = try await ProcessSupervisor.run(
            executable: ToolPaths.xcrun, arguments: arguments, workingDirectory: workspace, timeoutSeconds: 120
        )
        try #require(result.succeeded, "build failed: \(String(decoding: result.standardError, as: UTF8.self))")

        let productsDirectory = workspace.appendingPathComponent(".build/debug", isDirectory: true)
        let binary = try #require(
            SwiftPMTestProductResolver.resolve(productsDirectory: productsDirectory),
            "expected to resolve exactly one .xctest bundle's binary"
        )
        return (workspace, binary)
    }

    private func buildAndResolve() async throws -> (workspace: URL, binary: URL) {
        try await Self.built.value
    }

    private func scratchDirectory(in workspace: URL) -> URL {
        workspace.appendingPathComponent(".mutantkit-scratch-\(UUID().uuidString)", isDirectory: true)
    }

    private func lineNumber(containing needle: String) throws -> Int {
        try #require(Self.librarySource.components(separatedBy: "\n").firstIndex { $0.contains(needle) }) + 1
    }

    @Test("Two sequential isolated runs of disjoint tests produce disjoint coverage -- no contamination")
    func sequentialRunsProduceDisjointCoverage() async throws {
        let (workspace, binary) = try await buildAndResolve()
        let scratch = scratchDirectory(in: workspace)

        let testA = TestIdentifier(target: "WidgetsTests", qualifiedName: "WidgetsTests/widgetAPasses()")
        let testB = TestIdentifier(target: "WidgetsTests", qualifiedName: "WidgetsTests/widgetBPasses()")

        guard case let .succeeded(outcomeA) = await SwiftPMDirectCoverageRunner.run(
            testBundleBinary: binary, filter: testA.swiftTestFilterArgument, expectedTestCount: 1,
            workingDirectory: workspace, scratchDirectory: scratch, timeoutSeconds: 60
        ), case let .succeeded(outcomeB) = await SwiftPMDirectCoverageRunner.run(
            testBundleBinary: binary, filter: testB.swiftTestFilterArgument, expectedTestCount: 1,
            workingDirectory: workspace, scratchDirectory: scratch, timeoutSeconds: 60
        ) else {
            Issue.record("expected both isolated runs to succeed")
            return
        }

        guard case let .exported(jsonA) = await SwiftPMCoverageExporter.export(
            profileURL: outcomeA.profileURL, binaries: [binary], scratchDirectory: scratch
        ), case let .exported(jsonB) = await SwiftPMCoverageExporter.export(
            profileURL: outcomeB.profileURL, binaries: [binary], scratchDirectory: scratch
        ) else {
            Issue.record("expected both coverage exports to succeed")
            return
        }

        let executedA = try #require(SourceCoverageReader.parse(jsonA, projectRoot: workspace))
        let executedB = try #require(SourceCoverageReader.parse(jsonB, projectRoot: workspace))
        let widgetALine = try lineNumber(containing: "widgetA()")
        let widgetBLine = try lineNumber(containing: "widgetB()")
        let widgetsFile = "Sources/Widgets/Widgets.swift"

        // The actual proof: A's own export covers A's line and not B's;
        // B's own export covers B's line and not A's. Distinct profile
        // paths (already implied by each run succeeding independently)
        // prove nothing about coverage *content* on their own -- this is
        // the check that would catch a shared, leaking, or default-named
        // profile.
        #expect(executedA[widgetsFile]?.contains(widgetALine) == true)
        #expect(executedA[widgetsFile]?.contains(widgetBLine) != true)
        #expect(executedB[widgetsFile]?.contains(widgetBLine) == true)
        #expect(executedB[widgetsFile]?.contains(widgetALine) != true)
    }

    @Test("An impossible filter (a test that does not exist) is unavailable, not a false empty success")
    func impossibleFilterIsUnavailable() async throws {
        let (workspace, binary) = try await buildAndResolve()
        let scratch = scratchDirectory(in: workspace)

        let nonexistent = TestIdentifier(target: "WidgetsTests", qualifiedName: "WidgetsTests/thisTestDoesNotExist()")

        let result = await SwiftPMDirectCoverageRunner.run(
            testBundleBinary: binary, filter: nonexistent.swiftTestFilterArgument, expectedTestCount: 1,
            workingDirectory: workspace, scratchDirectory: scratch, timeoutSeconds: 60
        )
        guard case .unavailable = result else {
            Issue.record("expected .unavailable for a test that does not exist, got \(result)")
            return
        }
    }

    @Test("A test that fails in isolation is unavailable, matching the serial oracle's own all-or-nothing contract")
    func failingTestIsUnavailable() async throws {
        let (workspace, binary) = try await buildAndResolve()
        let scratch = scratchDirectory(in: workspace)

        let testC = TestIdentifier(target: "WidgetsTests", qualifiedName: "WidgetsTests/widgetCAlwaysFails()")

        let result = await SwiftPMDirectCoverageRunner.run(
            testBundleBinary: binary, filter: testC.swiftTestFilterArgument, expectedTestCount: 1,
            workingDirectory: workspace, scratchDirectory: scratch, timeoutSeconds: 60
        )
        guard case .unavailable = result else {
            Issue.record("expected .unavailable for a test that fails in isolation, got \(result)")
            return
        }
    }

    @Test("A disabled test is unavailable -- it emits testSkipped, never testStarted/testEnded")
    func disabledTestIsUnavailable() async throws {
        let (workspace, binary) = try await buildAndResolve()
        let scratch = scratchDirectory(in: workspace)

        let testD = TestIdentifier(target: "WidgetsTests", qualifiedName: "WidgetsTests/widgetDSkipped()")

        let result = await SwiftPMDirectCoverageRunner.run(
            testBundleBinary: binary, filter: testD.swiftTestFilterArgument, expectedTestCount: 1,
            workingDirectory: workspace, scratchDirectory: scratch, timeoutSeconds: 60
        )
        guard case .unavailable = result else {
            Issue.record("expected .unavailable for a disabled test, got \(result)")
            return
        }
    }
}
