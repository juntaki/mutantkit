#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif
import Foundation
@testable import MutationExecution
import Testing

/// Failure injection for the checked supervision primitives: launch setup,
/// exit observation, bounded drain and process-table sampling. Each primitive
/// reports its failure; none turns it into success, an empty result or a
/// fabricated exit.
@Suite("ProcessSupervisor: checked primitives", .subprocessExclusive)
struct ProcessSupervisorCheckedPrimitivesTests {
    private static func scratchDirectory() throws -> URL {
        let url = TestTemp.root.appendingPathComponent("mk-checked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - Launch

    #if os(Linux)
        /// Linux spawns through `clone3` into the attempt's cgroup; the posix_spawn setup steps do not exist there.
        static let setupOperations = ["pipe(stdout)", "pipe(stderr)", "fcntl(F_SETFD,stdout.read)", "fcntl(F_SETFD,stderr.write)"]
        static let setupFaultForRun = "fcntl(F_SETFD,stdout.read)"
    #else
        static let setupFaultForRun = "posix_spawn_file_actions_addchdir_np"
        static let setupOperations = [
            "pipe(stdout)", "pipe(stderr)", "fcntl(F_SETFD,stdout.read)", "fcntl(F_SETFD,stderr.write)",
            "posix_spawn_file_actions_init", "posix_spawn_file_actions_adddup2(stdout)",
            "posix_spawn_file_actions_adddup2(stderr)", "posix_spawn_file_actions_addclose(stdout.read)",
            "posix_spawn_file_actions_addclose(stderr.read)", "posix_spawn_file_actions_addchdir_np",
            "posix_spawnattr_init", "posix_spawnattr_setflags", "posix_spawnattr_setpgroup",
            "posix_spawnattr_setsigmask", "posix_spawnattr_setsigdefault"
        ]
    #endif

    @Test("A failing launch-setup step starts no child, reports the operation and errno, and leaks no descriptor",
          arguments: setupOperations)
    func setupFailureStartsNothing(operation: String) throws {
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("ran")
        let seen = Box<[OpenObjectIdentity]>([])

        do {
            _ = try ProcessLaunch.spawn(
                executable: "/usr/bin/touch", arguments: [marker.path], workingDirectory: directory,
                environment: [:], fault: { name, owned in
                    guard name == operation else { return nil }
                    seen.value = owned.compactMap(OpenObjectIdentity.init(descriptor:))
                    return EMFILE
                }
            )
            Issue.record("spawn succeeded despite a failing \(operation)")
        } catch let ProcessSupervisorError.spawnSetupFailed(failed, code) {
            #expect(failed == operation)
            #expect(code == EMFILE)
        }

        usleep(200_000)
        #expect(!FileManager.default.fileExists(atPath: marker.path), "no child may start after a setup failure")
        defer { seen.value.forEach { $0.release() } }
        if operation != "pipe(stdout)" { #expect(!seen.value.isEmpty, "\(operation) must have owned descriptors to check") }
        for identity in seen.value {
            #expect(!identity.isStillOpen(), "\(identity) leaked after \(operation) failed")
        }
    }

    @Test("A failing posix_spawn is spawnFailed and leaks no descriptor")
    func spawnFailureLeaksNothing() throws {
        let seen = Box<[OpenObjectIdentity]>([])
        #expect(throws: ProcessSupervisorError.self) {
            try ProcessLaunch.spawn(
                executable: "/usr/bin/true", arguments: [], workingDirectory: TestTemp.root,
                environment: [:], fault: { name, owned in
                    guard name == "posix_spawn" else { return nil }
                    seen.value = owned.compactMap(OpenObjectIdentity.init(descriptor:))
                    return EAGAIN
                }
            )
        }
        #expect(!seen.value.isEmpty)
        defer { seen.value.forEach { $0.release() } }
        for identity in seen.value { #expect(!identity.isStillOpen(), "\(identity) leaked") }
    }

    @Test("The child runs in the requested working directory and leads its own process group")
    func childRunsInWorkingDirectoryAsGroupLeader() async throws {
        let directory = try Self.scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try await ProcessSupervisor.run(
            executable: "/bin/sh", arguments: ["-c", "pwd -P; ps -o pid=,pgid= -p $$"],
            workingDirectory: directory, timeoutSeconds: 30
        )
        let lines = String(decoding: result.standardOutput, as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(lines.first == String(cString: realpath(directory.path, nil)))
        let ids = (lines.last ?? "").split(separator: " ").compactMap { Int($0) }
        #expect(ids.count == 2 && ids[0] == ids[1], "child must lead its own group: \(lines)")
    }

    @Test("A launch setup failure through run() throws and leaves the run usable")
    func runSurfacesSetupFailure() async throws {
        await #expect(throws: ProcessSupervisorError.self) {
            try await ProcessSupervisor.run(
                executable: "/usr/bin/true", arguments: [], workingDirectory: TestTemp.root,
                environment: [:], timeoutSeconds: 5, lifecycleEventHook: nil,
                launchFault: { name, _ in name == Self.setupFaultForRun ? ENOMEM : nil }
            )
        }
    }

    // MARK: - Exit observation

    private struct WaitStep {
        let rc: pid_t
        let status: Int32
        let errno: Int32
        init(_ rc: pid_t, _ status: Int32, _ errno: Int32) {
            self.rc = rc; self.status = status; self.errno = errno
        }
    }

    private static func fakeWait(_ script: @escaping @Sendable (Int) -> WaitStep) -> ProcessSupervisor.WaitPID {
        let calls = Counter()
        return { _, statusPointer, _ in
            let step = script(calls.next())
            statusPointer.pointee = step.status
            if step.rc < 0 { errno = step.errno }
            return step.rc
        }
    }

    @Test("reap retries EINTR and then reports the observed exit")
    func reapRetriesEINTR() {
        let wait = Self.fakeWait { $0 < 2 ? WaitStep(-1, 0, EINTR) : WaitStep(42, 3 << 8, 0) }
        #expect(ProcessSupervisor.reap(42, waitpid: wait) == .exited(code: 3))
    }

    @Test("reap reports a signalled process as signalled")
    func reapSignalled() {
        #expect(ProcessSupervisor.reap(42, waitpid: Self.fakeWait { _ in WaitStep(42, SIGKILL, 0) }) == .signaled(signal: SIGKILL))
    }

    @Test("ECHILD is unavailable, never a successful exit 0")
    func reapECHILDIsUnavailable() {
        let observation = ProcessSupervisor.reap(42, waitpid: Self.fakeWait { _ in WaitStep(-1, 0, ECHILD) })
        guard case .unavailable = observation else { Issue.record("got \(observation)"); return }
        #expect(observation.shellExitCode == nil)
    }

    @Test("A waitpid that reaps a different pid is unavailable")
    func reapWrongPidIsUnavailable() {
        let observation = ProcessSupervisor.reap(42, waitpid: Self.fakeWait { _ in WaitStep(7, 0, 0) })
        guard case .unavailable = observation else { Issue.record("got \(observation)"); return }
    }

    @Test("A failed reap through run() is an unverified result with no exit code, not exit 0")
    func failedReapIsNotSuccess() async throws {
        let pidBox = Box<pid_t>(0)
        let result = try await ProcessSupervisor.run(
            executable: "/usr/bin/true", arguments: [], workingDirectory: TestTemp.root,
            environment: [:], timeoutSeconds: 30,
            lifecycleEventHook: { if case let .groupSignal(pid, _) = $0 { pidBox.value = pid } },
            waitpid: { _, _, _ in errno = ECHILD; return -1 }
        )
        defer { if pidBox.value > 0 { var status: Int32 = 0; waitpid(pidBox.value, &status, 0) } }

        #expect(!result.exitStatusAvailable)
        #expect(!result.succeeded)
        #expect(result.exitCode == -1)
        #expect(!result.cleanupVerified)
        #expect(result.cleanupDiagnosis?.contains("exit status") == true)
    }

    @Test("A normal run still reports its real exit code")
    func normalExitStillReported() async throws {
        let result = try await ProcessSupervisor.run(
            executable: "/bin/sh", arguments: ["-c", "exit 7"], workingDirectory: TestTemp.root,
            timeoutSeconds: 30
        )
        #expect(result.exitStatusAvailable && result.exitCode == 7 && !result.succeeded)
    }

    // MARK: - Drain

    private static func makePipe() -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        precondition(pipe(&fds) == 0)
        return (fds[0], fds[1])
    }

    @Test("A held-open writer cannot keep the reader, descriptor or buffer alive once the drain is stopped")
    func heldOpenWriterIsReleasedByStop() throws {
        let ends = Self.makePipe()
        defer { close(ends.write) }
        let group = DispatchGroup()
        let readerIdentity = try #require(OpenObjectIdentity(descriptor: ends.read))
        defer { readerIdentity.release() }
        let drain = PipeDrain(fd: ends.read, group: group)
        _ = write(ends.write, "partial", 7)
        let readDeadline = Date().addingTimeInterval(120)
        while drain.value.count < 7, Date() < readDeadline { usleep(1000) }

        #expect(group.wait(timeout: .now() + 0.2) == .timedOut, "writer still open: reader keeps going until told to stop")
        drain.stop()
        #expect(group.wait(timeout: .now() + 60) == .success, "reader must exit and close its fd once stopped")
        #expect(String(decoding: drain.value, as: UTF8.self) == "partial")
        #expect(!drain.reachedEOF, "a stop is not EOF")
        #expect(!readerIdentity.isStillOpen(), "the reader must have closed its own descriptor")
    }

    @Test("An unbounded producer is capped and flagged truncated")
    func unboundedProducerIsBounded() {
        let ends = Self.makePipe()
        let group = DispatchGroup()
        let drain = PipeDrain(fd: ends.read, maxBytes: 10000, group: group)
        let chunk = [UInt8](repeating: 0x41, count: 4096)
        for _ in 0 ..< 64 { _ = write(ends.write, chunk, chunk.count) }
        close(ends.write)

        #expect(group.wait(timeout: .now() + 60) == .success)
        #expect(drain.value.count == 10000)
        #expect(drain.truncated)
        #expect(drain.reachedEOF, "EOF was reached; completeness must still be false because of truncation")
    }

    @Test("Large output under the cap is complete and untruncated")
    func largeOutputUnderCapIsComplete() {
        let ends = Self.makePipe()
        let group = DispatchGroup()
        let drain = PipeDrain(fd: ends.read, group: group)
        let writer = Thread {
            let chunk = [UInt8](repeating: 0x42, count: 64 * 1024)
            for _ in 0 ..< 32 { _ = write(ends.write, chunk, chunk.count) }
            close(ends.write)
        }
        writer.start()

        #expect(group.wait(timeout: .now() + 120) == .success)
        #expect(drain.value.count == 32 * 64 * 1024)
        #expect(drain.reachedEOF && !drain.truncated)
    }

    @Test("Output beyond the capture ceiling makes the run's output incomplete")
    func truncatedOutputIsIncompleteThroughRun() async throws {
        let result = try await ProcessSupervisor.run(
            executable: "/bin/sh", arguments: ["-c", "yes | head -c 100000"],
            workingDirectory: TestTemp.root, environment: [:], timeoutSeconds: 30,
            lifecycleEventHook: nil, maxCapturedBytes: 1000
        )
        #expect(result.standardOutput.count == 1000)
        #expect(!result.outputComplete)
        #expect(result.exitCode == 0)
    }

    // MARK: - Process table

    #if canImport(Darwin) // the sysctl table reader
        private static let entryStride = MemoryLayout<kinfo_proc>.stride

        /// A fake sysctl: the size call reports `sizedEntries`, the fill call
        /// writes `filledEntries` records (pids 100, 101, ...) and reports `filledBytes`.
        private static func fakeSysctl(
            sizedEntries: Int, filledEntries: Int, filledBytes: Int? = nil, failFill: Bool = false
        ) -> ProcessTree.SysctlCall {
            { _, _, old, length, _, _ in
                guard let old else { length.pointee = sizedEntries * entryStride; return 0 }
                if failFill { errno = ENOMEM; return -1 }
                let records = old.bindMemory(to: kinfo_proc.self, capacity: filledEntries)
                for index in 0 ..< filledEntries {
                    var record = kinfo_proc()
                    record.kp_proc.p_pid = pid_t(100 + index)
                    records[index] = record
                }
                length.pointee = filledBytes ?? filledEntries * entryStride
                return 0
            }
        }

        @Test("A table that shrank between sizing and filling yields only the filled entries")
        func shrunkTableHasNoSyntheticEntries() throws {
            let table = try #require(ProcessTree.readProcessTable(sysctl: Self.fakeSysctl(sizedEntries: 5, filledEntries: 3)))
            #expect(table.map(\.pid) == [100, 101, 102])
        }

        @Test("A table that grew within the headroom is read in full")
        func grownTableWithinHeadroomIsRead() throws {
            let table = try #require(ProcessTree.readProcessTable(sysctl: Self.fakeSysctl(sizedEntries: 3, filledEntries: 6)))
            #expect(table.count == 6)
        }

        @Test("A failed fill, an empty fill or a torn record length is unreadable, never an empty table")
        func unreadableTablesAreNil() {
            #expect(ProcessTree.readProcessTable(sysctl: Self.fakeSysctl(sizedEntries: 3, filledEntries: 3, failFill: true)) == nil)
            #expect(ProcessTree.readProcessTable(sysctl: Self.fakeSysctl(sizedEntries: 3, filledEntries: 0, filledBytes: 0)) == nil)
            let torn = Self.fakeSysctl(sizedEntries: 3, filledEntries: 3, filledBytes: Self.entryStride * 3 - 1)
            #expect(ProcessTree.readProcessTable(sysctl: torn) == nil)
            #expect(ProcessTree.readProcessTable(sysctl: { _, _, _, _, _, _ in -1 }) == nil)
        }

        /// The kernel answers the fill call with `ENOMEM` when the table grew
        /// past the buffer after it was sized; a loaded host forks enough for
        /// that to repeat. Reading again must succeed, never abort a run.
        @Test("A table that outgrew the buffer is sized again and read, within a bounded number of rounds")
        func tableGrowthIsRetried() throws {
            let fills = Counter()
            let flaky: ProcessTree.SysctlCall = { name, nameLength, old, length, new, newLength in
                if old != nil, fills.next() < 2 { errno = ENOMEM; return -1 }
                return Self.fakeSysctl(sizedEntries: 3, filledEntries: 3)(name, nameLength, old, &length.pointee, new, newLength)
            }
            let table = try #require(ProcessTree.readProcessTable(sysctl: flaky))
            #expect(table.count == 3)

            let always: ProcessTree.SysctlCall = { name, nameLength, old, length, new, newLength in
                if old != nil { errno = ENOMEM; return -1 }
                return Self.fakeSysctl(sizedEntries: 3, filledEntries: 3)(name, nameLength, old, &length.pointee, new, newLength)
            }
            #expect(ProcessTree.readProcessTable(sysctl: always) == nil, "a table that never settles stays unreadable")
        }
    #endif

    #if canImport(Darwin) // ancestry sampling only exists on macOS
        @Test("A failed sample is nil, not 'no descendants'")
        func failedSampleIsNotEmpty() {
            #expect(ProcessTree.descendantIdentities(of: getpid(), readTable: { nil }) == nil)
            #expect(ProcessTree.descendantIdentities(of: getpid(), readTable: { [] }) == [])
        }
    #endif

    // Ancestry sampling exists only where there is no cgroup (macOS); on Linux the attempt's cgroup replaces it.
    #if !os(Linux)
        @Test("A missed ancestry sample makes cleanup unverified even when the final check is clean")
        func missedSampleCannotClaimContainment() async throws {
            let calls = Counter()
            let result = try await ProcessSupervisor.run(
                executable: "/bin/sh", arguments: ["-c", "exit 0"], workingDirectory: TestTemp.root,
                environment: [:], timeoutSeconds: 30, lifecycleEventHook: nil,
                processTableReader: { calls.next() < ProcessTree.tableReadAttempts ? nil : ProcessTree.readProcessTable() }
            )
            #expect(result.exitCode == 0 && result.exitStatusAvailable)
            #expect(!result.cleanupVerified)
            #expect(result.cleanupDiagnosis?.contains("process-table sample") == true)
        }
    #endif
}

private final class Counter: @unchecked Sendable {
    private var value = 0
    private let lock = NSLock()
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        defer { value += 1 }
        return value
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Identity of the kernel object behind a descriptor, captured while the
/// descriptor is known to be open. A descriptor *number* is recycled by any
/// parallel suite the moment it is closed, so "number is closed" cannot be
/// asserted race-free. Instead a private duplicate pins the object (so its
/// (device, inode) identity cannot be recycled for an unrelated pipe), and
/// "leaked" means some descriptor other than the pin still refers to it.
private struct OpenObjectIdentity: CustomStringConvertible {
    let device: dev_t
    let inode: ino_t
    let number: Int32
    /// Read or write end: the two ends of a Linux pipe share one inode.
    private let accessMode: Int32
    private let pin: Int32

    /// Every live pin of every identity. The two ends of a Linux pipe share one inode, so one
    /// identity's pin would otherwise read as the other end of its pipe still being open.
    private static let livePins = LockedSet()

    init?(descriptor: Int32) {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_ino != 0 else { return nil }
        let pinned = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        guard pinned >= 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        number = descriptor
        accessMode = fcntl(descriptor, F_GETFL) & O_ACCMODE
        pin = pinned
        Self.livePins.insert(pinned)
    }

    var description: String { "descriptor \(number) (dev \(device) ino \(inode))" }

    /// Releases the pin; call once, after the last `isStillOpen()`.
    func release() {
        Self.livePins.remove(pin)
        close(pin)
    }

    func isStillOpen() -> Bool {
        for candidate in 0 ..< max(getdtablesize(), 256) where !Self.livePins.contains(Int32(candidate)) {
            var info = stat()
            if fstat(candidate, &info) == 0, info.st_dev == device, info.st_ino == inode,
               fcntl(candidate, F_GETFL) & O_ACCMODE == accessMode { return true }
        }
        return false
    }
}

private final class LockedSet: @unchecked Sendable {
    private let lock = NSLock()
    private var members: Set<Int32> = []

    func insert(_ value: Int32) { lock.withLock { _ = members.insert(value) } }
    func remove(_ value: Int32) { lock.withLock { _ = members.remove(value) } }
    func contains(_ value: Int32) -> Bool { lock.withLock { members.contains(value) } }
}
