import Foundation
import MutationExecution
import MutationModel
import SwiftPMToolchain

/// Turns one test's raw `.profraw` (from `SwiftPMDirectCoverageRunner`) into the exact
/// `llvm.coverage.json.export` JSON shape `swift test --enable-code-coverage`'s own
/// `codecov/*.json` files are, so this fast path feeds `SourceCoverageReader` the
/// identical evidence format the serial oracle does. The two tool invocations live in
/// `LLVMCoverageExporter`, shared with Linux; this runs them through `xcrun`.
enum SwiftPMCoverageExporter {
    typealias ExportResult = LLVMCoverageExporter.ExportResult

    /// The tools to export with: `xcrun`'s on macOS; on Linux the active toolchain's `llvm-profdata`/`llvm-cov`,
    /// located once per package directory (the probe is one `swift -print-target-info`). `nil` when they cannot
    /// be pinned down: the caller then measures the ordinary way.
    static func toolchain(
        workingDirectory: URL, platform: HostPlatform = .current, processRunner: ProcessRunner = defaultProcessRunner
    ) async -> HostToolchain? {
        guard platform == .linux else { return .xcrun(path: ToolPaths.xcrun) }
        if let cached = LinuxToolchainCache.value(for: workingDirectory.path) { return cached }
        guard let located = try? await HostToolchain.locate(
            platform: .linux, workingDirectory: workingDirectory,
            run: { executable, arguments, directory, timeout in
                let result = try await processRunner(executable, arguments, directory, timeout)
                return ToolOutput(
                    succeeded: result.succeeded, outputComplete: result.outputComplete,
                    standardOutput: result.standardOutput, standardError: result.standardError
                )
            }
        ) else { return nil }
        LinuxToolchainCache.store(located, for: workingDirectory.path)
        return located
    }

    static func export(
        profileURL: URL,
        binaries: [URL],
        sources: [URL] = [],
        scratchDirectory: URL,
        timeoutSeconds: Double = ToolBudgets.boundedToolSeconds,
        toolchain: HostToolchain = .xcrun(path: ToolPaths.xcrun),
        processRunner: ProcessRunner = defaultProcessRunner
    ) async -> ExportResult {
        await LLVMCoverageExporter.export(
            profile: profileURL,
            binaries: binaries,
            sources: sources,
            scratchDirectory: scratchDirectory,
            toolchain: toolchain,
            timeoutSeconds: timeoutSeconds,
            run: { executable, arguments, directory, timeout in
                let result = try await processRunner(executable, arguments, directory, timeout)
                return ToolOutput(
                    succeeded: result.succeeded, outputComplete: result.outputComplete,
                    standardOutput: result.standardOutput, standardError: result.standardError
                )
            }
        )
    }
}

/// The located Linux toolchain per package directory, so the per-unit direct measurement probes it once.
/// Only a successful location is kept, so a failed probe is retried.
enum LinuxToolchainCache {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cached: [String: HostToolchain] = [:]

    static func value(for directory: String) -> HostToolchain? {
        lock.lock()
        defer { lock.unlock() }
        return cached[directory]
    }

    static func store(_ toolchain: HostToolchain, for directory: String) {
        lock.lock()
        cached[directory] = toolchain
        lock.unlock()
    }
}
