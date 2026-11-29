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
/// Anything else is kept and not counted against `keep`: an archive without a
/// manifest (still recording, or abandoned: retention cannot tell which), one
/// whose manifest cannot be read, a symlink, a non-directory, or a name that is
/// not a run ID. Removing an archive makes the report that referenced it fall
/// back to Tier A.
public enum EvidenceArchivePruner {
    public struct Outcome: Sendable, Equatable {
        public let removed: [String]
        public let failures: [String]
    }

    @discardableResult
    public static func prune(root: URL, keep: Int, current: String) -> Outcome {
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
        var sealed: [(name: String, sealedAt: Int64)] = []
        for name in names where EvidenceArchiveCodec.isValidRunID(name) {
            let url = root.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  let manifest = sealedManifest(in: url), manifest.runID == name,
                  let sealedAt = manifest.sealedAtMilliseconds
            else { continue }
            sealed.append((name, sealedAt))
        }
        // The run's own archive always counts as the newest.
        sealed.sort { lhs, rhs in
            if lhs.name == current || rhs.name == current { return lhs.name == current }
            return lhs.sealedAt != rhs.sealedAt ? lhs.sealedAt > rhs.sealedAt : lhs.name > rhs.name
        }
        var removed: [String] = []
        var failures: [String] = []
        for archive in sealed.dropFirst(keep) {
            do {
                try fileManager.removeItem(at: root.appendingPathComponent(archive.name))
                removed.append(archive.name)
            } catch {
                failures.append("\(archive.name): \(error.localizedDescription)")
            }
        }
        return Outcome(removed: removed.sorted(), failures: failures.sorted())
    }

    private static func sealedManifest(in directory: URL) -> EvidenceArchiveManifest? {
        let url = directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? EvidenceArchiveCodec.decodeManifest(data)
    }
}
