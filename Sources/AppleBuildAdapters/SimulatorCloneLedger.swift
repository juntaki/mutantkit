import Foundation
#if !canImport(Darwin)
    import Glibc
#endif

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
/// Records are written atomically (a crash or `SIGKILL` cannot tear one) and made durable
/// (file, then directory, flushed) before a mutation returns, so a kernel panic or power
/// loss right after `simctl clone` cannot lose the record. The lock descriptor is closed in
/// the child of any `fork` (see `ForkSafeDescriptors`), so a child never keeps a released
/// session looking alive.
final class SimulatorCloneLedger: @unchecked Sendable {
    let directory: URL
    let sessionID: String
    private var fd: Int32
    private var records: [SimulatorCloneRecord]
    private var sequence = 0
    private let state = NSLock()
    private let sync: DurabilitySync

    /// Flushes one open descriptor (a records file, then its directory) to stable storage.
    typealias DurabilitySync = @Sendable (Int32) throws -> Void

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MutantKit/simulator-clones", isDirectory: true)
    }

    private init(directory: URL, sessionID: String, fd: Int32, records: [SimulatorCloneRecord], sync: @escaping DurabilitySync) {
        self.sync = sync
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
    static func open(directory: URL, sync: @escaping DurabilitySync = SimulatorCloneLedger.flushToDisk) throws -> SimulatorCloneLedger {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A recovering process may lock and sweep a lock file it finds before we do; the
        // inode check detects that, and a fresh id (a path nobody holds) is tried.
        for _ in 0 ..< 5 {
            let id = UUID().uuidString.lowercased()
            if let fd = try lockedDescriptor(lockURL(directory, id), create: true) {
                return SimulatorCloneLedger(directory: directory, sessionID: id, fd: fd, records: [], sync: sync)
            }
        }
        throw SimulatorCloneLedgerError.cannotOpen(path: directory.path, detail: "lock file kept disappearing")
    }

    /// Every session in `directory` whose owner is gone (its lock is acquirable), adopted
    /// by this process. Sessions whose owner is alive are skipped; unreadable ones are
    /// returned as failures and left on disk untouched (ownership cannot be proven).
    static func claimAbandoned(
        in directory: URL,
        sync: @escaping DurabilitySync = SimulatorCloneLedger.flushToDisk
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
                claimed.append(SimulatorCloneLedger(directory: directory, sessionID: id, fd: fd, records: records, sync: sync))
            } catch {
                ForkSafeDescriptors.unregister(fd)
                Libc.close(fd)
                failures.append("\(error)")
            }
        }
        return (claimed, failures)
    }

    /// The clone names recorded by every session in `directory`, live or abandoned, read
    /// without locking. Throws if any record file is unreadable: ownership of what it holds
    /// cannot then be ruled out.
    static func recordedNames(in directory: URL) throws -> Set<String> {
        // Only a missing directory means "no sessions"; any other failure is not an empty ledger.
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            files = []
        }
        var names: Set<String> = []
        for file in files where file.pathExtension == "json" {
            names.formUnion(try readRecords(file).map(\.name))
        }
        return names
    }

    /// Opens and exclusively locks `url`. `nil` = held by a live owner, or (when the file is
    /// swept between open and lock) gone.
    fileprivate static func lockedDescriptor(_ url: URL, create: Bool) throws -> Int32? {
        // O_CLOEXEC: spawned simctl children must not inherit the descriptor, or they
        // would keep the lock alive after this process dies.
        let flags = O_RDWR | O_CLOEXEC | (create ? O_CREAT : 0)
        let fd = url.path.withCString { Libc.open($0, flags, S_IRUSR | S_IWUSR) }
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw SimulatorCloneLedgerError.cannotOpen(path: url.path, detail: String(cString: strerror(errno)))
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Libc.close(fd)
            if code == EWOULDBLOCK { return nil }
            throw SimulatorCloneLedgerError.cannotOpen(path: url.path, detail: String(cString: strerror(code)))
        }
        var opened = stat()
        var onDisk = stat()
        guard fstat(fd, &opened) == 0, stat(url.path, &onDisk) == 0, opened.st_ino == onDisk.st_ino else {
            Libc.close(fd) // the file was swept after we opened it
            return nil
        }
        ForkSafeDescriptors.register(fd)
        return fd
    }

    private static func readRecords(_ url: URL) throws -> [SimulatorCloneRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return try JSONDecoder().decode([SimulatorCloneRecord].self, from: Data(contentsOf: url))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return [] // the session closed (and removed its file) between the check and the read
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
                try writeDurably(JSONEncoder().encode(next))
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
        ForkSafeDescriptors.unregister(fd)
        Libc.close(fd)
        fd = -1
    }

    // MARK: - Durability

    /// Temp file → flush → rename → flush the directory: after this returns the record
    /// survives power loss, and a reader never sees a torn file. If only the final directory
    /// flush fails the call throws although the renamed file is already in place (disk is
    /// ahead of memory); the extra record is retired by recovery like any other.
    private func writeDurably(_ data: Data) throws {
        let temporary = recordsURL.appendingPathExtension("tmp")
        let file = temporary.path.withCString { Libc.open($0, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, S_IRUSR | S_IWUSR) }
        guard file >= 0 else { throw Self.posix("open", temporary.path) }
        var published = false
        defer {
            Libc.close(file)
            if !published { unlink(temporary.path) }
        }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Libc.write(file, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Self.posix("write", temporary.path)
                }
                offset += written
            }
        }
        try sync(file)
        guard rename(temporary.path, recordsURL.path) == 0 else { throw Self.posix("rename", temporary.path) }
        published = true
        let folder = directory.path.withCString { Libc.open($0, O_RDONLY | O_CLOEXEC) }
        guard folder >= 0 else { throw Self.posix("open", directory.path) }
        defer { Libc.close(folder) }
        try sync(folder)
    }

    private static func posix(_ operation: String, _ path: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
            NSLocalizedDescriptionKey: "\(operation) \(path): \(String(cString: strerror(errno)))"
        ])
    }

    /// `F_FULLFSYNC` where the filesystem has it (plain `fsync` on macOS only reaches the
    /// drive's cache), `fsync` otherwise.
    static let flushToDisk: DurabilitySync = { descriptor in
        #if canImport(Darwin)
            if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        #endif
        guard fsync(descriptor) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "fsync: \(String(cString: strerror(errno)))"
            ])
        }
    }
}

