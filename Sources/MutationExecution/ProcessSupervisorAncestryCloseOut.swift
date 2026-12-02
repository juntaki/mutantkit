#if canImport(Darwin)
    import Darwin
    import Foundation
    import MutationModel

    // MARK: - macOS close-out: process-table ancestry (Linux uses the attempt's cgroup, see ProcessSupervisorCgroupCloseOut.swift)

    extension ProcessSupervisor {
        /// Times `ProcessTree.descendantIdentities(of:)`, accumulates whatever
        /// it finds into `observed` (never replaces — see `detectRootExit`'s
        /// own doc comment for why *continuous* accumulation across every poll,
        /// not a single snapshot, is what makes ancestry-based ownership
        /// survive `pid` exiting), and adapts `pollIntervalMicroseconds`
        /// (doubling, capped at `maxPollIntervalMicroseconds`, relaxing back
        /// toward the 1 ms baseline once polls are cheap again) so a poll that
        /// meaningfully exceeds the current interval — a large process table
        /// under real system load — backs this loop off gracefully instead of
        /// hammering an already-slow `sysctl` at a fixed cadence regardless of
        /// what that cadence now actually costs. Shared by `detectRootExit` and
        /// `closeOutOwnedGroup`, the two places that poll descendants.
        static func pollDescendants(
            of pid: pid_t, observed: inout DescendantObservation, readTable: ProcessTree.TableReader,
            pollIntervalMicroseconds: inout useconds_t
        ) {
            let pollStarted = Date()
            if let found = ProcessTree.descendantIdentities(of: pid, readTable: readTable) {
                observed.identities.formUnion(found)
            } else {
                observed.samplingGaps += 1
            }
            let pollDurationMicroseconds = Date().timeIntervalSince(pollStarted) * 1_000_000
            if pollDurationMicroseconds > Double(pollIntervalMicroseconds) {
                pollIntervalMicroseconds = min(pollIntervalMicroseconds * 2, maxPollIntervalMicroseconds)
            } else if pollIntervalMicroseconds > baselinePollIntervalMicroseconds {
                pollIntervalMicroseconds = max(pollIntervalMicroseconds / 2, baselinePollIntervalMicroseconds)
            }
        }

        /// What continuous ancestry polling has learned. `samplingGaps` counts
        /// polls whose process-table read failed: a descendant that escaped and
        /// was reparented during such a poll is unrecoverable afterwards, so any
        /// gap means containment of escaped descendants cannot be proven (the
        /// group-based cleanup still runs).
        struct DescendantObservation {
            var identities: Set<ProcessTree.ProcessIdentity> = []
            var samplingGaps = 0
        }

        /// TERM -> bounded grace -> KILL if still alive, on the process group
        /// `pid` leads plus every individually tracked `observed` identity.
        ///
        /// Safe to call regardless of whether `pid` has already exited (an
        /// unreaped zombie — `detectRootExit` returned
        /// `rootExitedOnItsOwn == true`) or is still running (a real
        /// timeout/cancellation while it was still alive): the caller must not
        /// have reaped `pid` yet either way (see `hasExited`'s own doc
        /// comment) — every signal below happens strictly before the caller's
        /// own final, consuming reap, so `pid` cannot have been recycled to an
        /// unrelated process, let alone an unrelated process-group leader, by
        /// the time any of them are sent.
        ///
        /// Unconditional, never shortcut to "nothing in `observed` looks
        /// alive, skip the group signal": `kill(-pid, ...)` reaches every
        /// process-group member by PGID alone, including a same-group
        /// descendant continuous polling never individually observed — the
        /// same real gap `ProcessSupervisorResidueTests
        /// .promptExitReapsAChildInTheSameGroup`'s own fixture (a `tail -f
        /// ... /dev/null` that never touches the supervised pipe) exists to
        /// pin, and the reason this must never be reduced to "only signal
        /// what `observed` already contains."
        ///
        /// Every exit sends a group SIGKILL, and is only reported verified if a
        /// bounded re-check afterwards reads the process table and finds the
        /// root exited, no tracked descendant running and no other member of
        /// the root's process group running. An unreadable table, or a survivor
        /// at the end of `postKillVerificationSeconds`, returns
        /// `verified == false` — never a silent success. `allDead()` before the
        /// kill is not enough on its own: it sees only the root and `observed`,
        /// and with nothing observed it never reads the table.
        static func closeOutOwnedGroup(
            pid: pid_t, observed: inout DescendantObservation, policy: SupervisionPolicy,
            pollIntervalMicroseconds: inout useconds_t
        ) -> CleanupVerification {
            let verification = closeOutAndVerify(
                pid: pid, observed: &observed, policy: policy, pollIntervalMicroseconds: &pollIntervalMicroseconds
            )
            // A failed ancestry sample is a hole no later check can fill, so a
            // clean final sample must not claim universal containment.
            guard observed.samplingGaps > 0, verification.verified else { return verification }
            return CleanupVerification(
                verified: false,
                diagnosis: """
                \(observed.samplingGaps) process-table sample(s) failed while tracking the descendants of pid \(pid); a \
                descendant that escaped its process group during a missed sample cannot be found afterwards, so \
                containment is unproven (the process group itself is verified empty)
                """
            )
        }

        private static func closeOutAndVerify(
            pid: pid_t, observed: inout DescendantObservation, policy: SupervisionPolicy,
            pollIntervalMicroseconds: inout useconds_t
        ) -> CleanupVerification {
            let readTable = policy.processTableReader
            // `ProcessTree.isRunning`, not `isAlive`: a descendant this process
            // is not the real OS parent of (a grandchild, reparented to
            // launchd once its own direct parent also exits) only ever gets
            // reaped by launchd's own, unpredictably timed pass — `isAlive`
            // reports a zombie as "alive" until that happens, which measurably
            // kept this grace loop waiting out its *entire* configured period
            // on every call, even for a descendant SIGTERM had already and
            // successfully killed seconds earlier. See `ProcessTree.isRunning`'s
            // own doc comment. An unreadable process table reads as "still
            // running", so a failed `sysctl` escalates to SIGKILL, never skips it.
            func allDead() -> Bool {
                guard policy.rootExitProbe(pid) else { return false }
                let table = readTable()
                return !observed.identities.contains { ProcessTree.isRunning($0, in: table) }
            }
            // `allDead()` sees only the root and `observed`, so a close-out it
            // ends before SIGKILL still sends the group SIGKILL: a same-group
            // descendant polling never observed, and that ignores SIGTERM, would
            // otherwise outlive a close-out reported verified. The same re-check
            // as the escalation path then confirms the group really emptied.
            // Safe for the same reason as every signal here: `pid` is still
            // unreaped.
            func groupKillThenVerify() -> CleanupVerification {
                kill(-pid, SIGKILL)
                policy.lifecycleEventHook?(.groupSignal(pid: pid, signal: SIGKILL))
                return verifyAfterKill(
                    pid: pid, observed: observed.identities, everyIdentityChecked: true, readTable: readTable,
                    rootExitProbe: policy.rootExitProbe,
                    verificationSeconds: policy.postKillVerificationSeconds ?? currentVerificationSeconds()
                )
            }

            // Politely first, to the group and to anything that left it —
            // `signal(_:_:)` re-verifies provenance before this ever reaches a
            // stale/reused PID, so a SIGTERM is exactly as safe to send here as
            // the SIGKILL below.
            kill(-pid, SIGTERM)
            policy.lifecycleEventHook?(.groupSignal(pid: pid, signal: SIGTERM))
            ProcessTree.signal(observed.identities, SIGTERM, readTable: readTable)

            guard !allDead() else { return groupKillThenVerify() }
            let graceDeadline = Date().addingTimeInterval(policy.terminationGracePeriodSeconds)
            while Date() < graceDeadline, !allDead() {
                pollDescendants(
                    of: pid, observed: &observed, readTable: readTable, pollIntervalMicroseconds: &pollIntervalMicroseconds
                )
                if allDead() { break }
                // F3 zero-base review Finding 3: a cancellation arriving
                // mid-grace must not sit out the remainder of
                // `terminationGracePeriodSeconds` when it is *this same
                // escalation* already in flight — escalate to KILL
                // immediately rather than waiting out a SIGTERM grace that
                // cancellation itself has already decided not to honor.
                if policy.cancellationFlag.isCancelled { break }
                usleep(pollIntervalMicroseconds)
            }
            guard !allDead() else { return groupKillThenVerify() }

            kill(-pid, SIGKILL)
            policy.lifecycleEventHook?(.groupSignal(pid: pid, signal: SIGKILL))
            let everyIdentityChecked = ProcessTree.reap(observed.identities, readTable: readTable)
            return verifyAfterKill(
                pid: pid, observed: observed.identities, everyIdentityChecked: everyIdentityChecked, readTable: readTable,
                rootExitProbe: policy.rootExitProbe,
                verificationSeconds: policy.postKillVerificationSeconds ?? currentVerificationSeconds()
            )
        }

        /// The bounded re-check after SIGKILL. `everyIdentityChecked == false`
        /// means `reap` had to skip at least one identity because it could not
        /// read the table; that identity may still be running unsignalled, so
        /// it is reported even if a later read succeeds and shows nothing.
        ///
        /// Besides `observed`, this lists the root's process group by PGID, so
        /// a same-group member polling never saw is caught too. A member forked
        /// while the group SIGKILL was being delivered can escape it, so a
        /// running member found here gets the group SIGKILL again before the
        /// next read. That is safe because `pid` is still unreaped, so no
        /// unrelated process can lead a group with that ID.
        private static func verifyAfterKill(
            pid: pid_t, observed: Set<ProcessTree.ProcessIdentity>, everyIdentityChecked: Bool,
            readTable: ProcessTree.TableReader, rootExitProbe: (pid_t) -> Bool,
            verificationSeconds: Double
        ) -> CleanupVerification {
            let deadline = Date().addingTimeInterval(verificationSeconds)
            // A sample that read the table is positive evidence of what was
            // still running; a later unreadable sample must not erase it, or a
            // transient `sysctl` failure on the last read hides the survivor
            // the diagnosis exists to name.
            var lastReadProblem: String?
            var unreadableSamplesSinceRead = 0
            while true {
                if let table = readTable() {
                    let groupSurvivors = ProcessTree.runningGroupMembers(pid, excluding: pid, in: table)
                    let survivors = Set(observed.filter { ProcessTree.isRunning($0, in: table) }.map(\.pid))
                        .union(groupSurvivors.map(\.pid))
                    if survivors.isEmpty, rootExitProbe(pid) {
                        if everyIdentityChecked { return .verified }
                        return CleanupVerification(
                            verified: false,
                            diagnosis: """
                            SIGKILL escalation skipped at least one tracked descendant of pid \(pid) because the process table \
                            could not be read to verify its identity, so its termination is unproven
                            """
                        )
                    }
                    if !groupSurvivors.isEmpty { kill(-pid, SIGKILL) }
                    let survivorPIDs = survivors.sorted().map(String.init).joined(separator: ", ")
                    lastReadProblem = survivors.isEmpty ? "root pid \(pid) had not exited" : "still running: \(survivorPIDs)"
                    unreadableSamplesSinceRead = 0
                } else {
                    unreadableSamplesSinceRead += 1
                }
                if Date() >= deadline { break }
                usleep(ToolBudgets.postKillSampleMicroseconds)
            }
            let lastProblem: String
            if let lastReadProblem {
                lastProblem = unreadableSamplesSinceRead == 0
                    ? lastReadProblem
                    : "\(lastReadProblem); the last \(unreadableSamplesSinceRead) sample(s) of the process table could not be read"
            } else {
                lastProblem = "the process table could not be read"
            }
            return CleanupVerification(
                verified: false,
                diagnosis: """
                descendant cleanup of pid \(pid) could not be verified \(String(format: "%.1f", verificationSeconds))s \
                after SIGKILL (\(lastProblem))
                """
            )
        }
    }
#endif
