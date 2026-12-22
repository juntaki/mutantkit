@testable import CLI
import Foundation
import MutationModel
import Testing

/// Turns a one-time manual audit into a permanent, mechanical gate — the
/// same stance `ProcessSupervisorBypassRegressionTests` takes, for a
/// different bug class.
///
/// The audit: `README.md` told every reader to pin
/// `uses: juntaki/mutantkit@v0.3.0` (three times, one of them annotated
/// "pin an exact release tag"), and `action.yml`'s `version:` input gave
/// `"v0.3.0"` as its example — while the only tags that have ever existed
/// are `v0.1.0-alpha.1`, `v0.1.0` and `v0.2.0`, and `README.md`'s own
/// status line three lines above the first bad pin said "Status: v0.2.0
/// (latest release)". A user copying the README's CI snippet got an
/// unresolvable action. It was byte-identical in the public repo, so it was
/// shipped, not merely drafted.
///
/// Nothing mechanical could have caught it: the version appears in prose,
/// in YAML the workflow linter never sees, and in a Markdown fence. The
/// only invariant available is an internal one, and it is enough —
/// **every MutantKit version this repository's user-facing documentation
/// names must be the version the documentation itself declares as the
/// latest release.** Whether that version has a matching git tag is the
/// release gate's job (`Scripts/release-gate.sh`), not this test's: a
/// snapshot checkout of the projected public tree has no tags to check
/// against, so a git-based assertion here would be untestable exactly
/// where it most needs to hold.
///
/// The scan is textual, per line, and deliberately narrow in one respect:
/// a `vX.Y.Z` inside a URL pointing somewhere other than this project's own
/// repository is somebody else's version number (the SARIF 2.1.0
/// specification link in `README.md` is the real instance) and is skipped.
/// Everything else — a pinned action ref, a release-download path, an
/// example in an input description, a version named in running prose — must
/// agree.
@Suite("Regression: documented MutantKit version pins agree with the declared release")
struct DocumentedVersionPinConsistencyTests {
    // MARK: - Locations

