@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// The `-showdestinations` probe covers an auto-resolved scheme, passes the
/// configured extra `xcodebuild` arguments, and reports a timeout as a typed
/// error instead of "unknown".
@Suite("Scheme destination probe")
struct SchemeDestinationProbeTests {
    private static let root = URL(fileURLWithPath: "/tmp/probe-root")
    private static let shape = XcodeInvocationShape(
        kind: .xcodeProject, container: root.appendingPathComponent("App.xcodeproj"),
        projectRoot: root, configuredDerivedDataPath: nil
    )
    private static let listing = """
    Available destinations for the "App" scheme:
        { platform:iOS Simulator, arch:arm64, id:U-1, OS:27.2, name:iPhone 17 }
    """

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [[String]] = []
        var all: [[String]] { lock.withLock { storage } }
        func record(_ arguments: [String]) { lock.withLock { storage.append(arguments) } }
    }

    private static func result(
        _ stdout: String, exit: Int32 = 0, timedOut: Bool = false, outputComplete: Bool = true
    ) -> ProcessResult {
        ProcessResult(
            exitCode: exit, standardOutput: Data(stdout.utf8), standardError: Data(),
            durationSeconds: 0.01, timedOut: timedOut, terminatingSignal: nil, outputComplete: outputComplete
        )
    }

    private static func runner(
        calls: Calls, schemes: [String], destinations: ProcessResult
    ) -> ProcessRunner {
        { _, arguments, _, timeout in
            calls.record(arguments + ["timeout=\(Int(timeout))"])
            if arguments.contains("-list") {
                let json = "{\"project\":{\"name\":\"App\",\"schemes\":[\(schemes.map { "\"\($0)\"" }.joined(separator: ","))]}}"
                return result(json)
            }
            return destinations
        }
    }

    private static let detection = ProjectDetection(
        kind: .xcodeProject, reason: "test", projectFile: root.appendingPathComponent("App.xcodeproj")
    )

    private static func logPath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("scheme-log-\(UUID().uuidString).jsonl").path
    }

    private static func logRows(_ path: String) -> Int {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    @Test("An auto-resolved single scheme costs one listing, logged, shared with the baseline")
    func autoResolvedSchemeIsListedOnceAndLogged() async throws {
        let calls = Calls()
        let log = Self.logPath()
        defer { try? FileManager.default.removeItem(atPath: log) }
        let runner = Self.runner(calls: calls, schemes: ["App"], destinations: Self.result(Self.listing))
        let probed = try await AppleAdapterFactory.probeScheme(
            detection: Self.detection, configuration: Configuration(), in: Self.root,
            processRunner: runner, schemeDiscoveryLogPath: log
        )
        #expect(probed.scheme == "App")
        #expect(probed.destinations?.supports(udid: "u-1") == true)
        #expect(calls.all.filter { $0.contains("-list") }.count == 1)
        #expect(Self.logRows(log) == 1)

        // The baseline resolves from the invocation context: the adapter the
        // factory builds from it already holds the scheme, so it lists nothing.
        let context = ResolvedInvocationContext(
            projectRoot: Self.root, projectPath: nil, detection: Self.detection,
            scheme: probed.scheme, resolvedDestination: nil
        )
        let projectAdapter = AppleAdapterFactory.adapter(for: context, configuration: Configuration())
        let xcode = try #require(projectAdapter.build as? XcodeBuildAdapter)
        #expect(xcode.schemeResolver.configuredScheme == "App")
        let baselineScheme = try await xcode.schemeResolver.resolve(in: Self.root, logPath: log)
        #expect(baselineScheme == "App")
    }

    @Test("No single scheme means unknown, not a guess; the listing that ran is logged")
    func ambiguousSchemeIsUnknown() async throws {
        for schemes in [[String](), ["A", "B"]] {
            let calls = Calls()
            let log = Self.logPath()
            defer { try? FileManager.default.removeItem(atPath: log) }
            let probed = try await AppleAdapterFactory.probeScheme(
                detection: Self.detection, configuration: Configuration(), in: Self.root,
                processRunner: Self.runner(calls: calls, schemes: schemes, destinations: Self.result(Self.listing)),
                schemeDiscoveryLogPath: log
            )
            #expect(probed.scheme == nil)
            #expect(probed.destinations == nil)
            #expect(!calls.all.contains { $0.contains("-showdestinations") })
            #expect(Self.logRows(log) >= 1)
        }
    }

    @Test("Configured extra xcodebuild arguments reach the probe")
    func extraArgumentsArePassed() async throws {
        let calls = Calls()
        _ = try await SchemeDestinations.probe(
            scheme: "App", shape: Self.shape, extraArguments: ["-sdk", "iphonesimulator", "-configuration", "Release"],
            in: Self.root, processRunner: Self.runner(calls: calls, schemes: [], destinations: Self.result(Self.listing))
        )
        let probe = try #require(calls.all.first { $0.contains("-showdestinations") })
        #expect(probe.contains("-project"))
        #expect(Array(probe.suffix(5)) == ["-sdk", "iphonesimulator", "-configuration", "Release", "timeout=60"])
    }

    @Test("A probe timeout is a typed error, bounded by the probe budget")
    func timeoutIsTyped() async throws {
        let calls = Calls()
        do {
            _ = try await SchemeDestinations.probe(
                scheme: "App", shape: Self.shape, extraArguments: [], in: Self.root,
                processRunner: Self.runner(calls: calls, schemes: [], destinations: Self.result("", exit: 15, timedOut: true))
            )
            Issue.record("expected schemeProbeTimedOut")
        } catch let DestinationResolutionError.schemeProbeTimedOut(scheme, seconds) {
            #expect(scheme == "App")
            #expect(seconds == SchemeDestinations.probeTimeoutSeconds)
            #expect(seconds < 180)
        }
        #expect(calls.all.last?.last == "timeout=60")
    }

    @Test("A failed listing stays unknown")
    func failureIsUnknown() async throws {
        let calls = Calls()
        let probed = try await SchemeDestinations.probe(
            scheme: "App", shape: Self.shape, extraArguments: [], in: Self.root,
            processRunner: Self.runner(calls: calls, schemes: [], destinations: Self.result("", exit: 65))
        )
        #expect(probed == nil)
        #expect(calls.all.contains { $0.contains("-showdestinations") })
    }

    @Test("A discovery timeout is a typed error too, not an unchecked run")
    func discoveryTimeoutIsTyped() async throws {
        let runner: ProcessRunner = { _, _, _, _ in Self.result("", exit: 15, timedOut: true) }
        await #expect(throws: DestinationResolutionError.self) {
            _ = try await AppleAdapterFactory.probeScheme(
                detection: Self.detection, configuration: Configuration(), in: Self.root,
                processRunner: runner, schemeDiscoveryLogPath: nil
            )
        }
    }

    @Test("Cancellation and run abort propagate instead of becoming unknown")
    func cancellationPropagates() async throws {
        let cancelling: ProcessRunner = { _, _, _, _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            _ = try await SchemeDestinations.probe(
                scheme: "App", shape: Self.shape, extraArguments: [], in: Self.root, processRunner: cancelling
            )
        }
        struct Launch: Error {}
        let unlaunchable: ProcessRunner = { _, _, _, _ in throw Launch() }
        let probed = try await SchemeDestinations.probe(
            scheme: "App", shape: Self.shape, extraArguments: [], in: Self.root, processRunner: unlaunchable
        )
        #expect(probed == nil)
    }

    @Test("Test-only extra arguments are not passed to the listing; listing-relevant ones are")
    func testOnlyArgumentsAreFiltered() async throws {
        let calls = Calls()
        _ = try await SchemeDestinations.probe(
            scheme: "App", shape: Self.shape,
            extraArguments: [
                "-testPlan", "Smoke", "-only-testing:AppTests/Foo", "-destination", "id=X",
                "-sdk", "iphonesimulator", "SWIFT_VERSION=5", "-configuration", "Release", "-arch"
            ],
            in: Self.root, processRunner: Self.runner(calls: calls, schemes: [], destinations: Self.result(Self.listing))
        )
        let probe = try #require(calls.all.first { $0.contains("-showdestinations") })
        let tail = try #require(probe.firstIndex(of: "-showdestinations"))
        #expect(Array(probe[tail...]) == [
            "-showdestinations", "-scheme", "App",
            "-sdk", "iphonesimulator", "SWIFT_VERSION=5", "-configuration", "Release", "timeout=60"
        ])
    }

    @Test("Output not confirmed complete is unknown, never a partial supported set")
    func incompleteOutputIsUnknown() async throws {
        let probed = try await SchemeDestinations.probe(
            scheme: "App", shape: Self.shape, extraArguments: [], in: Self.root,
            processRunner: Self.runner(calls: Calls(), schemes: [], destinations: Self.result(Self.listing, outputComplete: false))
        )
        #expect(probed == nil)
    }

    @Test("Available entries keep platform, OS and name for doctor; Ineligible ones are not counted")
    func descriptionsListAvailableOnly() {
        let output = """
        \tAvailable destinations for the "App" scheme:
        \t\t{ platform:iOS Simulator, id:11111111-AAAA, OS:18.0, name:iPhone 16 }
        \t\t{ platform:macOS, arch:arm64, variant:Designed for [iPad,iPhone], id:00008112-X, name:My Mac }

        \tIneligible destinations for the "App" scheme:
        \t\t{ platform:iOS, id:dvtdevice-placeholder, name:Any iOS Device }
        """
        #expect(SchemeDestinations.parse(scheme: "App", output: output)?.descriptions == [
            "platform:iOS Simulator OS:18.0 name:iPhone 16",
            "platform:macOS name:My Mac"
        ])
    }

    @Test("The run and doctor share one scheme rule: configured, else the only one, never the first of several")
    func uniqueSchemeRule() {
        #expect(XcodeSchemeResolver.uniqueScheme(configured: "C", discovered: ["A", "B"]) == "C")
        #expect(XcodeSchemeResolver.uniqueScheme(configured: nil, discovered: ["A"]) == "A")
        #expect(XcodeSchemeResolver.uniqueScheme(configured: nil, discovered: ["A", "B"]) == nil)
        #expect(XcodeSchemeResolver.uniqueScheme(configured: nil, discovered: []) == nil)
    }
}
