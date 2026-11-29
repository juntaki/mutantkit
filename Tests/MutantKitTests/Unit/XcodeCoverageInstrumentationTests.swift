@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import SwiftFrontend
import Testing

/// The Xcode coverage build wraps lazy static initializers (see `StaticInitializerCoverageWrapper`) so
/// xccov records a counter for them; the sources must come back byte for byte afterwards.
@Suite("XcodeBuildAdapter: static initializer coverage instrumentation")
struct XcodeCoverageInstrumentationTests {
    private static let checkout = """
    public enum Checkout {
        public static func canApply(subtotal: Int) -> Bool {
            subtotal >= 20
        }

        public static var expressCheckoutEnabled: Bool = true
    }

    """

    private func makeWorkspace(files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("XcodeCoverageInstrumentationTests-\(UUID().uuidString)", isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        return root
    }

    private func adapter(root: URL, sources: SourceSettings) -> XcodeBuildAdapter {
        var configuration = Configuration()
        configuration.sources = sources
        return XcodeBuildAdapter(
            configuration: configuration,
            kind: .xcodeProject,
            projectFile: nil,
            projectRoot: root,
            resolvedDestination: nil,
            simulators: SimulatorPool(workingDirectory: root),
            processRunner: { _, _, _, _ in throw CancellationError() }
        )
    }

    @Test("Wraps the configured sources only, keeps every line number, and restores the originals")
    func wrapsConfiguredSourcesAndRestores() throws {
        let root = try makeWorkspace(files: ["Sources/Checkout.swift": Self.checkout, "Other/Extra.swift": Self.checkout])
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))
        let checkoutURL = root.appendingPathComponent("Sources/Checkout.swift")

        let instrumentation = try #require(adapter.instrumentStaticInitializers(in: root))

        let wrapped = try String(contentsOf: checkoutURL, encoding: .utf8)
        #expect(wrapped.contains("Bool = { true }()"))
        #expect(wrapped.components(separatedBy: "\n").count == Self.checkout.components(separatedBy: "\n").count)
        #expect(try String(contentsOf: root.appendingPathComponent("Other/Extra.swift"), encoding: .utf8) == Self.checkout)

