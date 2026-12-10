@testable import CLI
import Foundation
import MutationExecution
import MutationModel
import Testing

/// What a persisted observation may be reused across: the checkpoint and the
/// result cache share one contract. The producer (release stamp and execution
/// version) is part of the key; the verifier is not, because every load
/// re-judges the raw observations.
@Suite("Producer identity")
struct ProducerIdentityTests {
    /// A development build: placeholder version, no commit.
    private let developmentBuild = ToolchainFingerprint(
        toolVersion: "0.1.0-dev", toolCommitSHA: nil, swiftVersion: "6.0",
        swiftSyntaxVersion: "604.0.0", xcodeVersion: "16.0", buildSDKIdentity: nil, destinationRuntimeIdentity: nil
    )

    private func checkpoint(executionVersion: Int) throws -> RunContextFingerprint {
        try RunContextProbe.compute(
            inputState: .placeholder, configuration: Configuration(), toolchain: developmentBuild,
            workUnitID: "unit", executionVersion: executionVersion
        )
    }

    private func resultDigest(executionVersion: Int) throws -> String {
        try RunContextProbe.computeContextDigest(
            inputState: .placeholder, configuration: Configuration(), toolchain: developmentBuild,
            purpose: "resultCache", executionVersion: executionVersion
        )
    }

    @Test("Under one development stamp, an execution version change misses both stores")
    func executionVersionChangeMisses() throws {
        let current = ExecutionImplementationVersion.current
        #expect(try checkpoint(executionVersion: current - 1) != checkpoint(executionVersion: current))
        #expect(try resultDigest(executionVersion: current - 1) != resultDigest(executionVersion: current))
    }

    @Test("The same producer finds the same checkpoint and result-cache entries")
    func sameProducerReuses() throws {
        let current = ExecutionImplementationVersion.current
        #expect(try checkpoint(executionVersion: current) == checkpoint(executionVersion: current))
        #expect(try resultDigest(executionVersion: current) == resultDigest(executionVersion: current))
    }

    @Test("A cached entry judged by an older verifier is re-judged, not discarded")
    func olderVerifierEntryIsRejudged() async throws {
        struct OlderVerifierRecord: Codable {
            let key: MutationResultCache.Key
            let observations: MutationObservations
            let verificationVersion: Int
        }
        let root = TestTemp.root.appendingPathComponent("producer-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let point = try makeAnchoredPoint()
        let key = MutationResultCache.Key(mutationID: point.id, contextDigest: "older-verifier")
        let kill = makeObservations(point: point, outcome: .killedByAssertion, planID: "p", workUnitID: "p")
        let name = ContentHash.shortDigest(of: key.mutationID.rawValue + "\u{1F}" + key.contextDigest, length: 32)
        try JSONEncoder().encode(OlderVerifierRecord(
            key: key, observations: kill, verificationVersion: MutationVerdictVerifier.currentVersion - 1
        )).write(to: root.appendingPathComponent(name + ".json"))

        let cache = MutationResultCache(root: root, policy: .permissive)
        let loaded = await cache.load(key, point: point, planID: "p", workUnitID: "p")

        #expect(loaded?.outcome == .killedByAssertion)
        #expect(loaded?.verificationVersion == MutationVerdictVerifier.currentVersion)
    }
}
