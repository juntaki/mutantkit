#if os(Linux)
    import Foundation
    import Glibc
    import MutantKitPlatformC
    import MutationModel

    /// Where Linux supervision gets its containment: a cgroup v2 subtree this process may write to.
    ///
    /// Every supervised attempt is born into a cgroup of its own (`clone3(CLONE_INTO_CGROUP)`), so none of its
    /// descendants can exist outside it however they detach (`setsid`, double fork, reparenting, scrubbing their
    /// environment). "Nothing of this attempt is running" is the kernel's own `populated 0` in `cgroup.events`,
    /// and stopping everything is one write to `cgroup.kill`; neither depends on watching processes fork or on
    /// reading a process table. There is no weaker fallback: without a writable cgroup v2 subtree supervision
    /// refuses to start (`ProcessSupervisorError.linuxContainmentUnavailable`) and nothing runs unsupervised.
    enum CgroupHost {
        static let remedy = """
        run mutantkit inside a delegated cgroup v2 subtree, for example \
        `systemd-run --user --scope -p Delegate=yes mutantkit run ...`, or in a container whose cgroup namespace is writable \
        (docker run --cgroupns=private with a writable /sys/fs/cgroup)
        """

        /// The cgroup v2 path named by `/proc/self/cgroup` contents (`0::/some/path`); `nil` when this process is not
        /// in the unified hierarchy.
        static func ownCgroupPath(procSelfCgroup contents: String) -> String? {
            for line in contents.split(separator: "\n") where line.hasPrefix("0::") {
                var path = String(line.dropFirst(3))
                if path.hasSuffix(" (deleted)") { path.removeLast(" (deleted)".count) }
                return path
            }
            return nil
        }

        /// The directory (an open descriptor) of this process's own cgroup, proven usable once: it is cgroup v2, a
        /// child can be created in it, a process can be started into it (`clone3` with `CLONE_INTO_CGROUP`) and the kernel has
        /// `cgroup.kill`. The result is cached by `shared` for the life of the process: a refusal stays a refusal.
        static func openOwnCgroup(
            procSelfCgroup: String = "/proc/self/cgroup", root: String = "/sys/fs/cgroup"
        ) -> Result<Int32, ProcessSupervisorError> {
            func unavailable(_ reason: String) -> Result<Int32, ProcessSupervisorError> {
                .failure(.linuxContainmentUnavailable(reason: reason, remedy: remedy))
            }
            guard let contents = readFile(procSelfCgroup), let path = ownCgroupPath(procSelfCgroup: contents) else {
                return unavailable("this process is not in a cgroup v2 hierarchy (/proc/self/cgroup has no `0::` entry)")
            }
            let directory = root + path
            let fd = PlatformLibc.open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else {
                return unavailable("cannot open \(directory): \(String(cString: strerror(errno)))")
            }
            guard mutantkit_is_cgroup2(fd) == 1 else {
                PlatformLibc.close(fd)
                return unavailable("\(directory) is not a cgroup v2 filesystem")
            }
            guard faccessat(fd, "cgroup.procs", W_OK, 0) == 0 else {
                let reason = String(cString: strerror(errno))
                PlatformLibc.close(fd)
                return unavailable("the cgroup \(path) is not writable by this user (cgroup.procs: \(reason)); it is not delegated")
            }
            let probe = ".mutantkit-probe-\(UUID().uuidString)"
            guard mkdirat(fd, probe, 0o755) == 0 else {
                let reason = String(cString: strerror(errno))
                PlatformLibc.close(fd)
                return unavailable("cannot create a child cgroup under \(path): \(reason)")
            }
            let failure = probeSpawn(into: fd, probe: probe)
            removeEmptyDirectory(fd, probe)
            if let failure {
                PlatformLibc.close(fd)
                return unavailable(failure)
            }
            return .success(fd)
        }

        private static func removeEmptyDirectory(_ parent: Int32, _ name: String) {
            for _ in 0 ..< 50 {
                if unlinkat(parent, name, AT_REMOVEDIR) == 0 || errno == ENOENT { return }
                usleep(ToolBudgets.postKillSampleMicroseconds)
            }
        }

        /// Starts a trivial process into the probe cgroup, as supervision will: this proves `clone3(CLONE_INTO_CGROUP)`
        /// is allowed here (kernel 5.7+, not blocked by a seccomp profile) and that the cgroup has `cgroup.kill`
        /// (kernel 5.14+). A reason string, or `nil` when everything works.
        private static func probeSpawn(into parent: Int32, probe: String) -> String? {
            guard faccessat(parent, "\(probe)/cgroup.kill", W_OK, 0) == 0 else {
                return "the kernel offers no writable cgroup.kill (Linux 5.14 or newer is required)"
            }
            let directory = mutantkit_openat(parent, probe, O_RDONLY | O_DIRECTORY)
            guard directory >= 0 else { return "cannot open the probe cgroup: \(String(cString: strerror(Int32(-directory))))" }
            defer { PlatformLibc.close(directory) }
            let null = PlatformLibc.open("/dev/null", O_RDWR | O_CLOEXEC)
            guard null >= 0 else { return "cannot open /dev/null: \(String(cString: strerror(errno)))" }
            defer { PlatformLibc.close(null) }
            let program = FileManager.default.isExecutableFile(atPath: "/bin/true") ? "/bin/true" : "/usr/bin/true"
            let argv = CStringArray([program])
            let envp = CStringArray([])
            var pid: Int32 = 0
            var pidfd: Int32 = -1
            let result = mutantkit_spawn_in_cgroup(program, argv.pointers, envp.pointers, "/", null, null, directory, &pid, &pidfd)
            // A negative result is the child failing after the clone (exec of the probe program): clone3 itself worked.
            guard result >= 0 else { return nil }
            guard result == 0 else {
                let detail = String(cString: strerror(result))
                return result == ENOSYS || result == EPERM || result == EINVAL
                    ? "starting a process into a cgroup (clone3 with CLONE_INTO_CGROUP, Linux 5.7+) is not permitted here: \(detail); a container seccomp profile may block clone3"
                    : "cannot start a process in the probe cgroup: \(detail)"
            }
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            PlatformLibc.close(pidfd)
            return nil
        }

        /// The process-wide result of `openOwnCgroup`, opened once and kept for the life of the process.
        private static let shared: Result<Int32, ProcessSupervisorError> = openOwnCgroup()

        static func ownCgroup() throws -> Int32 {
            switch shared {
            case let .success(fd): fd
            case let .failure(error): throw error
            }
        }

        static func readFile(_ path: String) -> String? {
            let fd = PlatformLibc.open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { PlatformLibc.close(fd) }
            return readAll(fd).map { String(decoding: $0, as: UTF8.self) }
        }

        /// Everything readable from `fd` from offset zero (cgroup and proc files report no size).
        static func readAll(_ fd: Int32) -> [UInt8]? {
            var bytes: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 4096)
            var offset: off_t = 0
            while bytes.count < 4 * 1024 * 1024 {
                let count = pread(fd, &chunk, chunk.count, offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if count == 0 { return bytes }
                bytes.append(contentsOf: chunk[..<count])
                offset += off_t(count)
            }
            return nil
        }
    }

    /// One attempt's cgroup: created before the attempt starts, removed after it ends.
    final class AttemptCgroup {
        let name: String
        /// The cgroup v2 path of this attempt, as `/proc/<pid>/cgroup` names it.
        private let attemptPath: String
        /// The attempt cgroup's directory; the child is spawned into it.
        let directoryFD: Int32
        private let parentFD: Int32
        private let eventsFD: Int32
        private let killFD: Int32
        private let procsFD: Int32
        /// Members held through a pidfd, so the close-out can confirm each is gone.
        private var pinned: [(pid: pid_t, fd: Int32)] = []
        /// Fails a named close-out step (`pidfd_open`, `cgroup.procs`, `pidfd_poll` of a pinned member) in tests; `nil` in
        /// production.
        private let fault: ProcessLaunch.Fault?
        /// Why some process of the attempt could not be held or listed by the close-out. Any entry means the close-out
        /// cannot confirm that every member is gone, so the attempt is unverified however empty the cgroup reads.
        private(set) var unaccounted: [String] = []

        private func noteUnaccounted(_ problem: String) {
            if !unaccounted.contains(problem) { unaccounted.append(problem) }
        }

        init(name: String = "mutantkit-attempt-\(UUID().uuidString)", fault: ProcessLaunch.Fault? = nil) throws {
            self.name = name
            self.fault = fault
            let parent = try CgroupHost.ownCgroup()
            let ownPath = CgroupHost.readFile("/proc/self/cgroup").flatMap { CgroupHost.ownCgroupPath(procSelfCgroup: $0) }
            attemptPath = (ownPath ?? "") + "/" + name
            parentFD = parent
            guard mkdirat(parent, name, 0o755) == 0 else {
                throw ProcessSupervisorError.linuxContainmentUnavailable(
                    reason: "cannot create the attempt cgroup: \(String(cString: strerror(errno)))", remedy: CgroupHost.remedy
                )
            }
            var opened: [Int32] = []
            func open(_ file: String?, _ flags: Int32) throws -> Int32 {
                let fd = mutantkit_openat(parent, file.map { "\(name)/\($0)" } ?? name, flags)
                guard fd >= 0 else {
                    opened.forEach { PlatformLibc.close($0) }
                    unlinkat(parent, name, AT_REMOVEDIR)
                    throw ProcessSupervisorError.linuxContainmentUnavailable(
                        reason: "cannot open the attempt cgroup\(file.map { " file \($0)" } ?? ""): \(String(cString: strerror(Int32(-fd))))",
                        remedy: CgroupHost.remedy
                    )
                }
                opened.append(fd)
                return fd
            }
            directoryFD = try open(nil, O_RDONLY | O_DIRECTORY)
            eventsFD = try open("cgroup.events", O_RDONLY)
            killFD = try open("cgroup.kill", O_WRONLY)
            procsFD = try open("cgroup.procs", O_RDONLY)
        }

        /// `populated` from `cgroup.events`: whether any live process remains in the attempt. `nil` if unreadable.
        func isPopulated() -> Bool? {
            guard let bytes = CgroupHost.readAll(eventsFD) else { return nil }
            for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") where line.hasPrefix("populated ") {
                return line.dropFirst("populated ".count) != "0"
            }
            return nil
        }

        /// Blocks until the attempt has no live process, `deadline` passes or `cancelled` turns true, waking on the
        /// kernel's change notification of `cgroup.events` rather than scanning anything. `true` means unpopulated;
        /// `false` means still populated at the deadline (or on cancellation); `nil` means the state is unreadable.
        func waitUnpopulated(until deadline: Date, cancelled: () -> Bool = { false }) -> Bool? {
            while true {
                guard let populated = isPopulated() else { return nil }
                if !populated { return true }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 || cancelled() { return false }
                var entry = pollfd(fd: eventsFD, events: Int16(POLLPRI), revents: 0)
                // Slices keep cancellation prompt; the kernel wakes the poll at once when the state changes.
                _ = poll(&entry, 1, Int32(min(remaining, ToolBudgets.postKillSliceSeconds) * 1000) + 1)
            }
        }

        /// `cgroup.kill`: SIGKILL to every process of the attempt, atomically, including ones forked while it runs.
        /// Returns 0 or the errno.
        func kill() -> Int32 {
            let one: [UInt8] = [UInt8(ascii: "1")]
            while true {
                let written = pwrite(killFD, one, 1, 0)
                if written == 1 { return 0 }
                if written < 0, errno == EINTR { continue }
                return written < 0 ? errno : EIO
            }
        }

        /// The pids currently in the attempt (`cgroup.procs`), or `nil` if unreadable.
        func processIDs() -> [pid_t]? {
            CgroupHost.readAll(procsFD).map(Self.parseProcessIDs)
        }

        private static func parseProcessIDs(_ bytes: [UInt8]) -> [pid_t] {
            String(decoding: bytes, as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
        }

        /// The pids the close-out must account for. An unreadable `cgroup.procs` is recorded as unaccounted, never read
        /// as "no members".
        private func membersToHold(excluding root: pid_t?) -> [pid_t] {
            if let injected = fault?("cgroup.procs", []) {
                noteUnaccounted("cgroup.procs of the attempt could not be read (errno \(injected))")
                return []
            }
            errno = 0
            guard let bytes = CgroupHost.readAll(procsFD) else {
                let error = errno
                noteUnaccounted(error == 0
                    ? "cgroup.procs of the attempt is larger than the close-out reads"
                    : "cgroup.procs of the attempt could not be read (errno \(error))")
                return []
            }
            return Self.parseProcessIDs(bytes).filter { $0 != root }
        }

        /// The pidfd already held for `pid`, unless that process is known to have exited (its pid may then name a new
        /// member): a member is held once, however often the close-out lists it.
        private func heldPidfd(_ pid: pid_t) -> Int32? {
            pinned.first { $0.pid == pid && mutantkit_pidfd_has_exited($0.fd) != 1 }?.fd
        }

        /// A pidfd for `pid` if, once opened, the process it names is in this attempt's cgroup. The pid came from
        /// `cgroup.procs` and may have been recycled since; the pidfd fixes which process it is, and the cgroup check after
        /// the open rejects a stranger, so a process outside the attempt is never signalled or held. A process that is
        /// already gone (ESRCH, exited) needs no holding. Anything else the close-out cannot open or inspect (EMFILE,
        /// an unreadable `/proc/<pid>/cgroup` of a live process) is recorded in `unaccounted`: never skipped.
        /// Limits, accepted: a member that moves itself out between the `cgroup.procs` read and this check reads like a
        /// stranger and is not held (recording it would turn every pid reuse into an unverified attempt); a pid reused
        /// as another process's thread makes `pidfd_open` fail with EINVAL and is recorded (rare: exit, reap and reuse
        /// inside one close-out).
        private func openMember(_ pid: pid_t) -> Int32? {
            let fd = fault?("pidfd_open", []).map { -$0 } ?? mutantkit_pidfd_open(pid)
            guard fd >= 0 else {
                if -fd != ESRCH {
                    noteUnaccounted("pid \(pid): pidfd_open failed: \(String(cString: strerror(-fd))) (errno \(-fd))")
                }
                return nil
            }
            func reject(_ reason: String?) -> Int32? {
                if let reason { noteUnaccounted("pid \(pid): \(reason)") }
                PlatformLibc.close(fd)
                return nil
            }
            switch mutantkit_pidfd_has_exited(fd) {
            case 0: break
            case 1: return reject(nil)
            case let error: return reject("its pidfd could not be polled (errno \(-error))")
            }
            guard let contents = CgroupHost.readFile("/proc/\(pid)/cgroup") else {
                let error = errno
                // Gone between the poll and the read: nothing to hold.
                return mutantkit_pidfd_has_exited(fd) == 1 ? reject(nil) : reject("/proc/\(pid)/cgroup could not be read (errno \(error))")
            }
            guard let path = CgroupHost.ownCgroupPath(procSelfCgroup: contents) else {
                return reject("/proc/\(pid)/cgroup has no cgroup v2 entry")
            }
            guard path == attemptPath || path.hasPrefix(attemptPath + "/") else { return reject(nil) }
            // Alive after the read too: only then are the pidfd and the /proc entry the same process (a pidfd does not
            // reserve the pid number). Exited in between: nothing to hold.
            guard mutantkit_pidfd_has_exited(fd) == 0 else { return reject(nil) }
            return fd
        }

        /// Sends `signal` to every process now in the attempt, each through its own pidfd, and holds those pidfds so the
        /// close-out can later confirm they are gone. Best effort: it reaches what is there now; `kill()` is
        /// the atomic stop. Returns how many processes were signalled.
        @discardableResult
        func signalMembers(_ signal: Int32, excluding root: pid_t? = nil) -> Int {
            var sent = 0
            for pid in membersToHold(excluding: root) {
                let fd: Int32
                if let held = heldPidfd(pid) {
                    fd = held
                } else {
                    guard let opened = openMember(pid) else { continue }
                    pinned.append((pid, opened))
                    fd = opened
                }
                if mutantkit_pidfd_send_signal(fd, signal) == 0 { sent += 1 }
            }
            return sent
        }

        /// Holds a pidfd for each pid now in the attempt (except `root`, which the supervisor reaps itself), so that
        /// after the attempt is stopped the close-out can confirm each of them is gone.
        func pinMembers(excluding root: pid_t) {
            for pid in membersToHold(excluding: root) where heldPidfd(pid) == nil {
                if let fd = openMember(pid) { pinned.append((pid, fd)) }
            }
        }

        /// How many pinned processes are still running. After `cgroup.kill` every member is dead, so one that still runs
        /// left the cgroup by moving itself out (a same-user process may write the parent's `cgroup.procs`). A pidfd that
        /// cannot be polled is not "gone": it is recorded in `unaccounted`.
        func runningPinned() -> Int {
            var running = 0
            for member in pinned {
                let state = fault?("pidfd_poll", []).map { -$0 } ?? mutantkit_pidfd_has_exited(member.fd)
                if state == 0 { running += 1 }
                if state < 0 { noteUnaccounted("pid \(member.pid): pidfd_poll failed (errno \(-state))") }
            }
            return running
        }

        /// SIGKILL to every pinned process not known to have exited, through its pidfd.
        func killPinned() {
            for member in pinned where mutantkit_pidfd_has_exited(member.fd) != 1 {
                _ = mutantkit_pidfd_send_signal(member.fd, SIGKILL)
            }
        }

        /// Closes every descriptor and removes the (empty) cgroup. Removal is best effort: an empty
        /// cgroup that cannot be removed is clutter, not an escaped process.
        func finish() {
            pinned.forEach { PlatformLibc.close($0.fd) }
            pinned = []
            [directoryFD, eventsFD, killFD, procsFD].forEach { PlatformLibc.close($0) }
            for _ in 0 ..< 20 {
                if unlinkat(parentFD, name, AT_REMOVEDIR) == 0 || errno == ENOENT { return }
                usleep(ToolBudgets.postKillSampleMicroseconds)
            }
        }
    }
#endif
