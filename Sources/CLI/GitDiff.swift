import Foundation
import MutationExecution
import MutationPlanner

enum GitDiffError: Error, CustomStringConvertible {
    case gitFailed(base: String, message: String)
    case unreadableDiff(base: String, DiffScope.ParseError)

    var description: String {
        switch self {
        case let .gitFailed(base, message):
            "Could not diff against '\(base)': \(message)"
        case let .unreadableDiff(base, error):
            "Could not read the diff against '\(base)': \(error)"
        }
    }
}

/// Reads changed line ranges from git.
///
/// This lives in the CLI rather than in `MutationPlanner` so that the planner
/// stays subprocess-free and testable: it takes a `DiffScope` as data and does
/// not care whether git, a CI provider, or a fixture produced it.
enum GitDiff {
    /// Line ranges changed in the working tree relative to `base`.
    ///
    /// Uses `--unified=0` so each hunk covers only changed lines: with the
    /// default context, a hunk would claim three untouched lines either side and
    /// a PR-scoped run would mutate code the change never touched.
    ///
    /// Uses `--relative` so paths come back relative to `root`, which is how the
    /// planner names files. Without it git prints paths relative to the
    /// repository root, so a project in a subdirectory of its repository
    /// (`repo/Packages/MyPackage`) gets keys like `Packages/MyPackage/Sources/…`
    /// that match nothing, and the plan is silently empty. When `root` is the
    /// repository root it changes nothing.
    ///
    /// The invocation is fixed so user git configuration cannot change what the
    /// parser sees: explicit `a/` `b/` prefixes (over `diff.noprefix` /
    /// `diff.mnemonicPrefix`), no external diff or textconv, no colour. Scope is
    /// *tracked* files only: `git diff` against `base` does not list untracked
    /// files, so a brand-new, never-added Swift file is outside the scope until
    /// it is added to the index. Unquoting of git's C-style paths and every
    /// hunk check live in `DiffScope.parse(unifiedDiff:)`, the only patch parser.
    static func changedLines(
        since base: String,
        in root: URL,
        processRunner: RunContextProbe.ProcessRunner = RunContextProbe.defaultProcessRunner
    ) async throws -> DiffScope {
        let result = try await processRunner(
            "/usr/bin/git",
            [
                "-c", "core.quotePath=true", "diff", "--inter-hunk-context=0", "--relative", "--unified=0",
                "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames",
                "--src-prefix=a/", "--dst-prefix=b/", base, "--", "*.swift"
            ],
            root,
            120
        )

        // A truncated diff would silently shrink the scope to the hunks that
        // happened to be captured, so incomplete output is a failure too.
        guard result.succeededWithCompleteOutput else {
            let message = String(decoding: result.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw GitDiffError.gitFailed(base: base, message: message.isEmpty
                ? (result.outputComplete
                    ? "git exited \(result.exitStatusDescription)"
                    : "git's output could not be fully captured")
                : message)
        }

        do {
            return try DiffScope.parse(unifiedDiff: String(decoding: result.standardOutput, as: UTF8.self))
        } catch let error as DiffScope.ParseError {
            throw GitDiffError.unreadableDiff(base: base, error)
        }
    }
}
