import Foundation
@testable import SwiftPMToolchain
import Testing

@Suite("Host toolchain location")
struct HostToolchainTests {
    private static let packageDirectory = URL(fileURLWithPath: "/work/package", isDirectory: true)

    private func targetInfo() throws -> Data {
        let url = try #require(Bundle.module.resourceURL).appendingPathComponent("Fixtures/LinuxToolchain/print-target-info.json")
        return try Data(contentsOf: url)
    }

    private func okRunner(_ data: Data, ran: ToolCallLog? = nil) -> ToolRunner {
        { executable, arguments, directory, _ in
            ran?.append("\(executable) \(arguments.joined(separator: " ")) in \(directory.path)")
            return ToolOutput(succeeded: true, outputComplete: true, standardOutput: data)
        }
    }

    /// `<root>/bin/swift` (the PATH entry) and `<root>/toolchain/bin/<tools>`.
    private func makeToolchain(tools: [String], executable: Bool = true) throws -> (root: URL, pathDir: URL) {
        let root = TestTemp.root.appendingPathComponent("mutantkit-toolchain-\(UUID().uuidString)")
        let pathDir = root.appendingPathComponent("bin")
        let bin = root.appendingPathComponent("toolchain/usr/bin")
        for dir in [pathDir, bin] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("#!/bin/sh\n".utf8).write(to: pathDir.appendingPathComponent("swift"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pathDir.appendingPathComponent("swift").path)
        for tool in tools {
            let url = bin.appendingPathComponent(tool)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        }
        return (root, pathDir)
    }

    private func locateLinux(path: String, run: @escaping ToolRunner) async throws -> HostToolchain {
        try await HostToolchain.locate(
            platform: .linux, workingDirectory: Self.packageDirectory, environment: ["PATH": path], run: run
        )
    }

    private func info(resourcePath: String) -> Data {
        Data("{\"paths\":{\"runtimeResourcePath\":\"\(resourcePath)\"}}".utf8)
    }

    @Test("macOS runs every tool through xcrun and looks nothing up")
    func macOS() async throws {
        let ran = ToolCallLog()
        let toolchain = try await HostToolchain.locate(
            platform: .macOS, workingDirectory: Self.packageDirectory, environment: [:], run: okRunner(Data(), ran: ran)
        )
        #expect(toolchain == .xcrun())
        #expect(toolchain.llvmCov.executable == "/usr/bin/xcrun")
        #expect(toolchain.llvmCov.arguments(["export"]) == ["llvm-cov", "export"])
        #expect(toolchain.swift.arguments(["build"]) == ["swift", "build"])
        #expect(ran.lines.isEmpty)
    }

    @Test("The recorded Linux target info names the toolchain's own bin directory")
    func recordedTargetInfo() throws {
        let bin = try HostToolchain.toolchainBinDirectory(fromTargetInfo: targetInfo())
        #expect(bin.path == "/opt/swift-toolchain/usr/bin")
    }

    @Test("Linux finds swift on PATH and the llvm tools in the toolchain it reports, not on PATH")
    func linuxLocates() async throws {
        let (root, pathDir) = try makeToolchain(tools: ["llvm-profdata", "llvm-cov"])
        defer { try? FileManager.default.removeItem(at: root) }
        let ran = ToolCallLog()
        let resource = root.appendingPathComponent("toolchain/usr/lib/swift").path

        let toolchain = try await HostToolchain.locate(
            platform: .linux, workingDirectory: Self.packageDirectory, environment: ["PATH": "/nonexistent:relative/dir:\(pathDir.path)"],
            run: okRunner(info(resourcePath: resource), ran: ran)
        )
        let bin = root.appendingPathComponent("toolchain/usr/bin").path
        #expect(toolchain.platform == .linux)
        #expect(toolchain.swift == ToolCommand(executable: pathDir.appendingPathComponent("swift").path))
        #expect(toolchain.llvmCov == ToolCommand(executable: "\(bin)/llvm-cov"))
        #expect(toolchain.llvmProfdata == ToolCommand(executable: "\(bin)/llvm-profdata"))
        // The probe runs in the package: a version manager picks its toolchain from that directory.
        #expect(ran.lines == ["\(pathDir.path)/swift -print-target-info in /work/package"])
    }

    @Test("Linux refuses instead of falling back: no swift, failed probe, bad shape, missing or non-executable tool")
    func linuxRefusals() async throws {
        await expectRefusal(.swiftNotFound(searchedPath: ""), path: "", data: Data())

        let (root, pathDir) = try makeToolchain(tools: ["llvm-cov"])
        defer { try? FileManager.default.removeItem(at: root) }
        let resource = root.appendingPathComponent("toolchain/usr/lib/swift").path
        let bin = root.appendingPathComponent("toolchain/usr/bin").path

        await expectRefusal(.toolMissing(name: "llvm-profdata", directory: bin), path: pathDir.path, data: info(resourcePath: resource))
        for bad in ["/usr/share", "rel/lib/swift"] {
            await expectRefusal(
                .targetInfoUnreadable("runtimeResourcePath \(bad) is not <toolchain>/lib/swift"),
                path: pathDir.path, data: info(resourcePath: bad)
            )
        }

        let failing: ToolRunner = { _, _, _, _ in ToolOutput(succeeded: false, outputComplete: true, standardOutput: Data()) }
        await #expect(throws: ToolchainLocationError.targetInfoFailed("non-zero exit, timeout or truncated output")) {
            try await locateLinux(path: pathDir.path, run: failing)
        }
        let withStderr: ToolRunner = { _, _, _, _ in
            ToolOutput(succeeded: false, outputComplete: true, standardOutput: Data(), standardError: Data("swiftly: no toolchain\n".utf8))
        }
        let withDetail = ToolchainLocationError.targetInfoFailed("non-zero exit, timeout or truncated output: swiftly: no toolchain")
        await #expect(throws: withDetail) {
            try await locateLinux(path: pathDir.path, run: withStderr)
        }
        let truncated: ToolRunner = { _, _, _, _ in ToolOutput(succeeded: true, outputComplete: false, standardOutput: Data()) }
        await #expect(throws: ToolchainLocationError.targetInfoFailed("non-zero exit, timeout or truncated output")) {
            try await locateLinux(path: pathDir.path, run: truncated)
        }
        struct Boom: Error {}
        let unlaunchable: ToolRunner = { _, _, _, _ in throw Boom() }
        do {
            _ = try await locateLinux(path: pathDir.path, run: unlaunchable)
            Issue.record("expected a refusal")
        } catch let error as ToolchainLocationError {
            guard case .targetInfoFailed = error else { Issue.record("wrong case \(error)"); return }
        }

        let (root2, pathDir2) = try makeToolchain(tools: ["llvm-profdata", "llvm-cov"], executable: false)
        defer { try? FileManager.default.removeItem(at: root2) }
        let resource2 = root2.appendingPathComponent("toolchain/usr/lib/swift").path
        await expectRefusal(
            .toolNotExecutable(path: root2.appendingPathComponent("toolchain/usr/bin/llvm-profdata").path),
            path: pathDir2.path, data: info(resourcePath: resource2)
        )
    }

    @Test("swift is `xcrun swift` on macOS and the PATH's own swift on Linux; a missing one is an absolute path that names nothing")
    func swiftCommandPerHost() throws {
        #expect(HostToolchain.swiftCommand(platform: .macOS, environment: [:])
            == ToolCommand(executable: "/usr/bin/xcrun", leadingArguments: ["swift"]))

        let (root, pathDir) = try makeToolchain(tools: [])
        defer { try? FileManager.default.removeItem(at: root) }
        let found = HostToolchain.swiftCommand(
            platform: .linux, environment: ["PATH": "/nonexistent:relative/dir:\(pathDir.path)"]
        )
        #expect(found == ToolCommand(executable: pathDir.appendingPathComponent("swift").path))
        #expect(found.arguments(["build"]) == ["build"])

        let missing = HostToolchain.swiftCommand(platform: .linux, environment: ["PATH": "/nonexistent"])
        #expect(missing == ToolCommand(executable: HostToolchain.unresolvedSwiftExecutable))
        #expect(missing.executable.hasPrefix("/"))
        #expect(!FileManager.default.fileExists(atPath: missing.executable))
        #expect(HostToolchain.swiftCommand(platform: .linux, environment: [:]) == missing)
    }

    @Test("macOS adds no build-system flag; Linux pins the native one so every build and test command agrees")
    func buildSystemArgumentsPerHost() {
        #expect(HostToolchain.buildSystemArguments(platform: .macOS).isEmpty)
        #expect(HostToolchain.buildSystemArguments(platform: .linux) == ["--build-system", "native"])
        #expect(HostToolchain.disableIndexStoreArguments(platform: .macOS) == ["--disable-index-store"])
        #expect(HostToolchain.disableIndexStoreArguments(platform: .linux).isEmpty)
    }

    private func expectRefusal(_ expected: ToolchainLocationError, path: String, data: Data) async {
        await #expect(throws: expected) {
            try await locateLinux(path: path, run: okRunner(data))
        }
    }
}

final class ToolCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}
