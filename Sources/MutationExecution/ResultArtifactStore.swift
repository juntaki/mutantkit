import Crypto
import Foundation
import MutationModel

/// Where preserved result bundles live, and the only way to name or find one.
///
/// A bundle is published under `<workUnitID>/<runToken>/<mutationID>/<filename>`
/// relative to the artifacts root. The run token is fresh per runner, so a later run
/// or a resumed one of the same mutation can never land on an earlier run's path, and
/// a reference recorded in a checkpoint or report stays true for as long as the file
/// is retained. Publishing never replaces anything: an occupied destination is a
/// collision, reported, not overwritten.
///
/// Each run token directory carries a `.run-state.json` record, written before the
/// first bundle lands and completed with the seal time when the runner has published
/// everything it will (a runner that sealed having landed no bundle leaves no token).
/// One token is one runner invocation, and an invocation has a single publishing runner (the
/// isolated one, or a hybrid run's fallback portion; schemata publishes nothing), so `evidence.keep`
/// counts invocations that published: a resumed run takes a new token.
/// Retention (`ResultArtifactPruner`) decides from that record only.
public struct ResultArtifactStore: Sendable {
    enum PublishError: Error, CustomStringConvertible {
        case unsafeComponent(String)
        case collision(String)
        case failed(String)

        var description: String {
            switch self {
            case let .unsafeComponent(name): "unsafe path component '\(name)'"
            case let .collision(path): "an artifact already exists at '\(path)' and is never replaced"
            case let .failed(reason): reason
            }
        }
    }

    /// A published bundle: its stable reference and the digest of the content that landed.
    struct Published: Sendable, Equatable {
        let reference: String
        let digest: String
    }

    let root: URL
    let planID: String
    let workUnitID: String
    let runToken: String
    /// The no-overwrite rename a bundle lands with; a test substitutes one that fails.
    let exclusiveRename: ExclusiveRename.Call

    init(
        root: URL, planID: String, workUnitID: String, runToken: String = UUID().uuidString.lowercased(),
        exclusiveRename: @escaping ExclusiveRename.Call = ExclusiveRename.live
    ) {
        self.exclusiveRename = exclusiveRename
        self.root = root
        self.planID = planID
        self.workUnitID = workUnitID
        self.runToken = runToken
    }

    static let stateFileName = ".run-state.json"

    var runDirectory: URL { root.appendingPathComponent(workUnitID).appendingPathComponent(runToken) }

