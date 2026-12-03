#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif
import Foundation
import MutationModel

/// What the writer records in its lock file: who the archive belongs to and when the run
/// began writing it. Retention orders an abandoned archive by this recorded time.
struct EvidenceArchiveWriterRecord: Codable, Equatable {
    let runID: String
    let startedAtMilliseconds: Int64
}

/// The OS-held liveness record of one evidence archive's writer.
///
/// The writer takes an exclusive `flock(2)` on `<archive>/.writer.lock` before it writes its
/// first file and holds it until it seals (or dies: the kernel drops the lock with the
/// process, `kill -9` included). An archive that has a lock file, no manifest and a lock
/// nobody holds is therefore provably abandoned: its run is not running and never sealed.
/// No process id, no timeout and no modification time takes part in that decision.
final class EvidenceArchiveLock: @unchecked Sendable {
    static let fileName = ".writer.lock"

    private var fd: Int32
    private let state = NSLock()

    private init(fd: Int32) { self.fd = fd }

    deinit { release() }

    /// Takes the lock for `directory` (which must exist) and records the writer in it.
    /// `nil` when another writer holds it; throws on any other failure.
    static func acquire(directory: URL, runID: String, now: Date = Date()) throws -> EvidenceArchiveLock? {
        let path = directory.appendingPathComponent(fileName).path
        // O_CLOEXEC: a spawned child must not inherit the descriptor and keep the lock alive.
        let fd = PlatformLibc.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw posixError(path, errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            PlatformLibc.close(fd)
            if code == EWOULDBLOCK { return nil }
            throw posixError(path, code)
        }
        let record = EvidenceArchiveWriterRecord(
            runID: runID, startedAtMilliseconds: Int64((now.timeIntervalSince1970 * 1000).rounded())
        )
        do {
            let data = try JSONEncoder().encode(record)
            guard ftruncate(fd, 0) == 0,
                  data.withUnsafeBytes({ PlatformLibc.pwrite(fd, $0.baseAddress, $0.count, 0) }) == data.count
            else { throw posixError(path, errno) }
        } catch {
            PlatformLibc.close(fd)
            throw error
        }
        return EvidenceArchiveLock(fd: fd)
    }

    /// Drops the lock; the record stays so a later reader can tell a released lock from none.
    func release() {
        state.lock()
        defer { state.unlock() }
        guard fd >= 0 else { return }
        PlatformLibc.close(fd)
        fd = -1
    }

    /// The recorded start time of an archive that is provably abandoned: it has a lock file
    /// that decodes and names `runID`, no manifest, and no process holds the lock.
    /// `nil` for everything else (sealed, running, never locked, unreadable record).
    static func abandonedStart(of directory: URL, runID: String) -> Int64? {
        withAbandonedLock(of: directory, runID: runID) { $0 }
    }

    /// Removes `directory` while holding its writer lock, so a writer cannot appear
    /// mid-removal. Returns false, removing nothing, unless the archive is still abandoned.
    static func removeIfAbandoned(_ directory: URL, runID: String) throws -> Bool {
        var failure: Error?
        let removed = withAbandonedLock(of: directory, runID: runID) { _ in
            // The lock file goes last: a partial removal leaves it behind, so the rest stays provably abandoned.
            do {
                let fileManager = FileManager.default
                for name in try fileManager.contentsOfDirectory(atPath: directory.path) where name != fileName {
                    try fileManager.removeItem(at: directory.appendingPathComponent(name))
                }
                try fileManager.removeItem(at: directory)
            } catch { failure = error }
            return true
        }
        if let failure { throw failure }
        return removed ?? false
    }

    private static func withAbandonedLock<T>(of directory: URL, runID: String, _ body: (Int64) -> T) -> T? {
        let lockPath = directory.appendingPathComponent(fileName).path
        let manifest = directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName).path
        let fd = PlatformLibc.open(lockPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { PlatformLibc.close(fd) }
        // Taking it exclusively proves no writer holds it, and keeps one from starting until `body` is done.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
        guard !FileManager.default.fileExists(atPath: manifest),
              let data = try? Data(contentsOf: URL(fileURLWithPath: lockPath)),
              let record = try? JSONDecoder().decode(EvidenceArchiveWriterRecord.self, from: data),
              record.runID == runID
        else { return nil }
        return body(record.startedAtMilliseconds)
    }

    private static func posixError(_ path: String, _ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "\(path): \(String(cString: strerror(code)))"
        ])
    }
}
