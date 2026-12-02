import Foundation
import MutationModel

// MARK: - Deterministic ownership close-out (F3)

//
// Split from ProcessSupervisor.swift's own declaration purely to keep that
// type's body under swiftlint's type_body_length ceiling — an `extension`
// in a separate file, not a different type, so everything below still
// resolves as ProcessSupervisor.<member> and shares its full context.

extension ProcessSupervisor {
    /// The ordinary caller's `processTableReader`. Linux has no process table to read, so it gets one that is never called.
    static let defaultProcessTableReader: ProcessTree.TableReader = {
        #if canImport(Darwin)
            ProcessTree.readProcessTable()
        #else
            nil
        #endif
    }

    /// Non-reaping peek: `true` once `pid` has exited, without ever
    /// consuming its zombie entry.
    ///
    /// F3 zero-base review Finding 2: `waitpid(pid, &status, WNOHANG)` —
    /// this codebase's previous detection mechanism — reaps the instant it
    /// reports a match, immediately freeing `pid` for the kernel to recycle
    /// to a completely unrelated process. Every caller of this function is
    /// required to defer its own *real*, consuming reap until every
    /// `-pid`/process-group signal it might send has already happened —
    /// only then can such a signal never reach a process the kernel has
    /// since reassigned that same numeric pid to. `WNOWAIT` is a real,
    /// kernel-enforced guarantee of this, not another observe-then-act
    /// race pushed to a different syscall pair the way a bare
    /// `kill(pid, 0)` / `getpgid(pid)` check-then-act pair would be:
    /// verified directly (a standalone spike, not committed here) that a
    /// pid peeked this way survives a 500-process rapid spawn/reap burst
    /// completely unreused, and only becomes reusable once a real,
    /// consuming `waitpid`/`waitid` call finally reaps it.
    ///
    /// `EINTR` is retried. Any other `waitid` failure (`ECHILD`: the child is
    /// no longer ours to wait for) means the root is not running under our
    /// ownership, so it reads as exited and the checked reap (`reap`) then
    /// reports the unavailable status rather than this probe inventing one.
    static func hasExited(_ pid: pid_t) -> Bool {
        while true {
            var info = siginfo_t()
            // Zeroed: with WNOHANG and nothing to report, `waitid` returns 0 and leaves the
            // pid field untouched, which must read as "not exited".
            let rc = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if rc == 0 { return Self.childPID(of: info) == pid }
            if errno == EINTR { continue }
            return true
        }
    }

    /// The child pid a `waitid` call reported (0 when it reported nothing). Glibc exposes
    /// `si_pid` only through the `_sifields` union.
    static func childPID(of info: siginfo_t) -> pid_t {
        #if canImport(Darwin)
            info.si_pid
        #else
            info._sifields._sigchld.si_pid
        #endif
    }

    /// `detectRootExit`'s own result — see that function's doc comment for
    /// what each case here means for `runBlocking`'s own subsequent
    /// handling.
    struct RootExitDetection {
        /// `true` when `pid` had already exited on its own (peeked via
        /// `hasExited`, never reaped) before any deadline/cancellation/
        /// stall fired; `false` when this loop broke out *because* one of
        /// those fired while `pid` was still running.
        let rootExitedOnItsOwn: Bool
        let stalled: Bool
        #if canImport(Darwin)
            let observed: DescendantObservation
        #endif
    }