/// An exclusive `flock` serializing legacy clone cleanups across processes. Not a `.lock`
/// file: recovery treats every `.lock` in the ledger directory as a session.
final class SimulatorCleanupGuard: @unchecked Sendable {
    private var fd: Int32

    /// `nil` = another process holds it.
    static func acquire(in directory: URL) throws -> SimulatorCleanupGuard? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let fd = try SimulatorCloneLedger.lockedDescriptor(
            directory.appendingPathComponent("legacy-cleanup.guard"), create: true
        ) else { return nil }
        return SimulatorCleanupGuard(fd: fd)
    }

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        ForkSafeDescriptors.unregister(fd)
        Libc.close(fd)
    }
}

/// Lock descriptors a `fork` must not leave open in the child. `O_CLOEXEC` covers
/// `exec`/`posix_spawn`; a plain `fork` copies the descriptor, and since a `flock` lives
/// as long as any copy of its open file description, the child would keep a released
/// session looking alive until it exits. The atfork child handler closes every registered
/// descriptor in the child only (the parent's copy, and so its lock, is untouched).
///
/// Slots are plain `Int32`s in a never-freed buffer: the handler runs in a possibly
/// multithreaded child and may take no lock and allocate nothing. A descriptor is cleared
/// from its slot before the parent closes it, so the handler never closes a recycled
/// descriptor number; a fork racing that instant leaves one stale copy in the child
/// until it execs or exits. The same holds for a fork between a successful `flock` and its
/// registration, and a child that keeps running Swift code (no exec) has ledger objects whose
/// descriptor numbers the handler already closed: such a child must not use them.
enum ForkSafeDescriptors {
    private static let capacity = 1024
    private static let mutation = NSLock()
    fileprivate nonisolated(unsafe) static var slots: UnsafeMutablePointer<Int32>?

    private static let installed: Bool = {
        let buffer = UnsafeMutablePointer<Int32>.allocate(capacity: capacity)
        buffer.initialize(repeating: -1, count: capacity)
        slots = buffer // published before the handler can run
        pthread_atfork(nil, nil) {
            guard let slots = ForkSafeDescriptors.slots else { return }
            for index in 0 ..< ForkSafeDescriptors.capacity where slots[index] >= 0 {
                Libc.close(slots[index])
            }
        }
        return true
    }()

    static func register(_ fd: Int32) {
        guard installed else { return }
        mutation.lock()
        defer { mutation.unlock() }
        guard let slots, let free = (0 ..< capacity).first(where: { slots[$0] < 0 }) else { return } // full: CLOEXEC only
        slots[free] = fd
    }

    static func unregister(_ fd: Int32) {
        mutation.lock()
        defer { mutation.unlock() }
        guard let slots, let index = (0 ..< capacity).first(where: { slots[$0] == fd }) else { return }
        slots[index] = -1
    }
}

/// The libc calls this file makes module-qualified (the enclosing types have members of the
/// same names); one place picks the platform's module.
private enum Libc {
    static func open(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 {
        #if canImport(Darwin)
            Darwin.open(path, flags, mode)
        #else
            Glibc.open(path, flags, mode)
        #endif
    }

    static func open(_ path: UnsafePointer<CChar>, _ flags: Int32) -> Int32 {
        #if canImport(Darwin)
            Darwin.open(path, flags)
        #else
            Glibc.open(path, flags)
        #endif
    }

    @discardableResult
    static func close(_ descriptor: Int32) -> Int32 {
        #if canImport(Darwin)
            Darwin.close(descriptor)
        #else
            Glibc.close(descriptor)
        #endif
    }

    static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
            Darwin.write(descriptor, buffer, count)
        #else
            Glibc.write(descriptor, buffer, count)
        #endif
    }
}
