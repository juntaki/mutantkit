import Foundation
@testable import MutationExecution
import Testing

/// A result bundle lands with the kernel's no-overwrite rename and never with a check followed by
/// a replacing rename. Where that rename is unavailable (an old kernel, a filesystem without the
/// flag) publishing fails, and nothing is replaced.
struct ResultArtifactExclusiveRenameTests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(String, String)] = []
        func record(_ source: String, _ destination: String) { lock.withLock { seen.append((source, destination)) } }
        var count: Int { lock.withLock { seen.count } }
    }

    private func makeRoot() throws -> URL {
        let root = TestTemp.root.appendingPathComponent("artifact-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func source(in root: URL, content: String = "bundle") throws -> URL {
        let url = root.appendingPathComponent("src-\(UUID().uuidString)/result.xcresult")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        return url
    }

    private func store(_ root: URL, rename: @escaping ExclusiveRename.Call = ExclusiveRename.live) -> ResultArtifactStore {
        ResultArtifactStore(
            root: root.appendingPathComponent("artifacts"), planID: "plan", workUnitID: "unit", runToken: "t1", exclusiveRename: rename
        )
    }

    private func landed(_ root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("artifacts/unit/t1/mut_1/result.xcresult").path)
    }

    @Test("The kernel's no-overwrite rename lands a bundle and refuses an occupied destination")
    func liveRenameLandsOnceAndNeverReplaces() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root)
        _ = try store.publish(source(in: root, content: "first"), mutationID: "mut_1", label: nil, moveSource: false)
        #expect(landed(root))
        // The destination is now occupied, so the early check is not what must stop this: call the rename itself.
        let occupied = root.appendingPathComponent("artifacts/unit/t1/mut_1/result.xcresult").path
        let staged = try source(in: root, content: "second").path
        #expect(ExclusiveRename.live(staged, occupied) == EEXIST)
        #expect(try String(contentsOfFile: occupied, encoding: .utf8) == "first", "an occupied destination is never replaced")
        #expect(throws: (any Error).self) {
            try store.publish(source(in: root, content: "third"), mutationID: "mut_1", label: nil, moveSource: false)
        }
    }

    @Test(
        "A kernel or filesystem without the no-overwrite rename fails the publish; no replacing rename is tried",
        arguments: [ENOSYS, EINVAL, ENOTSUP]
    )
    func unsupportedRenameFailsClosed(code: Int32) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let calls = Calls()
        let store = store(root) { source, destination in
            calls.record(source, destination)
            return code
        }
        let bundle = try source(in: root)
        var message = ""
        do {
            _ = try store.publish(bundle, mutationID: "mut_1", label: nil, moveSource: true)
            Issue.record("publish succeeded although the no-overwrite rename is unavailable")
        } catch {
            message = "\(error)"
        }
        #expect(message.contains("not supported"), "\(message)")
        #expect(calls.count == 1, "exactly one attempt, no fallback rename")
        #expect(!landed(root), "nothing may land at the destination")
        #expect(!FileManager.default.fileExists(atPath: bundle.path), "a moved source stays staged beside the destination, its only copy")
        let staged = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("artifacts/unit/t1/mut_1").path)
        #expect(staged.contains { $0.hasPrefix(".partial-") })
    }

    @Test("An occupied destination reported by the rename is a collision, not a failure to land silently")
    func collisionIsReported() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = store(root) { _, _ in EEXIST }
        var message = ""
        do {
            _ = try store.publish(source(in: root), mutationID: "mut_1", label: nil, moveSource: false)
            Issue.record("publish succeeded over an occupied destination")
        } catch {
            message = "\(error)"
        }
        #expect(message.contains("never replaced"), "\(message)")
        #expect(!landed(root))
    }
}
