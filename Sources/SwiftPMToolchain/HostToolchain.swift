import Foundation
import MutationModel

/// The operating system a SwiftPM package is built and tested on. Everything that
/// differs between them is chosen through this one value; nothing else in this
/// module branches on `#if os`.
public enum HostPlatform: Sendable, Equatable {
    case macOS
    case linux

    public static var current: HostPlatform {
        #if os(Linux)
            .linux
        #else
            .macOS
        #endif
    }
}

/// What one finished tool run established. Mirrors the facts the process
/// supervisor reports, without depending on it: a caller that derives anything
/// from the captured bytes must check `succeededWithCompleteOutput`.
public struct ToolOutput: Sendable, Equatable {
    /// Exited normally with status 0 (not timed out, not killed by a signal, status observed).
    public let succeeded: Bool
    /// Both streams were read to EOF.
    public let outputComplete: Bool
    public let standardOutput: Data
    public let standardError: Data

    public init(succeeded: Bool, outputComplete: Bool, standardOutput: Data, standardError: Data = Data()) {
        self.succeeded = succeeded
        self.outputComplete = outputComplete
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    public var succeededWithCompleteOutput: Bool { succeeded && outputComplete }
}

/// Runs one tool. A thrown error means it could not be launched. The production
/// runner wraps the process supervisor; tests pass a recorded one.
public typealias ToolRunner = @Sendable (
    _ executable: String, _ arguments: [String], _ workingDirectory: URL, _ timeoutSeconds: Double
) async throws -> ToolOutput

/// An executable plus the arguments that must precede the tool's own: on macOS
/// every Apple tool is reached as `xcrun <tool>`, so the active Xcode decides
/// which one runs; on Linux the tool is a file in the active Swift toolchain.
public struct ToolCommand: Sendable, Equatable {
    public let executable: String
    public let leadingArguments: [String]

    public init(executable: String, leadingArguments: [String] = []) {
        self.executable = executable
        self.leadingArguments = leadingArguments
    }

    public func arguments(_ rest: [String]) -> [String] { leadingArguments + rest }
}

/// Why the active Swift toolchain's tools could not be pinned down. Each case is
/// an infrastructure refusal: coverage and test runs must never fall back to
/// "whatever `llvm-cov` happens to be first on PATH".
public enum ToolchainLocationError: Error, CustomStringConvertible, Equatable, Sendable {
    case swiftNotFound(searchedPath: String)
    case targetInfoFailed(String)
    case targetInfoUnreadable(String)
    case toolMissing(name: String, directory: String)
    case toolNotExecutable(path: String)

    public var description: String {
        switch self {
        case let .swiftNotFound(path):
            "no executable `swift` was found on PATH (\(path))"
        case let .targetInfoFailed(reason):
            "`swift -print-target-info` failed: \(reason)"
        case let .targetInfoUnreadable(reason):
            "`swift -print-target-info` output could not be read: \(reason)"
        case let .toolMissing(name, directory):
            "the active Swift toolchain has no \(name) in \(directory)"
        case let .toolNotExecutable(path):
            "\(path) is not an executable file"
        }
    }
}

/// The commands for the tools a SwiftPM test run and its coverage need, resolved
/// once for the active toolchain.
public struct HostToolchain: Sendable, Equatable {
    public let platform: HostPlatform
    public let swift: ToolCommand
    public let llvmProfdata: ToolCommand
    public let llvmCov: ToolCommand

    public init(platform: HostPlatform, swift: ToolCommand, llvmProfdata: ToolCommand, llvmCov: ToolCommand) {
        self.platform = platform
        self.swift = swift
        self.llvmProfdata = llvmProfdata
        self.llvmCov = llvmCov
    }

    public static let macOSXcrun = "/usr/bin/xcrun"

    /// macOS: every tool through `xcrun`, exactly as the macOS adapter always ran them.
    public static func xcrun(path: String = macOSXcrun) -> HostToolchain {
        HostToolchain(
            platform: .macOS,
            swift: ToolCommand(executable: path, leadingArguments: ["swift"]),
            llvmProfdata: ToolCommand(executable: path, leadingArguments: ["llvm-profdata"]),
            llvmCov: ToolCommand(executable: path, leadingArguments: ["llvm-cov"])
        )
    }