        instrumentation.restore()
        #expect(try String(contentsOf: checkoutURL, encoding: .utf8) == Self.checkout)
    }

    @Test("Nothing to wrap leaves the sources untouched and returns nil")
    func nothingToWrap() throws {
        let plain = "public func f() -> Int { 1 }\n"
        let root = try makeWorkspace(files: ["Sources/F.swift": plain])
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))

        #expect(adapter.instrumentStaticInitializers(in: root) == nil)
        #expect(try String(contentsOf: root.appendingPathComponent("Sources/F.swift"), encoding: .utf8) == plain)
    }

    // MARK: restore failure

    @Test("A failed restore names the files still wrapped instead of staying silent")
    func failedRestoreIsReported() throws {
        // As root the directory permission is no obstacle, so the write cannot be made to fail this way.
        try #require(geteuid() != 0, "needs a non-root user")
        let root = try makeWorkspace(files: ["Sources/Checkout.swift": Self.checkout])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("Sources").path)
            try? FileManager.default.removeItem(at: root)
        }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))
        let instrumentation = try #require(adapter.instrumentStaticInitializers(in: root))

        // An atomic write needs the directory writable; take that away.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.appendingPathComponent("Sources").path)
        var messages: [String] = []
        instrumentation.restoreReportingFailures { messages.append($0) }

        #expect(messages.count == 1)
        #expect(messages.first?.contains("Checkout.swift") == true)
        #expect(messages.first?.contains("stay wrapped") == true)
    }

    @Test("A successful restore reports nothing")
    func successfulRestoreIsQuiet() throws {
        let root = try makeWorkspace(files: ["Sources/Checkout.swift": Self.checkout])
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))
        let instrumentation = try #require(adapter.instrumentStaticInitializers(in: root))
        var messages: [String] = []
        instrumentation.restoreReportingFailures { messages.append($0) }
        #expect(messages.isEmpty)
    }

    // MARK: wrapped build falls back to the plain build

    private func artifact() -> BuildArtifact {
        BuildArtifact(
            productsDirectory: URL(fileURLWithPath: "/tmp"), productHash: nil, xctestrunPath: nil,
            command: CommandRecord(executable: "xcodebuild", arguments: [], workingDirectory: ".")
        )
    }

    private final class Counter: @unchecked Sendable { var builds = 0; var bodies = 0 }

    @Test("A wrapped run that yields nothing is retried once on the unwrapped build, sources restored first")
    func bodyNilRetriesUnwrapped() async throws {
        let root = try makeWorkspace(files: ["Sources/Checkout.swift": Self.checkout])
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))
        let url = root.appendingPathComponent("Sources/Checkout.swift")
        let counter = Counter()
        var sourceAtBody: [String] = []

        let result: Int? = await XcodeBuildAdapter.wrappedThenPlain(
            instrument: { adapter.instrumentStaticInitializers(in: root) },
            build: { counter.builds += 1; return artifact() },
            retryWhenBodyYieldsNothing: true,
            body: { _ in
                counter.bodies += 1
                sourceAtBody.append((try? String(contentsOf: url, encoding: .utf8)) ?? "")
                return counter.bodies == 1 ? nil : 42
            }
        )

        #expect(result == 42)
        #expect(counter.builds == 2)
        #expect(sourceAtBody.first?.contains("{ true }()") == true)
        #expect(sourceAtBody.last == Self.checkout)
    }

    @Test("A wrapped run that yields a result is not repeated, and the sources are restored")
    func bodySuccessNotRepeated() async throws {
        let root = try makeWorkspace(files: ["Sources/Checkout.swift": Self.checkout])
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))
        let counter = Counter()
        let result: Int? = await XcodeBuildAdapter.wrappedThenPlain(
            instrument: { adapter.instrumentStaticInitializers(in: root) },
            build: { counter.builds += 1; return artifact() },
            retryWhenBodyYieldsNothing: true,
            body: { _ in 7 }
        )
        #expect(result == 7)
        #expect(counter.builds == 1)
        #expect(try String(contentsOf: root.appendingPathComponent("Sources/Checkout.swift"), encoding: .utf8) == Self.checkout)
    }

    @Test("Nothing to wrap runs the plain build once, with no retry")
    func nothingWrappedNoRetry() async {
        let counter = Counter()
        let result: Int? = await XcodeBuildAdapter.wrappedThenPlain(
            instrument: { nil }, build: { counter.builds += 1; return artifact() },
            retryWhenBodyYieldsNothing: true, body: { _ in nil }
        )
        #expect(result == nil)
        #expect(counter.builds == 1)
    }

    @Test("A wrapped build that fails is retried on the plain build even when body retries are off")
    func failedWrappedBuildFallsBack() async throws {
        let root = try makeWorkspace(files: ["Sources/Checkout.swift": Self.checkout])
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))
        let counter = Counter()
        let result: Int? = await XcodeBuildAdapter.wrappedThenPlain(
            instrument: { adapter.instrumentStaticInitializers(in: root) },
            build: { counter.builds += 1; return counter.builds == 1 ? nil : artifact() },
            retryWhenBodyYieldsNothing: false,
            body: { _ in 5 }
        )
        #expect(result == 5)
        #expect(counter.builds == 2)
    }

    @Test("A body that yields nothing is not retried when body retries are off")
    func bodyNilNotRetriedWhenOff() async throws {
        let root = try makeWorkspace(files: ["Sources/Checkout.swift": Self.checkout])
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = adapter(root: root, sources: SourceSettings(include: ["Sources/**"], exclude: []))
        let counter = Counter()
        let result: Int? = await XcodeBuildAdapter.wrappedThenPlain(
            instrument: { adapter.instrumentStaticInitializers(in: root) },
            build: { counter.builds += 1; return artifact() },
            retryWhenBodyYieldsNothing: false,
            body: { _ in nil }
        )
        #expect(result == nil)
        #expect(counter.builds == 1)
    }
}
