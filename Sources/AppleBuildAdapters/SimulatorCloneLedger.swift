import Foundation

/// One simulator clone this tool decided to create, written down *before* `simctl clone`
/// runs. `name` is unique per clone (it embeds the owning session's id), so it identifies
/// the clone even when its UDID never reached us (cancellation, truncated stdout, a crash).
struct SimulatorCloneRecord: Codable, Equatable, Sendable {
    let name: String
    let sourceUDID: String
    /// Filled once the UDID is verified against `simctl list`; `nil` while only the
    /// intent is known.
    var udid: String?
    /// When the intent was recorded: an unbound record whose device has not shown up is
    /// only retired after a grace period (the service may still be finishing the clone).
    let createdAt: Date
}

enum SimulatorCloneLedgerError: Error, CustomStringConvertible {
    case cannotOpen(path: String, detail: String)
    case cannotPersist(path: String, detail: String)
    case unreadable(path: String, detail: String)

    var description: String {
        switch self {
        case let .cannotOpen(path, detail): "cannot open clone ledger \(path): \(detail)"
        case let .cannotPersist(path, detail): "cannot write clone ledger \(path): \(detail)"
        case let .unreadable(path, detail): "clone ledger \(path) is unreadable: \(detail)"
        }
    }
}

/// Durable, per-session record of the simulator clones this tool created.
///
/// One session = one `<id>.lock` file the owning process holds an exclusive `flock` on for
/// as long as it lives, plus one `<id>.json` with its clone records. The kernel drops the
/// lock when the process dies, however it dies, so "lock acquirable" is proof the owner is
/// gone — no PID, no PID reuse. Recovery adopts such a session (`claimAbandoned`) and may
/// delete exactly the clones it records; a device that appears in no record is never ours.
/// Records are written atomically (a crash or `SIGKILL` cannot tear one); they are not
/// `fsync`ed, so a kernel panic or power loss right after `simctl clone` can lose one.
final class SimulatorCloneLedger: @unchecked Sendable {
    let directory: URL
    let sessionID: String
    private var fd: Int32
    private var records: [SimulatorCloneRecord]
    private var sequence = 0
    private let state = NSLock()

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MutantKit/simulator-clones", isDirectory: true)
    }

    private init(directory: URL, sessionID: String, fd: Int32, records: [SimulatorCloneRecord]) {
        self.directory = directory
        self.sessionID = sessionID
        self.fd = fd
        self.records = records
    }

    deinit {
        close()
    }

    private var lockURL: URL { Self.lockURL(directory, sessionID) }
    private var recordsURL: URL { Self.recordsURL(directory, sessionID) }
    private static func lockURL(_ dir: URL, _ id: String) -> URL { dir.appendingPathComponent("\(id).lock") }
    private static func recordsURL(_ dir: URL, _ id: String) -> URL { dir.appendingPathComponent("\(id).json") }

    /// Starts a new session owned by this process.
    static func open(directory: URL) throws -> SimulatorCloneLedger {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A recovering process may lock and sweep a lock file it finds before we do; the
        // inode check detects that, and a fresh id (a path nobody holds) is tried.
        for _ in 0 ..< 5 {
            let id = UUID().uuidString.lowercased()
            if let fd = try lockedDescriptor(lockURL(directory, id), create: true) {
                return SimulatorCloneLedger(directory: directory, sessionID: id, fd: fd, records: [])
            }
        }
        throw SimulatorCloneLedgerError.cannotOpen(path: directory.path, detail: "lock file kept disappearing")
    }

    /// Every session in `directory` whose owner is gone (its lock is acquirable), adopted
    /// by this process. Sessions whose owner is alive are skipped; unreadable ones are
    /// returned as failures and left on disk untouched (ownership cannot be proven).
    static func claimAbandoned(
        in directory: URL
    ) -> (claimed: [SimulatorCloneLedger], failures: [String]) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var claimed: [SimulatorCloneLedger] = []
        var failures: [String] = []
        for lock in files where lock.pathExtension == "lock" {
            let id = lock.deletingPathExtension().lastPathComponent
            let fd: Int32
            do {
                guard let held = try lockedDescriptor(lock, create: false) else { continue }
                fd = held
            } catch {
                failures.append("\(error)")
                continue
            }
            do {
                let records = try readRecords(recordsURL(directory, id))
                claimed.append(SimulatorCloneLedger(directory: directory, sessionID: id, fd: fd, records: records))
            } catch {
                Darwin.close(fd)
                failures.append("\(error)")
            }
        }
        return (claimed, failures)
    }

    /// Opens and exclusively locks `url`. `nil` = held by a live owner, or (when the file is
    /// swept between open and lock) gone.
    private static func lockedDescriptor(_ url: URL, create: Bool) throws -> Int32? {
        // O_CLOEXEC: spawned simctl children must not inherit the descriptor, or they
        // would keep the lock alive after this process dies.
        let flags = O_RDWR | O_CLOEXEC | (create ? O_CREAT : 0)
        let fd = url.path.withCString { Darwin.open($0, flags, S_IRUSR | S_IWUSR) }
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw SimulatorCloneLedgerError.cannotOpen(path: url.path, detail: String(cString: strerror(errno)))
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(fd)
            if code == EWOULDBLOCK { return nil }
            throw SimulatorCloneLedgerError.cannotOpen(path: url.path, detail: String(cString: strerror(code)))
        }
        var opened = stat()
        var onDisk = stat()
        guard fstat(fd, &opened) == 0, stat(url.path, &onDisk) == 0, opened.st_ino == onDisk.st_ino else {
            Darwin.close(fd) // the file was swept after we opened it
            return nil
        }
        return fd
    }

    private static func readRecords(_ url: URL) throws -> [SimulatorCloneRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return try JSONDecoder().decode([SimulatorCloneRecord].self, from: Data(contentsOf: url))
        } catch {
            throw SimulatorCloneLedgerError.unreadable(path: url.path, detail: "\(error)")
        }
    }

    // MARK: - Records

    var all: [SimulatorCloneRecord] {
        state.lock()
        defer { state.unlock() }
        return records
    }

    func owns(udid: String) -> Bool {
        all.contains { $0.udid == udid }
    }

    /// The unique device name for the next clone of this session.
    func nextName(prefix: String, label: String) -> String {
        state.lock()
        defer { state.unlock() }
        sequence += 1
        return "\(prefix)\(sessionID.prefix(8))-\(sequence)-\(label)"
    }

    /// Persists the intent to create `name` — must complete before `simctl clone` runs.
    func register(name: String, sourceUDID: String) throws {
        try mutate { $0.append(SimulatorCloneRecord(name: name, sourceUDID: sourceUDID, udid: nil, createdAt: Date())) }
    }

    func bind(name: String, udid: String) throws {
        try mutate { records in
            if let index = records.firstIndex(where: { $0.name == name }) { records[index].udid = udid }
        }
    }

    func remove(name: String) throws {
        try mutate { $0.removeAll { $0.name == name } }
    }

    private func mutate(_ change: (inout [SimulatorCloneRecord]) -> Void) throws {
        state.lock()
        defer { state.unlock() }
        var next = records
        change(&next)
        if next.isEmpty {
            do {
                if FileManager.default.fileExists(atPath: recordsURL.path) {
                    try FileManager.default.removeItem(at: recordsURL)
                }
            } catch {
                throw SimulatorCloneLedgerError.cannotPersist(path: recordsURL.path, detail: "\(error)")
            }
        } else {
            do {
                try JSONEncoder().encode(next).write(to: recordsURL, options: .atomic)
            } catch {
                throw SimulatorCloneLedgerError.cannotPersist(path: recordsURL.path, detail: "\(error)")
            }
        }
        records = next
    }

    /// Closing drops the lock. A session with no records is deleted first (while still
    /// locked, so nobody else can adopt it); one with records stays for recovery.
    private func close() {
        state.lock()
        defer { state.unlock() }
        guard fd >= 0 else { return }
        if records.isEmpty {
            try? FileManager.default.removeItem(at: recordsURL)
            try? FileManager.default.removeItem(at: lockURL)
        }
        Darwin.close(fd)
        fd = -1
    }
}
