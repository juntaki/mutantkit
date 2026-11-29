import Foundation
import MutationModel
import MutationPlanner
import Testing

/// `DiffScope` is the rule for "only mutate what the pull request touched". A
/// mutant outside the scope is still discovered, still counted in `discovered`,
/// and recorded as `outsideDiff` rather than silently dropped — that accounting
/// is the only thing keeping a PR-scoped score honest.
@Suite("Diff scope")
struct DiffScopeTests {
    // MARK: - Construction

    @Test("Changed lines are exposed per file")
    func changedLinesArePerFile() {
        let scope = DiffScope(changedLines: [
            "Sources/Foo.swift": [3 ..< 5, 10 ..< 11],
            "Sources/Bar.swift": [1 ..< 2]
        ])

        #expect(scope.changedFiles == ["Sources/Bar.swift", "Sources/Foo.swift"])
        #expect(!scope.isEmpty)
    }

    @Test("An empty map reports as empty")
    func emptyScopeIsEmpty() {
        #expect(DiffScope(changedLines: [:]).isEmpty)
    }

    /// A file whose only range collapses to zero (a deletion-only hunk) is
    /// dropped: there is nothing on the post-image side to mutate.
    @Test("Empty ranges are normalized away")
    func emptyRangesAreDropped() {
        let scope = DiffScope(changedLines: [
            "Sources/Foo.swift": [5 ..< 5, 1 ..< 2]
        ])

        #expect(scope.changedLines["Sources/Foo.swift"] == [1 ..< 2])
    }

    /// Overlapping and adjacent hunks merge into one, so a mutation just inside
    /// the seam does not depend on how the diff tool happened to carve it up.
    @Test("Overlapping and adjacent ranges are merged")
    func overlappingRangesAreMerged() {
        let scope = DiffScope(changedLines: [
            "Sources/Foo.swift": [1 ..< 4, 3 ..< 6, 10 ..< 12, 12 ..< 14]
        ])

        #expect(scope.changedLines["Sources/Foo.swift"] == [1 ..< 6, 10 ..< 14])
    }

    @Test("contains answers for the file and line it was given")
    func containsIsByFileAndLine() {
        let scope = DiffScope(changedLines: ["Sources/Foo.swift": [10 ..< 12]])

        #expect(scope.contains(file: "Sources/Foo.swift", line: 10))
        #expect(scope.contains(file: "Sources/Foo.swift", line: 11))
        #expect(!scope.contains(file: "Sources/Foo.swift", line: 12))
        #expect(!scope.contains(file: "Sources/Foo.swift", line: 9))
        #expect(!scope.contains(file: "Sources/Other.swift", line: 10))
    }

    // MARK: - split (the rule that feeds `.outsideDiff`)

    /// The split is what the planner turns into `SkippedMutation.reason ==
    /// .outsideDiff`. A point on a touched line stays in scope; a point one
    /// line above the hunk drops out — and never silently.
    @Test("split partitions points by whether their line is in the diff")
    func splitPartitionsByLine() {
        let inScope = Self.point(id: "in", file: "Sources/Foo.swift", line: 10)
        let belowHunk = Self.point(id: "below", file: "Sources/Foo.swift", line: 99)
        let otherFile = Self.point(id: "other", file: "Sources/Bar.swift", line: 1)

        let scope = DiffScope(changedLines: ["Sources/Foo.swift": [10 ..< 12]])
        let (inScopePoints, outOfScope) = scope.split([inScope, belowHunk, otherFile])

        #expect(inScopePoints.map(\.id.rawValue) == ["in"])
        #expect(outOfScope.map(\.id.rawValue) == ["below", "other"])
    }

    /// An empty-but-present scope means "nothing is in scope". The planner's
    /// nil-vs-present distinction is what separates "no diff requested" from
    /// "the diff is empty": the present-but-empty case has to drop everything
    /// rather than silently widening to the whole project.
    @Test("A present-but-empty scope drops every point")
    func emptyButPresentDropsEverything() {
        let a = Self.point(id: "a", file: "Sources/Foo.swift", line: 1)
        let b = Self.point(id: "b", file: "Sources/Bar.swift", line: 2)

        let (kept, dropped) = DiffScope(changedLines: [:]).split([a, b])

        #expect(kept.isEmpty)
        #expect(dropped.count == 2)
    }

