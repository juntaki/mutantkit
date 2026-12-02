#if os(Linux)
    import Foundation
    import Glibc
    import MutantKitPlatformC
    @testable import MutationExecution
    import Testing

    /// Linux descendant containment under the conditions that used to defeat it: a descendant that escapes its process
    /// group (`setsid`, double fork) while its root exits at once, heavy CPU load, and many attempts in parallel.
    /// Every attempt is born into its own cgroup, so a descendant is reaped because it is in the cgroup, not because
    /// anything saw it fork. `cleanupVerified` means the kernel reported the cgroup empty, so no test waits for
    /// survivors to disappear.
    ///
    /// `MUTANTKIT_STRESS_SCALE` multiplies the iteration counts (default 1); each test prints its counts.
    @Suite("Linux process containment", .serialized, .subprocessExclusive)
    struct ProcessSupervisorLinuxContainmentTests {
        private static let scale: Int = ProcessInfo.processInfo.environment["MUTANTKIT_STRESS_SCALE"].flatMap(Int.init) ?? 1
        private static let timeoutSeconds: Double = 60

        // MARK: - Scenarios

        private enum Shape: CaseIterable {
            /// The root forks a child into a new session (`setsid`) and exits at once.
            case setsidChild
            /// The classic daemonize: fork, `setsid`, fork again, the middle process exits, then the root exits.
            case doubleFork
        }

        private static func sleeperSource(_ marker: String) -> String {
            "['/usr/bin/python3', '-c', 'import time; time.sleep(600)', '\(marker)']"
        }

        private static func script(_ shape: Shape, marker: String) -> String {
            switch shape {
            case .setsidChild:
                """
                import subprocess
                subprocess.Popen(\(sleeperSource(marker)), start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                raise SystemExit(1)
                """
            case .doubleFork:
                """
                import os, sys
                if os.fork() == 0:
                    os.setsid()
                    if os.fork() == 0:
                        devnull = os.open('/dev/null', os.O_RDWR)
                        os.dup2(devnull, 0); os.dup2(devnull, 1); os.dup2(devnull, 2)
                        os.execv('/usr/bin/python3', ['/usr/bin/python3', '-c', 'import time; time.sleep(600)', '\(marker)'])
                    os._exit(0)
                os._exit(1)
                """
            }
        }

        private static func marker(_ label: String) -> String {
            "mk-containment-\(label)-\(UUID().uuidString)"
        }

        /// Pids of live processes whose command line mentions `marker` (zombies have an empty command line). A test
        /// observer, not containment: one pass over `/proc`, and an entry that vanishes while it is read cannot be a
        /// survivor, so churn elsewhere on the host never makes it fail. `nil` only if `/proc` cannot be listed.
        fileprivate static func readableSurvivors(_ marker: String) -> [pid_t]? {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
            return entries.compactMap { entry -> pid_t? in
                guard let pid = pid_t(entry), let bytes = readProcFile("/proc/\(pid)/cmdline") else { return nil }
                return String(decoding: bytes, as: UTF8.self).contains(marker) ? pid : nil
            }
        }

        fileprivate static func survivors(_ marker: String) -> [pid_t] { readableSurvivors(marker) ?? [] }

        /// `FileManager.contents` mis-sizes procfs files (reported size 0), so read them with plain `read(2)`.
        private static func readProcFile(_ path: String) -> [UInt8]? {
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var bytes: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(fd, &chunk, chunk.count)
                if count < 0 { return nil }
                if count == 0 { return bytes }
                bytes.append(contentsOf: chunk[..<count])
            }
        }

        private static func zombieChildrenOfThisProcess() -> Int {
            (ProcessTree.readProcessTable() ?? []).filter { $0.ppid == getpid() && $0.isZombie }.count
        }

        private struct AttemptOutcome {
            let survivors: [pid_t]
            let verified: Bool
            let rootOK: Bool
            let diagnosis: String?
        }

        private struct Tally {
            var attempts = 0
            var survivors = 0
            var unverified = 0
            var rootFailures = 0
            var diagnoses: [String] = []
        }

        /// One attempt: run the shape, then count what is wrong with the result.
        private static func attempt(_ shape: Shape) async throws -> AttemptOutcome {
            let mark = marker("\(shape)")
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", script(shape, marker: mark)],
                workingDirectory: TestTemp.root, timeoutSeconds: timeoutSeconds
            )
            // An unreadable table is retried, then counted as a survivor: "none" is never claimed blind.
            var scan = readableSurvivors(mark)
            for _ in 0 ..< 10 where scan == nil {
                usleep(20000)
                scan = readableSurvivors(mark)
            }
            let left = scan ?? [-1]
            for pid in left where pid > 0 { kill(pid, SIGKILL) }
            return AttemptOutcome(
                survivors: left, verified: result.cleanupVerified, rootOK: result.exitCode == 1 && !result.timedOut,
                diagnosis: result.cleanupDiagnosis
            )
        }

        private static func run(_ shape: Shape, count: Int) async throws -> Tally {
            var tally = Tally()
            for _ in 0 ..< count {
                let outcome = try await attempt(shape)
                tally.attempts += 1
                tally.survivors += outcome.survivors.count
                if !outcome.verified {
                    tally.unverified += 1
                    tally.diagnoses.append(outcome.diagnosis ?? "(none)")
                }
                if !outcome.rootOK { tally.rootFailures += 1 }
            }
            return tally
        }

        private static func report(_ name: String, _ tally: Tally) {
            print("[containment] \(name): attempts=\(tally.attempts) survivors=\(tally.survivors) unverified=\(tally.unverified) rootFailures=\(tally.rootFailures)")
            for diagnosis in tally.diagnoses { print("[containment]   unverified: \(diagnosis)") }
        }

        // MARK: - Tests

        @Test("A setsid-escaped child whose root exits at once is reaped on every attempt, and the cleanup is verified")
        func setsidEscapeIsAlwaysReaped() async throws {
            let zombiesBefore = Self.zombieChildrenOfThisProcess()
            let tally = try await Self.run(.setsidChild, count: 40 * Self.scale)
            Self.report("setsid", tally)
            #expect(tally.survivors == 0)
            #expect(tally.unverified == 0)
            #expect(tally.rootFailures == 0)
            // Orphans go to init; none may be left as a zombie child of this process.
            #expect(Self.zombieChildrenOfThisProcess() <= zombiesBefore, "orphans of finished attempts must not stay zombies")
        }

        @Test("A double-forked, setsid daemon is reaped on every attempt, and the cleanup is verified")
        func doubleForkDaemonIsAlwaysReaped() async throws {
            let zombiesBefore = Self.zombieChildrenOfThisProcess()
            let tally = try await Self.run(.doubleFork, count: 40 * Self.scale)
            Self.report("doubleFork", tally)
            #expect(tally.survivors == 0)
            #expect(tally.unverified == 0)
            #expect(tally.rootFailures == 0)
            // The daemonizing middle process exits before the root. This process is not a subreaper, so it goes to init
            // and never becomes a zombie child of ours.
            let leaked = Self.zombieChildrenOfThisProcess() - zombiesBefore
            print("[containment] doubleFork zombie children left by \(tally.attempts) attempts: \(leaked)")
            #expect(leaked <= 0)
        }

        @Test("Both escape shapes stay contained while every core is busy")
        func escapesAreContainedUnderHighLoad() async throws {
            let burners = try CPUBurners(count: max(2, ProcessInfo.processInfo.activeProcessorCount))
            defer { burners.stopAndVerifyGone() }
            var total = Tally()
            for shape in Shape.allCases {
                let tally = try await Self.run(shape, count: 20 * Self.scale)
                total.attempts += tally.attempts
                total.survivors += tally.survivors
                total.unverified += tally.unverified
                total.rootFailures += tally.rootFailures
                total.diagnoses += tally.diagnoses
            }
            Self.report("highLoad(\(burners.pids.count) burners)", total)
            #expect(total.survivors == 0)
            #expect(total.unverified == 0)
            #expect(total.rootFailures == 0)
            #expect(burners.stopAndVerifyGone().isEmpty, "every CPU burner is reaped before the test ends")
        }

        @Test("No CPU burner of this suite survives it")
        func noBurnerSurvivesTheSuite() {
            #expect(Self.readableSurvivors(CPUBurners.tag)?.isEmpty == true, "a burner outlived its test (or the table was unreadable)")
        }

        @Test("A burner reaps itself when its owner dies without cleaning up, and SIGKILL stops live ones")
        func burnersDoNotOutliveTheirOwner() throws {
            // The owner (a throwaway python) starts a burner and dies at once, as a killed or timed-out test run would.
            let orphanTag = "mk-cpu-burner-orphan-\(UUID().uuidString)"
            let owner = """
            import os, subprocess, sys
            subprocess.Popen(['/usr/bin/python3', '-c', sys.argv[1], sys.argv[2], str(os.getpid())], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", owner, CPUBurners.script, orphanTag]
            try process.run()
            process.waitUntilExit()
            let deadline = Date().addingTimeInterval(15)
            var observed = Self.readableSurvivors(orphanTag)
            while observed?.isEmpty != true, Date() < deadline {
                usleep(50000)
                observed = Self.readableSurvivors(orphanTag)
            }
            let left = observed ?? [-1]
            for pid in left where pid > 0 { kill(pid, SIGKILL) }
            #expect(left.isEmpty, "an orphaned burner must exit by itself")

            let burners = try CPUBurners(count: 2)
            #expect(Self.readableSurvivors(CPUBurners.tag)?.count == 2)
            #expect(burners.stopAndVerifyGone().isEmpty)
            #expect(Self.readableSurvivors(CPUBurners.tag)?.isEmpty == true)
        }

        @Test("Concurrent attempts each reap only their own descendants and never another attempt's")
        func parallelAttemptsDoNotInterfere() async throws {
            // A long-lived attempt with a live escaped descendant of its own, running while others come and go.
            let ownMarker = Self.marker("long-lived")
            let readyFile = TestTemp.root.appendingPathComponent("\(ownMarker).ready").path
            defer { try? FileManager.default.removeItem(atPath: readyFile) }
            let longScript = """
            import subprocess, time
            subprocess.Popen(\(Self.sleeperSource(ownMarker)), start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            open('\(readyFile)', 'w').close()
            time.sleep(600)
            """
            let longLived = Task {
                try await ProcessSupervisor.run(
                    executable: "/usr/bin/python3", arguments: ["-c", longScript],
                    workingDirectory: TestTemp.root, timeoutSeconds: 300
                )
            }
            let deadline = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: readyFile), Date() < deadline { usleep(10000) }
            let ownBefore = Self.survivors(ownMarker)
            #expect(!ownBefore.isEmpty, "the long-lived attempt's escaped descendant must be running before the storm")

            let workers = 8
            let rounds = 6 * Self.scale
            let storm = try await withThrowingTaskGroup(of: Tally.self) { group in
                for index in 0 ..< workers {
                    group.addTask {
                        try await Self.run(index.isMultiple(of: 2) ? .setsidChild : .doubleFork, count: rounds)
                    }
                }
                var total = Tally()
                for try await tally in group {
                    total.attempts += tally.attempts
                    total.survivors += tally.survivors
                    total.unverified += tally.unverified
                    total.rootFailures += tally.rootFailures
                    total.diagnoses += tally.diagnoses
                }
                return total
            }
            Self.report("parallel(\(workers) workers)", storm)
            #expect(storm.survivors == 0)
            #expect(storm.unverified == 0)
            #expect(storm.rootFailures == 0)
            let ownDuring = Self.survivors(ownMarker)
            #expect(Set(ownDuring) == Set(ownBefore), "no other attempt may signal or reap this attempt's processes")

            longLived.cancel()
            _ = try? await longLived.value
            #expect(Self.survivors(ownMarker).isEmpty, "cancelling the long-lived attempt reaps its own descendant")
            print("[containment] parallel isolation: long-lived descendants before=\(ownBefore.count) during=\(ownDuring.count) after cancel=\(Self.survivors(ownMarker).count)")
        }
    }

    extension ProcessSupervisorLinuxContainmentTests {
        @Test("A 16-way fork storm inside the attempt does not disturb containment: nothing to scan, nothing to miss")
        func forkStormIsContainedAndVerified() async throws {
            // What a 16-way parallel build does to a process table: thousands of short-lived processes, a few of them
            // long-lived and escaped. The attempt's cgroup does not care how many pids come and go.
            let mark = Self.marker("storm")
            let script = """
            import subprocess, threading
            def churn():
                for _ in range(150 * \(Self.scale)):
                    subprocess.run(['/bin/true'])
            for _ in range(2):
                subprocess.Popen(\(Self.sleeperSource(mark)), start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            workers = [threading.Thread(target: churn) for _ in range(16)]
            for worker in workers: worker.start()
            for worker in workers: worker.join()
            raise SystemExit(3)
            """.replacingOccurrences(of: "target:", with: "target=")
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", script],
                workingDirectory: TestTemp.root, timeoutSeconds: Self.timeoutSeconds * 4
            )
            let left = Self.survivors(mark)
            for pid in left { kill(pid, SIGKILL) }
            print("[containment] forkStorm: exit=\(result.exitCode) verified=\(result.cleanupVerified) survivors=\(left.count) \(result.cleanupDiagnosis ?? "")")
            #expect(result.exitCode == 3 && !result.timedOut)
            #expect(result.cleanupVerified, "\(result.cleanupDiagnosis ?? "")")
            #expect(left.isEmpty)
        }

        /// The dogfood case: a real 16-way `swift build` of a package, supervised as mutantkit supervises its builds.
        /// Opt in with `MUTANTKIT_SUPERVISED_BUILD_PACKAGE=<package directory>` (a clean build takes minutes).
        @Test(
            "A supervised 16-way swift build of a real package ends verified",
            .enabled(if: ProcessInfo.processInfo.environment["MUTANTKIT_SUPERVISED_BUILD_PACKAGE"] != nil)
        )
        func supervisedParallelBuildIsVerified() async throws {
            let package = try #require(ProcessInfo.processInfo.environment["MUTANTKIT_SUPERVISED_BUILD_PACKAGE"])
            let scratch = TestTemp.root.appendingPathComponent("mk-build-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: scratch) }
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/env", arguments: ["swift", "build", "--build-tests", "-j", "16", "--scratch-path", scratch.path],
                workingDirectory: URL(fileURLWithPath: package), environment: ProcessInfo.processInfo.environment,
                timeoutSeconds: 3600
            )
            print("[containment] supervisedBuild: exit=\(result.exitCode) verified=\(result.cleanupVerified) \(result.cleanupDiagnosis ?? "")")
            #expect(result.exitCode == 0 && !result.timedOut)
            #expect(result.cleanupVerified, "\(result.cleanupDiagnosis ?? "")")
        }

        @Test("A pinned member that moves itself out of the cgroup is killed through its pidfd, and the attempt is unverified")
        func memberThatLeavesTheCgroupIsKilledAndUnverified() async throws {
            // Same-user processes may write the parent's cgroup.procs, so a member can walk out. One that was pinned when
            // the close-out began (the root exits at once, the escapee ignores SIGTERM and leaves a moment later) is still
            // stopped through its pidfd, but whatever it started after leaving is unknown, so the attempt is unverified.
            // An unpinned one would be a limit of delegation (documented).
            let mark = Self.marker("leaver")
            let ownPath = try #require(CgroupHost.ownCgroupPath(procSelfCgroup: CgroupHost.readFile("/proc/self/cgroup") ?? ""))
            let ready = TestTemp.root.appendingPathComponent("\(mark).ready").path
            defer { try? FileManager.default.removeItem(atPath: ready) }
            let script = """
            import os, signal, subprocess, time
            code = "import os, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); open('\(ready)', 'w').close(); time.sleep(1.0); open('/sys/fs/cgroup\(ownPath)/cgroup.procs', 'w').write(str(os.getpid())); time.sleep(600)"
            subprocess.Popen(['/usr/bin/python3', '-c', code, '\(mark)'], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            while not os.path.exists('\(ready)'): time.sleep(0.01)
            raise SystemExit(0)
            """
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", script], workingDirectory: TestTemp.root,
                environment: ProcessInfo.processInfo.environment, timeoutSeconds: 30, terminationGracePeriodSeconds: 3,
                lifecycleEventHook: nil
            )
            let left = Self.survivors(mark)
            for pid in left { kill(pid, SIGKILL) }
            print("[containment] leaver: verified=\(result.cleanupVerified) survivors=\(left.count) \(result.cleanupDiagnosis ?? "")")
            #expect(left.isEmpty, "the pinned escapee must be killed")
            #expect(!result.cleanupVerified, "an attempt with a member that left its cgroup is not contained")
            #expect(result.cleanupDiagnosis?.contains("moved itself out") == true, "\(result.cleanupDiagnosis ?? "")")
        }

        @Test(
            "A member the close-out cannot hold, list or poll (descriptor exhaustion, unreadable state) leaves the attempt unverified",
            arguments: [("pidfd_open", EMFILE), ("cgroup.procs", EIO), ("pidfd_poll", EINVAL)]
        )
        func closeOutThatCannotAccountForAMemberIsUnverified(operation: String, errorNumber: Int32) async throws {
            // The root exits at once and leaves a setsid child running, so the close-out must hold that child to confirm it is
            // gone. With the step failing it cannot, and skipping it would let a member that moved itself out of the cgroup go
            // unseen: cgroup.kill and an empty cgroup alone may not be reported as verified.
            let mark = Self.marker("unheld-\(operation)")
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", Self.script(.setsidChild, marker: mark)],
                workingDirectory: TestTemp.root, environment: ProcessInfo.processInfo.environment,
                timeoutSeconds: 30, terminationGracePeriodSeconds: 1, lifecycleEventHook: nil,
                launchFault: { name, _ in name == operation ? errorNumber : nil }
            )
            let left = Self.survivors(mark)
            for pid in left { kill(pid, SIGKILL) }
            print("[containment] unheld \(operation): verified=\(result.cleanupVerified) survivors=\(left.count) \(result.cleanupDiagnosis ?? "")")
            #expect(left.isEmpty, "cgroup.kill still stops the child")
            #expect(!result.cleanupVerified, "a member that could not be held is not accounted for")
            #expect(result.cleanupDiagnosis?.contains(operation) == true, "\(result.cleanupDiagnosis ?? "")")
            #expect(result.cleanupDiagnosis?.contains("errno \(errorNumber)") == true, "\(result.cleanupDiagnosis ?? "")")
        }

        @Test("Without a writable cgroup v2 subtree supervision refuses with a typed error and starts nothing")
        func refusesWithoutADelegatedCgroup() {
            // Not a cgroup filesystem: a temporary directory stands in for /sys/fs/cgroup.
            let root = TestTemp.root.appendingPathComponent("mk-cgroup-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let selfFile = root.appendingPathComponent("self-cgroup")
            try? "0::/\n".write(to: selfFile, atomically: true, encoding: .utf8)
            for (label, selfPath) in [("not cgroup v2", selfFile.path), ("no unified entry", "/nonexistent/cgroup")] {
                guard case let .failure(error) = CgroupHost.openOwnCgroup(procSelfCgroup: selfPath, root: root.path) else {
                    Issue.record("\(label): must be refused")
                    continue
                }
                guard case let .linuxContainmentUnavailable(reason, remedy) = error else {
                    Issue.record("\(label): wrong error \(error)")
                    continue
                }
                #expect(!reason.isEmpty)
                #expect(remedy.contains("systemd-run --user --scope -p Delegate=yes"), "the refusal must say how to run")
                #expect("\(error)".contains(remedy))
            }
        }

        @Test("The own cgroup path is read from the unified entry of /proc/self/cgroup")
        func ownCgroupPathParsing() {
            #expect(CgroupHost.ownCgroupPath(procSelfCgroup: "0::/user.slice/a.scope\n") == "/user.slice/a.scope")
            #expect(CgroupHost.ownCgroupPath(procSelfCgroup: "12:cpu:/x\n0::/y (deleted)\n") == "/y")
            #expect(CgroupHost.ownCgroupPath(procSelfCgroup: "12:cpu:/x\n") == nil)
        }

        @Test("A real attempt cgroup reports populated, is emptied by cgroup.kill, and is removed")
        func attemptCgroupLifecycle() throws {
            let cgroup = try AttemptCgroup()
            let name = cgroup.name
            #expect(cgroup.isPopulated() == false)
            var pid: pid_t = 0
            var pidfd: Int32 = -1
            let argv = CStringArray(["/usr/bin/python3", "-c", "import time; time.sleep(600)"])
            let envp = CStringArray([])
            let rc = mutantkit_spawn_in_cgroup(
                "/usr/bin/python3", argv.pointers, envp.pointers, "/", STDOUT_FILENO, STDERR_FILENO, cgroup.directoryFD, &pid, &pidfd
            )
            #expect(rc == 0)
            defer { if pidfd >= 0 { close(pidfd) } }
            #expect(cgroup.isPopulated() == true)
            #expect(cgroup.processIDs() == [pid], "a child is born in the cgroup, nothing else is there")
            cgroup.pinMembers(excluding: pid)
            #expect(cgroup.kill() == 0)
            #expect(cgroup.waitUnpopulated(until: Date().addingTimeInterval(10)) == true)
            var status: Int32 = 0
            #expect(waitpid(pid, &status, 0) == pid)
            #expect(status & 0x7F == SIGKILL)
            cgroup.finish()
            let parent = try CgroupHost.ownCgroup()
            #expect(faccessat(parent, name, F_OK, 0) != 0, "the empty attempt cgroup is removed")
        }
    }

    /// CPU load generators, owned by the test: each burner is its own process-group leader, is killed with
    /// SIGKILL (a Python child can inherit an ignored SIGTERM and then outlive it), is reaped, and is then
    /// confirmed gone by scanning for the suite-unique tag in its command line. A burner also exits by itself
    /// when its owner stops being its parent (the test process died or was killed, so no `defer` ran) or after a 2 h deadline (longer than any scale of the suite),
    /// so a crashed or timed-out run cannot leave the host saturated.
    private final class CPUBurners {
        static let tag = "mk-cpu-burner-\(UUID().uuidString)"
        fileprivate static let script = """
        import os, signal, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        os.setpgrp()
        owner = int(sys.argv[2])
        deadline = time.time() + 7200
        while True:
            for _ in range(200000):
                pass
            if os.getppid() != owner or time.time() > deadline:
                break
        """
        private var processes: [Process] = []
        var pids: [pid_t] { processes.map(\.processIdentifier) }

        init(count: Int) throws {
            do {
                for _ in 0 ..< count {
                    let burner = Process()
                    burner.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    burner.arguments = ["-c", Self.script, Self.tag, String(getpid())]
                    burner.standardOutput = FileHandle.nullDevice
                    burner.standardError = FileHandle.nullDevice
                    try burner.run()
                    processes.append(burner)
                }
            } catch {
                stopAndVerifyGone()
                throw error
            }
        }

        /// SIGKILLs every burner and its group, reaps it, and returns the pids still alive afterwards (empty
        /// when all are gone, confirmed by a successful read of the process table). Safe to call more than
        /// once: a reaped burner is forgotten, so a recycled pid is never signalled.
        @discardableResult
        func stopAndVerifyGone() -> [pid_t] {
            let stopping = processes
            processes = []
            for burner in stopping where burner.isRunning {
                let pid = burner.processIdentifier
                killpg(pid, SIGKILL)
                kill(pid, SIGKILL)
            }
            for burner in stopping { burner.waitUntilExit() }
            let deadline = Date().addingTimeInterval(10)
            while true {
                let left = ProcessSupervisorLinuxContainmentTests.readableSurvivors(Self.tag)
                if let left, left.isEmpty { return [] }
                if Date() >= deadline { return left ?? [-1] }
                for pid in left ?? [] { kill(pid, SIGKILL) }
                usleep(20000)
            }
        }
    }

#endif
