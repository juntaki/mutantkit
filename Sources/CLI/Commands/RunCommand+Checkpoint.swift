import ArgumentParser
import Foundation
import MutationExecution
import MutationModel

extension RunCommand {
    /// The run's checkpoint store. Under `--no-resume`, or when the inputs
    /// could not be fingerprinted, no earlier record may be read: the old
    /// file is removed, or the run stops with an operational error.
    static func openCheckpoint(
        runDirectory: URL, workUnitID: String, fingerprint: RunContextFingerprint?,
        noResume: Bool, policy: MutationVerdictVerifier.VerdictVerificationPolicy
    ) throws -> CheckpointStore {
        let suffix = fingerprint?.shortDigest ?? "unfingerprinted"
        let url = runDirectory.appendingPathComponent("checkpoint-\(workUnitID)-\(suffix).jsonl")
        if noResume || fingerprint == nil {
            do {
                try FileManager.default.removeItem(at: url)
            } catch CocoaError.fileNoSuchFile {
                // Nothing earlier to read.
            } catch {
                StderrDiagnostics.note("This run must not resume, but the old checkpoint \(url.path) cannot be removed: \(error)")
                throw ExitCode(MutantKitExit.operationalError)
            }
        }
        return CheckpointStore(url: url, policy: policy)
    }
}
