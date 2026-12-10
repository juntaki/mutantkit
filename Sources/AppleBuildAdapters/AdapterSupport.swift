import Foundation
import MutationExecution
import MutationModel
import SwiftFrontend
import SwiftPMToolchain

/// Absolute paths to the tools these adapters spawn.
///
/// Absolute because `ProcessSupervisor` hands the executable straight to
/// `posix_spawn`, which does not search `PATH`. Everything Apple ships is reached
/// through `xcrun`, so the active toolchain — not this process's environment —
/// decides which `swift` or `simctl` actually runs.
enum ToolPaths {
    static let xcrun = HostToolchain.macOSXcrun
    /// `swift` for this host: `xcrun swift` on macOS, the `swift` on `PATH` on Linux.
    static let swift = HostToolchain.swiftCommand()

    /// `swift <arguments>` for a build or test command, with the host's build-system flags.
    static func swiftBuilding(_ arguments: [String]) -> [String] {
        swift.arguments(arguments + HostToolchain.buildSystemArguments())
    }

    static let xcodebuild = "/usr/bin/xcodebuild"
}

public enum SchemataWriteError: Error, Equatable, CustomStringConvertible {
    case pathOutsideWorkspace(path: String, workspace: String)

    public var description: String {
        switch self {
        case let .pathOutsideWorkspace(path, workspace):
            "lowered source path \(path) resolves outside workspace \(workspace)"
        }
    }
}

/// Writes a `SchemataLowerer`-produced source into a workspace — shared by
/// every `SchemataBuildable` adapter (`SwiftPackageMacOSAdapter`,
/// `XcodeBuildAdapter`), since none of this is build-system-specific.
enum SchemataSourceWriter {
    static func write(_ source: SchemataSourceFile, in workspace: URL) throws {
        let destination = try resolveWriteURL(in: workspace, relativePath: source.relativePath)
        try SourceRewrite.write(Data(source.contents.utf8), to: destination)
    }

    /// The same directory-traversal discipline `WorkspaceManager
    /// .resolveSourceURL` already applies to isolated-mode mutation
    /// application: a lowered source's `relativePath` is data, and data
    /// does not get to name its way outside the sandbox, nor through a
    /// symlink that happens to resolve outside it. Not implemented by
    /// calling into `WorkspaceManager` directly — no `SchemataBuildable`
    /// adapter holds an instance of it.
    ///
    /// Deliberately resolves symlinks on the candidate's *parent*
    /// directory, not the candidate itself, unlike a naive port of
    /// `resolveSourceURL`'s own two-stage check: `URL
    /// .resolvingSymlinksInPath()` only resolves an intermediate symlink
    /// when the *full* path, including the last component, already
    /// exists on disk — confirmed empirically, not assumed. A lowered
    /// source in practice always overwrites a file the sandbox already
    /// has (every `relativePath` a chunk touches names a real file from
    /// the checked-out project), so that gap is not reachable from
    /// `buildSchemataChunk`'s real call pattern — but writing this check
    /// so it only defends the reachable case would be exactly the kind
    /// of narrow, assumption-laden safety check this codebase does not
    /// trust elsewhere. Resolving the *parent* directory (which does
    /// exist, being part of the sandbox's own tree) and re-appending the
    /// leaf catches a malicious intermediate symlink regardless of
    /// whether the leaf file itself exists yet.
    private static func resolveWriteURL(in workspace: URL, relativePath: String) throws -> URL {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        guard candidate.path.hasPrefix(root.path + "/") else {
            throw SchemataWriteError.pathOutsideWorkspace(path: candidate.path, workspace: root.path)
        }

        let resolvedParent = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let resolved = resolvedParent.appendingPathComponent(candidate.lastPathComponent).standardizedFileURL
        guard resolved.path.hasPrefix(root.path + "/") else {
            throw SchemataWriteError.pathOutsideWorkspace(path: resolved.path, workspace: root.path)
        }
        return resolved
    }
}

/// Strips credentials from output before it is stored in a diagnosis.
///
/// Build logs quote the environment they ran with, and CI environments routinely
/// carry signing secrets and registry tokens. A diagnosis is written to disk and
/// pasted into issues, so it must never be the thing that leaks them.
enum OutputRedactor {
    /// Environment variables whose *values* are removed wherever they appear.
    /// Matching by name is not enough — the value gets echoed inside compiler
    /// invocations where the name is nowhere nearby.
    private static let sensitiveNamePattern =
        "(?:TOKEN|SECRET|PASSWORD|PASSWD|APIKEY|API_KEY|KEY|CREDENTIAL|AUTH|SESSION|COOKIE|PRIVATE)"