    /// Watches for two things at once, neither ever consuming `pid`'s zombie
    /// (see `hasExited`'s own doc comment): every descendant `pid` has ever
    /// forked, and whether `pid` itself has exited.
    ///
    /// **Why continuous descendant tracking, not a single snapshot.** The
    /// process group is the first defense but cannot be the only one:
    /// spawning the child as a group leader makes `kill(-pgid)` reach
    /// everything that stays in that group, and some things do not —
    /// SwiftPM's `swiftpm-testing-helper` puts *itself* into a new group,
    /// so the process actually running the mutated tests is unreachable
    /// that way. Measured: after killing the group of a mutant whose test
    /// loops forever, the helper survived with `PGID == PID` and
    /// `PPID == 1`, still burning half a core, and still holding the write
    /// end of our stdout pipe, so EOF never arrived and the supervisor
    /// itself blocked forever draining it. The same escape is reachable
    /// from a process that exits *promptly* too (a crash, not only a hang),
    /// so the tree must be known *before* the root is gone: ancestry is the
    /// only proof a descendant is really ours, and it disappears the
    /// instant the root exits (reparented to launchd — confirmed directly,
    /// 5/5 trials with zero variance, by
    /// `ProcessSupervisorZeroBaseReviewFindingsTests
    /// .reparentingToLaunchdIsAlreadyCompleteTheInstantRootExits`).
    /// Accumulating every identity across every scan (`pollDescendants`) is
    /// what makes that proof available *after* the root is gone:
    /// `ProcessTree.reap(_:)` re-verifies each one (PID *and* recorded start
    /// time, surviving PID reuse) against the live table before ever
    /// signalling it.
    ///
    /// **When it scans (macOS).** A fork-then-parent-exit round trip
    /// (including a fresh `python3`'s startup) measured under 10 ms, and
    /// polling at 10 ms or 5 ms missed it most of the time, so the scan has
    /// to follow a fork within about a millisecond. It used to get there by
    /// reading the whole process table every 1 ms per supervised child,
    /// idle or not. It now scans when `DescendantEvents` reports a fork in
    /// the tree (and again right after registering anything new), never
    /// sooner after the previous scan than that scan took (1 ms floor,
    /// 50 ms cap, the old poll interval's bounds), and at least every
    /// `descendantIdleScanSeconds` (50 ms, the old backed-off ceiling)
    /// when nothing forks. The delay from a fork to the scan that can see
    /// it is therefore bounded like polling's, and is usually shorter: the
    /// scan starts when the fork happens rather than at the next tick. When the event source is
    /// unavailable or a registration fails, it polls exactly as before.
    ///
    /// **The one gap this cannot close** — confirmed structurally, not just
    /// empirically, by F3's zero-base review — **is a descendant that
    /// forks, escapes its own process group, and whose parent exits before
    /// the next scan reads the table.** `NOTE_TRACK`/`NOTE_CHILD`, the one
    /// kernel primitive that could close this atomically, is `ENOTSUP` on
    /// Darwin, and `NOTE_FORK` carries no child pid; within the macOS APIs
    /// an ordinary, unprivileged CLI can use, no mechanism was found that
    /// removes this gap outright.
    /// `ProcessSupervisorZeroBaseReviewFindingsTests
    /// .groupEscapedDescendantIsUnrecoverableAfterZeroObservationWindow`
    /// pins this as a deterministic, timing-independent fact rather than a
    /// probabilistic one.
    static func detectRootExit(
        for pid: pid_t, policy: SupervisionPolicy, pollIntervalMicroseconds: inout useconds_t
    ) -> RootExitDetection {
        let stallDetection = policy.stallDetection
        let cancellationFlag = policy.cancellationFlag
        let deadline = Date().addingTimeInterval(policy.timeoutSeconds)
        #if canImport(Darwin)
            var observed = DescendantObservation()
            let events = DescendantEvents(root: pid, cancellationFlag: cancellationFlag)
            defer { events.close() }
        #endif
        func detection(rootExitedOnItsOwn: Bool, stalled: Bool) -> RootExitDetection {
            #if canImport(Darwin)
                RootExitDetection(rootExitedOnItsOwn: rootExitedOnItsOwn, stalled: stalled, observed: observed)
            #else
                RootExitDetection(rootExitedOnItsOwn: rootExitedOnItsOwn, stalled: stalled)
            #endif
        }

        // Tracks `stallDetection.progressFilePath`'s own
        // size — deliberately just a byte count, not any understanding of
        // what the file contains — resetting `lastProgressAt` whenever it
        // grows, checked no more often than `checkIntervalSeconds` so this
        // never adds meaningful overhead to the tight descendant-polling
        // loop below. `nil` `stallDetection` (every caller before Gate 3
        // Phase H10, and every caller that does not opt in) makes this
        // whole block dead code — `lastStallCheckAt`/`lastProgressSize`
        // never read, `isStalled()` never called.
        func progressFileSize() -> Int64? {
            guard let stallDetection else { return nil }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: stallDetection.progressFilePath.path) else {
                return nil
            }
            return attributes[.size] as? Int64
        }

