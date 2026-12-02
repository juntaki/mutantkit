#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The few libc entry points that MutationExecution calls module-qualified (because the
/// caller's own type has a member of the same name). One place picks the platform's
/// module, so every call site stays identical on macOS and Linux.
enum PlatformLibc {
    static func open(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        #if canImport(Darwin)
            Darwin.open(path, flags)
        #else
            Glibc.open(path, flags)
        #endif
    }

    static func open(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 {
        #if canImport(Darwin)
            Darwin.open(path, flags, mode)
        #else
            Glibc.open(path, flags, mode)
        #endif
    }

    @discardableResult
    static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
            Darwin.close(fd)
        #else
            Glibc.close(fd)
        #endif
    }

    static func pwrite(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ offset: off_t) -> Int {
        #if canImport(Darwin)
            Darwin.pwrite(fd, buffer, count, offset)
        #else
            Glibc.pwrite(fd, buffer, count, offset)
        #endif
    }

    static func waitpid(_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>, _ options: Int32) -> pid_t {
        #if canImport(Darwin)
            Darwin.waitpid(pid, status, options)
        #else
            Glibc.waitpid(pid, status, options)
        #endif
    }
}
