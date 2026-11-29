@testable import CLI
import Foundation
import MutationModel
import Testing

/// One precedence resolution (file > environment > defaults; CLI flags are
/// applied afterwards) from one parsed representation of the file.
@Suite("Configuration resolution")
struct ConfigurationResolutionTests {
    private static let base = "version: 1\nproject:\n  kind: auto\n"

    @Test("scheme: file wins over env, env fills the gap")
    func schemePrecedence() throws {
        let file = try ConfigurationLoader.parse(
            "version: 1\nproject:\n  scheme: FromFile\n", environment: ["MUTANTKIT_SCHEME": "FromEnv"]
        )
        #expect(file.project.scheme == "FromFile")
        let gap = try ConfigurationLoader.parse(Self.base, environment: ["MUTANTKIT_SCHEME": "FromEnv"])
        #expect(gap.project.scheme == "FromEnv")
    }

    @Test("workers: file wins over env, env fills the gap")
    func workersPrecedence() throws {
        let file = try ConfigurationLoader.parse(
            Self.base + "execution:\n  workers: 3\n", environment: ["MUTANTKIT_WORKERS": "9"]
        )
        #expect(file.execution.workers == 3)
        let gap = try ConfigurationLoader.parse(Self.base, environment: ["MUTANTKIT_WORKERS": "9"])
        #expect(gap.execution.workers == 9)
    }

    /// Policy: a recognized variable that is set must be interpretable even
    /// when the file shadows it. Before, an invalid MUTANTKIT_WORKERS was
    /// ignored if the file set workers, while an invalid
    /// MUTANTKIT_OPERATOR_PROFILE was rejected regardless.
    @Test("An invalid MUTANTKIT_WORKERS is rejected even when the file shadows it")
    func shadowedInvalidWorkersRejected() {
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse(
                Self.base + "execution:\n  workers: 3\n", environment: ["MUTANTKIT_WORKERS": "abc"]
            )
        }
    }

    @Test("An invalid MUTANTKIT_OPERATOR_PROFILE is rejected even when the file shadows it")
    func shadowedInvalidProfileRejected() {
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse(
                Self.base + "operators:\n  profile: stronger\n", environment: ["MUTANTKIT_OPERATOR_PROFILE": "nope"]
            )
        }
    }

    @Test("operators.profile presence: explicit (also via merge key) beats env; null/absent does not")
    func profilePresenceMatrix() throws {
        let env = ["MUTANTKIT_OPERATOR_PROFILE": "all"]
        let explicit = try ConfigurationLoader.parse(Self.base + "operators:\n  profile: default\n", environment: env)
        #expect(explicit.operators.profile == .default)

        let merged = try ConfigurationLoader.parse(
            Self.base + "operators:\n  <<: {profile: stronger}\n", environment: env
        )
        #expect(merged.operators.profile == .stronger)

        let null = try ConfigurationLoader.parse(Self.base + "operators:\n  profile: null\n", environment: env)
        #expect(null.operators.profile == .all)
        let emptyOperators = try ConfigurationLoader.parse(Self.base + "operators:\n  disable: []\n", environment: env)
        #expect(emptyOperators.operators.profile == .all)
        let absent = try ConfigurationLoader.parse(Self.base, environment: env)
        #expect(absent.operators.profile == .all)
    }

    @Test("load and parse resolve identically for the same bytes")
    func loadParseEquivalence() throws {
        let text = Self.base + "execution:\n  workers: 2\noperators:\n  profile: stronger\n"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cfg-res-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try text.write(to: dir.appendingPathComponent("mutantkit.yml"), atomically: true, encoding: .utf8)
        let env = ["MUTANTKIT_SCHEME": "S", "MUTANTKIT_WORKERS": "7", "MUTANTKIT_OPERATOR_PROFILE": "all"]
        let loaded = try ConfigurationLoader.load(explicitPath: nil, projectRoot: dir, environment: env)
        let parsed = try ConfigurationLoader.parse(text, environment: env)
        #expect(loaded == parsed)
        #expect(try loaded.configurationHash == parsed.configurationHash)
    }

    /// Pinned on the pre-change implementation's output: resolving once must
    /// not move the identity of an unchanged configuration (every stored plan
    /// compares against it).
    @Test("configurationHash of unchanged configurations is stable")
    func hashesArePinned() throws {
        let minimal = try ConfigurationLoader.parse("version: 1\n", environment: [:])
        let m = try minimal.configurationHash
        #expect(m == "sha256:5c4ecd20ff2e879874209efb59c5e4986a73f90e1b544a7c4312cabc4efb4ffa", "\(m)")
        let full = try ConfigurationLoader.parse(
            "version: 1\nproject:\n  scheme: App\nexecution:\n  workers: 3\noperators:\n  profile: stronger\n",
            environment: [:]
        )
        let f = try full.configurationHash
        #expect(f == "sha256:381a23a2863761e5ca3c6d2b2f64e31d84eef3bd69a36cacdf4dba8b003dc734", "\(f)")
    }
}
