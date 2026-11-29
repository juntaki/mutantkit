import Foundation
import MutationModel

/// Applies `evidence.keep`: removes the oldest sealed evidence archives so
/// that only the newest `keep` remain, the run that just sealed its own
/// included.
///
/// The decision comes from recorded state only. An archive is sealed when its
/// `manifest.json` decodes and names the directory's run ID; its age is the
/// seal time recorded in that manifest. Never the file system's modification
/// times: a manifest without a recorded seal time (written before it existed)
/// has no known age, so it is kept like any other undetermined archive.
///
/// An archive that never sealed is abandoned only when the OS proves it: its
/// writer lock file names the run and no process holds the lock (see
/// `EvidenceArchiveLock`). It then counts like a sealed one, aged by the start
/// time recorded in that lock file, and is removed under the lock.
///
/// A legacy archive, written before run state was recorded, has no proof of
/// abandonment and no known age: it has no lock record and no manifest, or a
/// manifest without a seal time. It is never pruned by `keep`. It is kept and
/// listed in `Outcome.legacy`, so the caller can say so, unless the caller opted in
/// (`removeLegacy`), in which case it is removed whatever its age. A run that
/// started writing an archive in the instant before taking its lock looks the same, so
/// the opt-in is for a root no run is writing to.
///
/// Anything else is kept and not counted against `keep`: an archive whose
/// writer may still be running (lock held), one whose manifest cannot be read, a
/// symlink, a non-directory, or a name that is not a run ID. Removing an archive makes the report that referenced it fall
/// back to Tier A.
public enum EvidenceArchivePruner {
    public struct Outcome: Sendable, Equatable {
        public let removed: [String]
        public let failures: [String]
        /// Legacy archives left in place (see the type's note), sorted.
        public let legacy: [String]

        init(removed: [String], failures: [String], legacy: [String] = []) {
            self.removed = removed
            self.failures = failures
            self.legacy = legacy
        }
    }

    private struct Candidate {
        let name: String
        let sealedAt: Int64
        let abandoned: Bool
    }

    @discardableResult
    public static func prune(root: URL, keep: Int, current: String, removeLegacy: Bool = false) -> Outcome {
        let fileManager = FileManager.default
        guard keep >= 1 else { return Outcome(removed: [], failures: []) }
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: root.path)
        } catch {
            // A root that does not exist holds no archives; any other failure
            // means the archives could not be enumerated, which is reported.
            if (error as NSError).code == NSFileReadNoSuchFileError { return Outcome(removed: [], failures: []) }
            return Outcome(removed: [], failures: ["\(root.lastPathComponent): could not list evidence archives: \(error.localizedDescription)"])
        }
        var sealed: [Candidate] = []
        var legacy: [String] = []
        for name in names where EvidenceArchiveCodec.isValidRunID(name) {
            let url = root.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory
            else { continue }
            if let startedAt = EvidenceArchiveLock.abandonedStart(of: url, runID: name) {
                sealed.append(Candidate(name: name, sealedAt: startedAt, abandoned: true))
            } else if let manifest = sealedManifest(in: url), manifest.runID == name, let sealedAt = manifest.sealedAtMilliseconds {
                sealed.append(Candidate(name: name, sealedAt: sealedAt, abandoned: false))
            } else if name != current, isLegacy(url, runID: name) {
                legacy.append(name)
            }
        }
        // The run's own archive always counts as the newest.
        sealed.sort { lhs, rhs in
            if lhs.name == current || rhs.name == current { return lhs.name == current }
            return lhs.sealedAt != rhs.sealedAt ? lhs.sealedAt > rhs.sealedAt : lhs.name > rhs.name
        }
        var removed: [String] = []
        var failures: [String] = []
        let legacyOutcome = settleLegacy(legacy, root: root, remove: removeLegacy)
        removed += legacyOutcome.removed
        failures += legacyOutcome.failures
        for archive in sealed.dropFirst(keep) {
            do {
                if try remove(archive, root: root) { removed.append(archive.name) }
            } catch {
                failures.append("\(archive.name): \(error.localizedDescription)")
            }
        }
        return Outcome(removed: removed.sorted(), failures: failures.sorted(), legacy: legacyOutcome.legacy.sorted())
    }

    /// Removes one sealed or abandoned archive. An abandoned one is re-proven under its lock; one that came alive meanwhile stays.
    private static func remove(_ archive: Candidate, root: URL) throws -> Bool {
        let url = root.appendingPathComponent(archive.name)
        if archive.abandoned { return try EvidenceArchiveLock.removeIfAbandoned(url, runID: archive.name) }
        try FileManager.default.removeItem(at: url)
        return true
    }

    /// Removes the legacy archives when opted in; what is not removed (or fails to be) stays listed as kept.
    private static func settleLegacy(_ names: [String], root: URL, remove: Bool) -> Outcome {
        guard remove else { return Outcome(removed: [], failures: [], legacy: names) }
        var removed: [String] = []
        var failures: [String] = []
        var kept: [String] = []
        for name in names {
            do {
                try FileManager.default.removeItem(at: root.appendingPathComponent(name))
                removed.append(name)
            } catch {
                failures.append("\(name): \(error.localizedDescription)")
                kept.append(name)
            }
        }
        return Outcome(removed: removed, failures: failures, legacy: kept)
    }

    /// No lock record and no manifest, or a manifest naming the run but carrying no seal time.
    private static func isLegacy(_ directory: URL, runID: String) -> Bool {
        if let manifest = sealedManifest(in: directory) {
            return manifest.runID == runID && manifest.sealedAtMilliseconds == nil
        }
        let fileManager = FileManager.default
        func present(_ name: String) -> Bool {
            (try? fileManager.attributesOfItem(atPath: directory.appendingPathComponent(name).path)) != nil
        }
        return !present(EvidenceArchiveCodec.manifestFileName) && !present(EvidenceArchiveLock.fileName)
    }

    private static func sealedManifest(in directory: URL) -> EvidenceArchiveManifest? {
        let url = directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? EvidenceArchiveCodec.decodeManifest(data)
    }
}