    // MARK: - Unified diff parsing

    @Test("Parses git diff --unified=0 into a scope")
    func parsesUnifiedDiff() throws {
        let diff = """
        diff --git a/Sources/Foo.swift b/Sources/Foo.swift
        index 0000000..1111111 100644
        --- a/Sources/Foo.swift
        +++ b/Sources/Foo.swift
        @@ -10,3 +10,5 @@ struct Foo {
         context line
        +added line one
        +added line two
         context line
         context line
        @@ -40,1 +42,1 @@ struct Foo {
        -old line
        +new line
        """

        let scope = try DiffScope.parse(unifiedDiff: diff)

        #expect(scope.changedFiles == ["Sources/Foo.swift"])
        // First hunk: 5 post-image lines (10..15).
        // Second hunk: 1 post-image line (42..43).
        #expect(scope.changedLines["Sources/Foo.swift"] == [10 ..< 15, 42 ..< 43])
        #expect(scope.contains(file: "Sources/Foo.swift", line: 10))
        #expect(scope.contains(file: "Sources/Foo.swift", line: 14))
        #expect(!scope.contains(file: "Sources/Foo.swift", line: 15))
        #expect(scope.contains(file: "Sources/Foo.swift", line: 42))
    }

    /// `@@ -10,3 +12 @@` with no count means one line. Diff tools do emit this
    /// abbreviation, and reading it as zero would silently drop the line.
    @Test("A hunk header with no count means one line")
    func omittedCountMeansOne() throws {
        let diff = """
        --- a/Sources/Foo.swift
        +++ b/Sources/Foo.swift
        @@ -1,0 +5 @@ struct Foo
        +added
        """

        let scope = try DiffScope.parse(unifiedDiff: diff)
        #expect(scope.changedLines["Sources/Foo.swift"] == [5 ..< 6])
    }

    /// A count of zero means the hunk only deleted lines; nothing on the
    /// post-image was touched, so there is nothing to mutate.
    @Test("A zero-count hunk contributes nothing")
    func zeroCountHunkContributesNothing() throws {
        let diff = """
        --- a/Sources/Foo.swift
        +++ b/Sources/Foo.swift
        @@ -1,1 +5,0 @@ struct Foo
        -removed
        """

        let scope = try DiffScope.parse(unifiedDiff: diff)
        #expect(scope.isEmpty)
    }

    @Test("A deleted file contributes nothing")
    func deletedFileContributesNothing() throws {
        let diff = """
        --- a/Sources/Deleted.swift
        +++ /dev/null
        @@ -1,3 +0,0 @@ struct Deleted
        -line
        -line
        -line
        """

        #expect(try DiffScope.parse(unifiedDiff: diff).isEmpty)
    }

    /// The `a/`/`b/` prefixes are stripped. A diff with quoted paths and the
    /// other prefixes git sometimes emits (`c/`, `i/`, `w/`, `o/`) has to be
    /// normalised back to a repository-relative path the plan can use.
    @Test("Path prefixes are stripped, including quoted paths")
    func pathPrefixesAreStripped() throws {
        let diff = """
        --- "a/Sources/Quote Path.swift"
        +++ "b/Sources/Quote Path.swift"
        @@ -1,1 +1,2 @@ struct Q
         context
        +added
        """

        let scope = try DiffScope.parse(unifiedDiff: diff)
        #expect(scope.changedFiles == ["Sources/Quote Path.swift"])
    }

    @Test("A diff with no hunks produces an empty scope")
    func noHunksIsEmpty() throws {
        #expect(try DiffScope.parse(unifiedDiff: "").isEmpty)
        #expect(try DiffScope.parse(unifiedDiff: "diff --git a/A.swift b/A.swift\nindex 1..2 100644\n").isEmpty)
    }