    /// `#filePath`-anchored, like `ProcessSupervisorBypassRegressionTests`:
    /// it resolves identically in this repository and in a projected public
    /// snapshot, and needs no environment, no git, and no build products.
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath) // …/Tests/MutantKitTests/Regression/<this file>
            .deletingLastPathComponent() // Regression
            .deletingLastPathComponent() // MutantKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repository root
    }

    /// Every file a user reads before typing a version. `docs/` and
    /// `plugins/` are globbed rather than listed so a new document is
    /// covered the day it is added, which is exactly when a stale pin is
    /// most likely to be copied into it.
    ///
    /// Also globs the public CI workflow YAML — the exact file class this
    /// project's own historical README/`action.yml` version-drift incident
    /// recurred in once already (an `@v1`-style floating tag, and a
    /// `version:` example naming a since-superseded release), in a place
    /// the workflow linter itself never checks for a MutantKit version
    /// string. Handles both trees this test file ships in unchanged: the
    /// published tree's real `.github/workflows/`, and the full development
    /// checkout's own source for that overlay, `oss-public/.github/workflows/`.
    ///
    /// Deliberately checks for `oss-public/` itself, not `.github/workflows`'
    /// own existence, to pick the right one: the development checkout has a
    /// real `.github/workflows/` of its own too (`codeql.yml`/`release.yml`,
    /// unrelated internal CI that never actually runs there), which looked
    /// like a false match for "we're in the published tree" and would have
    /// silently scanned the wrong, unrelated 2-file set instead of the real
    /// 5-file overlay source.
    private static var scannedFiles: [URL] {
        let root = repositoryRoot
        var files = [root.appendingPathComponent("README.md"), root.appendingPathComponent("action.yml")]
        for directory in ["docs", "plugins"] {
            let base = root.appendingPathComponent(directory)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "md" {
                files.append(url)
            }
        }
        let overlayWorkflowSource = root.appendingPathComponent("oss-public/.github/workflows")
        let isFullDevelopmentCheckout = FileManager.default.fileExists(atPath: root.appendingPathComponent("oss-public").path)
        let workflowsDirectory = isFullDevelopmentCheckout ? overlayWorkflowSource : root.appendingPathComponent(".github/workflows")
        if let walker = FileManager.default.enumerator(at: workflowsDirectory, includingPropertiesForKeys: nil) {
            for case let url as URL in walker where ["yml", "yaml"].contains(url.pathExtension) {
                files.append(url)
            }
        }
        return files.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - Scanner

    struct VersionReference: Equatable, CustomStringConvertible {
        let version: String
        let file: String
        let line: Int
        let text: String

        var description: String { "\(file):\(line) — \(version) in: \(text.trimmingCharacters(in: .whitespaces))" }
    }

    /// Scanned by hand rather than by `NSRegularExpression`, for one
    /// practical reason: every regex here would have to be built with
    /// `try!` in a `static let`, which this project's lint configuration
    /// rejects (`force_try`) and its baseline comment forbids papering over.
    /// The grammar is small enough that the character walk below is both
    /// shorter to verify and directly unit-tested at the bottom of this file.
    ///
    /// Recognises `vMAJOR.MINOR.PATCH`, optionally followed by a
    /// `-prerelease` suffix, so `v0.1.0-alpha.1` — a tag this project really
    /// has cut — is read whole rather than silently truncated to `v0.1.0`.
    /// Boundaries match what `\bv…\b` would do: the character before the
    /// `v` and the character after the token must not be alphanumeric.
    static func versionReferences(in text: String, file: String) -> [VersionReference] {
        var found: [VersionReference] = []
        for (index, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            guard !rawLine.contains(historicalVersionFixtureMarker) else { continue }
            let masked = maskingForeignActionReferences(maskingForeignURLs(rawLine))
            for version in versionTokens(in: masked) {
                found.append(VersionReference(version: version, file: file, line: index + 1, text: rawLine))
            }
        }
        return found
    }

    /// A line carrying this exact marker is a deliberate, historically-
    /// scoped reference to an old MutantKit version — e.g. a CI job
    /// proving the current CLI still correctly rejects/handles a real,
    /// no-longer-latest release — never a live recommendation to a reader
    /// about which version to use. `oss-public/.github/workflows/
    /// action-smoke-test.yml` tests exactly this (an old-CLI-version
    /// rejection path) against a real historical tag; added after this
    /// scan grew to cover CI workflow YAML and correctly found those lines
    /// disagreeing with the declared latest release, which they are not
    /// meant to.
    ///
    /// A structural marker, not a value-keyed allowlist: the file's own
    /// `maskingForeignURLs` doc comment explains why keying an exception on
    /// the literal version value would silently permit a real future
    /// problem sharing that same value.
    static let historicalVersionFixtureMarker = "historical-version-fixture, not a live pin"

    /// Blanks a `uses: <owner>/<repo>@<ref>` action reference's trailing
    /// `# vX.Y.Z` comment when `<owner>/<repo>` is not this project's own —
    /// a third-party GitHub Action's own pinned version (e.g. `uses:
    /// codecov/codecov-action@<sha> # v7.0.0`) is not a MutantKit version
    /// claim, the same reasoning `maskingForeignURLs` already applies to a
    /// foreign URL.
    static func maskingForeignActionReferences(_ line: String) -> String {
        guard let usesRange = line.range(of: "uses: "), !line.contains("juntaki/mutantkit") else { return line }
        var characters = Array(line)
        let start = line.distance(from: line.startIndex, to: usesRange.upperBound)
        for position in start ..< characters.count { characters[position] = " " }
        return String(characters)
    }

    static func versionTokens(in line: String) -> [String] {
        let characters = Array(line)
        var tokens: [String] = []
        var index = 0

        while index < characters.count {
            guard characters[index] == "v" else { index += 1; continue }
            // Leading boundary: `sarif-v2.1.0` still starts a token (`-` is
            // not alphanumeric), matching `\b`; `revv1.2.3` does not.
            if index > 0, characters[index - 1].isLetter || characters[index - 1].isNumber {
                index += 1
                continue
            }
            guard let end = versionTokenEnd(characters, from: index) else { index += 1; continue }
            tokens.append(String(characters[index ..< end]))
            index = end
        }
        return tokens
    }

    /// The index just past a well-formed version token starting at `start`,
    /// or `nil` if what follows the `v` is not one.
    private static func versionTokenEnd(_ characters: [Character], from start: Int) -> Int? {
        var index = start + 1
        for component in 0 ..< 3 {
            let digitsStart = index
            while index < characters.count, characters[index].isNumber { index += 1 }
            guard index > digitsStart else { return nil }
            if component < 2 {
                guard index < characters.count, characters[index] == "." else { return nil }
                index += 1
            }
        }
        // Optional `-prerelease`, itself alphanumeric-and-dots.
        if index < characters.count, characters[index] == "-" {
            let suffixStart = index + 1
            var suffixEnd = suffixStart
            while suffixEnd < characters.count,
                  characters[suffixEnd].isLetter || characters[suffixEnd].isNumber || characters[suffixEnd] == "." {
                suffixEnd += 1
            }
            if suffixEnd > suffixStart { index = suffixEnd }
        }
        // Trailing boundary.
        if index < characters.count, characters[index].isLetter || characters[index].isNumber { return nil }
        return index
    }

    /// Blanks every character of a URL that does not point at this
    /// project's own repository, so nothing inside it can match.
    ///
    /// Masked rather than allow-listed by value on purpose: an allow-list
    /// keyed on the literal `v2.1.0` (the SARIF specification link in
    /// `README.md`, the only real instance today) would also silence a
    /// genuine MutantKit `v2.1.0` pin the day one exists.
    static func maskingForeignURLs(_ line: String) -> String {
        var characters = Array(line)
        var index = 0
        while index < characters.count {
            guard characters[index] == "h",
                  let schemeEnd = matchScheme(characters, at: index) else { index += 1; continue }
            var end = schemeEnd
            while end < characters.count, !" \t`)]".contains(characters[end]) { end += 1 }
            if !String(characters[index ..< end]).contains("juntaki/mutantkit") {
                for position in index ..< end { characters[position] = " " }
            }
            index = end
        }
        return String(characters)
    }

    /// The index just past `http://` or `https://` starting at `start`.
    private static func matchScheme(_ characters: [Character], at start: Int) -> Int? {
        for scheme in ["https://", "http://"] {
            let scheme = Array(scheme)
            guard start + scheme.count <= characters.count else { continue }
            if Array(characters[start ..< start + scheme.count]) == scheme { return start + scheme.count }
        }
        return nil
    }

    /// The one version the documentation declares authoritative, read from
    /// `README.md`'s own status line.
    static func declaredLatestRelease(in readme: String) -> String? {
        for line in readme.components(separatedBy: .newlines) where line.contains("(latest release)") {
            if let version = versionTokens(in: maskingForeignURLs(line)).first { return version }
        }
        return nil
    }

    // MARK: - The gate

    @Test("README declares exactly one latest release, and it parses")
    func readmeDeclaresALatestRelease() throws {
        let readme = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("README.md"), encoding: .utf8)
        let declared = try #require(
            Self.declaredLatestRelease(in: readme),
            "README.md must carry a line naming the latest release, e.g. \"**Status: v0.2.0 (latest release)**\""
        )
        #expect(declared.hasPrefix("v"))

        let declaringLines = readme.components(separatedBy: .newlines).filter { $0.contains("(latest release)") }
        #expect(
            declaringLines.count == 1,
            "exactly one line may declare the latest release, or there is no single source of truth; found \(declaringLines.count)"
        )
    }

    @Test("Every documented MutantKit version equals the declared latest release")
    func everyDocumentedVersionMatchesTheDeclaredRelease() throws {
        let readme = try String(contentsOf: Self.repositoryRoot.appendingPathComponent("README.md"), encoding: .utf8)
        let declared = try #require(Self.declaredLatestRelease(in: readme))

        var mismatches: [VersionReference] = []
        var scanned = 0
        for file in Self.scannedFiles {
            let text = try String(contentsOf: file, encoding: .utf8)
            let relative = file.path.replacingOccurrences(of: Self.repositoryRoot.path + "/", with: "")
            for reference in Self.versionReferences(in: text, file: relative) {
                scanned += 1
                if reference.version != declared { mismatches.append(reference) }
            }
        }

        // Zero references would mean the scan silently covered nothing --
        // "no work" must not read as "passed", the same way this project
        // refuses to treat an empty test filter as a green run.
        #expect(scanned > 0, "the version scan matched nothing at all; the file set or the pattern is wrong")

        #expect(
            mismatches.isEmpty,
            """
            \(mismatches.count) documented version(s) disagree with README's declared latest release (\(declared)):
            \(mismatches.map(\.description).joined(separator: "\n"))

            Either the pin is stale, or the release was cut and README's status line was not updated.
            A tag that does not exist makes `uses: juntaki/mutantkit@<tag>` unresolvable for every user
            who copies the snippet.
            """
        )
    }

    /// v0.6 Distribution Trust: a second, real instance of the same bug
    /// class the suite's own doc comment describes, invisible to
    /// `versionTokens`/`versionTokenEnd` above because it isn't the
    /// `vMAJOR.MINOR.PATCH` shape at all. `action.yml`'s own usage-comment
    /// examples once read `uses: juntaki/mutantkit@v1` — a bare,
    /// major-only floating-tag reference — while no `v1` ref has ever
    /// existed (only `vMAJOR.MINOR.PATCH`/`-prerelease` tags are cut). This
    /// project has no floating major-version tag policy (unlike, say,
    /// `actions/checkout@v4`), so a bare `@vN` naming this repository is
    /// never valid and is checked separately, by exact substring match
    /// rather than by extending the dotted-version scanner (which would
    /// have to grow real ambiguity-resolution logic — `v4` alone is not
    /// obviously a version reference the way `v0.3.0` is).
    @Test("No shipped file references a bare, major-only floating tag for this repository")
    func noBareFloatingMajorTagReferencesThisRepo() throws {
        var hits: [VersionReference] = []
        for file in Self.scannedFiles {
            let text = try String(contentsOf: file, encoding: .utf8)
            let relative = file.path.replacingOccurrences(of: Self.repositoryRoot.path + "/", with: "")
            for (index, rawLine) in text.components(separatedBy: .newlines).enumerated() {
                guard rawLine.contains("juntaki/mutantkit@v") else { continue }
                // A real `vMAJOR.MINOR.PATCH` pin on the same line is fine;
                // only flag a line whose `@v` is followed directly by
                // digits then a non-`.` boundary (a bare major number).
                guard let range = rawLine.range(of: "juntaki/mutantkit@v") else { continue }
                let afterV = rawLine[range.upperBound...]
                let digits = afterV.prefix { $0.isNumber }
                guard !digits.isEmpty else { continue }
                let afterDigits = afterV.dropFirst(digits.count)
                if afterDigits.first != "." {
                    hits.append(VersionReference(version: "v\(digits)", file: relative, line: index + 1, text: rawLine))
                }
            }
        }
        #expect(
            hits.isEmpty,
            """
            \(hits.count) reference(s) to a bare, major-only floating tag for this repository \
            (this project has no such tag; only vMAJOR.MINOR.PATCH tags are ever cut):
            \(hits.map(\.description).joined(separator: "\n"))
            """
        )
    }

    @Test("Release notes, plugin manifests and the Japanese README name the declared release")
    func releaseArtifactsMatchTheDeclaredRelease() throws {
        let root = Self.repositoryRoot
        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let declared = try #require(Self.declaredLatestRelease(in: try read("README.md")))

        let notes = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Release-Notes").path)
        let newest = notes.filter { $0.hasSuffix(".md") }.map { String($0.dropLast(".md".count)) }
            .max { $0.compare($1, options: .numeric) == .orderedAscending }
        #expect(newest == declared, "the newest Release-Notes file and README's latest release disagree")

        for manifest in ["plugins/mutantkit/.claude-plugin/plugin.json", "plugins/mutantkit/.codex-plugin/plugin.json"] {
            let json = try JSONSerialization.jsonObject(with: Data(try read(manifest).utf8)) as? [String: Any]
            #expect(json?["version"] as? String == String(declared.dropFirst()), "\(manifest) is stale")
        }

        let japanese = Self.versionReferences(in: try read("README.ja.md"), file: "README.ja.md")
        #expect(!japanese.isEmpty && japanese.allSatisfy { $0.version == declared }, "README.ja.md is stale")
    }

    // MARK: - The scanner itself is tested, not assumed

    @Test("The scan catches the exact shape of the bug it exists to prevent")
    func scanCatchesAStalePin() {
        let document = """
        > **Status: v0.2.0 (latest release), in active development.**

        ```yaml
        - uses: juntaki/mutantkit@v0.3.0   # pin an exact release tag
        ```
        """
        let declared = Self.declaredLatestRelease(in: document)
        #expect(declared == "v0.2.0")

        let references = Self.versionReferences(in: document, file: "fixture.md")
        #expect(references.map(\.version) == ["v0.2.0", "v0.3.0"])
        #expect(references.filter { $0.version != declared }.map(\.line) == [4])
    }

    @Test("A version inside a foreign URL is not a MutantKit version")
    func foreignURLVersionsAreIgnored() {
        let line = "see [SARIF 2.1.0](https://docs.oasis-open.org/sarif/sarif/v2.1.0/os/sarif-v2.1.0-os.html)"
        #expect(Self.versionReferences(in: line, file: "fixture.md").isEmpty)
    }

    @Test("A version inside this project's own release URL is still checked")
    func projectOwnURLVersionsAreChecked() {
        let line = "https://github.com/juntaki/mutantkit/releases/download/v9.9.9/mutantkit.tar.gz"
        #expect(Self.versionReferences(in: line, file: "fixture.md").map(\.version) == ["v9.9.9"])
    }

    @Test("A pre-release tag is read whole, not truncated to its release part")
    func preReleaseTagsAreReadWhole() {
        let references = Self.versionReferences(in: "pinned at v0.1.0-alpha.1 for now", file: "fixture.md")
        #expect(references.map(\.version) == ["v0.1.0-alpha.1"])
    }
}

