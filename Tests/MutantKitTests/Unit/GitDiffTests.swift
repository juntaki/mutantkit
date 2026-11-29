@testable import CLI
import Foundation
import MutationExecution
import Testing

/// `changedLines(since:in:)` wraps a real `git diff` subprocess call, covered
/// against a real, disposable git repository rather than mocked. Patch parsing
/// itself lives in `DiffScope.parse(unifiedDiff:)` (see `DiffScopeTests`).
@Suite("GitDiff")
struct GitDiffTests {
    // MARK: - GitDiffError

    @Test("GitDiffError.gitFailed describes the base and the underlying message")
    func gitFailedErrorDescribesBaseAndMessage() {
        let error = GitDiffError.gitFailed(base: "main", message: "unknown revision")
        #expect(error.description.contains("main"))
        #expect(error.description.contains("unknown revision"))
    }

    // MARK: - changedLines(since:in:) — a real git subprocess, a real repo

    private func makeGitRepository() async throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mutantkit-gitdiff-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        func git(_ arguments: [String]) async throws {
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/git", arguments: arguments, workingDirectory: root, timeoutSeconds: 30
            )
            try #require(result.succeeded, "git \(arguments.joined(separator: " ")) failed: \(String(decoding: result.standardError, as: UTF8.self))")
        }

        try await git(["init", "-q"])
        try await git(["config", "user.email", "test@example.com"])
        try await git(["config", "user.name", "Test"])
        try Data("func original() {}\n".utf8).write(to: root.appendingPathComponent("Foo.swift"))
        try await git(["add", "Foo.swift"])
        try await git(["commit", "-q", "-m", "initial"])
        return root
    }

    @Test("changedLines reports the new-file range of an actual uncommitted edit")
    func changedLinesReportsARealEdit() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("func original() {}\nfunc added() {}\n".utf8).write(to: root.appendingPathComponent("Foo.swift"))

        let scope = try await GitDiff.changedLines(since: "HEAD", in: root)
        #expect(scope.changedLines["Foo.swift"] == [2 ..< 3])
    }

    @Test("changedLines against a base that does not exist throws GitDiffError.gitFailed with git's own message")
    func changedLinesAgainstUnknownBaseThrows() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }

        await #expect(throws: GitDiffError.self) {
            _ = try await GitDiff.changedLines(since: "not-a-real-ref", in: root)
        }
    }

    // MARK: - Real git output through the one parser

    private func commit(_ root: URL, _ files: [String: String]) async throws {
        for (name, body) in files {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(body.utf8).write(to: url)
        }
        for arguments in [["add", "."], ["commit", "-q", "-m", "c"]] {
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/git", arguments: arguments, workingDirectory: root, timeoutSeconds: 30
            )
            try #require(result.succeeded)
        }
    }

    private func stageAll(_ root: URL) async throws {
        let result = try await ProcessSupervisor.run(
            executable: "/usr/bin/git", arguments: ["add", "-A"], workingDirectory: root, timeoutSeconds: 30
        )
        try #require(result.succeeded)
    }

    @Test("An untracked Swift file is outside the scope (tracked-only policy) until it is added")
    func untrackedFilesAreOutOfScopeUntilAdded() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("let n = 1\n".utf8).write(to: root.appendingPathComponent("New.swift"))
        #expect(try await GitDiff.changedLines(since: "HEAD", in: root).isEmpty)
        try await stageAll(root)
        #expect(try await GitDiff.changedLines(since: "HEAD", in: root).changedLines == ["New.swift": [1 ..< 2]])
    }

    private func gitConfig(_ root: URL, _ key: String, _ value: String) async throws {
        let result = try await ProcessSupervisor.run(
            executable: "/usr/bin/git", arguments: ["config", key, value], workingDirectory: root, timeoutSeconds: 30
        )
        try #require(result.succeeded)
    }

    @Test("Japanese, quoted, tabbed and spaced file names are keyed by their real paths")
    func unusualPathsAreKeyedByRealPaths() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let names = [
            "日本語.swift", "q\"uote.swift", "tab\tname.swift", "with space.swift",
            "Nested/ディレクトリ/ü.swift", "café x.swift", "q\"s p.swift"
        ]
        try await commit(root, Dictionary(uniqueKeysWithValues: names.map { ($0, "let a = 1\n") }))
        for name in names {
            try Data("let a = 2\n".utf8).write(to: root.appendingPathComponent(name))
        }

        let scope = try await GitDiff.changedLines(since: "HEAD", in: root)
        #expect(scope.changedFiles == names.sorted())
        for name in names {
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path))
            #expect(scope.contains(file: name, line: 1), "\(name)")
        }
    }

    @Test("diff.interHunkContext and quotePath=false in user config cannot widen or change the scope")
    func interHunkAndQuotePathConfig() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try await commit(root, ["Wide.swift": (1 ... 6).map { "let v\($0) = 0\n" }.joined(), "日.swift": "let a = 1\n"])
        try await gitConfig(root, "diff.interHunkContext", "5")
        try await gitConfig(root, "core.quotePath", "false")
        try Data("let v1 = 1\nlet v2 = 0\nlet v3 = 0\nlet v4 = 1\nlet v5 = 0\nlet v6 = 0\n".utf8)
            .write(to: root.appendingPathComponent("Wide.swift"))
        try Data("let a = 2\n".utf8).write(to: root.appendingPathComponent("日.swift"))

        let scope = try await GitDiff.changedLines(since: "HEAD", in: root)
        #expect(scope.changedLines == ["Wide.swift": [1 ..< 2, 4 ..< 5], "日.swift": [1 ..< 2]])
    }

    @Test("User diff configuration (noprefix, mnemonic prefixes, external diff, colour) cannot change the scope")
    func userConfigurationDoesNotChangeTheParse() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try await gitConfig(root, "diff.noprefix", "true")
        try await gitConfig(root, "diff.mnemonicPrefix", "true")
        try await gitConfig(root, "color.ui", "always")
        try await gitConfig(root, "diff.external", "/usr/bin/false")
        try Data("func original() {}\nfunc added() {}\n".utf8).write(to: root.appendingPathComponent("Foo.swift"))

        let scope = try await GitDiff.changedLines(since: "HEAD", in: root)
        #expect(scope.changedLines == ["Foo.swift": [2 ..< 3]])
    }

    @Test("Added lines that look like diff headers do not create phantom files or lose the real one")
    func headerLookalikeContentInRealDiff() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("func original() {}\n++ b/Ghost.swift\n@@ -1 +1 @@\n-- a/Ghost.swift\n".utf8)
            .write(to: root.appendingPathComponent("Foo.swift"))

        let scope = try await GitDiff.changedLines(since: "HEAD", in: root)
        #expect(scope.changedLines == ["Foo.swift": [2 ..< 5]])
    }

    @Test("Files without a trailing newline, renames and deletions are read")
    func noNewlineRenameAndDelete() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try await commit(root, ["Gone.swift": "let g = 1\n", "Old.swift": (1 ... 10).map { "let v\($0) = \($0)\n" }.joined()])
        try FileManager.default.removeItem(at: root.appendingPathComponent("Gone.swift"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("Old.swift"), to: root.appendingPathComponent("New.swift"))
        try Data(((1 ... 10).map { "let v\($0) = \($0 == 2 ? 99 : $0)" }.joined(separator: "\n")).utf8).write(to: root.appendingPathComponent("New.swift"))
        try Data("func original() {}".utf8).write(to: root.appendingPathComponent("Foo.swift"))
        // Tracked-only policy: the rename is only visible to `git diff` once staged.
        try await stageAll(root)

        let scope = try await GitDiff.changedLines(since: "HEAD", in: root)
        #expect(scope.changedLines == ["Foo.swift": [1 ..< 2], "New.swift": [2 ..< 3, 10 ..< 11]])
    }

    @Test("A nested project root keys paths relative to that root")
    func nestedRootIsRelative() async throws {
        let root = try await makeGitRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        try await commit(root, ["Pkg/Sources/ユニット.swift": "let a = 1\n"])
        try Data("let a = 2\n".utf8).write(to: root.appendingPathComponent("Pkg/Sources/ユニット.swift"))

        let scope = try await GitDiff.changedLines(since: "HEAD", in: root.appendingPathComponent("Pkg"))
        #expect(scope.changedLines == ["Sources/ユニット.swift": [1 ..< 2]])
    }

    @Test("Diff output the parser cannot read is a GitDiffError, never a smaller scope")
    func unreadableDiffIsAnError() async {
        await #expect(throws: GitDiffError.self) {
            _ = try await GitDiff.changedLines(since: "HEAD", in: URL(fileURLWithPath: "/tmp")) { _, _, _, _ in
                ProcessResult(
                    exitCode: 0, standardOutput: Data("+++ b/A.swift\n@@ -1,0 +1,2 @@\n".utf8), standardError: Data(),
                    durationSeconds: 0, timedOut: false, terminatingSignal: nil, outputComplete: true, cleanupVerified: true
                )
            }
        }
    }
}
