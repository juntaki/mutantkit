#if os(Linux)
    import Foundation
    import Glibc
    import MutationModel

    extension ProcessSupervisor {
        /// Linux close-out: stop everything the attempt started and prove it, using only its cgroup.
        ///
        /// SIGTERM goes to the root's process group, then the attempt gets the termination grace period to become
        /// unpopulated (`cgroup.events` wakes the wait; nothing is scanned). Whatever is left, and anything that escaped
        /// the group, is killed atomically with `cgroup.kill`. The close-out is verified only if the cgroup then reads
        /// `populated 0`, the root has exited, and every member it had to hold was held. Any failure to write the kill,
        /// to read the state, to open or inspect a member (`AttemptCgroup.unaccounted`), or a process that survives, is
        /// unverified: an infrastructure result, never a verdict.
        static func closeOutInCgroup(pid: pid_t, cgroup: AttemptCgroup?, policy: SupervisionPolicy) -> CleanupVerification {
            guard let cgroup else {
                return CleanupVerification(verified: false, diagnosis: "no attempt cgroup holds the descendants of pid \(pid)")
            }
            kill(-pid, SIGTERM)
            policy.lifecycleEventHook?(.groupSignal(pid: pid, signal: SIGTERM))
            // Members that left the group (setsid, daemonizing) get the polite signal too; the pidfds are kept so the
            // close-out can confirm each of them is gone.
            cgroup.signalMembers(SIGTERM, excluding: pid)

            let graceDeadline = Date().addingTimeInterval(policy.terminationGracePeriodSeconds)
            let graceOutcome = cgroup.waitUnpopulated(until: graceDeadline, cancelled: { policy.cancellationFlag.isCancelled })
            // Unconditional, like the group kill on the other platforms: the root's group, then everything in the cgroup.
            kill(-pid, SIGKILL)
            policy.lifecycleEventHook?(.groupSignal(pid: pid, signal: SIGKILL))
            if graceOutcome != true { cgroup.pinMembers(excluding: pid) }
            let killError = cgroup.kill()
            guard killError == 0 else {
                return CleanupVerification(
                    verified: false,
                    diagnosis: "cgroup.kill of the attempt of pid \(pid) failed: \(String(cString: strerror(killError))) (errno \(killError))"
                )
            }
            let seconds = policy.postKillVerificationSeconds ?? currentVerificationSeconds()
            switch cgroup.waitUnpopulated(until: Date().addingTimeInterval(seconds)) {
            case true?:
                return verifyEmptied(pid: pid, cgroup: cgroup, policy: policy, budgetSeconds: seconds)
            case false?:
                return CleanupVerification(
                    verified: false,
                    diagnosis: "descendant cleanup of pid \(pid) could not be verified \(String(format: "%.1f", seconds))s after cgroup.kill (processes still in its cgroup: \((cgroup.processIDs() ?? []).map(String.init).joined(separator: ", ")))"
                )
            case nil:
                return CleanupVerification(verified: false, diagnosis: "cgroup.events of the attempt of pid \(pid) could not be read")
            }
        }

        /// The cgroup reads empty. Before calling that verified, confirm what is pinned is gone and the root has exited.
        /// Both are checked with a bounded wait, because the kernel empties the cgroup of an exiting task a moment
        /// before it shows as exited.
        private static func verifyEmptied(
            pid: pid_t, cgroup: AttemptCgroup, policy: SupervisionPolicy, budgetSeconds: Double
        ) -> CleanupVerification {
            let settle = Date().addingTimeInterval(budgetSeconds)
            while cgroup.runningPinned() > 0, Date() < settle { usleep(ToolBudgets.postKillSampleMicroseconds) }
            if cgroup.runningPinned() > 0 {
                // Running although the cgroup is empty: it moved itself out. It is killed, but whatever it started after
                // leaving is unknown, so the attempt is not contained.
                cgroup.killPinned()
                return CleanupVerification(
                    verified: false,
                    diagnosis: "a process of the attempt of pid \(pid) moved itself out of the attempt's cgroup; it was killed, but its later children cannot be accounted for"
                )
            }
            // The cgroup is empty, but a member the close-out could not hold could have moved itself out unseen.
            if let first = cgroup.unaccounted.first {
                return CleanupVerification(
                    verified: false,
                    diagnosis: "the close-out of pid \(pid) could not account for every member of its attempt (\(cgroup.unaccounted.count) problem(s), first: \(first))"
                )
            }
            while !policy.rootExitProbe(pid), Date() < settle { usleep(ToolBudgets.postKillSampleMicroseconds) }
            return policy.rootExitProbe(pid)
                ? .verified
                : CleanupVerification(verified: false, diagnosis: "root pid \(pid) had not exited after SIGKILL although its cgroup is empty")
        }
    }
#endif