/// The other way a version pin drifts: not documentation falling behind the
/// release, but two constants in the source that mean the same thing and are
/// maintained separately.
///
/// `ToolVersion.planSchemaVersion`/`.reportSchemaVersion` were literals
/// copied from `SchemaVersion.plan`/`.result`. Nothing tied them and nothing
/// checked them, so bumping the constant the writers actually stamp into a
/// file would have left `mutantkit --version` reporting a schema this build
/// no longer writes.
@Suite("Regression: reported schema versions are the ones actually written")
struct ReportedSchemaVersionConsistencyTests {
    @Test("The version output reports the same plan schema the plan writer stamps")
    func planSchemaMatches() {
        #expect(ToolVersion.planSchemaVersion == SchemaVersion.plan)
    }

    @Test("The version output reports the same result schema the report writer stamps")
    func resultSchemaMatches() {
        #expect(ToolVersion.reportSchemaVersion == SchemaVersion.result)
    }

    /// Pins the mechanism, not just today's values: with both sides at 1, an
    /// equality assertion passes just as well for two unrelated literals that
    /// happen to agree. This fails unless the reported value is *derived*
    /// from the written one.
    @Test("The reported values track the written ones rather than happening to match")
    func reportedValuesAreDerivedNotCopied() {
        #expect(ToolVersion.summary.contains("plan schema: \(SchemaVersion.plan)"))
        #expect(ToolVersion.summary.contains("report schema: \(SchemaVersion.result)"))
    }
}

