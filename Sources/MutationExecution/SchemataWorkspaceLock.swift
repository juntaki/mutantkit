import Foundation
#if os(Linux)
    import MutantKitPlatformC
#endif

/// Makes a built chunk workspace read-only for the time its entries run in lanes.
///
/// A lane runs tests in a clone, but a test binary built in the original workspace can still reach it through an
/// absolute path compiled into it (`#filePath`, `Bundle.module`'s fallback into `.build`). Detecting such a write
/// afterwards cannot be made sound (a write that is reverted, one that keeps size and time, one into build products,
/// an entry that cannot be read); preventing it is: with every write bit cleared in the original, a write through
/// that path fails in the test instead of landing, and reads, which are harmless, keep working. Clones are taken
/// from an unlocked template clone first, never from the locked original, so lanes are writable.
///
/// Limits, stated rather than hidden: permission bits do not stop the file's owner from changing them again, so a
/// test that deliberately `chmod`s a fixture it finds through such a path can write it; and root is refused outright.
/// ACLs, which can grant write whatever the bits say (macOS extended ACLs, Linux POSIX ACLs), make the lock fail
/// closed, as does a platform where they cannot be checked.
///
/// A failure to lock (an entry that cannot be listed or changed, or a user for whom permission bits do not apply)
/// is an error: the caller then runs the chunk's entries serially instead, as before lanes existed.
enum SchemataWorkspaceLock {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// The original mode of every entry the lock changed, to put back exactly.
    struct Restore: Sendable {
        fileprivate let modes: [String: mode_t]
    }

    /// Whether clearing permission bits stops this process from writing at all (it does not for root).
    static var preventsWrites: Bool { geteuid() != 0 }

    /// Clears every write bit of `root` and everything below it, the root first (the first sign of a lock a killed run
    /// left behind); symbolic links are left alone (the mode of a link's
    /// target is never changed, and a link is never followed out of the tree). Throws, after putting back what it had
    /// changed, on the first entry that cannot be listed or changed, on an entry with an ACL, and on a lock that does
    /// not hold (the root still accepts a new file).
    static func lock(_ root: URL) throws -> Restore {
        guard preventsWrites else { throw Failure(description: "running as root: permission bits do not prevent writes") }
        var modes: [String: mode_t] = [:]
        do {
            try walk(root.path, parentFirst: true) { path, mode in
                if hasACL(path) { throw Failure(description: "\(path) has an ACL, which can grant writes whatever its mode says") }
                let locked = mode & ~mode_t(S_IWUSR | S_IWGRP | S_IWOTH)
                if locked != mode { modes[path] = mode }
                return locked
            }
            let probe = root.appendingPathComponent(".mutantkit-lock-probe-\(UUID().uuidString)")
            if FileManager.default.createFile(atPath: probe.path, contents: Data()) {
                try? FileManager.default.removeItem(at: probe)
                throw Failure(description: "the locked workspace still accepts new files")
            }
        } catch {
            unlock(root, restoring: Restore(modes: modes))
            throw error
        }
        return Restore(modes: modes)
    }

    /// Puts back the modes `lock` recorded, deepest first so the root, which is also what a later run looks at to see
    /// a stale lock, is the last to be unlocked. Best effort: it runs on every exit path.
    static func unlock(_ root: URL, restoring restore: Restore) {
        for (path, mode) in restore.modes.sorted(by: { $0.key.count > $1.key.count }) { _ = chmod(path, mode & 0o7777) }
    }

    /// Makes `root` and everything below it owner read/write/search again, top-down so an unreadable directory can
    /// be listed: for a tree a killed run left locked, whose original modes are gone.
    static func unlockWithoutRecord(_ root: URL) {
        try? walk(root.path, parentFirst: true) { _, mode in
            let isDirectory = mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
            return mode | mode_t(S_IRUSR | S_IWUSR) | (isDirectory ? mode_t(S_IXUSR) : 0)
        }
    }

    private static func hasACL(_ path: String) -> Bool {
        #if canImport(Darwin)
            guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return false }
            acl_free(UnsafeMutableRawPointer(acl))
            return true
        #elseif os(Linux)
            // Fails closed: an answer that cannot be had (anything but "no ACL here") counts as an ACL.
            return mutantkit_has_posix_acl(path) != 0
        #else
            return true
        #endif
    }

    private static func walk(
        _ path: String, parentFirst: Bool = false, change: (String, mode_t) throws -> mode_t
    ) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Failure(description: "cannot stat \(path): errno \(errno)") }
        let kind = info.st_mode & mode_t(S_IFMT)
        guard kind != mode_t(S_IFLNK) else { return }
        func apply() throws {
            let target = try change(path, info.st_mode) & 0o7777
            guard target != info.st_mode & 0o7777 else { return }
            guard chmod(path, target) == 0 else { throw Failure(description: "cannot change the mode of \(path): errno \(errno)") }
        }
        if parentFirst { try apply() }
        if kind == mode_t(S_IFDIR) {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: path) } catch {
                throw Failure(description: "cannot list \(path): \(error)")
            }
            for name in names { try walk(path + "/" + name, parentFirst: parentFirst, change: change) }
        }
        if !parentFirst { try apply() }
    }
}
