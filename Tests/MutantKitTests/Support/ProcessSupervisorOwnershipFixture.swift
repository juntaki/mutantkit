import Darwin
import Foundation
@testable import MutationExecution

/// Deterministic ownership-race fixtures for F3 (`ProcessSupervisor`
/// descendant ownership). Every scenario here synchronizes with real
/// process/file-descriptor state (a `readyPath` file a child creates the
/// moment it is alive and blocked, matching `ForcedIncompleteOutputFixture`'s
/// own established convention) — never a `sleep`/`usleep` guess at how long
/// a race "usually" takes. The one thing left genuinely non-deterministic on
/// purpose is exactly what F3 exists to characterize: whether
/// `ProcessSupervisor` actually owns a descendant that existed before its
/// root exited, regardless of how much (or little) wall-clock time elapsed
/// between the two.
enum ProcessSupervisorOwnershipFixture {
    struct SetupFailure: Error, CustomStringConvertible {
        let description: String
    }

    struct FastExitResult {
        let processResult: ProcessResult
        /// The descendant's PID, read back from `readyPath` — real process
        /// identity, not assumed from spawn order.
        let descendantPID: pid_t
        /// Set only by `runFastParentExitWithGrandchild` — `nil` for the
        /// plain child-only scenario.
        let grandchildPID: pid_t?
    }

    /// Mode A: `root` starts `child` and blocks on a **pipe read** (never a
    /// poll loop) for `child`'s own readiness signal — the tightest
    /// deterministic ordering achievable without a kernel event source: a
    /// blocking `read()` wakes the instant the writer's `write()` returns,
    /// with no polling-interval granularity on either side to pad the
    /// window between "child exists and is blocked" and "root proceeds to
    /// exit." `child` stays in `root`'s own process group (no
    /// `setsid`/`setpgid`), the ordinary, unescaped case, and blocks
    /// (`time.sleep`) long enough that it can only end via a real signal,
    /// never by outliving the fixture on its own.
    /// The surviving child holds the output pipe open, so the supervisor waits out its drain period before
    /// it reaps the child (5 s by default). What these scenarios assert is that the child is owned and then
    /// reaped, not how long the drain is, so it is 1 s.
    private static let shortDrainGracePeriodSeconds: Double = 1

    static func runFastParentExit(timeoutSeconds: Double = 30) async throws -> FastExitResult {
        let readyPath = uniquePath("ready")
        defer { try? FileManager.default.removeItem(atPath: readyPath) }

        let script = """
        import os, sys, time
        ready_path = \(pythonLiteral(readyPath))
        r, w = os.pipe()
        pid = os.fork()
        if pid == 0:
            os.close(r)
            with open(ready_path + ".tmp", "w") as f:
                f.write(str(os.getpid()))
            os.rename(ready_path + ".tmp", ready_path)
            os.write(w, b"x")
            os.close(w)
            time.sleep(300)
            os._exit(0)
        else:
            os.close(w)
            # Blocking read -- wakes the instant the child's write() lands,
            # no polling interval of root's own choosing to pad the window.
            os.read(r, 1)
            os.close(r)
            sys.exit(0)
        """

        let result = try await ProcessSupervisor.run(
            executable: "/usr/bin/python3", arguments: ["-c", script],
            workingDirectory: FileManager.default.temporaryDirectory, environment: ProcessInfo.processInfo.environment,
            timeoutSeconds: timeoutSeconds, lifecycleEventHook: nil,
            drainGracePeriodSeconds: shortDrainGracePeriodSeconds
        )
        guard result.exitCode == 0, !result.timedOut else {
            throw SetupFailure(description: "root did not exit promptly and successfully: \(result)")
        }
        let descendantPID = try readPID(at: readyPath)
        return FastExitResult(processResult: result, descendantPID: descendantPID, grandchildPID: nil)
    }

