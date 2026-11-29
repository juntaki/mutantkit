@testable import CLI
import MutationModel
import Testing

/// `ConfigurationLoader.parse` decodes a `mutantkit.yml`-shaped YAML string
/// directly — the entry point `mutantkit setup`/`setup --dry-run` use so
/// they diagnose the exact `Configuration` they are about to write (or would
/// write), parsed from `ProjectDetectionPlan`'s own generated template text,
/// instead of one independently re-read from a path on disk.
@Suite("ConfigurationLoader.parse")
struct ConfigurationLoaderParseTests {
    @Test("Decodes the same fields ConfigurationLoader.load would, from text instead of a file")
    func decodesFieldsFromText() throws {
        let configuration = try ConfigurationLoader.parse("""
        version: 1
        project:
          kind: xcodeProject
          scheme: MyApp
        tests:
          targets:
            - MyAppTests
        """, environment: [:])

        #expect(configuration.project.kind == .xcodeProject)
        #expect(configuration.project.scheme == "MyApp")
        #expect(configuration.tests.targets == ["MyAppTests"])
    }

    @Test("Applies environment overrides the same way ConfigurationLoader.load does")
    func appliesEnvironmentOverrides() throws {
        let configuration = try ConfigurationLoader.parse(
            "version: 1\nproject:\n  kind: auto\n",
            environment: ["MUTANTKIT_SCHEME": "FromEnvironment"]
        )
        #expect(configuration.project.scheme == "FromEnvironment")
    }

