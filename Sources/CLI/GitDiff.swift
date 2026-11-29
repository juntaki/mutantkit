import Foundation
import MutationExecution
import MutationPlanner

enum GitDiffError: Error, CustomStringConvertible {
    case gitFailed(base: String, message: String)
    case unreadableDiff(base: String, DiffScope.ParseError)
    case untrackedListingFailed(message: String)
    case untrackedFileUnreadable(path: String, reason: String)

    var description: String {
        switch self {
        case let .gitFailed(base, message):
            "Could not diff against '\(base)': \(message)"
        case let .unreadableDiff(base, error):
            "Could not read the diff against '\(base)': \(error)"
        case let .untrackedListingFailed(message):
            "Could not list untracked files to include them in the diff scope: \(message)"
        case let .untrackedFileUnreadable(path, reason):
            "Could not include the untracked file '\(path)' in the diff scope: \(reason). "
                + "Add it to .gitignore, or delete or move it, so it is not silently left out of the scope."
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
    /// tracked changes; `git diff` against `base` does not list untracked
    /// files. A new, not-yet-added Swift file is still part of the change, so
    /// untracked, non-ignored `*.swift` files (`git ls-files --others
    /// --exclude-standard`, run through the same checked process path) join the
    /// scope as whole-file ranges (symbolic links, binary files and paths the
    /// planner's mandatory eligibility policy never admits are skipped, as the
    /// source walker and `git diff` skip them). One that cannot be read as a regular UTF-8-named
    /// file, or a nested git repository, fails with `untrackedFileUnreadable`
    /// rather than being left out. Unquoting of git's C-style paths and every hunk check live in
    /// `DiffScope.parse(unifiedDiff:)`, the only patch parser.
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

        try Self.requireComplete(result, base: base)

        let tracked: DiffScope
        do {
            tracked = try DiffScope.parse(unifiedDiff: String(decoding: result.standardOutput, as: UTF8.self))
        } catch let error as DiffScope.ParseError {
            throw GitDiffError.unreadableDiff(base: base, error)
        }

        let listing = try await processRunner(
            "/usr/bin/git",
            ["ls-files", "-z", "--others", "--exclude-standard"],
            root,
            120
        )
        try Self.requireComplete(listing, base: base) { .untrackedListingFailed(message: $0) }

        // Merged last: a path that is both a tracked deletion and untracked
        // (`git rm --cached`) contributes nothing from the deletion, so the
        // whole-file range is the right answer.
        var lines = tracked.changedLines
        for rawPath in listing.standardOutput.split(separator: 0, omittingEmptySubsequences: true) {
            guard let path = String(validatingUTF8: Array(rawPath).map { CChar(bitPattern: $0) } + [0]) else {
                throw GitDiffError.untrackedFileUnreadable(
                    path: String(decoding: rawPath, as: UTF8.self), reason: "its name is not valid UTF-8"
                )
            }
            // Paths the planner's mandatory eligibility policy never admits
            // (unignored `Pods/`, `.build/checkouts`, manifests) cannot be
            // planned, so they are neither read nor able to fail the scope.
            if path.hasSuffix("/")
                ? SourceEligibilityPolicy.mandatoryDirectoryVerdict(relativePath: path) != nil
                : SourceEligibilityPolicy.mandatoryFileVerdict(relativePath: path) != nil {
                continue
            }
            // Listed without a pathspec so a nested git repository, which git
            // reports as a bare `dir/` entry that no `*.swift` pathspec could
            // match, is seen instead of silently skipped.
            if path.hasSuffix("/") {
                throw GitDiffError.untrackedFileUnreadable(
                    path: path, reason: "it is a nested git repository whose files cannot be listed"
                )
            }
            let count = try Self.lineCount(ofUntracked: path, in: root)
            if count > 0 { lines[path] = [1 ..< count + 1] }
        }
        return DiffScope(changedLines: lines)
    }

    /// A truncated result would silently shrink the scope to what happened to
    /// be captured, so incomplete output is a failure too.
    private static func requireComplete(
        _ result: ProcessResult,
        base: String,
        failure: ((String) -> GitDiffError)? = nil
    ) throws {
        guard result.succeededWithCompleteOutput else {
            let message = String(decoding: result.standardError, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = message.isEmpty
                ? (result.outputComplete
                    ? "git exited \(result.exitStatusDescription)"
                    : "git's output could not be fully captured")
                : message
            throw failure?(detail) ?? GitDiffError.gitFailed(base: base, message: detail)
        }
    }

    /// Number of lines `git diff` would report for a new file (none for binary): newline count,
    /// plus one for a final line without a trailing newline.
    private static func lineCount(ofUntracked path: String, in root: URL) throws -> Int {
        let url = root.appendingPathComponent(path)
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            // The source walker never follows symbolic links, so a linked
            // file can never be planned; it is out of scope by construction.
            if values.isSymbolicLink == true { return 0 }
            guard values.isRegularFile == true else {
                throw GitDiffError.untrackedFileUnreadable(path: path, reason: "it is not a regular file")
            }
            let data = try Data(contentsOf: url)
            // git treats a NUL in the first 8000 bytes as binary and reports
            // no lines for it, so it contributes no range here either
            // (`.gitattributes` overrides of that heuristic are not consulted).
            if data.prefix(8000).contains(0) { return 0 }
            let newlines = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
            return newlines + (data.last.map { $0 != 0x0A } == true ? 1 : 0)
        } catch let error as GitDiffError {
            throw error
        } catch {
            throw GitDiffError.untrackedFileUnreadable(path: path, reason: error.localizedDescription)
        }
    }
}