    /// Mode B: `root` -> `child` -> `grandchild`, all in the same process
    /// group. `root` blocks on the identical pipe-read handshake as
    /// `runFastParentExit`, this time waiting on the *grandchild's* own
    /// readiness signal (relayed through `child`), so both intermediate
    /// levels are guaranteed alive and blocked at the moment root exits.
    static func runFastParentExitWithGrandchild(timeoutSeconds: Double = 30) async throws -> FastExitResult {
        let childReadyPath = uniquePath("child-ready")
        let grandchildReadyPath = uniquePath("grandchild-ready")
        defer {
            try? FileManager.default.removeItem(atPath: childReadyPath)
            try? FileManager.default.removeItem(atPath: grandchildReadyPath)
        }

        let script = """
        import os, sys, time
        child_ready_path = \(pythonLiteral(childReadyPath))
        grandchild_ready_path = \(pythonLiteral(grandchildReadyPath))
        r, w = os.pipe()
        child_pid = os.fork()
        if child_pid == 0:
            os.close(r)
            gr, gw = os.pipe()
            grandchild_pid = os.fork()
            if grandchild_pid == 0:
                os.close(gr)
                with open(grandchild_ready_path + ".tmp", "w") as f:
                    f.write(str(os.getpid()))
                os.rename(grandchild_ready_path + ".tmp", grandchild_ready_path)
                os.write(gw, b"x")
                os.close(gw)
                time.sleep(300)
                os._exit(0)
            else:
                os.close(gw)
                os.read(gr, 1)
                os.close(gr)
                with open(child_ready_path + ".tmp", "w") as f:
                    f.write(str(os.getpid()))
                os.rename(child_ready_path + ".tmp", child_ready_path)
                os.write(w, b"x")
                os.close(w)
                os.waitpid(grandchild_pid, 0)
                os._exit(0)
        else:
            os.close(w)
            os.read(r, 1)
            os.close(r)
            sys.exit(0)
        """

        let result = try await ProcessSupervisor.run(
            executable: "/usr/bin/python3", arguments: ["-c", script],
            workingDirectory: FileManager.default.temporaryDirectory, environment: ProcessInfo.processInfo.environment,
            timeoutSeconds: timeoutSeconds, lifecycleEventHook: nil,
            drainGracePeriodSeconds: shortDrainGracePeriodSeconds
        )
        guard result.exitCode == 0, !result.timedOut else {
            throw SetupFailure(description: "root did not exit promptly and successfully: \(result)")
        }
        let childPID = try readPID(at: childReadyPath)
        let grandchildPID = try readPID(at: grandchildReadyPath)
        return FastExitResult(processResult: result, descendantPID: childPID, grandchildPID: grandchildPID)
    }