    /// The command that runs `swift`, resolved without launching anything: macOS `xcrun swift`; Linux the first
    /// executable `swift` on `PATH` (`posix_spawn` does not search it). When Linux finds none, the command's
    /// executable is a name that cannot be spawned, so the launch fails loudly and names it: nothing falls
    /// back to another `swift`.
    public static func swiftCommand(
        platform: HostPlatform = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> ToolCommand {
        switch platform {
        case .macOS:
            return ToolCommand(executable: macOSXcrun, leadingArguments: ["swift"])
        case .linux:
            let found = firstExecutable(named: "swift", inSearchPath: environment["PATH"] ?? "", fileManager: fileManager)
            return ToolCommand(executable: found ?? unresolvedSwiftExecutable)
        }
    }

    /// The flags every `swift build` / `swift test` of one run must share so they agree on the build system and
    /// therefore on the products layout. macOS: none. Linux: SwiftPM's `native` build system, because the default
    /// one (SwiftBuild, Swift 6.4) neither discovers XCTest tests (`swift test list` omits them, `swift test`
    /// never runs them) nor links one `<Package>PackageTests.xctest` image that `SwiftPMTestProductResolver`
    /// expects. A run that silently skipped a test framework would call mutants survivors that tests would kill.
    public static func buildSystemArguments(platform: HostPlatform = .current) -> [String] {
        switch platform {
        case .macOS: []
        case .linux: ["--build-system", "native"]
        }
    }

    /// `--disable-index-store` skips writing the IDE index, which no verdict reads. macOS only: SwiftPM's native build
    /// system on Linux discovers tests through that index, so with it off the test image is never built.
    public static func disableIndexStoreArguments(platform: HostPlatform = .current) -> [String] {
        switch platform {
        case .macOS: ["--disable-index-store"]
        case .linux: []
        }
    }

    /// An absolute path that names nothing, so spawning it fails (`ENOENT`). Never a bare name: the process
    /// supervisor changes into the package directory before it spawns, and a relative name would find a file there.
    public static let unresolvedSwiftExecutable = "/nonexistent/swift-not-found-on-PATH"

    /// Resolves the toolchain for `platform`. macOS needs no lookup. Linux finds
    /// `swift` on `PATH`, asks that same `swift` where its toolchain lives
    /// (`-print-target-info`, which also sees through a version-manager proxy), and
    /// requires `llvm-profdata` and `llvm-cov` to be executables in that
    /// toolchain's `bin` directory. The probe runs in `workingDirectory` (the package): a
    /// version manager's proxy picks the toolchain from that directory (`.swift-version`),
    /// so probing from anywhere else could name a different toolchain than the build uses.
    public static func locate(
        platform: HostPlatform = .current,
        workingDirectory: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        run: ToolRunner
    ) async throws -> HostToolchain {
        switch platform {
        case .macOS:
            return xcrun()
        case .linux:
            return try await locateLinux(
                workingDirectory: workingDirectory, environment: environment, fileManager: fileManager, run: run
            )
        }
    }

    private static func locateLinux(
        workingDirectory: URL, environment: [String: String], fileManager: FileManager, run: ToolRunner
    ) async throws -> HostToolchain {
        let searchPath = environment["PATH"] ?? ""
        guard let swift = firstExecutable(named: "swift", inSearchPath: searchPath, fileManager: fileManager) else {
            throw ToolchainLocationError.swiftNotFound(searchedPath: searchPath)
        }

        let output: ToolOutput
        do {
            output = try await run(swift, ["-print-target-info"], workingDirectory, ToolBudgets.quickProbeSeconds)
        } catch {
            throw ToolchainLocationError.targetInfoFailed("could not launch \(swift): \(error)")
        }
        guard output.succeededWithCompleteOutput else {
            let detail = String(decoding: output.standardError.suffix(400), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolchainLocationError.targetInfoFailed(
                "non-zero exit, timeout or truncated output" + (detail.isEmpty ? "" : ": \(detail)")
            )
        }
        let binDirectory = try toolchainBinDirectory(fromTargetInfo: output.standardOutput)

        func tool(_ name: String) throws -> ToolCommand {
            let path = binDirectory.appendingPathComponent(name).path
            guard fileManager.fileExists(atPath: path) else {
                throw ToolchainLocationError.toolMissing(name: name, directory: binDirectory.path)
            }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  fileManager.isExecutableFile(atPath: path)
            else { throw ToolchainLocationError.toolNotExecutable(path: path) }
            return ToolCommand(executable: path)
        }

        return try HostToolchain(
            platform: .linux,
            swift: ToolCommand(executable: swift),
            llvmProfdata: tool("llvm-profdata"),
            llvmCov: tool("llvm-cov")
        )
    }

    /// `<toolchain>/usr/bin`, derived from the `runtimeResourcePath` (`<toolchain>/usr/lib/swift`)
    /// that `swift -print-target-info` reports. Anything that does not have that shape is refused.
    static func toolchainBinDirectory(fromTargetInfo data: Data) throws -> URL {
        struct TargetInfo: Decodable {
            struct Paths: Decodable { let runtimeResourcePath: String }
            let paths: Paths
        }
        let info: TargetInfo
        do {
            info = try JSONDecoder().decode(TargetInfo.self, from: data)
        } catch {
            throw ToolchainLocationError.targetInfoUnreadable("\(error)")
        }
        let resource = URL(fileURLWithPath: info.paths.runtimeResourcePath, isDirectory: true).standardizedFileURL
        guard info.paths.runtimeResourcePath.hasPrefix("/"),
              resource.lastPathComponent == "swift",
              resource.deletingLastPathComponent().lastPathComponent == "lib"
        else {
            throw ToolchainLocationError.targetInfoUnreadable(
                "runtimeResourcePath \(info.paths.runtimeResourcePath) is not <toolchain>/lib/swift"
            )
        }
        return resource.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("bin", isDirectory: true)
    }

    private static func firstExecutable(named name: String, inSearchPath searchPath: String, fileManager: FileManager) -> String? {
        for directory in searchPath.split(separator: ":", omittingEmptySubsequences: true) where directory.hasPrefix("/") {
            let candidate = "\(directory)/\(name)"
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
