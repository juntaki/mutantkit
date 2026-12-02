import Foundation
import MutationModel

/// Turns raw LLVM profiles into the `llvm-cov export` JSON that `SourceCoverageReader`
/// reads, on either OS: the same two tool invocations, reached through the
/// `HostToolchain`'s commands (`xcrun llvm-cov` or the toolchain's own `llvm-cov`).
///
/// The result is the identical `llvm.coverage.json.export` document `swift test
/// --enable-code-coverage` writes to `codecov/*.json`, so there is one meaning of
/// "coverage" for both platforms.
public enum LLVMCoverageExporter {
    public enum ExportResult: Sendable, Equatable {
        case exported(Data)
        case unavailable(reason: String)
    }

    /// `llvm-profdata merge -sparse <profile> -o <profdata>`. Required even for one
    /// `.profraw`: `llvm-cov export` reads only the indexed form. Always one profile
    /// into one profdata, never two tests' profiles combined.
    static func mergeArguments(profile: URL, output: URL) -> [String] {
        ["merge", "-sparse", profile.path, "-o", output.path]
    }

    /// `llvm-cov export` arguments: the first binary positional, every other as `-object`.
    /// `sources`, when non-empty, are the only files the export reports on (llvm-cov's trailing positionals).
    /// `-skip-functions` drops the `functions[]` array, which is most of the document and which
    /// `SourceCoverageReader` never reads; `files[].segments` were verified identical with and without it.
    static func exportArguments(
        profileData: URL, binaries: [URL], textFormat: Bool = false, sources: [URL] = []
    ) -> [String] {
        guard let first = binaries.first else { return [] }
        var arguments = ["export", "-skip-functions"]
        if textFormat { arguments.append("-format=text") }
        arguments.append("-instr-profile=\(profileData.path)")
        arguments.append(first.path)
        for binary in binaries.dropFirst() { arguments += ["-object", binary.path] }
        return arguments + sources.map(\.path)
    }

    /// - Parameters:
    ///   - profile: one test's own `.profraw`.
    ///   - binaries: the binary(ies) the profile was recorded against: a Mach-O test bundle
    ///     executable on macOS, the ELF test executable on Linux.
    ///   - sources: restricts the export to these files; empty reports every file.
    ///   - scratchDirectory: where the intermediate `.profdata` is written.
    public static func export(
        profile: URL,
        binaries: [URL],
        sources: [URL] = [],
        scratchDirectory: URL,
        toolchain: HostToolchain,
        timeoutSeconds: Double = ToolBudgets.boundedToolSeconds,
        run: ToolRunner
    ) async -> ExportResult {
        guard FileManager.default.fileExists(atPath: profile.path) else {
            return .unavailable(reason: "no profile at \(profile.path)")
        }
        guard !binaries.isEmpty else {
            return .unavailable(reason: "no binary to export coverage against")
        }

        try? FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
        let profdata = scratchDirectory.appendingPathComponent("\(UUID().uuidString).profdata")

        let merge = toolchain.llvmProfdata
        let mergeResult: ToolOutput
        do {
            mergeResult = try await run(
                merge.executable, merge.arguments(mergeArguments(profile: profile, output: profdata)),
                scratchDirectory, timeoutSeconds
            )
        } catch {
            return .unavailable(reason: "could not launch llvm-profdata: \(error)")
        }
        guard mergeResult.succeededWithCompleteOutput else {
            return .unavailable(reason: "llvm-profdata merge failed or produced incomplete output")
        }

        let cov = toolchain.llvmCov
        let exportResult: ToolOutput
        do {
            exportResult = try await run(
                cov.executable, cov.arguments(exportArguments(profileData: profdata, binaries: binaries, sources: sources)),
                scratchDirectory, timeoutSeconds
            )
        } catch {
            return .unavailable(reason: "could not launch llvm-cov: \(error)")
        }
        guard exportResult.succeededWithCompleteOutput else {
            return .unavailable(reason: "llvm-cov export failed or produced incomplete output")
        }

        return .exported(exportResult.standardOutput)
    }
}