        var lastProgressSize = progressFileSize() ?? 0
        var lastProgressAt = Date()
        var lastStallCheckAt = Date()

        func isStalled() -> Bool {
            guard let stallDetection else { return false }
            let now = Date()
            guard now.timeIntervalSince(lastStallCheckAt) >= stallDetection.checkIntervalSeconds else { return false }
            lastStallCheckAt = now
            if let currentSize = progressFileSize(), currentSize > lastProgressSize {
                lastProgressSize = currentSize
                lastProgressAt = now
                return false
            }
            return now.timeIntervalSince(lastProgressAt) >= stallDetection.stallTimeoutSeconds
        }

        while true {
            // Linux needs no ancestry: every descendant is in the attempt's cgroup (`closeOutInCgroup`).
            #if canImport(Darwin)
                events.scanIfDue(
                    of: pid, observed: &observed, policy: policy, pollIntervalMicroseconds: &pollIntervalMicroseconds
                )
            #endif
            if hasExited(pid) {
                // An on-time, non-timeout exit — the path a single
                // at-deadline snapshot could never reach at all. `pid`
                // is *not* reaped here (see `hasExited`'s own doc
                // comment) — `runBlocking` is responsible for the
                // ownership close-out and deferred final reap that
                // follow.
                return detection(rootExitedOnItsOwn: true, stalled: false)
            }

            // F3: cancellation is checked exactly like the absolute
            // deadline above it — the same break, into the same
            // ownership close-out `runBlocking` runs either way, never a
            // second, independently maintained teardown path.
            // `cancellationFlag` is set by `run(...)`'s own
            // `withTaskCancellationHandler`, from whatever thread
            // requested cancellation — this loop is the only place
            // that ever observes it, since nothing in this blocking
            // implementation has a cooperative suspension point of its
            // own (on macOS `cancel()` also wakes the `kevent` wait below).
            let stopping = Date() >= deadline || cancellationFlag.isCancelled
            let stalled = !stopping && isStalled()
            if stopping || stalled {
                #if canImport(Darwin)
                    events.scanIfRequested(
                        of: pid, observed: &observed, policy: policy, pollIntervalMicroseconds: &pollIntervalMicroseconds
                    )
                #endif
                return detection(rootExitedOnItsOwn: false, stalled: stalled)
            }
            #if canImport(Darwin)
                // A fork, the root's exit or a cancellation ends the wait early.
                var timeout = deadline.timeIntervalSinceNow
                if let stallDetection {
                    timeout = min(timeout, stallDetection.checkIntervalSeconds - Date().timeIntervalSince(lastStallCheckAt))
                }
                events.waitForChange(
                    atMostSeconds: timeout, policy: policy, pollIntervalMicroseconds: pollIntervalMicroseconds
                )
            #else
                // 1 ms baseline: Linux only peeks at the root's exit here (no process-table read).
                usleep(pollIntervalMicroseconds)
            #endif
        }
    }

    /// How the root ended, or why that cannot be known. Never a synthesized
    /// exit: `unavailable` is reported as such and never read as success or
    /// as a crash.
    enum ProcessExitObservation: Equatable {
        case exited(code: Int32)
        case signaled(signal: Int32)
        case unavailable(String)

        /// The shell-style exit code (128 + signal for a signalled process);
        /// `nil` when unavailable.
        var shellExitCode: Int32? {
            switch self {
            case let .exited(code): code
            case let .signaled(signal): 128 + signal
            case .unavailable: nil
            }
        }
    }

    /// `waitpid(2)` as `reap` calls it; a test substitutes a fake to inject
    /// `EINTR`, `ECHILD` and success.
    typealias WaitPID = @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t

    /// The one checked, consuming reap. `EINTR` is retried; any other failure
    /// (or a different pid) means the status was never observed.
    static func reap(_ pid: pid_t, waitpid wait: WaitPID = { PlatformLibc.waitpid($0, $1, $2) }) -> ProcessExitObservation {
        var status: Int32 = 0
        while true {
            let rc = wait(pid, &status, 0)
            if rc == pid { break }
            if rc < 0, errno == EINTR { continue }
            let code = errno
            let detail = rc < 0 ? " (\(String(cString: strerror(code))), errno \(code))" : ""
            return .unavailable("waitpid(\(pid)) returned \(rc)\(detail)")
        }
        if status & 0x7F == 0 { return .exited(code: (status >> 8) & 0xFF) }
        return .signaled(signal: status & 0x7F)
    }

    /// Reaps the root after close-out and returns how it ended.
    ///
    /// When close-out could not be verified because the root still had not
    /// exited after SIGKILL, it may never exit (for example, stuck in an
    /// uninterruptible sleep). A blocking `waitpid` here would then keep
    /// the unverified result, and with it the run's abort, from ever
    /// reaching the caller. So in that case the reap moves to a detached
    /// thread and the exit is reported unavailable. Until that reap
    /// completes the pid stays unreaped, so it still cannot be reused.
    static func reapRoot(pid: pid_t, cleanup: CleanupVerification, policy: SupervisionPolicy) -> ProcessExitObservation {
        let hook = policy.lifecycleEventHook
        let wait = policy.waitpid
        guard cleanup.verified || policy.rootExitProbe(pid) else {
            Thread.detachNewThread {
                if case .unavailable = reap(pid, waitpid: wait) { return }
                hook?(.finalReap(pid: pid))
            }
            return .unavailable("root pid \(pid) had not exited after SIGKILL; its reap was handed to a detached thread")
        }
        let observation = reap(pid, waitpid: wait)
        // Only a completed reap frees the pid; a failed one did not.
        if case .unavailable = observation {} else { hook?(.finalReap(pid: pid)) }
        return observation
    }

    /// Whether close-out proved containment. See `closeOutOwnedGroup`.
    struct CleanupVerification {
        let verified: Bool
        let diagnosis: String?

        static let verified = CleanupVerification(verified: true, diagnosis: nil)
    }

    /// How long the post-SIGKILL re-check waits for the kernel to finish
    /// tearing down killed processes. SIGKILL cannot be caught, so a
    /// healthy kill settles well inside this; the bound only exists so an
    /// unreadable table cannot stall close-out.
    static let postKillVerificationSeconds: Double = ToolBudgets.postKillVerificationSeconds

    /// The re-check deadline scaled for a busy host (`LoadScaledBudget`): on an
    /// oversubscribed machine the kernel finishes tearing down killed
    /// processes, and the table reads themselves, later.
    static func currentVerificationSeconds(
        sampler: LoadScaledBudget.Sampler = LoadScaledBudget.systemSampler
    ) -> Double {
        LoadScaledBudget.current(base: postKillVerificationSeconds, sampler: sampler).seconds
    }

    /// Waits for `drainGroup`, bounded by `timeoutSeconds`, but polled in
    /// short slices so a `cancellationFlag` set mid-wait is noticed
    /// promptly rather than only after the full bound elapses — unlike a
    /// single `drainGroup.wait(timeout:)` call, which
    /// `ProcessSupervisorZeroBaseReviewFindingsTests
    /// .cancellationAfterRootExitEscalatesPromptlyRatherThanWaitingOutTheDrain`
    /// measured taking the entire bound (~5s) regardless of cancellation
    /// (F3 zero-base review Finding 3).
    static func waitForDrain(
        _ drainGroup: DispatchGroup, timeoutSeconds: Double, cancellationFlag: CancellationFlag
    ) -> DispatchTimeoutResult {
        let sliceSeconds = ToolBudgets.postKillSliceSeconds
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return .timedOut }
            if drainGroup.wait(timeout: .now() + min(sliceSeconds, remaining)) == .success { return .success }
            if cancellationFlag.isCancelled { return .timedOut }
        }
    }
}
