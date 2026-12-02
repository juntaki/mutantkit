#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif
import Foundation

/// Readiness handshakes for fixtures that start a real process and must know
/// a fact about it (it wrote its pid, it holds a descriptor) before the test
/// proceeds.
///
/// A fixed wall-clock budget ("the file must appear within 10 s") measures
/// host load, not the fact: a loaded host starves the fixture's child for
/// longer than any chosen constant, and the test fails with a setup error
/// that says nothing about the code under test. The wait here ends on one of
/// exactly two facts instead:
/// - the handshake file exists (the producer reached its handshake), or
/// - the producer is provably gone (`producerAlive()` is false), so the file
///   can never appear and waiting longer cannot help.
/// There is no time bound; a producer that is alive but never writes is
/// bounded by the producer's own lifetime (the supervisor's `timeoutSeconds`,
/// the fixture's `sleep`), not by a guess in the waiter.
struct ReadinessHandshakeFailure: Error, CustomStringConvertible {
    let description: String
}

enum ReadinessHandshake {
    /// Waits for `path` to exist and reads the pid in it. `producerAlive` is
    /// consulted only while the file is absent; it is re-checked once more
    /// after returning false so a write that landed just before the
    /// producer's exit is not misreported as a failure.
    static func waitForPID(at path: String, producerAlive: () -> Bool) throws -> pid_t {
        try waitForFile(at: path, producerAlive: producerAlive)
        return try readPID(at: path)
    }

    /// Existence-only variant, for marker files whose content is irrelevant.
    static func waitForFile(at path: String, producerAlive: () -> Bool) throws {
        while !FileManager.default.fileExists(atPath: path) {
            if !producerAlive(), !FileManager.default.fileExists(atPath: path) {
                throw ReadinessHandshakeFailure(description: "\(path) never appeared: its producer is gone")
            }
            usleep(1000)
        }
    }

    /// Reads a pid file whose existence is guaranteed by construction (the
    /// producer wrote it before an event the caller has already observed,
    /// e.g. the producer's own exit). No waiting: absence is a failure.
    static func readPID(at path: String) throws -> pid_t {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = pid_t(contents.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            throw ReadinessHandshakeFailure(description: "\(path) has no readable pid")
        }
        return pid
    }
}

/// Set when a supervised launch's `Task` has finished, so a waiter can tell
/// "producer still starting" from "producer gone".
final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }
    func markDone() { lock.lock(); done = true; lock.unlock() }

    /// Runs `operation` as a task that marks the flag when it ends, however it ends.
    static func task<T: Sendable>(
        _ flag: CompletionFlag, operation: @escaping @Sendable () async throws -> T
    ) -> Task<T, Error> {
        Task {
            defer { flag.markDone() }
            return try await operation()
        }
    }
}