    /// Mode E: launches a process with the *same* executable/arguments
    /// shape `runFastParentExit`'s own descendant uses, but entirely
    /// outside anything `ProcessSupervisor` ever supervises — a real
    /// process this fixture's own cleanup (and any correct implementation)
    /// must never touch, regardless of how name/argument-similar it looks
    /// to a real supervised descendant. `release()` must be called by the
    /// test to terminate it; nothing here ever signals it automatically.
    static func spawnUnrelatedBystander() throws -> (pid: pid_t, release: () -> Void) {
        let readyPath = uniquePath("bystander-ready")
        let script = """
        import os, time
        ready_path = \(pythonLiteral(readyPath))
        with open(ready_path + ".tmp", "w") as f:
            f.write(str(os.getpid()))
        os.rename(ready_path + ".tmp", ready_path)
        time.sleep(300)
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", script]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()

        let pid: pid_t
        do {
            pid = try ReadinessHandshake.waitForPID(at: readyPath) { process.isRunning }
        } catch {
            process.terminate()
            throw error
        }
        try? FileManager.default.removeItem(atPath: readyPath)

        return (pid, {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            BoundedProcessWait.wait(process, timeoutSeconds: 10)
        })
    }

    /// Mode D: a child that installs a real `SIGTERM` handler that does
    /// nothing (`signal.signal(signal.SIGTERM, lambda *_: None)`), so a
    /// polite termination attempt provably cannot end it — only escalation
    /// to `SIGKILL` after the grace period can. Announces readiness the
    /// same way every other fixture here does.
    ///
    /// A lost startup race (see `runIgnoringSIGTERMOnce`) is retried instead of answered with a longer
    /// timeout: the timeout is also how long the test waits for the escalation, so a margin big enough for
    /// the worst load would be paid on every run, while a retry is paid only when the race is really lost.
    static func runIgnoringSIGTERM(
        timeoutSeconds: Double, terminationGracePeriodSeconds: Double,
        lifecycleEventHook: (@Sendable (ProcessSupervisor.LifecycleEvent) -> Void)? = nil
    ) async throws -> FastExitResult {
        let maxAttempts = 3
        for _ in 1 ..< maxAttempts {
            do {
                return try await runIgnoringSIGTERMOnce(
                    timeoutSeconds: timeoutSeconds, terminationGracePeriodSeconds: terminationGracePeriodSeconds,
                    lifecycleEventHook: lifecycleEventHook
                )
            } catch is LostStartupRace {
                continue
            }
        }
        return try await runIgnoringSIGTERMOnce(
            timeoutSeconds: timeoutSeconds, terminationGracePeriodSeconds: terminationGracePeriodSeconds,
            lifecycleEventHook: lifecycleEventHook
        )
    }

    private struct LostStartupRace: Error, CustomStringConvertible {
        let description: String
    }

    private static func runIgnoringSIGTERMOnce(
        timeoutSeconds: Double, terminationGracePeriodSeconds: Double,
        lifecycleEventHook: (@Sendable (ProcessSupervisor.LifecycleEvent) -> Void)?
    ) async throws -> FastExitResult {
        let readyPath = uniquePath("sigterm-ignoring-ready")
        defer { try? FileManager.default.removeItem(atPath: readyPath) }

        let script = """
        import os, signal, time
        signal.signal(signal.SIGTERM, lambda *_: None)
        ready_path = \(pythonLiteral(readyPath))
        with open(ready_path + ".tmp", "w") as f:
            f.write(str(os.getpid()))
        os.rename(ready_path + ".tmp", ready_path)
        while True:
            time.sleep(0.05)
        """

        // Unlike every other fixture here, this one cannot wait for the
        // readiness file before the clock starts: `timeoutSeconds` is what
        // forces the TERM -> grace -> KILL escalation this mode exists to
        // produce, and it begins at spawn. So the interpreter's own startup
        // is charged against the caller's timeout, and the child only
        // announces its pid if it wins that race.
        //
        // Idle, python3 starts in ~0.02s and a 1s timeout looked like a
        // 50x margin. Under a full `swift test` run — ~2400 tests, many of
        // them spawning real subprocesses, on a few real cores — that same
        // startup can exceed a second, the child is killed before it ever
        // writes the file, and `readPID` fails with a setup error that
        // looks nothing like the invariant under test. Observed for real on
        // unmodified `main`, intermittently, in full-suite runs.
        //
        // Reported as what it is, rather than letting a lost startup race
        // read as a product failure. Callers pass a timeout with enough
        // headroom that this should not fire; if it does, the message says
        // the child never announced itself, not that an invariant broke.
        let result = try await ProcessSupervisor.run(
            executable: "/usr/bin/python3", arguments: ["-c", script],
            workingDirectory: FileManager.default.temporaryDirectory, environment: ProcessInfo.processInfo.environment,
            timeoutSeconds: timeoutSeconds, terminationGracePeriodSeconds: terminationGracePeriodSeconds,
            stallDetection: nil, lifecycleEventHook: lifecycleEventHook
        )
        guard FileManager.default.fileExists(atPath: readyPath) else {
            throw LostStartupRace(description: """
            the SIGTERM-ignoring child never announced its pid within timeoutSeconds=\(timeoutSeconds)s on any \
            attempt — python3 startup lost the race against the supervisor's own deadline each time, which is a \
            machine-load artifact of this fixture, not a ProcessSupervisor failure.
            """)
        }
        let descendantPID = try readPID(at: readyPath)
        return FastExitResult(processResult: result, descendantPID: descendantPID, grandchildPID: nil)
    }

    /// Runs a long-lived root (blocks for `rootSleepSeconds`, well past any
    /// realistic test duration) that forks a child staying in the same
    /// process group, through the real `ProcessSupervisor.run`, inside a
    /// caller-cancellable `Task`. Returns the `Task` itself (still running)
    /// and `readyPath` — poll `readyPath` for the child's real PID before
    /// cancelling the task, exactly as every other fixture's own readiness
    /// handshake works, never a sleep guessing when the fork has happened.
    struct LongRunningLaunch {
        let task: Task<ProcessResult, Error>
        let readyPath: String
        let finished: CompletionFlag
    }

    static func runLongRunningWithChild(rootSleepSeconds: Double = 300) -> LongRunningLaunch {
        let readyPath = uniquePath("cancel-ready")
        let script = """
        import os, sys, time
        ready_path = \(pythonLiteral(readyPath))
        r, w = os.pipe()
        pid = os.fork()
        if pid == 0:
            os.close(r)
            with open(ready_path + ".tmp", "w") as f:
                f.write(str(os.getpid()))
            os.rename(ready_path + ".tmp", ready_path)
            os.write(w, b"x")
            os.close(w)
            time.sleep(\(rootSleepSeconds))
            os._exit(0)
        else:
            # Root's own lifetime now tracks the child's handshake: if the child
            # dies before announcing itself, root exits (EOF) and the waiter
            # sees the run end instead of waiting out the full sleep.
            os.close(w)
            if os.read(r, 1) != b"x":
                sys.exit(1)
            os.close(r)
            time.sleep(\(rootSleepSeconds))
        """
        let finished = CompletionFlag()
        let task = CompletionFlag.task(finished) {
            try await ProcessSupervisor.run(
                executable: "/usr/bin/python3", arguments: ["-c", script],
                workingDirectory: FileManager.default.temporaryDirectory, timeoutSeconds: rootSleepSeconds
            )
        }
        return LongRunningLaunch(task: task, readyPath: readyPath, finished: finished)
    }

    /// Waits for `path` — a real readiness handshake (the file only exists
    /// once a real process wrote it) with no wall-clock budget: it ends when
    /// the file appears or `producerAlive` reports the writer gone.
    static func waitForReadyFile(at path: String, producerAlive: () -> Bool) throws -> pid_t {
        try ReadinessHandshake.waitForPID(at: path, producerAlive: producerAlive)
    }

    // MARK: - Support

    private static func uniquePath(_ label: String) -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("mkit-ownership-\(label)-\(UUID().uuidString)").path
    }

    private static func readPID(at path: String) throws -> pid_t {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = pid_t(contents.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            throw SetupFailure(description: "could not read a PID from \(path)")
        }
        return pid
    }

    private static func pythonLiteral(_ value: String) -> String {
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
