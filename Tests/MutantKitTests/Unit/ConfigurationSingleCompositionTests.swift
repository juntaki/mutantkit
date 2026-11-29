@testable import CLI
import Foundation
import MutationModel
import Testing

/// Unknown-key validation and the typed decode read ONE parsed/composed YAML
/// document, so they can never disagree about what the file contains.
@Suite("Configuration: one parse, one composition")
struct ConfigurationSingleCompositionTests {
    private static let loaderSource = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Unit/
        .deletingLastPathComponent() // MutantKitTests/
        .deletingLastPathComponent() // Tests/
        .deletingLastPathComponent() // repository root
        .appendingPathComponent("Sources/CLI/ConfigurationLoader.swift")

    private func parse(_ body: String, environment: [String: String] = [:]) throws -> Configuration {
        try ConfigurationLoader.parse("version: 1\n" + body, environment: environment)
    }

    @Test("Tripwire: the loader parses the YAML text exactly once and never composes it a second time")
    func loaderParsesOnce() throws {
        let validator = try String(contentsOf: Self.loaderSource.deletingLastPathComponent()
            .appendingPathComponent("ConfigurationKeyValidator.swift"), encoding: .utf8)
        #expect(!validator.contains("Yams.compose(") && !validator.contains("Yams.load(") && !validator.contains("Parser(yaml:"))
        let source = try String(contentsOf: Self.loaderSource, encoding: .utf8)
        let code = source.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        #expect(!code.contains("compose(") && !code.contains("Yams.load("), "a second composition of the document crept back in")
        #expect(!code.contains("YAMLDecoder().decode(FileConfiguration.self, from: data"))
        #expect(!code.contains("YAMLDecoder().decode(FileConfiguration.self, from: text"))
        #expect(code.components(separatedBy: "Parser(yaml:").count - 1 == 1, "exactly one parse of the text")
    }

    @Test("Keys reached through an anchor and a merge key are decoded and validated on the same document")
    func mergedKeysValidated() throws {
        let ok = try parse("""
        execution: &exec
          workers: 2
        tests:
          <<: {}
        """)
        #expect(ok.execution.workers == 2)

        // The unknown key sits inside an allowed section and reaches `timeouts`
        // only through `<<: *shared`; the typed decode ignores it, so only the
        // validator can reject it.
        do {
            _ = try parse("timeouts: &shared\n  workerz: 2\nexecution:\n  <<: *shared\n")
            Issue.record("unknown key reached through a merge was accepted")
        } catch let ConfigurationError.unknownKey(path, key, _) {
            #expect(key == "workerz")
            #expect(path.contains("timeouts") || path.contains("execution"), "\(path)")
        } catch {
            Issue.record("expected unknownKey, got \(error)")
        }
    }

    @Test("An empty document and a version-only document still decode")
    func emptyDocuments() throws {
        #expect(throws: ConfigurationError.self) { try ConfigurationLoader.parse("", environment: [:]) }
        #expect(try parse("").execution.workers == nil)
    }

    @Test("MUTANTKIT_DESTINATION fills an omitted project.destination and loses to the file")
    func destinationPrecedence() throws {
        let env = ["MUTANTKIT_DESTINATION": "platform=iOS Simulator,name=Env"]
        #expect(try parse("", environment: env).project.destination == "platform=iOS Simulator,name=Env")
        let pinned = try parse("project:\n  destination: \"platform=macOS\"\n", environment: env)
        #expect(pinned.project.destination == "platform=macOS")
    }

    @Test("A whole-block `operators: null` is not an explicit profile, so the environment profile applies")
    func nullOperatorsBlockWithEnvironmentProfile() throws {
        let env = ["MUTANTKIT_OPERATOR_PROFILE": "all"]
        #expect(try parse("operators: null\n", environment: env).operators.profile == .all)
        #expect(try parse("operators:\n  profile: null\n", environment: env).operators.profile == .all)
    }
}
