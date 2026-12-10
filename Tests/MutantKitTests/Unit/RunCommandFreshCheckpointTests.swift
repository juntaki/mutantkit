import ArgumentParser
@testable import CLI
import Foundation
import MutationExecution
import MutationModel
import Testing

/// A run that must not resume either starts from an empty checkpoint or
/// stops: a reset that failed can never be followed by a read of old records.
@Suite("Fresh run checkpoint isolation")
struct RunCommandFreshCheckpointTests {
    private static let fingerprint = RunContextFingerprint(value: String(repeating: "a", count: 64))

    @Test("A checkpoint that cannot be removed stops a run that must not resume", arguments: [true, false])
    func failedResetStopsTheRun(noResume: Bool) throws {
        // `--no-resume` with a fingerprint, or a run with no fingerprint.
        let fingerprint = noResume ? Self.fingerprint : nil
        let directory = try Self.directory(holding: fingerprint)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }

        #expect(throws: ExitCode(MutantKitExit.operationalError)) {
            _ = try RunCommand.openCheckpoint(
                runDirectory: directory, workUnitID: "unit", fingerprint: fingerprint,
                noResume: noResume, policy: .permissive
            )
        }
    }

    @Test("A fresh run removes the old checkpoint; a resuming run keeps it", arguments: [true, false])
    func resetOnlyWhenFresh(noResume: Bool) throws {
        let directory = try Self.directory(holding: Self.fingerprint)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try RunCommand.openCheckpoint(
            runDirectory: directory, workUnitID: "unit", fingerprint: Self.fingerprint,
            noResume: noResume, policy: .permissive
        )

        #expect(FileManager.default.fileExists(atPath: store.fileURL.path) != noResume)
    }

    @Test("A run with no fingerprint removes the old checkpoint", arguments: [true, false])
    func unfingerprintedRunResets(noResume: Bool) throws {
        let directory = try Self.directory(holding: nil)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = try RunCommand.openCheckpoint(
            runDirectory: directory, workUnitID: "unit", fingerprint: nil, noResume: noResume, policy: .permissive
        )

        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    @Test("A fresh run with no old checkpoint starts normally")
    func nothingToReset() throws {
        let directory = TestTemp.root.appendingPathComponent("fresh-\(UUID().uuidString)")

        #expect(throws: Never.self) {
            _ = try RunCommand.openCheckpoint(
                runDirectory: directory, workUnitID: "unit", fingerprint: nil, noResume: true, policy: .permissive
            )
        }
    }

    /// A run directory holding one earlier checkpoint for `fingerprint`.
    private static func directory(holding fingerprint: RunContextFingerprint?) throws -> URL {
        let directory = TestTemp.root.appendingPathComponent("fresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = "checkpoint-unit-\(fingerprint?.shortDigest ?? "unfingerprinted").jsonl"
        try Data("old\n".utf8).write(to: directory.appendingPathComponent(name))
        return directory
    }
}