    /// Records that this token has bundles in flight. Written once, before the first bundle lands.
    private func recordStarted() throws {
        let url = runDirectory.appendingPathComponent(Self.stateFileName)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        let state = ResultArtifactRunState(runToken: runToken, sealedAtMilliseconds: nil, planID: planID, workUnitID: workUnitID)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    /// Records that this runner will publish nothing more. When it landed no bundle (nothing was
    /// published, or every publish failed after the record was written) the token is dropped
    /// instead: an empty sealed token would take a retention slot from a run that has artifacts.
    /// Throws when the record cannot be rewritten or the empty token removed; a token left with
    /// no seal time (or, after a partly failed removal, no record) is kept by retention.
    func seal() throws {
        let fileManager = FileManager.default
        let url = runDirectory.appendingPathComponent(Self.stateFileName)
        guard fileManager.fileExists(atPath: url.path) else { return }
        if try !holdsBundles() {
            try fileManager.removeItem(at: runDirectory)
            return
        }
        let sealedAt = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let state = ResultArtifactRunState(runToken: runToken, sealedAtMilliseconds: sealedAt, planID: planID, workUnitID: workUnitID)
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    /// Whether anything sits at `<mutationID>/<filename>` under this token, a bundle or a moved
    /// source staged for lack of a rename (its only surviving copy, never dropped).
    private func holdsBundles() throws -> Bool {
        let fileManager = FileManager.default
        for mutation in try fileManager.contentsOfDirectory(atPath: runDirectory.path) where mutation != Self.stateFileName {
            let path = runDirectory.appendingPathComponent(mutation).path
            var isDirectory: ObjCBool = false
            // Anything that is not a directory is unknown content: kept, never judged empty.
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
                  try fileManager.contentsOfDirectory(atPath: path).isEmpty else { return true }
        }
        return false
    }

    /// Publishes `source` and returns its stable relative reference with the digest of what
    /// landed. `moveSource` moves rather than copies (the bundle lives in a sandbox about to be
    /// deleted).
    func publish(_ source: URL, mutationID: String, label: String?, moveSource: Bool) throws -> Published {
        let filename = label.map { "\($0)-\(source.lastPathComponent)" } ?? source.lastPathComponent
        let components = [workUnitID, runToken, mutationID, filename]
        for component in components where !Self.isSafeComponent(component) {
            throw PublishError.unsafeComponent(component)
        }
        let relative = components.joined(separator: "/")
        let destination = root.appendingPathComponent(relative)
        let fileManager = FileManager.default
        // Early and cheap; the exclusive rename below is the real guard.
        guard !fileManager.fileExists(atPath: destination.path) else { throw PublishError.collision(relative) }
        do {
            // Before anything moves: a bundle must never land under a token that has no record.
            try recordStarted()
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Land complete or not at all: stage beside the destination, then rename.
            let staged = destination.deletingLastPathComponent().appendingPathComponent(".partial-\(UUID().uuidString)")
            if moveSource {
                try fileManager.moveItem(at: source, to: staged)
            } else {
                try fileManager.copyItem(at: source, to: staged)
            }
            // Exclusive rename: the kernel refuses an occupied destination, so a racing publish
            // cannot be silently replaced (a directory would otherwise rename over an empty one).
            let code = exclusiveRename(staged.path, destination.path)
            guard code == 0 else {
                // A copy's staging is ours to drop; a moved source stays staged so its only copy survives.
                if !moveSource { try? fileManager.removeItem(at: staged) }
                if code == EEXIST { throw PublishError.collision(relative) }
                if ExclusiveRename.isUnsupported(code) {
                    throw PublishError.failed(
                        "no-overwrite rename is not supported here (\(String(cString: strerror(code))), errno \(code)); "
                            + "nothing was published and no replacing rename is attempted (kept at \(staged.lastPathComponent) if moved)"
                    )
                }
                throw PublishError.failed("rename failed: \(String(cString: strerror(code))) (kept at \(staged.lastPathComponent) if moved)")
            }
        } catch let error as PublishError {
            throw error
        } catch {
            throw PublishError.failed("\(error)")
        }
        // Hashed from the landed copy, so the digest names exactly what a reader will find.
        do {
            return Published(reference: relative, digest: try Self.digest(of: destination))
        } catch {
            throw PublishError.failed("published but could not be hashed: \(error)")
        }
    }

    /// Content digest of a bundle: a file's bytes, or for a directory the sorted relative paths
    /// with each entry's kind and content (a symlink contributes its target text, never followed).
    static func digest(of url: URL) throws -> String {
        let fileManager = FileManager.default
        var hasher = SHA256()
        func feed(_ text: String) { hasher.update(data: Data(text.utf8)) }
        func feedFile(_ file: URL) throws {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        }
        let type = try fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        if type == .typeDirectory {
            for sub in try fileManager.subpathsOfDirectory(atPath: url.path).sorted() {
                let entry = url.appendingPathComponent(sub)
                switch try fileManager.attributesOfItem(atPath: entry.path)[.type] as? FileAttributeType {
                case .typeDirectory?: feed("d\0\(sub)\0")
                case .typeSymbolicLink?:
                    feed("l\0\(sub)\0\(try fileManager.destinationOfSymbolicLink(atPath: entry.path))\0")
                case .typeRegular?:
                    feed("f\0\(sub)\0")
                    try feedFile(entry)
                    feed("\0")
                default:
                    // A device, FIFO or socket is never read (it could block): its kind only.
                    feed("o\0\(sub)\0")
                }
            }
            return "dir:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        try feedFile(url)
        return "file:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// How a recorded reference stands when re-checked.
    public enum Verification: Sendable, Equatable {
        case verified
        /// Cannot be judged: no digest recorded (legacy), the run's artifacts are no longer
        /// retained, or the run cannot be linked to the report.
        case notVerifiable(String)
        /// The retained artifact is gone from its run or no longer has its recorded digest, or its
        /// run belongs to another plan or work unit than the report.
        case failed(String)
    }

    /// Re-checks `reference` against the digest recorded with it and, for a result this report's
    /// own run produced (`fresh`), against the report's run identity. A resumed or cache-served
    /// result names an earlier run's bundle, whose run record legitimately names an earlier plan:
    /// its digest is still checked, but the run link is then not verifiable.
    public static func verify(
        _ reference: String, digest: String?, under root: URL, planID: String, workUnitID: String?, fresh: Bool
    ) -> Verification {
        let parts = reference.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts.allSatisfy(isSafeComponent) else {
            return .notVerifiable("not a reference in the current layout")
        }
        let runDirectory = root.appendingPathComponent(parts[0]).appendingPathComponent(parts[1])
        guard FileManager.default.fileExists(atPath: runDirectory.path) else {
            return .notVerifiable("its run's artifacts are no longer retained")
        }
        guard let file = resolve(reference, under: root) else { return .failed("missing from its run or outside the artifacts directory") }
        guard let digest else { return .notVerifiable("no content digest was recorded with this reference") }
        guard let actual = try? Self.digest(of: file) else { return .failed("could not be read to re-check its digest") }
        guard actual == digest else { return .failed("its content differs from the digest recorded at publish") }
        guard let data = try? Data(contentsOf: runDirectory.appendingPathComponent(stateFileName)),
              let state = try? JSONDecoder().decode(ResultArtifactRunState.self, from: data),
              state.runToken == parts[1], let statePlan = state.planID, let stateUnit = state.workUnitID, stateUnit == parts[0]
        else { return .notVerifiable("its run record is missing or does not name the run's plan") }
        guard fresh else { return .notVerifiable("served from an earlier run, whose record cannot be linked to this report's run") }
        guard let workUnitID else { return .notVerifiable("the report records no work unit to link the run to") }
        guard statePlan == planID, stateUnit == workUnitID else {
            return .failed("its run record names a different plan or work unit than the report")
        }
        return .verified
    }

    /// The file a recorded reference names, or nil when it is not a contained, existing
    /// path under this root — a reader treats nil as not verifiable, never as evidence.
    public static func resolve(_ relative: String, under root: URL) -> URL? {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts.allSatisfy(isSafeComponent) else { return nil }
        let resolved = root.appendingPathComponent(relative)
        let canonicalRoot = root.resolvingSymlinksInPath().path
        guard resolved.resolvingSymlinksInPath().path.hasPrefix(canonicalRoot + "/"),
              FileManager.default.fileExists(atPath: resolved.path) else { return nil }
        return resolved
    }

    private static func isSafeComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." && !component.contains("/")
            && !component.hasPrefix(".partial-") && component != stateFileName
    }
}

extension TestAttemptEvidence {
    /// The bundle this attempt published, when it recorded both reference and digest.
    var preservedArtifact: ResultArtifactStore.Published? {
        guard let resultArtifact, let resultArtifactDigest else { return nil }
        return ResultArtifactStore.Published(reference: resultArtifact, digest: resultArtifactDigest)
    }
}
