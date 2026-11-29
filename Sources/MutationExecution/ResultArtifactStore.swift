import Foundation

/// Where preserved result bundles live, and the only way to name or find one.
///
/// A bundle is published under `<workUnitID>/<runToken>/<mutationID>/<filename>`
/// relative to the artifacts root. The run token is fresh per runner, so a later run
/// or a resumed one of the same mutation can never land on an earlier run's path, and
/// a reference recorded in a checkpoint or report stays true for as long as the file
/// is retained. Publishing never replaces anything: an occupied destination is a
/// collision, reported, not overwritten.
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

    let root: URL
    let workUnitID: String
    let runToken: String

    init(root: URL, workUnitID: String, runToken: String = UUID().uuidString.lowercased()) {
        self.root = root
        self.workUnitID = workUnitID
        self.runToken = runToken
    }

    /// Publishes `source` and returns its stable relative reference. `moveSource` moves
    /// rather than copies (the bundle lives in a sandbox about to be deleted).
    func publish(_ source: URL, mutationID: String, label: String?, moveSource: Bool) throws -> String {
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
            guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                // A copy's staging is ours to drop; a moved source stays staged so its only copy survives.
                if !moveSource { try? fileManager.removeItem(at: staged) }
                if code == EEXIST { throw PublishError.collision(relative) }
                throw PublishError.failed("rename failed: \(String(cString: strerror(code))) (kept at \(staged.lastPathComponent) if moved)")
            }
        } catch let error as PublishError {
            throw error
        } catch {
            throw PublishError.failed("\(error)")
        }
        return relative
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
        !component.isEmpty && component != "." && component != ".." && !component.contains("/") && !component.hasPrefix(".partial-")
    }
}