    private static let patterns: [(NSRegularExpression, String)] = {
        let specifications: [(String, String)] = [
            // `SOME_TOKEN=value` / `SOME_TOKEN: value` in echoed environments.
            ("(?i)\\b([A-Z0-9_]*\(sensitiveNamePattern)[A-Z0-9_]*)\\s*[=:]\\s*(\"[^\"]*\"|'[^']*'|\\S+)", "$1=<redacted>"),
            // `--password value`, `-token value` on recorded command lines.
            ("(?i)(--?[a-z0-9-]*\(sensitiveNamePattern)[a-z0-9-]*)[= ]+(\"[^\"]*\"|'[^']*'|\\S+)", "$1 <redacted>"),
            // Bearer tokens in any quoted header.
            ("(?i)\\b(bearer|basic)\\s+[A-Za-z0-9._~+/=-]{8,}", "$1 <redacted>"),
            // Credentials embedded in a URL's authority.
            ("(?i)([a-z][a-z0-9+.-]*://)[^/@\\s:]+:[^/@\\s]+@", "$1<redacted>@")
        ]
        return specifications.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    static func redact(_ text: String) -> String {
        patterns.reduce(text) { partial, entry in
            entry.0.stringByReplacingMatches(
                in: partial,
                range: NSRange(partial.startIndex..., in: partial),
                withTemplate: entry.1
            )
        }
    }

    /// Replaces the current user's home directory with `~`, so a quoted path
    /// does not carry the account name into a report.
    static func abbreviatingHomeDirectory(_ text: String, home: String = NSHomeDirectory()) -> String {
        let trimmedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard trimmedHome.count > 1 else { return text }
        return text.replacingOccurrences(of: trimmedHome + "/", with: "~/")
    }

    /// Redacts, then keeps the tail.
    ///
    /// The tail, because a compiler's first error is followed by hundreds of
    /// cascading ones and the summary that names the real problem is printed last.
    static func redactAndTruncate(_ text: String, limit: Int = 16000) -> String {
        let redacted = redact(text)
        guard redacted.count > limit else { return redacted }
        return "<earlier output truncated>\n" + String(redacted.suffix(limit))
    }
}

/// Builds a `CommandRecord` from a supervised run.
///
/// Every command this module spawns is recorded, because `reproduce` must be able
/// to replay the exact invocation rather than an approximation of it.
enum CommandRecording {
    static func record(
        executable: String,
        arguments: [String],
        workingDirectory: URL,
        result: ProcessResult?
    ) -> CommandRecord {
        CommandRecord(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory.path,
            exitCode: result.flatMap { $0.exitStatusAvailable ? $0.exitCode : nil },
            durationSeconds: result?.durationSeconds
        )
    }
}

extension ProcessResult {
    /// Why the process failed, never empty: a timeout (naming the budget it was
    /// held to when the caller knows it), an uncaptured stream, stderr, or the
    /// exit status when stderr is blank.
    func failureDiagnosis(budgetSeconds: Double? = nil) -> String {
        func seconds(_ value: Double) -> String { String(format: "%.0f", value) }
        if timedOut {
            let budget = budgetSeconds.map { " at its \(seconds($0))s budget" } ?? ""
            return "timed out after \(seconds(durationSeconds))s\(budget)"
        }
        guard outputComplete else { return "the process's output could not be fully captured" }
        let stderr = String(decoding: standardError, as: UTF8.self)
        if !stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return stderr }
        if let terminatingSignal { return "terminated by signal \(terminatingSignal) with no stderr" }
        return "exited with status \(exitCode) with no stderr"
    }

    /// Redacted stdout and stderr together, in the order a reader expects.
    var combinedOutput: String {
        let out = String(decoding: standardOutput, as: UTF8.self)
        let err = String(decoding: standardError, as: UTF8.self)
        return [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// A production call to `ProcessSupervisor.run`, injectable — mirrors
/// `RunContextProbe.ProcessRunner` for the identical reason: a test can
/// substitute a real `ProcessResult` (e.g. one with `outputComplete ==
/// false`) without reproducing the real subprocess condition that produces
/// it. `XcodeBuildAdapter.uninstallStaleApp` is the one caller today.
typealias ProcessRunner = @Sendable (
    _ executable: String, _ arguments: [String], _ workingDirectory: URL, _ timeoutSeconds: Double
) async throws -> ProcessResult

let defaultProcessRunner: ProcessRunner = { executable, arguments, workingDirectory, timeoutSeconds in
    try await ProcessSupervisor.run(
        executable: executable, arguments: arguments, workingDirectory: workingDirectory, timeoutSeconds: timeoutSeconds
    )
}

/// Free space on the volume holding `url`, in bytes.
public func availableDiskSpace(at url: URL) -> Int64? {
    #if canImport(Darwin)
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    #else
        // Foundation on Linux has no volume-capacity resource key: ask the filesystem directly
        // (blocks an unprivileged process may still use, times the fragment size).
        var stats = statvfs()
        guard statvfs(url.path, &stats) == 0 else { return nil }
        let (bytes, overflow) = Int64(stats.f_bavail).multipliedReportingOverflow(by: Int64(stats.f_frsize))
        return overflow ? nil : bytes
    #endif
}

func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useGB, .useMB]
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}
