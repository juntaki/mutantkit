#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif
import Foundation
@testable import MutationExecution
import Testing

/// F3 zero-base review (HEAD `08e8b019a176646c2f5bb42300f562ba1c9dc26e`) raised
/// three blocking findings before approval. See the review response report
/// for the full writeup (real `swiftpm-testing-helper` process-tree
/// capture, the `kqueue`/`EVFILT_PROC`/`NOTE_TRACK` bounded spike, and the
/// `waitid(WNOWAIT)` PID-reuse spike).
///
/// Findings 2 and 3 are regression tests here, expected to stay GREEN —
/// both landed a production fix. Finding 1's own permanent RED proof lives
/// separately, excluded from the default suite on purpose: see
/// `Tests/MutantKitTests/Diagnostics
/// /ProcessSupervisorEscapedDescendantOwnershipBoundaryDiagnostic.swift`'s
/// own doc comment for why a documented implementation *boundary* does not
/// belong in the same suite as a *regression* the codebase is expected to
/// keep fixed.
@Suite("F3 zero-base review: blocking findings", .subprocessExclusive)
struct ProcessSupervisorZeroBaseReviewFindingsTests {
    // MARK: - Finding 1: group-escaped descendant ownership boundary (supporting fact)

    /// Independent confirmation of the claim
    /// `EscapedDescendantOwnershipBoundaryDiagnostic
    /// .groupEscapedDescendantIsUnrecoverableAfterZeroObservationWindow`
    /// (see `Tests/MutantKitTests/Diagnostics/`, excluded from the default
    /// suite — see that file's own doc comment for why) depends on:
    /// once root has exited (reaped), the escaped child's own `ppid` is
    /// already `1` (launchd), not root's pid -- reparenting happens at
    /// (or effectively immediately after) the parent's exit, not at the
    /// parent's later reaping. 5 trials, no retry: this is not a timing
    /// race being measured for "how often" -- it is checking whether the
    /// fact ever fails to hold at all.
    @Test("Reparenting to launchd is already complete by the time root has been reaped, every time")
    func reparentingToLaunchdIsAlreadyCompleteTheInstantRootExits() throws {
        for _ in 0 ..< 5 {
            let resultsPath = TestTemp.root
                .appendingPathComponent("mkit-zbr-f1-reparent-\(UUID().uuidString)").path
            defer { try? FileManager.default.removeItem(atPath: resultsPath) }

            let script = """
            import os, time
            r, w = os.pipe()
            pid = os.fork()
            if pid == 0:
                os.close(r)
                os.setpgid(0, 0)
                with open(\(ProcessFixtureSupport.pythonLiteral(resultsPath)) + ".tmp", "w") as f:
                    f.write(str(os.getpid()))
                os.rename(\(ProcessFixtureSupport.pythonLiteral(resultsPath)) + ".tmp", \(ProcessFixtureSupport.pythonLiteral(resultsPath)))
                os.write(w, b"x")
                os.close(w)
                time.sleep(1.0)
                os._exit(0)
            else:
                # Root exits only after the child's pid file exists, so the file
                # is there by construction once root has been reaped.
                os.close(w)
                os.read(r, 1)
                os._exit(0)
            """
            #if canImport(Darwin)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = ["-c", script]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                let rootPID = process.processIdentifier
            #else
                // Foundation's Process.waitUntilExit on Linux does not return at root's exit while
                // a descendant still runs, so root is spawned and reaped directly.
                let rootPID = try Self.spawnAndReap(script)
            #endif

            let childPID = try ReadinessHandshake.readPID(at: resultsPath)
            defer { if ProcessTree.isAlive(childPID) { kill(childPID, SIGKILL) } }

            #if canImport(Darwin)
                var info = kinfo_proc()
                var size = MemoryLayout<kinfo_proc>.stride
                var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, childPID]
                let rc = sysctl(&name, UInt32(name.count), &info, &size, nil, 0)
                #expect(rc == 0, "could not read the child's own process-table entry")
                #expect(
                    info.kp_eproc.e_ppid == 1,
                    """
                    the escaped child's ppid must already be launchd (1), confirming reparenting happens at root's exit, \
                    not at root's later reaping
                    """
                )
            #else
                // Linux reparents to init or the nearest subreaper, not necessarily pid 1.
                let table = try #require(ProcessTree.readProcessTable(), "could not read the process table")
                let entry = try #require(table.first { $0.pid == childPID }, "could not find the child's own process-table entry")
                #expect(
                    entry.ppid != rootPID,
                    "the escaped child must already be reparented away from the exited root, not at root's later reaping"
                )
            #endif
        }
    }

    // MARK: - Finding 2: PID-reuse safety (deterministic event-ordering, not forced reuse)

    /// F3 zero-base review Finding 2. Forcing an *actual* PID-reuse
    /// collision on demand is not something any portable API can do —
    /// no syscall lets a caller request a specific PID from the kernel —
    /// so this proves the actual safety property instead: every `-pid`
    /// process-group signal `ProcessSupervisor` ever sends for a given
    /// `pid` happens strictly before that `pid`'s own final, consuming
    /// reap (`waitpid`) — the reap that is the only thing that ever makes
    /// `pid` recyclable. If that ordering always holds, no group signal
    /// can ever reach a process the kernel has since reassigned that same
    /// numeric pid to, regardless of how fast or slow real PID recycling
    /// happens to be on any given machine.
    ///
    /// Passes a `lifecycleEventHook` (see `ProcessSupervisor.LifecycleEvent`'s
    /// own doc comment — a per-invocation closure threaded through
    /// `SupervisionPolicy`, never process-global mutable state, so this
    /// test's own log cannot be corrupted by, or corrupt, any concurrently
    /// running `ProcessSupervisor` invocation elsewhere in the binary) to
    /// record every `.groupSignal`/`.finalReap` event this one invocation
    /// emits — real production code paths, not simulated. Still grouped by
    /// `pid` below regardless, since a hook only ever observes its own
    /// invocation's events anyway, matching how `runBlocking` itself never
    /// mixes pids within a single run.
    ///
    /// Drives `ProcessSupervisorOwnershipFixture.runIgnoringSIGTERM` (Mode
    /// D) specifically because it is the one existing fixture guaranteed to
    /// produce *both* a TERM and a KILL `.groupSignal` event for the same
    /// pid (a SIGTERM-ignoring child forces the full TERM -> grace -> KILL
    /// escalation) — the richest ordering this invariant could actually be
    /// violated by, not just the single-TERM common case.
    @Test("No -pid process-group signal is ever sent after that pid's own final reap")
    func noGroupSignalEverFollowsThatPidsFinalReap() async throws {
        final class EventLog: @unchecked Sendable {
            private var events: [ProcessSupervisor.LifecycleEvent] = []
            private let lock = NSLock()
            func record(_ event: ProcessSupervisor.LifecycleEvent) {
                lock.lock()
                events.append(event)
                lock.unlock()
            }

            var snapshot: [ProcessSupervisor.LifecycleEvent] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }
        }

        let log = EventLog()

        // `timeoutSeconds` is the fixture child's entire budget for
        // interpreter startup as well as announcing its pid (see
        // `runIgnoringSIGTERM`'s own comment), charged against the same
        // clock that triggers this mode's TERM escalation — python3
        // startup competes with the supervisor's own deadline for real.
        // Raised 1 -> 5 once already for exactly this reason; **real public
        // CI evidence (2026-09-10) showed 5s still insufficient** under
        // genuine runner load, not merely a hypothetical margin concern.
        // Raised again, this time with real headroom (5 -> 20, a 4x jump,
        // not another incremental nudge) precisely because "just raise the
        // number a little" already failed once — a rare full-suite CI run
        // with unusually slow python3 startup is exactly the tail case a
        // generous constant is supposed to absorb, not something to keep
        // re-tuning by small increments. Nothing here measures the
        // timeout's value — the assertions below are about signal
        // *ordering* — so the added wall time is paid only in the (rare)
        // case that startup is genuinely slow; the escalation and log
        // assertions below are unaffected by the fixture's own budget.
        let outcome = try await ProcessSupervisorOwnershipFixture.runIgnoringSIGTERM(
            timeoutSeconds: 6, terminationGracePeriodSeconds: 1, // a lost startup race is retried by the fixture
            lifecycleEventHook: { log.record($0) }
        )
        defer { if ProcessTree.isAlive(outcome.descendantPID) { kill(outcome.descendantPID, SIGKILL) } }

        #expect(outcome.processResult.timedOut)
        #expect(outcome.processResult.terminatingSignal == SIGKILL)

        let events = log.snapshot
        var pidsWithSignalsAfterTheirOwnReap: Set<pid_t> = []
        var sawGroupSignal = false
        var sawFinalReap = false
        var reapedPids: Set<pid_t> = []
        for event in events {
            switch event {
            case let .groupSignal(pid, _):
                sawGroupSignal = true
                if reapedPids.contains(pid) { pidsWithSignalsAfterTheirOwnReap.insert(pid) }
            case let .finalReap(pid):
                sawFinalReap = true
                reapedPids.insert(pid)
            }
        }

        #expect(sawGroupSignal, "this scenario must exercise at least one group signal for the assertion below to mean anything")
        #expect(sawFinalReap, "this scenario must exercise at least one final reap for the assertion below to mean anything")
        #expect(
            pidsWithSignalsAfterTheirOwnReap.isEmpty,
            """
            a -pid group signal was sent for a pid after that same pid's own final reap: \
            \(pidsWithSignalsAfterTheirOwnReap) -- events: \(events)
            """
        )
    }

    // MARK: - Finding 3: cancellation after root has already exited

    /// F3 zero-base review Finding 3, made deterministic via
    /// `CancellationAfterRootExitFixture`'s real-fact polling (never a
    /// sleep guess) for "root has already exited and been reaped by the
    /// supervisor's own `wait(for:policy:)`." Cancellation is issued only
    /// after that fact is confirmed, landing the cancellation squarely in
    /// `runBlocking`'s post-exit drain wait -- a window
    /// `cancellationFlag` is never consulted in today.
    ///
    /// The contract this pins: cancellation must trigger the *same*
    /// SIGTERM -> grace -> SIGKILL escalation a timeout already uses,
    /// bounded by `terminationGracePeriodSeconds` (set to 1s here) --
    /// **not** silently fall back to waiting out the passive post-exit
    /// drain window (`drainGracePeriodSeconds` = 5s, plus a further
    /// unconditional 2s second-wait in the current ownership-close-out
    /// code = up to ~7s), which is what actually happens today because
    /// nothing after `wait(for:policy:)` returns ever checks
    /// `cancellationFlag` again.
    ///
    /// `elapsed < 4` is the RED assertion: comfortably above what a
    /// correct 1s-grace escalation should take even under real scheduling
    /// jitter, comfortably below the ~7s the current unconditional,
    /// cancellation-blind drain wait actually takes. This is a real,
    /// documented timeout boundary being measured (`terminationGracePeriodSeconds`),
    /// the same class of assertion `ProcessSupervisorOwnershipTests
    /// .sigtermIgnoringChildEscalatesToSIGKILL`'s own `elapsed >= 1 + 2`
    /// already makes -- not a race being hidden behind a stopwatch.
    @Test("Cancelling after root has already exited must trigger prompt owned-tree escalation, not wait out the passive drain window")
    func cancellationAfterRootExitEscalatesPromptlyRatherThanWaitingOutTheDrain() async throws {
        let started = try CancellationAfterRootExitFixture.startAndWaitUntilRootHasExited(
            terminationGracePeriodSeconds: 1
        )
        defer { if ProcessTree.isAlive(started.childPID) { kill(started.childPID, SIGKILL) } }

        // Root is now confirmed gone (fact-polled, not guessed) -- the
        // supervisor is inside, or about to enter, the post-exit drain.
        #expect(
            ProcessTree.isRunning(pid: started.childPID),
            "the descendant holding the pipe must still be alive at the moment of cancellation for this to test anything"
        )

        let cancelledAt = Date()
        started.task.cancel()

        var thrown: Error?
        do {
            _ = try await started.task.value
        } catch {
            thrown = error
        }
        let elapsed = Date().timeIntervalSince(cancelledAt)

        #expect(thrown is CancellationError, "expected CancellationError, got \(String(describing: thrown))")
        #expect(
            elapsed < 4,
            """
            cancellation after root's exit took \(elapsed)s -- a correct implementation escalates the owned tree \
            within terminationGracePeriodSeconds (1s here); ~7s means cancellation was never observed and the \
            passive drain window ran to completion instead
            """
        )
        #expect(
            !ProcessTree.isRunning(pid: started.childPID),
            "the descendant holding the pipe must be torn down as part of cancellation, not left running"
        )
    }

    // MARK: - Satisfiable positive invariant: the root process itself is always reaped

    /// One of the small set of *satisfiable* ownership invariants F3's own
    /// zero-base review asked to keep in the default suite regardless of
    /// Finding 1's own, separately-scoped boundary (the root process
    /// itself is never the thing that boundary is about — only a
    /// descendant that both escapes its process group *and* forks within
    /// the same instant the root exits is): whatever else happens, the
    /// one process `ProcessSupervisor.run` itself spawned is always fully
    /// reaped by the time it returns — not merely killed, not left as an
    /// unreaped zombie holding its own pid reserved forever.
    ///
    /// Real-fact checked, not inferred from `ProcessResult` alone: root
    /// announces its own pid via the same handshake-file convention every
    /// other fixture here uses, and the test independently confirms — via
    /// a second, non-consuming `waitid(..., WNOWAIT)` peek of its own,
    /// mirroring production's own `ProcessSupervisor.hasExited` — that the
    /// pid no longer refers to *any* process at all (not even a zombie)
    /// once `run` has returned.
    @Test("The supervised root process itself is always fully reaped by the time run(...) returns")
    func rootProcessIsAlwaysFullyReapedWhenRunReturns() async throws {
        let rootPidPath = TestTemp.root
            .appendingPathComponent("mkit-zbr-root-reaped-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: rootPidPath) }

        let script = """
        import os
        with open(\(ProcessFixtureSupport.pythonLiteral(rootPidPath)) + ".tmp", "w") as f:
            f.write(str(os.getpid()))
        os.rename(\(ProcessFixtureSupport.pythonLiteral(rootPidPath)) + ".tmp", \(ProcessFixtureSupport.pythonLiteral(rootPidPath)))
        """
        let result = try await ProcessSupervisor.run(
            executable: "/usr/bin/python3", arguments: ["-c", script],
            workingDirectory: TestTemp.root, timeoutSeconds: 10
        )
        #expect(result.succeeded)

        // root wrote the file before exiting, and run(...) returned only after root exited
        let rootPID = try ReadinessHandshake.readPID(at: rootPidPath)
        var info = siginfo_t()
        let rc = waitid(P_PID, id_t(rootPID), &info, WEXITED | WNOHANG | WNOWAIT)
        #expect(
            !(rc == 0 && ProcessSupervisor.childPID(of: info) == rootPID),
            "root's own pid (\(rootPID)) still refers to a live-or-zombie process after run(...) returned -- it was not fully reaped"
        )
    }

    #if !canImport(Darwin)
        /// Runs `python3 -c script` with no stdio and returns its pid once it has exited and been reaped.
        private static func spawnAndReap(_ script: String) throws -> pid_t {
            var actions = posix_spawn_file_actions_t()
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
                posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0)
            }
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] = ["python3", "-c", script].map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            let rc = posix_spawn(&pid, "/usr/bin/python3", &actions, nil, argv, environ)
            try #require(rc == 0, "posix_spawn failed: \(rc)")
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            return pid
        }
    #endif

    // MARK: - Support
}
