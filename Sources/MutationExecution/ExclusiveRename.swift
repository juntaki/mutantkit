#if canImport(Darwin)
    import Darwin
#else
    import Glibc
    import MutantKitPlatformC
#endif

/// The kernel's no-overwrite rename: it fails with `EEXIST` rather than replacing an
/// occupied destination, atomically. There is deliberately no fallback to a
/// check-then-rename when the platform or filesystem lacks it: that would reopen the
/// race this call exists to close, so an unsupported rename is reported as such.
enum ExclusiveRename {
    /// Renames `source` to `destination` only if `destination` does not exist. Returns 0
    /// on success, otherwise the `errno` the kernel reported.
    typealias Call = @Sendable (_ source: String, _ destination: String) -> Int32

    static let live: Call = { source, destination in
        #if canImport(Darwin)
            return renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        #else
            return mutantkit_rename_noreplace(source, destination)
        #endif
    }

    /// The errors that mean "this kernel or filesystem cannot do a no-overwrite rename"
    /// (`ENOSYS`: kernel without `renameat2`; `EINVAL`/`ENOTSUP`: filesystem without the
    /// flag), as opposed to a failure of this particular rename.
    static func isUnsupported(_ code: Int32) -> Bool {
        code == ENOSYS || code == EINVAL || code == ENOTSUP || code == EOPNOTSUPP
    }
}
