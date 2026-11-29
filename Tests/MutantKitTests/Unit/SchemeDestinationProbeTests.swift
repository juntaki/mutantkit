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

    private static func result(_ stdout: String, exit: Int32 = 0, timedOut: Bool = false) -> ProcessResult {
        ProcessResult(
            exitCode: exit, standardOutput: Data(stdout.utf8), standardError: Data(),
            durationSeconds: 0.01, timedOut: timedOut, terminatingSignal: nil, outputComplete: true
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

    @Test("An auto-resolved single scheme is probed")
    func autoResolvedSchemeIsProbed() async throws {
        let calls = Calls()
        let probed = try await SchemeDestinations.probe(
            configuredScheme: nil, shape: Self.shape, extraArguments: [], in: Self.root,
            processRunner: Self.runner(calls: calls, schemes: ["App"], destinations: Self.result(Self.listing))
        )
        #expect(probed?.scheme == "App")
        #expect(probed?.supports(udid: "u-1") == true)
    }

    @Test("No single scheme means unknown, not a guess")
    func ambiguousSchemeIsUnknown() async throws {
        for schemes in [[String](), ["A", "B"]] {
            let calls = Calls()
            let probed = try await SchemeDestinations.probe(
                configuredScheme: nil, shape: Self.shape, extraArguments: [], in: Self.root,
                processRunner: Self.runner(calls: calls, schemes: schemes, destinations: Self.result(Self.listing))
            )
            #expect(probed == nil)
            #expect(!calls.all.contains { $0.contains("-showdestinations") })
        }
    }

    @Test("Configured extra xcodebuild arguments reach the probe")
    func extraArgumentsArePassed() async throws {
        let calls = Calls()
        _ = try await SchemeDestinations.probe(
            configuredScheme: "App", shape: Self.shape, extraArguments: ["-sdk", "iphonesimulator", "-configuration", "Release"],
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
                configuredScheme: "App", shape: Self.shape, extraArguments: [], in: Self.root,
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
            configuredScheme: "App", shape: Self.shape, extraArguments: [], in: Self.root,
            processRunner: Self.runner(calls: calls, schemes: [], destinations: Self.result("", exit: 65))
        )
        #expect(probed == nil)
        #expect(calls.all.contains { $0.contains("-showdestinations") })
    }

    @Test("A discovery timeout is a typed error too, not an unchecked run")
    func discoveryTimeoutIsTyped() async throws {
        let runner: ProcessRunner = { _, _, _, _ in Self.result("", exit: 15, timedOut: true) }
        await #expect(throws: DestinationResolutionError.self) {
            _ = try await SchemeDestinations.probe(
                configuredScheme: nil, shape: Self.shape, extraArguments: [], in: Self.root, processRunner: runner
            )
        }
    }

    @Test("Cancellation and run abort propagate instead of becoming unknown")
    func cancellationPropagates() async throws {
        let cancelling: ProcessRunner = { _, _, _, _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            _ = try await SchemeDestinations.probe(
                configuredScheme: "App", shape: Self.shape, extraArguments: [], in: Self.root, processRunner: cancelling
            )
        }
        struct Launch: Error {}
        let unlaunchable: ProcessRunner = { _, _, _, _ in throw Launch() }
        let probed = try await SchemeDestinations.probe(
            configuredScheme: "App", shape: Self.shape, extraArguments: [], in: Self.root, processRunner: unlaunchable
        )
        #expect(probed == nil)
    }
}
