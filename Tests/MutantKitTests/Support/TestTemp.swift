import Foundation
#if canImport(Glibc)
    import Glibc
#endif

/// The one place a test asks for a scratch directory. Every directory a test
/// creates lives under a single per-process root that is removed when the
/// test process exits, so a suite run leaves nothing behind in `TMPDIR`
/// (individual tests never had to remember to clean up; many did not, and
/// each leaked sandbox tree was hundreds of MB).
///
/// Tests must not use `FileManager.temporaryDirectory` or
/// `NSTemporaryDirectory()` directly; `TestTempGuardTests` enforces that.
enum TestTemp {
    /// `<TMPDIR>/mutantkit-tests-<pid>-<uuid>`, created on first use.
    static let root: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mutantkit-tests-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            preconditionFailure("cannot create the test temp root \(url.path): \(error)")
        }
        sweepDeadRoots(besides: url)
        rootPath = url.path
        atexit { TestTemp.removeRoot() }
        return url
    }()

    private nonisolated(unsafe) static var rootPath: String?

    /// Removes the per-process root. Runs at process exit.
    static func removeRoot() {
        guard let path = rootPath else { return }
        rootPath = nil
        removeTree(atPath: path)
    }

    /// A process that crashed or was killed never ran its exit handler; its
    /// root is removed by the next run once its pid is gone.
    private static func sweepDeadRoots(besides current: URL) {
        let parent = current.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix("mutantkit-tests-") && name != current.lastPathComponent {
            let pidField = name.dropFirst("mutantkit-tests-".count).prefix { $0 != "-" }
            guard let pid = pid_t(pidField), kill(pid, 0) != 0, errno == ESRCH else { continue }
            removeTree(atPath: parent.appendingPathComponent(name).path)
        }
    }

    /// Deletes `path`, first making any directory a test left unreadable writable.
    static func removeTree(atPath path: String) {
        restorePermissions(under: path)
        try? FileManager.default.removeItem(atPath: path)
    }

    private static func restorePermissions(under path: String) {
        let manager = FileManager.default
        guard let walker = manager.enumerator(atPath: path) else { return }
        for case let relative as String in walker {
            let full = path + "/" + relative
            var info = stat()
            guard lstat(full, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_mode & 0o700 != 0o700 else { continue }
            chmod(full, 0o755)
        }
    }
}
