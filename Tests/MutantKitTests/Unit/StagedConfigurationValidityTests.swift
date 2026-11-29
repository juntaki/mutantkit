@testable import CLI
import Foundation
import MutationModel
import Testing

/// Standing guard: every `mutantkit.yml` the repository stages or documents must
/// be a valid configuration for the CURRENT loader + validator (the same two
/// steps `mutantkit config` runs). A validation tightening that invalidates a
/// workflow-staged config, a fixture config or a documented example fails here,
/// at unit-test time, instead of silently breaking a CI job or a doc that only
/// public CI or a reader would notice.
@Suite("Staged and documented configurations stay valid")
struct StagedConfigurationValidityTests {
    private struct Sample {
        let origin: String
        let yaml: String
        let projectRoot: URL?
        var environment: [String: String] = [:]
    }

    /// A YAML comment line with this text anywhere in a block exempts it from
    /// the guard: use it ONLY for a block that is intentionally not a
    /// configuration or intentionally invalid (e.g. a negative example).
    static let exemptMarker = "mutantkit-config-guard: exempt"

    /// Files other than workflows that may stage a `mutantkit.yml`.
    private static let compositeActionPaths = ["action.yml", "oss-public/action.yml"]
    private static let compositeActionDirectories = ["Scripts/action", "oss-public/Scripts/action"]

    /// The variables `ConfigurationLoader` reads. Environment sits below the
    /// file, so these can only change validity by being uninterpretable; the
    /// CI job's working directory is not reproduced (relative paths are checked
    /// against a temporary root), which is documented rather than emulated.
    private static let configEnvironmentKeys = [
        "MUTANTKIT_SCHEME", "MUTANTKIT_DESTINATION", "MUTANTKIT_WORKERS", "MUTANTKIT_OPERATOR_PROFILE"
    ]

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Unit/
        .deletingLastPathComponent() // MutantKitTests/
        .deletingLastPathComponent() // Tests/
        .deletingLastPathComponent() // repository root

    @Test("Fixtures/**/mutantkit.yml are valid")
    func fixtureConfigurationsAreValid() throws {
        let samples = try Self.fixtureSamples()
        #expect(!samples.isEmpty, "no Fixtures/**/mutantkit.yml found: the guard would pass vacuously")
        try Self.expectAllValid(samples)
    }

    @Test("Workflow heredoc-staged mutantkit.yml files are valid")
    func workflowStagedConfigurationsAreValid() throws {
        let samples = try Self.workflowSamples()
        #expect(!samples.isEmpty, "no staged mutantkit.yml heredoc found: the guard would pass vacuously")
        try Self.expectAllValid(samples)
    }

    @Test("Composite action files are scanned and any staged mutantkit.yml is valid")
    func compositeActionStagedConfigurationsAreValid() throws {
        let scan = try Self.compositeActionScan()
        // No composite action stages a config today, so zero samples is fine;
        // zero FILES means the scan paths rotted and the guard is vacuous.
        #expect(scan.fileCount > 0, "no composite action file found (action.yml, Scripts/action/*): update compositeActionPaths")
        try Self.expectAllValid(scan.samples)
    }

    @Test("YAML examples in README and docs are valid configuration")
    func documentedExamplesAreValid() throws {
        let samples = try Self.documentationSamples()
        #expect(!samples.isEmpty, "no YAML example found in README/docs: the guard would pass vacuously")
        try Self.expectAllValid(samples)
    }

    @Test("The heredoc extractor de-indents the body and stops at the delimiter")
    func heredocExtractorShape() {
        let workflow = """
        steps:
          - run: |
              cat > mutantkit.yml <<'YAML'
              version: 1
              project:
                kind: auto
              YAML
              echo done
        """
        let bodies = Self.heredocBodies(in: workflow)
        #expect(bodies == ["version: 1\nproject:\n  kind: auto\n"])
    }

    @Test("The exemption marker drops a block; an unmarked invalid block is still caught")
    func exemptionMarker() {
        let marked = "# \(Self.exemptMarker)\nversion: 1\nunknownTopLevelKey: true\n"
        let unmarked = "version: 1\nunknownTopLevelKey: true\n"
        #expect(Self.isExempt(marked))
        #expect(!Self.isExempt("# do not add \(Self.exemptMarker)\nversion: 1\n"))
        #expect(!Self.isExempt(unmarked))
        let fences = Self.yamlFences(in: "```yaml\n\(marked)```\n\n```yaml\n\(unmarked)```\n")
        #expect(fences.count == 2)
        #expect(fences.filter { !Self.isExempt($0) }.count == 1)
        let script = """
        # see <project-root>/mutantkit.yml
          Path at "<project-root>/mutantkit.yml".
          cat > mutantkit.yml <<'YAML'
          echo x | tee -a cfg/mutantkit.yml
        """
        #expect(Self.stagingWriterLines(in: script).count == 2)
        let forms = [
            "a >> m/mutantkit.yml", "b | tee m/mutantkit.yml", "c > \"$d\"/mutantkit.yml",
            "d | tee --append mutantkit.yml", "e 2> mutantkit.yml"
        ].joined(separator: "\n")
        #expect(Self.stagingWriterLines(in: forms).count == 5)
    }

