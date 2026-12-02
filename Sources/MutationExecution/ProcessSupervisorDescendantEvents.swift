#if canImport(Darwin)
    import Darwin
    import Foundation
    import MutationModel

    extension ProcessSupervisor {
        /// Decides when `detectRootExit` reads the process table: when a supervised process forks, instead of
        /// every millisecond.
        ///
        /// A `kqueue` with `EVFILT_PROC` `NOTE_FORK | NOTE_EXIT` on the root and on every descendant a scan has
        /// found, plus `EVFILT_USER` for cancellation. The kernel posts `NOTE_FORK` to the parent for `fork`,
        /// `vfork` and `posix_spawn` alike, and a registration survives `exec`. It carries no child pid
        /// (`NOTE_TRACK` is `ENOTSUP` on Darwin), so an event never decides ownership: it only makes the loop scan,
        /// and the scan's ancestry walk from the live root is still the only thing that attributes a process.
        /// A wrong or stale registration (a pid reused between the scan that found it and `watch`) can therefore
        /// cause an extra scan, never an attribution or a signal.
        ///
        /// Every pid is registered *before* the scan that relies on it: the root here, before the first scan; a
        /// newly found descendant right after the scan that found it, followed by another scan (at most one scan's
        /// duration later, like polling's interval). So when the loop blocks with no scan requested, every running
        /// descendant whose ancestry was intact at the last scan is registered, and any
        /// later fork anywhere in the tree is either posted by a registered parent or made by a process that such
        /// a fork created, which the scan that fork's event triggers will find.
        ///
        /// `reliable` turns `false` when the queue cannot be created or a registration fails for any reason other
        /// than `ESRCH` (that process is already gone, so it can fork nothing): the loop then polls exactly as it
        /// did before events existed.
        final class DescendantEvents {
            private let queue: Int32
            private let cancellationFlag: CancellationFlag
            private(set) var reliable: Bool
            /// The root's `NOTE_EXIT` arrived, or the root was already gone when registered.
            private(set) var rootExitSignalled = false
            private let root: pid_t
            private static let userEventIdent: UInt = 1
            /// A scan is due as soon as spacing allows: a fork was posted, something new was just registered, or
            /// the last read failed. Initially `true`: nothing has been scanned since the root was registered.
            private var scanRequested = true
            private var lastScanEnded = Date.distantPast
            private var scanSpacing = ProcessSupervisor.baselineSeconds

            private static var maximumSpacing: Double { Double(ProcessSupervisor.maxPollIntervalMicroseconds) / 1_000_000 }

            init(root: pid_t, cancellationFlag: CancellationFlag) {
                self.root = root
                self.cancellationFlag = cancellationFlag
                queue = kqueue()
                reliable = queue >= 0
                guard reliable else { return }
                var user = kevent(
                    ident: Self.userEventIdent, filter: Int16(EVFILT_USER), flags: UInt16(EV_ADD | EV_CLEAR),
                    fflags: 0, data: 0, udata: nil
                )
                if kevent(queue, &user, 1, nil, 0, nil) != 0 {
                    reliable = false
                    return
                }
                let queue = queue
                cancellationFlag.installWaker {
                    var trigger = kevent(
                        ident: Self.userEventIdent, filter: Int16(EVFILT_USER), flags: 0,
                        fflags: UInt32(NOTE_TRIGGER), data: 0, udata: nil
                    )
                    _ = kevent(queue, &trigger, 1, nil, 0, nil)
                }
                // Already gone (`ESRCH`): its exit was posted before this registration could see it.
                if !register(root), reliable { rootExitSignalled = true }
            }

            /// Scans when one is due: always while events are unreliable (the old polling), at least every
            /// `descendantIdleScanSeconds`, and on request once `scanSpacing` has passed since the last scan.
            func scanIfDue(
                of pid: pid_t, observed: inout DescendantObservation, policy: SupervisionPolicy,
                pollIntervalMicroseconds: inout useconds_t
            ) {
                let sinceScan = Date().timeIntervalSince(lastScanEnded)
                guard !reliable || sinceScan >= policy.descendantIdleScanSeconds || (scanRequested && sinceScan >= scanSpacing)
                else { return }
                scan(of: pid, observed: &observed, policy: policy, pollIntervalMicroseconds: &pollIntervalMicroseconds)
            }

            /// Before the loop stops for the deadline, a cancellation or a stall, with the root still alive: runs a
            /// scan that was requested but held back by spacing, so a fork already posted is still seen (polling
            /// scanned on every pass before these checks).
            func scanIfRequested(
                of pid: pid_t, observed: inout DescendantObservation, policy: SupervisionPolicy,
                pollIntervalMicroseconds: inout useconds_t
            ) {
                // A fork posted during the last scan may still be queued: collect it without waiting.
                if reliable, wait(timeoutSeconds: 0) { scanRequested = true }
                guard scanRequested else { return }
                scan(of: pid, observed: &observed, policy: policy, pollIntervalMicroseconds: &pollIntervalMicroseconds)
            }

            private func scan(
                of pid: pid_t, observed: inout DescendantObservation, policy: SupervisionPolicy,
                pollIntervalMicroseconds: inout useconds_t
            ) {
                let known = observed.identities
                let gaps = observed.samplingGaps
                let scanStarted = Date()
                ProcessSupervisor.pollDescendants(
                    of: pid, observed: &observed, readTable: policy.processTableReader,
                    pollIntervalMicroseconds: &pollIntervalMicroseconds
                )
                lastScanEnded = Date()
                // At most half the time scanning, from the last scan alone: carried-over backoff would relax only
                // as scans run, and with events they run rarely, so one slow scan would hold back the scan of a
                // fork long after the table got cheap to read again.
                scanSpacing = min(max(lastScanEnded.timeIntervalSince(scanStarted), ProcessSupervisor.baselineSeconds), Self.maximumSpacing)
                // Registered before the next scan, which is due because a process registered only now may already
                // have forked. A failed read observed nothing, so it is retried like a fork.
                let found = observed.identities.subtracting(known)
                if reliable {
                    for identity in found {
                        _ = register(identity.pid)
                    }
                }
                scanRequested = !found.isEmpty || observed.samplingGaps > gaps
            }

            /// Waits until the next scan is due, or `atMostSeconds` (the deadline or the next stall check). Polls as
            /// before (the adaptive interval) while events are unreliable, and every 1 ms while the root's exit has
            /// been posted but `waitid` does not report it yet.
            func waitForChange(atMostSeconds: Double, policy: SupervisionPolicy, pollIntervalMicroseconds: useconds_t) {
                let untilScan = !reliable
                    ? Double(pollIntervalMicroseconds) / 1_000_000
                    : rootExitSignalled ? ProcessSupervisor.baselineSeconds
                    : (scanRequested ? scanSpacing : policy.descendantIdleScanSeconds) - Date().timeIntervalSince(lastScanEnded)
                if wait(timeoutSeconds: min(untilScan, atMostSeconds)) { scanRequested = true }
            }

            /// `false` when `pid` is already gone (`ESRCH`); any other failure makes the source unreliable.
            /// A descendant's pid may still have a knote of an earlier process with that pid whose `NOTE_EXIT` is
            /// not yet collected; `EV_ADD` would modify that one, so it is deleted first (failure ignored).
            private func register(_ pid: pid_t) -> Bool {
                if pid != root {
                    var stale = kevent(
                        ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_DELETE), fflags: 0, data: 0, udata: nil
                    )
                    _ = kevent(queue, &stale, 1, nil, 0, nil)
                }
                var change = kevent(
                    ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_CLEAR),
                    fflags: UInt32(NOTE_FORK) | NOTE_EXIT, data: 0, udata: nil
                )
                while kevent(queue, &change, 1, nil, 0, nil) != 0 {
                    if errno == EINTR { continue }
                    if errno != ESRCH { reliable = false }
                    return false
                }
                return true
            }

            /// Blocks until an event or `timeoutSeconds`. Returns `true` when the loop must scan: a watched process
            /// forked, or the queue failed (the source is then unreliable and the loop polls).
            private func wait(timeoutSeconds: Double) -> Bool {
                // Never negative, and bounded so the conversion below cannot trap (callers pass at most the idle scan).
                let seconds = min(max(timeoutSeconds, 0), 3600)
                guard reliable else {
                    usleep(useconds_t(min(seconds, 1) * 1_000_000))
                    return false
                }
                var timeout = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - seconds.rounded(.down)) * 1_000_000_000))
                var received = Array(repeating: kevent(ident: 0, filter: 0, flags: 0, fflags: 0, data: 0, udata: nil), count: 16)
                let count = kevent(queue, nil, 0, &received, Int32(received.count), &timeout)
                if count < 0 {
                    if errno != EINTR { reliable = false }
                    return true
                }
                var forked = false
                for event in received.prefix(Int(count)) where event.filter == Int16(EVFILT_PROC) {
                    if event.fflags & UInt32(NOTE_FORK) != 0 { forked = true }
                    if event.fflags & NOTE_EXIT != 0, event.ident == UInt(root) { rootExitSignalled = true }
                }
                return forked
            }

            /// Detaches the cancellation waker (so it can never trigger a reused descriptor) and closes the queue.
            func close() {
                guard queue >= 0 else { return }
                cancellationFlag.removeWaker()
                Darwin.close(queue)
            }
        }
    }
#endif
