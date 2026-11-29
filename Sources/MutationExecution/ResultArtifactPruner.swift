import Foundation

/// The record a runner leaves in its run token directory (`.run-state.json`).
/// Present without a seal time: bundles may still be landing. Sealed: the runner
/// published everything it will, at the recorded time.
struct ResultArtifactRunState: Codable, Equatable {
    let runToken: String
    let sealedAtMilliseconds: Int64?
    /// The plan and work unit the run executed, to link the token to the report that cites it.
    /// `nil` in a record written before they were recorded: such a run is not linkable.
    var planID: String?
    var workUnitID: String?
}

/// Retention for the run-scoped result artifacts of one work unit: removes the oldest
/// sealed run token directories so that only the newest `keep` remain.
///
/// Same rules as `EvidenceArchivePruner`. The decision comes from the recorded run state
/// only, never from modification times. A token is sealed when its `.run-state.json`
/// decodes, names the directory's token and carries a seal time; its age is that time.
/// Everything else is kept and not counted: a token still publishing (no seal time), a
/// directory with no or unreadable record (legacy or unknown), a symlink, a non-directory.
/// A token the caller's own report still cites (`protecting`) is kept and not counted. Any other
/// removed token's references stop resolving, so a later `inspect` reports them as not verifiable.
public enum ResultArtifactPruner {
    public struct Outcome: Sendable, Equatable {
        public let removed: [String]
        public let failures: [String]
    }

    @discardableResult
    public static func prune(root: URL, workUnitID: String, keep: Int, protecting cited: Set<String> = []) -> Outcome {
        let fileManager = FileManager.default
        guard keep >= 1 else { return Outcome(removed: [], failures: []) }
        let unit = root.appendingPathComponent(workUnitID)
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: unit.path)
        } catch {
            if (error as NSError).code == NSFileReadNoSuchFileError { return Outcome(removed: [], failures: []) }
            return Outcome(removed: [], failures: ["\(workUnitID): could not list result artifacts: \(error.localizedDescription)"])
        }
        var sealed: [(name: String, sealedAt: Int64)] = []
        for name in names {
            let url = unit.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  let data = try? Data(contentsOf: url.appendingPathComponent(ResultArtifactStore.stateFileName)),
                  let state = try? JSONDecoder().decode(ResultArtifactRunState.self, from: data),
                  state.runToken == name, !cited.contains(name), let sealedAt = state.sealedAtMilliseconds
            else { continue }
            sealed.append((name, sealedAt))
        }
        sealed.sort { $0.sealedAt != $1.sealedAt ? $0.sealedAt > $1.sealedAt : $0.name > $1.name }
        var removed: [String] = []
        var failures: [String] = []
        for token in sealed.dropFirst(keep) {
            do {
                try fileManager.removeItem(at: unit.appendingPathComponent(token.name))
                removed.append(token.name)
            } catch {
                failures.append("\(token.name): \(error.localizedDescription)")
            }
        }
        return Outcome(removed: removed.sorted(), failures: failures.sorted())
    }
}
