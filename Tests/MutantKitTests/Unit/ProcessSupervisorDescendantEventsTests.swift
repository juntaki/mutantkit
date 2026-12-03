#if canImport(Darwin)
    import Darwin
    import Foundation
    @testable import MutationExecution
    import Testing

    /// macOS descendant tracking is event-driven: it reads the process table when a supervised process forks, and
    /// otherwise only at the idle-scan interval. It used to read it every 1 ms per supervised child, idle or not
    /// (eight concurrent builds kept the tool at ~180% CPU).
    @Suite("ProcessSupervisor: event-driven descendant tracking", .subprocessExclusive)
    struct ProcessSupervisorDescendantEventsTests {
        /// Counts the process-table reads a supervision makes, passing each through to the real table.
        final class CountingReader: @unchecked Sendable {
            private let lock = NSLock()
            private var reads = 0

            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return reads
            }

            var reader: ProcessTree.TableReader {
                { [self] in
                    lock.lock()
                    reads += 1
                    lock.unlock()
                    return ProcessTree.readProcessTable()
                }
            }
        }

        @Test("An idle supervised child costs a few process-table reads per second, not one per millisecond")
        func idleChildReadsTheProcessTableRarely() async throws {
            let counter = CountingReader()
            let started = Date()
            let result = try await ProcessSupervisor.run(
                executable: "/bin/sleep", arguments: ["1"], workingDirectory: TestTemp.root,
                environment: ProcessInfo.processInfo.environment, timeoutSeconds: 30,
                lifecycleEventHook: nil, processTableReader: counter.reader
            )
            let wall = Date().timeIntervalSince(started)
            #expect(result.succeeded)
            // `sleep` never forks, so only the idle-scan interval (50 ms) and close-out read the table: about 20 reads
            // per second plus a handful. Polling every millisecond made several hundred per second.
            let ceiling = Int(wall * 40) + 10
            print("IDLE-READS reads=\(counter.count) wall=\(String(format: "%.2f", wall))s ceiling=\(ceiling)")
            #expect(counter.count <= ceiling, "\(counter.count) process-table reads in \(wall)s of idle supervision")
        }

        /// The idle scan is pushed out to 30 s, so only the fork event can make the loop scan while the root waits.
        /// The root forks a child into a new session (out of the process group's reach) and exits as soon as a scan
        /// has followed the fork; the child is then reaped by provenance.
        @Test("A fork while the loop is idle is scanned at once, so a session-escaped child of a promptly exiting root is reaped")
        func forkWhileIdleIsScannedAtOnce() async throws {
            let scans = TestTemp.root.appendingPathComponent("scans-\(UUID().uuidString)")
            let childPIDFile = TestTemp.root.appendingPathComponent("child-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: scans.path, contents: nil)
            let scanPath = scans.path
            let reader: ProcessTree.TableReader = {
                if let handle = FileHandle(forWritingAtPath: scanPath) {
                    handle.seekToEndOfFile()
                    handle.write(Data([0x2E]))
                    try? handle.close()
                }
                return ProcessTree.readProcessTable()
            }
            let script = """
            import os, subprocess, time
            time.sleep(0.5)
            before = os.path.getsize('\(scans.path)')
            child = subprocess.Popen(['/bin/sleep', '60'], start_new_session=True,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            open('\(childPIDFile.path)', 'w').write(str(child.pid))
            deadline = time.time() + 10
            while os.path.getsize('\(scans.path)') == before and time.time() < deadline:
                time.sleep(0.001)
            raise SystemExit(0 if os.path.getsize('\(scans.path)') > before else 3)
            """
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", script], workingDirectory: TestTemp.root,
                environment: ProcessInfo.processInfo.environment, timeoutSeconds: 60,
                lifecycleEventHook: nil, processTableReader: reader, descendantIdleScanSeconds: 30
            )
            let reads = (try? FileManager.default.attributesOfItem(atPath: scans.path)[.size] as? Int) ?? 0
            let childPID = (try? String(contentsOf: childPIDFile, encoding: .utf8)).flatMap { pid_t($0) }
            defer { if let childPID { kill(childPID, SIGKILL) } }
            #expect(result.exitCode == 0, "no scan followed the fork (exit \(result.exitCode)): \(String(decoding: result.standardError, as: UTF8.self))")
            #expect(result.cleanupVerified, "\(result.cleanupDiagnosis ?? "")")
            // Events, not the 1 ms polling fallback (which would read the table hundreds of times in this run).
            #expect(reads < 100, "\(reads) process-table reads: descendant tracking fell back to polling")
            let child = try #require(childPID)
            #expect(!ProcessTree.isRunning(pid: child), "the session-escaped child \(child) survived close-out")
        }

        /// The same with the fork one level down, and by `posix_spawn` (how the build tools start children): the
        /// root starts a child (found by a scan and registered), the child later spawns a session-escaped grandchild and exits once a scan has followed that fork, and the
        /// root exits right after it. Only the child's own registration can wake the loop for that fork.
        @Test("A fork by a registered descendant is scanned at once, so its session-escaped child is reaped")
        func forkByRegisteredDescendantIsScannedAtOnce() async throws {
            let scans = TestTemp.root.appendingPathComponent("scans-\(UUID().uuidString)")
            let grandchildPIDFile = TestTemp.root.appendingPathComponent("grandchild-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: scans.path, contents: nil)
            let scanPath = scans.path
            let reader: ProcessTree.TableReader = {
                if let handle = FileHandle(forWritingAtPath: scanPath) {
                    handle.seekToEndOfFile()
                    handle.write(Data([0x2E]))
                    try? handle.close()
                }
                return ProcessTree.readProcessTable()
            }
            let child = """
            import os, subprocess, time
            time.sleep(0.5)
            before = os.path.getsize('\(scans.path)')
            null = os.open('/dev/null', os.O_WRONLY)
            g = os.posix_spawn('/bin/sleep', ['sleep', '60'], os.environ, setsid=True,
                               file_actions=[(os.POSIX_SPAWN_DUP2, null, 1), (os.POSIX_SPAWN_DUP2, null, 2)])
            open('\(grandchildPIDFile.path)', 'w').write(str(g))
            deadline = time.time() + 10
            while os.path.getsize('\(scans.path)') == before and time.time() < deadline:
                time.sleep(0.001)
            raise SystemExit(0 if os.path.getsize('\(scans.path)') > before else 3)
            """
            let root = """
            import subprocess, sys
            sys.exit(subprocess.call(['/usr/bin/python3', '-c', \(Self.pythonLiteral(child))]))
            """
            let result = try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", root], workingDirectory: TestTemp.root,
                environment: ProcessInfo.processInfo.environment, timeoutSeconds: 60,
                lifecycleEventHook: nil, processTableReader: reader, descendantIdleScanSeconds: 30
            )
            let reads = (try? FileManager.default.attributesOfItem(atPath: scans.path)[.size] as? Int) ?? 0
            let grandchildPID = (try? String(contentsOf: grandchildPIDFile, encoding: .utf8)).flatMap { pid_t($0) }
            defer { if let grandchildPID { kill(grandchildPID, SIGKILL) } }
            #expect(result.exitCode == 0, "no scan followed the descendant's fork (exit \(result.exitCode))")
            #expect(result.cleanupVerified, "\(result.cleanupDiagnosis ?? "")")
            #expect(reads < 100, "\(reads) process-table reads: descendant tracking fell back to polling")
            let grandchild = try #require(grandchildPID)
            #expect(!ProcessTree.isRunning(pid: grandchild), "the session-escaped grandchild \(grandchild) survived close-out")
        }

        /// With the idle scan pushed out to 30 s, only the cancellation's own wake-up can end the wait promptly.
        @Test("Cancellation wakes a supervision loop that is blocked waiting for events")
        func cancellationWakesTheBlockedLoop() async throws {
            let counter = CountingReader()
            let task = Task {
                try await ProcessSupervisor.run(
                    executable: "/bin/sleep", arguments: ["30"], workingDirectory: TestTemp.root,
                    environment: ProcessInfo.processInfo.environment, timeoutSeconds: 60,
                    lifecycleEventHook: nil, processTableReader: counter.reader, descendantIdleScanSeconds: 30
                )
            }
            try await Task.sleep(nanoseconds: 500_000_000)
            let cancelled = Date()
            task.cancel()
            let outcome = await task.result
            let elapsed = Date().timeIntervalSince(cancelled)
            #expect(throws: CancellationError.self) { try outcome.get() }
            #expect(elapsed < 10, "cancellation took \(elapsed)s to end supervision")
            // Woken by the event, not by the 1 ms polling fallback.
            #expect(counter.count < 100, "\(counter.count) process-table reads: descendant tracking fell back to polling")
        }

        private static func pythonLiteral(_ text: String) -> String {
            "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: "\\n") + "'"
        }

        /// Evidence only (`MUTANTKIT_SUPERVISOR_COST_REPORT=1`): the tool's own CPU while it supervises 1, 4 and 8
        /// concurrent idle children. Process-wide CPU, so it is meaningful only when this test runs alone.
        @Test(
            "Report: CPU of supervising 1/4/8 idle children",
            .enabled(if: ProcessInfo.processInfo.environment["MUTANTKIT_SUPERVISOR_COST_REPORT"] == "1")
        )
        func reportIdleSupervisionCPU() async throws {
            for children in [1, 4, 8] {
                let before = Self.processCPUSeconds()
                let started = Date()
                try await withThrowingTaskGroup(of: ProcessResult.self) { group in
                    for _ in 0 ..< children {
                        group.addTask {
                            try await ProcessSupervisor.run(
                                executable: "/bin/sleep", arguments: ["5"], workingDirectory: TestTemp.root, timeoutSeconds: 60
                            )
                        }
                    }
                    for try await result in group {
                        #expect(result.succeeded)
                    }
                }
                let wall = Date().timeIntervalSince(started)
                let cpu = Self.processCPUSeconds() - before
                print(
                    "SUPERVISOR-CPU children=\(children) cpu=\(String(format: "%.3f", cpu))s "
                        + "wall=\(String(format: "%.2f", wall))s pct=\(String(format: "%.1f", cpu / wall * 100))"
                )
            }
        }

        /// Evidence only (`MUTANTKIT_SUPERVISOR_COST_REPORT=1`): how often a child that forks into a new session is
        /// still attributed when its parent, the root, exits a given time after the fork (0 = at once).
        @Test(
            "Report: attribution of a session-escaped child by delay between fork and root exit",
            .enabled(if: ProcessInfo.processInfo.environment["MUTANTKIT_SUPERVISOR_COST_REPORT"] == "1")
        )
        func reportEscapeAttribution() async throws {
            for delay in [0.0, 0.0002, 0.0005, 0.001, 0.003] {
                var reaped = 0
                let trials = 100
                for _ in 0 ..< trials {
                    let pidFile = TestTemp.root.appendingPathComponent("escape-\(UUID().uuidString)")
                    let script = """
                    import os, time
                    pid = os.fork()
                    if pid == 0:
                        os.setsid()
                        null = os.open('/dev/null', os.O_WRONLY)
                        os.dup2(null, 1)
                        os.dup2(null, 2)
                        os.execv('/bin/sleep', ['sleep', '30'])
                    if \(delay) > 0:
                        time.sleep(\(delay))
                    open('\(pidFile.path)', 'w').write(str(pid))
                    os._exit(0)
                    """
                    _ = try await ProcessSupervisor.run(
                        executable: "/usr/bin/python3", arguments: ["-c", script], workingDirectory: TestTemp.root,
                        timeoutSeconds: 30
                    )
                    guard let child = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap({ pid_t($0) }) else { continue }
                    if ProcessTree.isRunning(pid: child) { kill(child, SIGKILL) } else { reaped += 1 }
                }
                print("ESCAPE-ATTRIBUTION delay=\(delay) reaped=\(reaped)/\(trials)")
            }
        }

        private static func processCPUSeconds() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
            return seconds(usage.ru_utime) + seconds(usage.ru_stime)
        }
    }
#endif
