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
    }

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
                let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
                let bodies = heredocBodies(in: text)
                let writers = text.components(separatedBy: "\n").filter {
                    $0.contains("mutantkit.yml") && ($0.contains("<<") || $0.contains(">") || $0.contains("tee "))
                }
                #expect(
                    writers.count == bodies.count,
                    "\(dir)/\(name): \(writers.count) line(s) write mutantkit.yml but \(bodies.count) heredoc(s) were extracted; use `cat > mutantkit.yml <<'YAML'` or extend the extractor"
                )
                for (index, body) in bodies.enumerated() {
                    samples.append(Sample(origin: "\(dir)/\(name) heredoc #\(index + 1)", yaml: body, projectRoot: nil))
                }
            }
        }
        return samples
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
            let configuration = try ConfigurationLoader.parse(sample.yaml, environment: [:])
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
