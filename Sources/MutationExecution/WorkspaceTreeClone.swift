import Foundation
#if os(Linux)
    import Glibc
    import MutantKitPlatformC
#endif

/// The whole-tree copy-on-write clone `WorkspaceManager.cloneSandbox` is built on, and the probe for it.
///
/// macOS: `clonefile(2)` of the tree. Linux: one `ioctl(FICLONE)` (reflink) per regular file, with directories,
/// symbolic links, modes and timestamps recreated, which is what `cp -a --reflink=always` does. There is no other
/// strategy: a volume that cannot reflink (ext4, tmpfs, …) reports no support, and the caller then runs a
/// chunk's entries in one workspace as before; a plain copy is never substituted.
///
/// Host setup (Linux), never done by mutantkit itself since it must not need root: the scratch root (below the
/// run directory's `.mutantkit`) has to live on a reflink filesystem, i.e. XFS
/// (`mkfs.xfs` >= 5.1 enables reflink by default) or btrfs, mounted by the host's administrator; and the process runs
/// in a delegated cgroup v2 subtree (`systemd-run --user --scope -p Delegate=yes`), which the supervisor already
/// requires. Without the volume, a chunk's entries run one after another, as before lanes existed.
public enum WorkspaceTreeClone {
    /// Whether `directory`'s volume can clone a tree, determined by cloning a probe file rather than by asking.
    public static func probe(at directory: URL, fileManager: FileManager = .default) -> Bool {
        #if os(Linux)
            let source = directory.appendingPathComponent(".mutantkit-reflink-probe")
            let destination = directory.appendingPathComponent(".mutantkit-reflink-probe-clone")
            try? fileManager.removeItem(at: source)
            try? fileManager.removeItem(at: destination)
            defer {
                try? fileManager.removeItem(at: source)
                try? fileManager.removeItem(at: destination)
            }
            // A file with data: cloning an empty file proves nothing about the volume.
            guard fileManager.createFile(atPath: source.path, contents: Data(repeating: 0x5A, count: 8192)) else { return false }
            return cloneFile(source.path, to: destination.path, mode: 0o600) == 0
        #else
            return WorkspaceManager.probeAPFSCloneSupport(at: directory, fileManager: fileManager)
        #endif
    }

    /// Clones the tree at `source` to `destination`, which must not exist. `false` on any failure, leaving whatever
    /// was created below `destination` for the caller to remove.
    public static func clone(_ source: URL, to destination: URL) -> Bool {
        #if os(Linux)
            return cloneEntry(source.path, to: destination.path)
        #else
            return WorkspaceManager.clone(source, to: destination)
        #endif
    }

    /// Removes what a failed `clone` left at `destination`: a directory already finished read-only would make a plain
    /// removal fail silently.
    public static func removeFailedClone(at destination: URL) {
        SchemataWorkspaceLock.unlockWithoutRecord(destination)
        try? FileManager.default.removeItem(at: destination)
    }

    #if os(Linux)
        /// Creates `destination` (exclusively) as a reflink of the regular file `source`; 0 or an errno.
        private static func cloneFile(_ source: String, to destination: String, mode: mode_t) -> Int32 {
            let src = open(source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard src >= 0 else { return errno }
            defer { close(src) }
            let dst = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard dst >= 0 else { return errno }
            defer { close(dst) }
            var info = stat()
            guard fstat(src, &info) == 0 else { return errno }
            // An empty file has no blocks to share (and some filesystems refuse to clone zero bytes).
            if info.st_size > 0 {
                let rc = mutantkit_ficlone(dst, src)
                if rc != 0 { return rc }
            }
            return fchmod(dst, mode & 0o7777) == 0 ? 0 : errno
        }

        /// A clone with wrong timestamps is not a faithful clone (build tools compare them), so a failure here fails it.
        private static func stampTimes(_ path: String, from info: stat) -> Bool {
            let times = [info.st_atim, info.st_mtim]
            return utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW) == 0
        }

        private static func cloneEntry(_ source: String, to destination: String) -> Bool {
            var info = stat()
            guard lstat(source, &info) == 0 else { return false }
            switch info.st_mode & mode_t(S_IFMT) {
            case mode_t(S_IFREG):
                guard cloneFile(source, to: destination, mode: info.st_mode) == 0 else { return false }
                return stampTimes(destination, from: info)
            case mode_t(S_IFLNK):
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let length = readlink(source, &buffer, buffer.count - 1)
                guard length >= 0 else { return false }
                buffer[length] = 0
                guard symlink(buffer, destination) == 0 else { return false }
                return stampTimes(destination, from: info)
            case mode_t(S_IFDIR):
                // Owner-writable while the children go in; the recorded mode is put back afterwards.
                guard mkdir(destination, 0o700) == 0 else { return false }
                // Sorted: which entry fails first, and so what a failed clone leaves behind, must not depend on the volume.
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: source).sorted() else { return false }
                for name in names where !cloneEntry(source + "/" + name, to: destination + "/" + name) { return false }
                guard chmod(destination, info.st_mode & 0o7777) == 0 else { return false }
                return stampTimes(destination, from: info)
            default:
                // A socket, FIFO or device is never part of a built workspace: refuse rather than approximate.
                return false
            }
        }
    #endif
}
