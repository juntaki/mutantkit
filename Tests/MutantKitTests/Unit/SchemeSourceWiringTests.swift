@testable import AppleBuildAdapters
@testable import CLI
import Foundation
import MutationExecution
import MutationModel
import Testing

/// The scheme source is decided where the scheme is resolved, then has to
/// survive two hand-offs: `AppleAdapterFactory` → the adapter it builds, and
/// the resolution → the `RunManifest` `mutantkit run` saves. Each hand-off is
/// driven here against a fake `xcodebuild`/`simctl`, so a dropped or hard-coded
/// source fails a test instead of silently mislabelling an auto-resolved scheme.
@Suite("Scheme source wiring")
struct SchemeSourceWiringTests {
    private static let udid = "C0FFEE-0000-0000-0000-0000000000A1"
    private static let destination = "platform=iOS Simulator,name=iPhone 16"

    private static let devicesJSON = """
    {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-18-0": [
        {"udid": "\(udid)", "name": "iPhone 16", "state": "Shutdown", "isAvailable": true}
    ]}}
    """

    private static let showDestinations = """
    Available destinations for the "App" scheme:
        { platform:iOS Simulator, arch:arm64, id:\(udid), OS:18.0, name:iPhone 16 }
    """

    private static func result(_ stdout: String) -> ProcessResult {
        ProcessResult(
            exitCode: 0, standardOutput: Data(stdout.utf8), standardError: Data(),
            durationSeconds: 0.01, timedOut: false, terminatingSignal: nil, outputComplete: true
        )
    }

    /// A fake `xcodebuild -list`/`-showdestinations` and `simctl`; nothing real runs.
    private static func fakeTools(schemes: [String]) -> ProcessRunner {
        { _, arguments, _, _ in
            if arguments.contains("-list") {
                let names = schemes.map { "\"\($0)\"" }.joined(separator: ",")
                return result("{\"project\":{\"name\":\"App\",\"schemes\":[\(names)]}}")
            }
            if arguments.contains("-showdestinations") { return result(showDestinations) }
            if arguments.contains("runtimes") { return result(SimctlFixtures.iOS18RuntimesJSON) }
            return result(devicesJSON)
        }
    }

    private static func projectRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scheme-wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true
        )
        return root
    }

    private static func configuration(scheme: String?) -> Configuration {
        var configuration = Configuration()
        configuration.project.kind = .xcodeProject
        configuration.project.destination = destination
        configuration.project.scheme = scheme
        return configuration
    }

    private static func resolve(configuredScheme: String?, schemes: [String], root: URL) async throws
        -> AppleAdapterFactory.Resolution {
        try await AppleAdapterFactory.resolve(
            configuration: configuration(scheme: configuredScheme), in: root,
            processRunner: fakeTools(schemes: schemes), schemeDiscoveryLogPath: nil
        )
    }

    private func savedManifest(from resolution: AppleAdapterFactory.Resolution) throws -> RunManifest {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wiring-manifest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let context = RunCommand.ManifestWriteContext(
            resolution: resolution, settings: Configuration(), toolchain: makeToolchain(),
            resourceSnapshot: ResourceSnapshot(
                capturedAt: Date(), loadAverage1Minute: 0, loadAverage5Minute: 0, loadAverage15Minute: 0,
                freeMemoryBytes: nil, availableMemoryBytes: nil, runLockFilesPresent: 1
            ),
            simulatorPreparation: SimulatorPreparationRecord(outcome: .notApplicable)
        )
        RunCommand().writeManifest(plan: makePlan(mutations: []), context: context, baselineDuration: 0, to: url)
        return try RunManifest.read(from: url)
    }

    @Test("An auto-resolved scheme reaches the adapter and the saved manifest as auto-resolved")
    func autoResolvedIsCarriedThrough() async throws {
        let root = try Self.projectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let resolution = try await Self.resolve(configuredScheme: nil, schemes: ["App"], root: root)

        #expect(resolution.context.scheme == "App")
        #expect(resolution.context.schemeSource == .autoResolved)
        let adapter = try #require(resolution.adapter.build as? XcodeBuildAdapter)
        #expect(adapter.schemeSource == .autoResolved)
        #expect(adapter.configuration.project.scheme == "App")

        let manifest = try savedManifest(from: resolution)
        #expect(manifest.scheme == "App")
        #expect(manifest.schemeSource == .autoResolved)
    }

    @Test("A configured scheme reaches the adapter and the saved manifest as configured")
    func configuredIsCarriedThrough() async throws {
        let root = try Self.projectRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let resolution = try await Self.resolve(configuredScheme: "Other", schemes: ["App", "Other"], root: root)

        let adapter = try #require(resolution.adapter.build as? XcodeBuildAdapter)
        #expect(adapter.schemeSource == .configured)
        #expect(adapter.configuration.project.scheme == "Other")

        let manifest = try savedManifest(from: resolution)
        #expect(manifest.scheme == "Other")
        #expect(manifest.schemeSource == .configured)
    }
}
