import Foundation
import MutationExecution
import SwiftPMToolchain

/// What launches a test bundle directly, and the environment `swift test` runs it in (see
/// `SwiftPMDirectCoverageRunner`, `SwiftPMDirectMutantRunner`). macOS: SwiftPM's own `swiftpm-testing-helper`,
/// which loads the bundle. Linux: there is no helper; `swift test` runs the test ELF itself (observed with
/// strace on Swift 6.4.2: `<elf> --dump-tests-json`, then the XCTest ids, then `<elf>` with `swift test`'s own
/// arguments and `--testing-library swift-testing`), so the ELF is the executable.
enum SwiftPMTestingHelper {
    struct Launch: Sendable, Equatable {
        /// The executable to spawn: the helper (macOS) or the test binary itself (Linux).
        let helper: URL
        /// The ambient environment plus what `swift test` adds for the launch: framework and library search paths
        /// the helper needs to load the bundle (macOS); the products directory on `LD_LIBRARY_PATH` and
        /// `NO_COLOR=1` (Linux, where `swift test` captures the output).
        let environment: [String: String]
    }

    /// The command line `swift test` gives the launch for its Swift Testing run: `swiftTestArguments` are the
    /// arguments after the subcommand, in `swift test`'s own order, with the xunit path already the
    /// `-swift-testing` sibling.
    static func commandLine(
        testBundleBinary: URL, swiftTestArguments: [String], platform: HostPlatform = .current
    ) -> [String] {
        switch platform {
        case .macOS:
            ["--test-bundle-path", testBundleBinary.path] + swiftTestArguments
                + [testBundleBinary.path, "--testing-library", "swift-testing"]
        case .linux:
            swiftTestArguments + ["--testing-library", "swift-testing"]
        }
    }

    enum Location: Sendable, Equatable {
        case found(Launch)
        case unavailable(String)
    }

    /// - Parameter developerRoot: `xcode-select -p`'s output, injectable for tests; `nil` discovers it.
    static func locate(
        testBundleBinary: URL, developerRoot: URL? = nil, platform: HostPlatform = .current,
        processRunner: ProcessRunner = defaultProcessRunner
    ) async -> Location {
        if platform == .linux { return locateLinux(testBundleBinary: testBundleBinary) }
        let root: URL
        if let developerRoot {
            root = developerRoot
        } else if let cached = DeveloperRootCache.value {
            root = cached
        } else {
            guard let discovered = await discoverDeveloperRoot(processRunner: processRunner) else {
                return .unavailable("could not resolve the active Xcode developer directory (xcode-select -p)")
            }
            DeveloperRootCache.store(discovered)
            root = discovered
        }
        let helper = root.appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            return .unavailable("swiftpm-testing-helper not found at \(helper.path)")
        }
        let platformDeveloper = root.appendingPathComponent("Platforms/MacOSX.platform/Developer")
        let productsDirectory = testBundleBinary
            .deletingLastPathComponent() // MacOS
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // <name>.xctest
            .deletingLastPathComponent() // products directory
        var environment = ProcessInfo.processInfo.environment
        environment["DYLD_FRAMEWORK_PATH"] = [
            platformDeveloper.appendingPathComponent("Library/Frameworks").path,
            platformDeveloper.appendingPathComponent("Library/PrivateFrameworks").path
        ].joined(separator: ":")
        environment["DYLD_LIBRARY_PATH"] = "\(productsDirectory.path):\(platformDeveloper.appendingPathComponent("usr/lib").path)"
        return .found(Launch(helper: helper, environment: environment))
    }

    private static func locateLinux(testBundleBinary: URL) -> Location {
        guard FileManager.default.isExecutableFile(atPath: testBundleBinary.path) else {
            return .unavailable("the test binary \(testBundleBinary.path) is not an executable file")
        }
        let products = testBundleBinary.deletingLastPathComponent().path
        var environment = ProcessInfo.processInfo.environment
        // swift test appends the products directory to whatever the caller had.
        environment["LD_LIBRARY_PATH"] = [environment["LD_LIBRARY_PATH"], products]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
        environment["NO_COLOR"] = "1"
        return .found(Launch(helper: testBundleBinary, environment: environment))
    }

    private static func discoverDeveloperRoot(processRunner: ProcessRunner) async -> URL? {
        guard let result = try? await processRunner(
            "/usr/bin/xcode-select", ["-p"], FileManager.default.temporaryDirectory, 30
        ), result.succeeded, result.outputComplete else { return nil }
        let path = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }
}

/// `xcode-select -p`'s answer, resolved once per process: the developer directory does not change during a run,
/// and the direct launch asks for it once per mutant. Only a successful answer is kept, so a failed lookup is retried.
enum DeveloperRootCache {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cached: URL?

    static var value: URL? {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    static func store(_ root: URL) {
        lock.lock()
        cached = root
        lock.unlock()
    }

    /// For tests: forget the answer.
    static func reset() {
        lock.lock()
        cached = nil
        lock.unlock()
    }
}