    @Test("Staging-job environment: literal MUTANTKIT_* config variables are honoured, expressions skipped")
    func stagingEnvironmentExtraction() {
        let workflow = """
        env:
          MUTANTKIT_WORKERS: 2
          MUTANTKIT_SCHEME: "App"
          MUTANTKIT_DESTINATION: ${{ matrix.destination }}
          MUTANTKIT_ACCEPTANCE: "1"
        """
        #expect(Self.stagingEnvironment(in: workflow) == ["MUTANTKIT_WORKERS": "2", "MUTANTKIT_SCHEME": "App"])
        // The environment is really applied: an uninterpretable value fails the sample.
        let sample = Sample(origin: "synthetic", yaml: "version: 1\n", projectRoot: nil, environment: ["MUTANTKIT_WORKERS": "abc"])
        #expect(Self.failure(of: sample) != nil)
    }

    @Test("The guard really rejects a config the validator rejects (RED proof)")
    func guardDetectsInvalidConfiguration() {
        let bad = Sample(origin: "synthetic", yaml: "version: 1\nunknownTopLevelKey: true\n", projectRoot: nil)
        #expect(Self.failure(of: bad) != nil)
        // Loads fine, rejected only by ConfigurationValidator (the second step).
        let invalid = Sample(origin: "synthetic", yaml: "version: 1\nqualityGate:\n  effectiveScore:\n    minimum: 101\n", projectRoot: nil)
        #expect(Self.failure(of: invalid) != nil)
    }

    // MARK: - Collection

    private static func fixtureSamples() throws -> [Sample] {
        let fixtures = repoRoot.appendingPathComponent("Fixtures")
        var samples: [Sample] = []
        let enumerator = FileManager.default.enumerator(at: fixtures, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            guard url.lastPathComponent == ConfigurationLoader.fileName else { continue }
            samples.append(Sample(
                origin: relativePath(url),
                yaml: try String(contentsOf: url, encoding: .utf8),
                projectRoot: url.deletingLastPathComponent()
            ))
        }
        return samples
    }

    private static func workflowSamples() throws -> [Sample] {
        // The private tree stages them under oss-public/.github, the projected
        // public tree under .github: scan whichever exist.
        var samples: [Sample] = []
        for dir in [".github/workflows", "oss-public/.github/workflows"] {
            let directory = repoRoot.appendingPathComponent(dir)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names.sorted() where name.hasSuffix(".yml") || name.hasSuffix(".yaml") {
                samples += try stagedSamples(in: directory.appendingPathComponent(name), origin: "\(dir)/\(name)")
            }
        }
        return samples
    }