    // MARK: - Checked contract: anything unparsable is an error, never a smaller scope

    private static func rejects(_ diff: String, containing fragment: String) {
        do {
            let scope = try DiffScope.parse(unifiedDiff: diff)
            Issue.record("Expected a ParseError, got scope \(scope.changedLines)", sourceLocation: #_sourceLocation)
        } catch let error as DiffScope.ParseError {
            #expect(error.description.contains(fragment), "\(error)")
        } catch {
            Issue.record("Wrong error \(error)")
        }
    }

    @Test("A ---/+++ pair with no hunk is a truncated patch, not an empty scope")
    func headerOnlyPairIsRejected() {
        Self.rejects("--- a/A.swift\n+++ b/A.swift\n", containing: "without any hunk")
        Self.rejects(
            "diff --git a/A.swift b/A.swift\n--- a/A.swift\n+++ b/A.swift\ndiff --git a/B.swift b/B.swift\n",
            containing: "without any hunk"
        )
    }

    private static let head = "--- a/A.swift\n+++ b/A.swift\n"

    @Test("Unrecognised text is an error, not an empty scope")
    func unrecognisedTextThrows() {
        Self.rejects("no diff content here\n", containing: "unrecognised")
    }

    @Test("A malformed hunk header is an error")
    func malformedHunkHeaderThrows() {
        Self.rejects(Self.head + "@@ garbage @@\n+a\n", containing: "malformed hunk header")
        Self.rejects(Self.head + "@@ -1,0 + @@\n+a\n", containing: "malformed hunk header")
        Self.rejects(Self.head + "@@ -1,0 +1,x @@\n+a\n", containing: "malformed hunk header")
        Self.rejects(Self.head + "@@ -1,0 +99999999999999999999 @@\n+a\n", containing: "malformed hunk header")
    }

    @Test("A hunk outside any file, or with a non-b/ post-image, is an error")
    func hunkWithoutFileThrows() {
        Self.rejects("@@ -1,0 +1 @@\n+a\n", containing: "before any post-image")
        Self.rejects("--- a/A.swift\n+++ c/A.swift\n@@ -1,0 +1 @@\n+a\n", containing: "'b/' prefix")
    }

    @Test("A truncated hunk body is an error")
    func truncatedHunkThrows() {
        Self.rejects(Self.head + "@@ -1,0 +1,2 @@\n", containing: "truncated")
        Self.rejects(Self.head + "@@ -1,0 +1,2 @@\n+a\n", containing: "truncated")
    }

    @Test("A hunk body longer than its header declares is an error")
    func overlongHunkThrows() {
        Self.rejects(Self.head + "@@ -1,0 +1 @@\n+a\n+b\n", containing: "unrecognised")
    }

    @Test("Combined diffs are rejected")
    func combinedDiffThrows() {
        Self.rejects("diff --cc A.swift\n@@@ -1 -1 +1 @@@\n", containing: "combined")
    }

    @Test("An added line that looks like a file header is content, not a header")
    func addedLineResemblingHeaderIsContent() throws {
        let diff = Self.head + "@@ -1,0 +1,2 @@\n+++ b/Other.swift\n+@@ -9 +9 @@\n"
        let scope = try DiffScope.parse(unifiedDiff: diff)
        #expect(scope.changedLines == ["A.swift": [1 ..< 3]])
    }

    @Test("Removed lines that look like headers do not end the hunk")
    func removedLineResemblingHeaderIsContent() throws {
        let diff = Self.head + "@@ -3,2 +3 @@\n--- a/Other.swift\n-x\n+y\n"
        #expect(try DiffScope.parse(unifiedDiff: diff).changedLines == ["A.swift": [3 ..< 4]])
    }

    @Test("A no-newline marker and CRLF content do not disturb the hunk accounting")
    func noNewlineMarkerAndCRLF() throws {
        let diff = Self.head + "@@ -1 +1 @@\n-old\r\n\\ No newline at end of file\n+new\r\n\\ No newline at end of file\n"
        #expect(try DiffScope.parse(unifiedDiff: diff).changedLines == ["A.swift": [1 ..< 2]])
    }

    @Test("Binary, mode-only and pure-rename sections are valid and contribute nothing")
    func headerOnlySections() throws {
        let diff = """
        diff --git a/B.swift b/B.swift
        Binary files a/B.swift and b/B.swift differ
        diff --git a/M.swift b/M.swift
        old mode 100644
        new mode 100755
        diff --git a/Old.swift b/New.swift
        similarity index 100%
        rename from Old.swift
        rename to New.swift

        """
        #expect(try DiffScope.parse(unifiedDiff: diff).isEmpty)
    }

    @Test("A renamed-and-edited file is keyed by its new path")
    func renamedFileUsesNewPath() throws {
        let diff = [
            "diff --git a/Old.swift b/New.swift", "similarity index 90%", "rename from Old.swift", "rename to New.swift",
            "--- a/Old.swift", "+++ b/New.swift", "@@ -2 +2 @@", "-a", "+b", ""
        ].joined(separator: "\n")
        #expect(try DiffScope.parse(unifiedDiff: diff).changedLines == ["New.swift": [2 ..< 3]])
    }

    @Test("Quoted paths decode C-style escapes, octal UTF-8, tabs and quotes")
    func quotedPathsDecode() throws {
        let cases: [(quoted: String, path: String)] = [
            (#""b/\346\227\245\346\234\254.swift""#, "日本.swift"),
            (#""b/a\tb.swift""#, "a\tb.swift"),
            (#""b/q\"x\".swift""#, "q\"x\".swift"),
            (#""b/back\\slash.swift""#, "back\\slash.swift")
        ]
        for (quoted, path) in cases {
            let diff = "--- a/x.swift\n+++ \(quoted)\n@@ -1,0 +1 @@\n+a\n"
            #expect(try DiffScope.parse(unifiedDiff: diff).changedLines == [path: [1 ..< 2]], "\(quoted)")
        }
        Self.rejects("--- a/x.swift\n+++ \"b/\\377.swift\"\n@@ -1,0 +1 @@\n+a\n", containing: "UTF-8")
        Self.rejects("--- a/x.swift\n+++ \"b/bad\\q.swift\"\n@@ -1,0 +1 @@\n+a\n", containing: "escape")
        Self.rejects("--- a/x.swift\n+++ \"b/open.swift\n@@ -1,0 +1 @@\n+a\n", containing: "unterminated")
    }

    @Test("A quoted path containing a space carries git's trailing tab after the closing quote")
    func quotedSpacePathTrailingTab() throws {
        let diff = "--- a/x.swift\n+++ \"b/caf\\303\\251 x.swift\"\t\n@@ -1,0 +1 @@\n+a\n"
        #expect(try DiffScope.parse(unifiedDiff: diff).changedFiles == ["café x.swift"])
    }

    @Test("An unquoted path with a space carries git's trailing tab, which is not part of the name")
    func spacePathTrailingTab() throws {
        let diff = "--- a/A B.swift\t\n+++ b/A B.swift\t\n@@ -1,0 +1 @@\n+a\n"
        #expect(try DiffScope.parse(unifiedDiff: diff).changedFiles == ["A B.swift"])
    }

    // MARK: - Fixtures

    private static func point(id: String, file: String, line: Int) -> MutationPoint {
        let declaration = DeclarationIdentity(path: ["Q", "f()"])
        let mutationID = MutationID(rawValue: id)
        return MutationPoint(
            id: mutationID,
            file: file,
            enclosingDeclaration: declaration,
            operatorID: "swift.core.bool-literal-inversion",
            operatorVersion: 1,
            occurrenceIndex: 0,
            utf8Range: ByteRange(start: 0, end: 4),
            originalText: "true",
            replacementText: "false",
            prefixTokenFingerprint: "prefix",
            suffixTokenFingerprint: "suffix",
            sourceFileHash: ContentHash.of(file),
            expectedSyntaxKind: "booleanLiteralExpr",
            confidence: .high,
            executionMode: .isolated,
            line: line,
            column: 1
        )
    }
}
