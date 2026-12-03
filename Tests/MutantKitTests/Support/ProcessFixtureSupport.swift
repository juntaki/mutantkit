#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif
import Foundation

/// Helpers the subprocess test fixtures share.
enum ProcessFixtureSupport {
    /// A `Pipe` whose descriptors are close-on-exec.
    ///
    /// `pipe(2)` does not set `FD_CLOEXEC`, so an unrelated `posix_spawn` /
    /// `Process.run()` racing on another thread can inherit the write end and
    /// hold it open long after the intended child exited, blocking
    /// `readDataToEndOfFile()` forever (the bug class already fixed in
    /// `ProcessSupervisor` and `ToolRunner`; seen in CI inside
    /// `ProcessSupervisorResidueTests.survivingProcesses(referencing:)`).
    /// It is safe for the intended child's stdout/stderr: `dup2` always clears
    /// close-on-exec on the new descriptor, so `Process.run()`'s wiring into
    /// the child's fds 1/2 is unaffected.
    static func cloexecPipe() -> Pipe {
        let pipe = Pipe()
        for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] {
            let flags = fcntl(handle.fileDescriptor, F_GETFD)
            _ = fcntl(handle.fileDescriptor, F_SETFD, flags | FD_CLOEXEC)
        }
        return pipe
    }

    /// `value` as a double-quoted Python string literal, for splicing a path or
    /// marker into a `python3 -c` script.
    static func pythonLiteral(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.unicodeScalars.append(scalar)
            }
        }
        return "\"\(escaped)\""
    }
}