/// The third instance of the same class, and the one that costs the most
/// when it drifts.
///
/// `ToolVersion.swiftSyntaxVersion` is what a plan records as the parser it
/// was discovered with, and `PlanCompatibility.check` compares a stored
/// plan's copy against the running build's to warn that byte anchors — and
/// therefore Mutation IDs — may have moved. A dependency bumped without
/// bumping the literal makes that comparison stale-against-stale: it always
/// agrees, the warning never fires, and the plan claims a parser the binary
/// is not linked against. Unlike the schema versions above there is no
/// in-process symbol to derive it from, so `Package.resolved` — the file
/// that decides what actually gets linked — is the thing it is tied to.
@Suite("Regression: the recorded SwiftSyntax version is the one actually resolved")
struct SwiftSyntaxVersionPinConsistencyTests {
    /// `#filePath`-anchored for the same reason as the suite above: it
    /// resolves identically here and in a projected public snapshot, with no
    /// environment, git, or build products involved.
    private static var packageResolved: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Regression
            .deletingLastPathComponent() // MutantKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repository root
            .appendingPathComponent("Package.resolved")
    }

    static func resolvedVersion(ofPin identity: String, in data: Data) throws -> String? {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let pins = root?["pins"] as? [[String: Any]] ?? []
        guard let pin = pins.first(where: { $0["identity"] as? String == identity }) else { return nil }
        return (pin["state"] as? [String: Any])?["version"] as? String
    }

    @Test("ToolVersion.swiftSyntaxVersion equals the version Package.resolved pins")
    func recordedVersionMatchesTheResolvedPin() throws {
        let data = try Data(contentsOf: Self.packageResolved)
        let resolved = try #require(
            try Self.resolvedVersion(ofPin: "swift-syntax", in: data),
            "Package.resolved must pin swift-syntax; without it nothing decides which parser is linked"
        )
        #expect(
            ToolVersion.swiftSyntaxVersion == resolved,
            """
            ToolVersion.swiftSyntaxVersion is \(ToolVersion.swiftSyntaxVersion) but Package.resolved pins \(resolved).
            Every plan would record the stale one, and PlanCompatibility.check's byte-anchor warning compares
            that recorded value against this same constant — so it would agree with itself and never fire.
            """
        )
    }

    /// The second copy of the same fact, and the one that bit first: the
    /// published tree does not use the root `Package.swift` at all — the
    /// hand-maintained `oss-public/Package.swift` overlay is copied verbatim
    /// over it (see that file's own header, which says it must be kept in
    /// sync by hand). Bumping only the root manifest left the projected
    /// tree resolving the old parser while `ToolVersion` claimed the new
    /// one, and the projected tree's own build was the first thing to notice.
    ///
    /// Compares every external package requirement, not just SwiftSyntax's:
    /// the drift is a property of the hand-copy, so nothing about it is
    /// specific to one dependency.
    ///
    /// Skipped in the projected public tree, where the overlay is the only
    /// manifest and there is no second copy to disagree with — the same
    /// both-trees handling `DocumentedVersionPinConsistencyTests.scannedFiles`
    /// uses.
    @Test("The public overlay manifest pins the same dependency versions as the root one")
    func overlayManifestAgreesWithTheRootManifest() throws {
        let root = Self.packageResolved.deletingLastPathComponent()
        let overlay = root.appendingPathComponent("oss-public/Package.swift")
        guard FileManager.default.fileExists(atPath: overlay.path) else { return }

        let rootRequirements = Self.packageRequirements(
            in: try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        )
        let overlayRequirements = Self.packageRequirements(in: try String(contentsOf: overlay, encoding: .utf8))

        #expect(!rootRequirements.isEmpty, "the scan matched no dependency at all; the manifest shape changed")
        #expect(
            rootRequirements == overlayRequirements,
            """
            oss-public/Package.swift declares different dependency requirements from Package.swift.
            The overlay is copied verbatim over the root manifest when the public tree is projected, so
            the published build resolves what it says, not what the root manifest says.
            root:    \(rootRequirements.sorted(by: { $0.key < $1.key }))
            overlay: \(overlayRequirements.sorted(by: { $0.key < $1.key }))
            """
        )
    }

    /// The Linux test file list and Linux targets are a second hand copy: a stale
    /// one only fails on the published tree's Linux jobs.
    @Test("The public overlay manifest builds the same Linux targets as the root one")
    func overlayManifestAgreesOnTheLinuxBuild() throws {
        let root = Self.packageResolved.deletingLastPathComponent()
        let overlay = root.appendingPathComponent("oss-public/Package.swift")
        guard FileManager.default.fileExists(atPath: overlay.path) else { return }

        let rootSection = try Self.linuxSection(of: root.appendingPathComponent("Package.swift"))
        let overlaySection = try Self.linuxSection(of: overlay)
        #expect(rootSection == overlaySection, "copy the Linux section of Package.swift into oss-public/Package.swift")
    }

    /// From the Linux test source list to the end of the `#if os(Linux)` branch.
    private static func linuxSection(of manifest: URL) throws -> String {
        let text = try String(contentsOf: manifest, encoding: .utf8)
        let start = try #require(text.range(of: "let portableTestSources"))
        let end = try #require(text.range(of: "\n#else\n", range: start.upperBound ..< text.endIndex))
        return String(text[start.lowerBound ..< end.lowerBound])
    }

    /// Every `.package(url: "…", from: "…")` line, as `url -> from`.
    /// Deliberately literal: these manifests are hand-written in exactly
    /// this one shape, and a parser general enough for the others would be
    /// harder to trust than the thing it checks.
    static func packageRequirements(in manifest: String) -> [String: String] {
        var found: [String: String] = [:]
        for line in manifest.components(separatedBy: .newlines) {
            guard line.contains(".package(url:") else { continue }
            let quoted = line.components(separatedBy: "\"")
            guard quoted.count >= 4 else { continue }
            found[quoted[1]] = quoted[3]
        }
        return found
    }

    @Test("The manifest scan reads a url and its requirement, and ignores anything else")
    func manifestScanReadsRequirements() {
        let manifest = """
        dependencies: [
            .package(url: "https://example.com/a.git", from: "1.2.3"),
            .package(url: "https://example.com/b.git", from: "4.0.0")
        ],
        targets: [.target(name: "X", dependencies: [.product(name: "A", package: "a")])]
        """
        #expect(Self.packageRequirements(in: manifest) == [
            "https://example.com/a.git": "1.2.3", "https://example.com/b.git": "4.0.0"
        ])
    }

    /// The parser here is the test's own load-bearing part, so it is tested
    /// rather than assumed — a silently-nil lookup would turn this whole
    /// suite into one that cannot fail.
    @Test("An absent pin is reported as absent, not as a match")
    func missingPinIsDistinguishable() throws {
        let data = Data(#"{"pins":[{"identity":"yams","state":{"version":"6.2.2"}}],"version":3}"#.utf8)
        #expect(try Self.resolvedVersion(ofPin: "swift-syntax", in: data) == nil)
        #expect(try Self.resolvedVersion(ofPin: "yams", in: data) == "6.2.2")
    }
}