    @Test("Rejects an unsupported schema version, matching ConfigurationLoader.load's own check")
    func rejectsUnsupportedVersion() {
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse("version: 2\n", environment: [:])
        }
    }

    /// v1 config precedence contract (2026-09-12): CLI > project config file
    /// > environment > built-in defaults, with no exception for
    /// `operators.profile`. Before this fix, `MUTANTKIT_OPERATOR_PROFILE`
    /// unconditionally overwrote `configuration.operators.profile` because
    /// the decoded value (`.default`) is indistinguishable from "the file
    /// never mentioned profile at all" without checking the raw YAML.
    @Test("An explicit operators.profile in the config file wins over MUTANTKIT_OPERATOR_PROFILE, even matching the default")
    func explicitOperatorProfileBeatsEnvironment() throws {
        let configuration = try ConfigurationLoader.parse(
            "version: 1\nproject:\n  kind: auto\noperators:\n  profile: default\n",
            environment: ["MUTANTKIT_OPERATOR_PROFILE": "experimental"]
        )
        #expect(configuration.operators.profile == .default)
    }

    @Test("MUTANTKIT_OPERATOR_PROFILE fills the gap when the config file never mentions operators.profile")
    func environmentOperatorProfileFillsAnUnsetGap() throws {
        let configuration = try ConfigurationLoader.parse(
            "version: 1\nproject:\n  kind: auto\n",
            environment: ["MUTANTKIT_OPERATOR_PROFILE": "experimental"]
        )
        #expect(configuration.operators.profile == .experimental)
    }

    @Test("An unrecognized MUTANTKIT_OPERATOR_PROFILE value fails closed instead of silently keeping the default")
    func unknownEnvironmentOperatorProfileFailsClosed() {
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse(
                "version: 1\nproject:\n  kind: auto\n",
                environment: ["MUTANTKIT_OPERATOR_PROFILE": "not-a-real-profile"]
            )
        }
    }

    @Test("A non-numeric MUTANTKIT_WORKERS fails closed instead of silently keeping the default")
    func nonNumericEnvironmentWorkersFailsClosed() {
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse(
                "version: 1\nproject:\n  kind: auto\n",
                environment: ["MUTANTKIT_WORKERS": "abc"]
            )
        }
    }

    @Test("A zero or negative MUTANTKIT_WORKERS fails closed instead of silently keeping the default")
    func nonPositiveEnvironmentWorkersFailsClosed() {
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse(
                "version: 1\nproject:\n  kind: auto\n",
                environment: ["MUTANTKIT_WORKERS": "0"]
            )
        }
    }

    @Test("execution.workers explicitly set in the config file wins over MUTANTKIT_WORKERS")
    func explicitWorkersBeatsEnvironment() throws {
        let configuration = try ConfigurationLoader.parse(
            "version: 1\nproject:\n  kind: auto\nexecution:\n  workers: 3\n",
            environment: ["MUTANTKIT_WORKERS": "9"]
        )
        #expect(configuration.execution.workers == 3)
    }

    /// Unrecognized keys at any level are rejected at load, so a typo can never
    /// silently fall back to a default; the allowed set is the published schema.
    @Test("An unrecognized key, top-level or nested, is rejected rather than ignored")
    func unrecognizedKeysAreRejected() {
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse("version: 1\nbogusTopLevelKey: 1\n", environment: [:])
        }
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse("version: 1\nexecution:\n  workerz: 4\n", environment: [:])
        }
    }

    @Test("ProjectDetectionPlan's own generated template always parses back cleanly")
    func detectionPlanTemplateRoundTrips() throws {
        for kind: ProjectKind in [.auto, .swiftPackageMacOS, .swiftPackageApple, .xcodeProject, .xcodeWorkspace] {
            let template = ConfigurationLoader.template(for: kind, scheme: nil, destination: nil, testTargets: [])
            let configuration = try ConfigurationLoader.parse(template, environment: [:])
            #expect(configuration.project.kind == kind)
        }
    }

    /// An explicit null on a list/scalar key is a load error, so a starter config must
    /// never write a key with an empty value (a bare `key:` that nothing is nested under).
    @Test("The generated template has no uncommented key with an empty or null value")
    func templateHasNoEmptyValues() throws {
        let kinds: [ProjectKind] = [.auto, .swiftPackageMacOS, .swiftPackageApple, .xcodeProject, .xcodeWorkspace]
        for kind in kinds {
            for (scheme, destination, targets) in [
                (String?.none, String?.none, [String]()),
                ("App", "platform=iOS Simulator,name=iPhone 16", ["AppTests"])
            ] {
                let template = ConfigurationLoader.template(
                    for: kind, scheme: scheme, destination: destination, testTargets: targets
                )
                let lines = template.split(separator: "\n", omittingEmptySubsequences: false)
                    .map(String.init)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
                func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
                for (index, line) in lines.enumerated() {
                    let value = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first
                        .map { $0.split(separator: "#", omittingEmptySubsequences: false).first.map(String.init) ?? "" }?
                        .trimmingCharacters(in: .whitespaces)
                    guard let value, !line.trimmingCharacters(in: .whitespaces).hasPrefix("-") else { continue }
                    if ["null", "~"].contains(value) {
                        Issue.record("\(kind): null value in `\(line)`")
                    } else if value.isEmpty {
                        let nested = lines.indices.contains(index + 1) && indent(lines[index + 1]) > indent(line)
                        #expect(nested, "\(kind): empty value in `\(line)`")
                    }
                }
            }
        }
    }

    /// Caught by `codex review` before this shipped: an unquoted `- **`
    /// (the "no additional narrowing" marker a resolved SwiftPM detection
    /// writes for `sources.include`, see `ConfigurationLoader
    /// .sourceIncludeEntry`'s own doc comment) parses in YAML as an alias
    /// reference, not a literal string — `Yams.compose` throws on it, so
    /// every freshly `setup`-generated SwiftPM config would have failed to
    /// load at all. `detectionPlanTemplateRoundTrips` above never exercised
    /// this because it only ever calls `template(...)` with the default
    /// `sourcesInclude`, never `["**"]` — this closes exactly that gap,
    /// through the real Yams parser, not a string-containment check.
    @Test("The \"**\" sources.include marker parses back as a real, literal string, not a YAML alias")
    func doubleStarMarkerRoundTrips() throws {
        let template = ConfigurationLoader.template(
            for: .swiftPackageMacOS, scheme: nil, destination: nil, testTargets: [], sourcesInclude: ["**"]
        )
        let configuration = try ConfigurationLoader.parse(template, environment: [:])
        #expect(configuration.sources.include == ["**"])
    }
}
