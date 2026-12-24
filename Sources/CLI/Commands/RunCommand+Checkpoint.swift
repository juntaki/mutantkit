import ArgumentParser
import Foundation
import MutationExecution
import MutationModel

/// A checkpoint of this work unit that holds results but sits under another fingerprint.
struct UnreachableCheckpoint {
    let url: URL
    let recorded: Int
    let savedAt: Date
}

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

    /// The newest checkpoint of this work unit under a different fingerprint
    /// that still holds results and is newer than the current one: what a
    /// changed input left unreachable, reported once rather than on every
    /// later run.
    static func unreachableCheckpoint(
        runDirectory: URL, workUnitID: String, current: URL, plan: MutationPlan,
        policy: MutationVerdictVerifier.VerdictVerificationPolicy
    ) async -> UnreachableCheckpoint? {
        func modified(_ url: URL) -> Date? {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        let prefix = "checkpoint-\(workUnitID)-"
        let currentModified = modified(current)
        let candidates: [(url: URL, savedAt: Date)] = ((try? FileManager.default.contentsOfDirectory(atPath: runDirectory.path)) ?? [])
            .filter { name in
                name.hasPrefix(prefix) && name.hasSuffix(".jsonl") && name != current.lastPathComponent
                    && !name.dropFirst(prefix.count).dropLast(".jsonl".count).contains("-")
            }
            .compactMap { name in
                let url = runDirectory.appendingPathComponent(name)
                return modified(url).map { (url, $0) }
            }
            .filter { currentModified == nil || $0.savedAt > currentModified! }
            .sorted { $0.savedAt > $1.savedAt }
        for candidate in candidates {
            let recorded = (try? await CheckpointStore(url: candidate.url, policy: policy).completedIDs(plan: plan).count) ?? 0
            if recorded > 0 { return UnreachableCheckpoint(url: candidate.url, recorded: recorded, savedAt: candidate.savedAt) }
        }
        return nil
    }
}