    /// Composite actions (`action.yml`) and the scripts they call.
    private static func compositeActionScan() throws -> (fileCount: Int, samples: [Sample]) {
        var files = compositeActionPaths.map { repoRoot.appendingPathComponent($0) }
        for dir in compositeActionDirectories {
            let directory = repoRoot.appendingPathComponent(dir)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let found = names.sorted().map { directory.appendingPathComponent($0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) && !$0.hasDirectoryPath }
            if FileManager.default.fileExists(atPath: directory.path) {
                #expect(!found.isEmpty, "\(dir) exists but has no files: update compositeActionDirectories")
            }
            files += found
        }
        #expect(
            FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("Scripts/action").path),
            "Scripts/action moved: update compositeActionDirectories"
        )
        files = files.filter { FileManager.default.fileExists(atPath: $0.path) }
        var samples: [Sample] = []
        for file in files {
            samples += try stagedSamples(in: file, origin: relativePath(file))
        }
        return (files.count, samples)
    }

    private static func stagedSamples(in file: URL, origin: String) throws -> [Sample] {
        let text = try String(contentsOf: file, encoding: .utf8)
        let bodies = heredocBodies(in: text)
        let writers = stagingWriterLines(in: text)
        #expect(
            writers.count == bodies.count,
            "\(origin): \(writers.count) line(s) write mutantkit.yml but \(bodies.count) heredoc(s) were extracted; use `cat > mutantkit.yml <<'YAML'` or extend the extractor"
        )
        let environment = stagingEnvironment(in: text)
        return bodies.enumerated().compactMap { index, body in
            isExempt(body) ? nil
                : Sample(origin: "\(origin) heredoc #\(index + 1)", yaml: body, projectRoot: nil, environment: environment)
        }
    }

    static func isExempt(_ block: String) -> Bool {
        block.split(separator: "\n").contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line == "# \(exemptMarker)"
        }
    }

    /// Non-comment lines that redirect into / tee a `mutantkit.yml`.
    static func stagingWriterLines(in text: String) -> [String] {
        text.components(separatedBy: "\n").filter { line in
            guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") else { return false }
            let writer = #"(?:(?:^|[\s0-9&])>>?|\btee\b(?:\s+(?:-a|--append))?)\s*[^\s]*mutantkit\.yml"#
            return line.range(of: writer, options: .regularExpression) != nil
        }
    }

    /// Literal `MUTANTKIT_*` config variables assigned anywhere in the staging
    /// file (any `env:` level, applied to all its heredocs: coarse on purpose,
    /// and an over-applied bad value only makes the guard fail, never pass).
    /// `${{ }}` expressions are not knowable and are skipped.
    static func stagingEnvironment(in text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon])
            guard configEnvironmentKeys.contains(key) else { continue }
            var value = trimmed[trimmed.index(after: colon)...]
                .components(separatedBy: " #")[0]
                .trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
                value = String(value.dropFirst().dropLast())
            }
            guard !value.isEmpty, !value.contains("${{") else { continue }
            result[key] = value
        }
        return result
    }

    private static func documentationSamples() throws -> [Sample] {
        var files = ["README.md", "README.ja.md"]
        let docs = repoRoot.appendingPathComponent("docs")
        let found = FileManager.default.enumerator(atPath: docs.path)?.allObjects as? [String] ?? []
        files += found.filter { $0.hasSuffix(".md") }.sorted().map { "docs/\($0)" }
        var samples: [Sample] = []
        for file in files {
            let url = repoRoot.appendingPathComponent(file)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (index, block) in yamlFences(in: text).enumerated() {
                // A top-level list is not a configuration (e.g. workflow steps).
                guard !block.drop(while: { $0 == "\n" || $0.isWhitespace }).hasPrefix("-") else { continue }
                guard !isExempt(block) else { continue }
                // Fragments show one section; they are valid as that section of a config.
                let hasVersion = block.split(separator: "\n").contains { $0.hasPrefix("version:") }
                let yaml = hasVersion ? block : "version: 1\n" + block
                samples.append(Sample(origin: "\(file) yaml #\(index + 1)", yaml: yaml, projectRoot: nil))
            }
        }
        return samples
    }

    /// Bodies of `cat > …/mutantkit.yml <<'DELIM'` heredocs, de-indented.
    static func heredocBodies(in text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        var bodies: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard let redirect = line.range(of: ">"), line.contains("mutantkit.yml"),
                  let marker = line.range(of: "<<", range: redirect.upperBound ..< line.endIndex)
            else { continue }
            let delimiter = (line[marker.upperBound...].split(separator: " ").first.map(String.init) ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "-'\""))
            guard !delimiter.isEmpty else { continue }
            var body: [String] = []
            while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces) != delimiter {
                body.append(lines[index])
                index += 1
            }
            index += 1 // closing delimiter
            let indent = body.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
            bodies.append(body.map { String($0.dropFirst(min(indent, $0.prefix(while: { $0 == " " }).count))) }
                .joined(separator: "\n") + "\n")
        }
        return bodies
    }

    /// Contents of ```yaml / ```yml fenced blocks.
    static func yamlFences(in text: String) -> [String] {
        var blocks: [String] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if current == nil {
                let fence = trimmed.lowercased()
                if fence == "```yaml" || fence == "```yml" || fence == "~~~yaml" { current = [] }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                blocks.append(current!.joined(separator: "\n") + "\n")
                current = nil
            } else {
                current!.append(line)
            }
        }
        return blocks
    }

    // MARK: - Validation

    /// nil when valid; otherwise the loader error or the validator's errors.
    private static func failure(of sample: Sample) -> String? {
        let root = sample.projectRoot ?? FileManager.default.temporaryDirectory
        do {
            let configuration = try ConfigurationLoader.parse(sample.yaml, environment: sample.environment)
            let errors = ConfigurationValidator.validate(configuration, projectRoot: root)
                .filter { $0.severity == .error }
            return errors.isEmpty ? nil : errors.map(\.description).joined(separator: "; ")
        } catch {
            return "\(error)"
        }
    }

    private static func expectAllValid(_ samples: [Sample]) throws {
        let failures = samples.compactMap { sample in
            failure(of: sample).map { "\(sample.origin): \($0)" }
        }
        #expect(failures.isEmpty, "invalid configuration(s):\n\(failures.joined(separator: "\n"))")
    }

    private static func relativePath(_ url: URL) -> String {
        url.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
    }
}
