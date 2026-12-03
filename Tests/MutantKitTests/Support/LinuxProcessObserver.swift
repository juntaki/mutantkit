#if os(Linux)
    import Foundation
    import Glibc
    @testable import MutationExecution

    /// What the Linux tests use to look at processes from outside the supervisor.
    ///
    /// Production Linux close-out uses the attempt's cgroup and never reads a process table, so the supervisor has no
    /// `/proc` reader. Tests still need to ask "is this pid running", "who is its parent" and "which children of mine
    /// are zombies"; this answers them with a plain `/proc/<pid>/stat` scan that fails closed (an unreadable entry is
    /// "running" / no table). It is an observer only: nothing in the product uses it.
    extension ProcessTree {
        /// `nil` when any live entry cannot be read: like the reader this replaces, an observer that cannot see a
        /// process must not report it gone. A process that exits between the directory listing and its read (`ENOENT`)
        /// is simply no longer there.
        static func readProcessTable() -> [Entry]? {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
            var entries: [Entry] = []
            for pid in names.compactMap({ pid_t($0) }) {
                switch read(pid) {
                case let .entry(entry): entries.append(entry)
                case .gone: continue
                case .unreadable: return nil
                }
            }
            return entries
        }

        static func isAlive(_ pid: pid_t) -> Bool {
            kill(pid, 0) == 0 || errno == EPERM
        }

        static func isRunning(pid: pid_t) -> Bool {
            switch read(pid) {
            case let .entry(entry): !entry.isZombie
            case .gone: false
            case .unreadable: true
            }
        }

        private enum StatRead {
            case entry(Entry), gone, unreadable
        }

        /// `pid (comm) S ppid pgrp ...`: `comm` may contain spaces and parentheses, so the fields start after the last `)`.
        private static func read(_ pid: pid_t) -> StatRead {
            let fd = open("/proc/\(pid)/stat", O_RDONLY | O_CLOEXEC)
            if fd < 0 { return errno == ENOENT || errno == ESRCH ? .gone : .unreadable }
            defer { close(fd) }
            var buffer = [UInt8](repeating: 0, count: 2048)
            var filled = 0
            while true {
                let count = Glibc.read(fd, &buffer[filled], buffer.count - filled)
                if count < 0 {
                    if errno == EINTR { continue }
                    return errno == ESRCH ? .gone : .unreadable
                }
                if count == 0 { break }
                filled += count
                if filled == buffer.count { return .unreadable }
            }
            let stat = String(decoding: buffer[..<filled], as: UTF8.self)
            guard let close = stat.lastIndex(of: ")") else { return .unreadable }
            let fields = stat[stat.index(after: close)...].split(separator: " ")
            guard fields.count > 2, let ppid = pid_t(fields[1]), let pgid = pid_t(fields[2]) else { return .unreadable }
            // The start time is not read: no Linux test uses an observer entry's `identity`.
            return .entry(
                Entry(pid: pid, ppid: ppid, pgid: pgid, startTimeSeconds: 0, startTimeMicroseconds: 0, isZombie: fields[0] == "Z")
            )
        }
    }
#endif
