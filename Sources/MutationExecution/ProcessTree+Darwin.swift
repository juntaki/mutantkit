#if canImport(Darwin)
    import Darwin

    extension ProcessTree {
        /// `sysctl(3)` as `readProcessTable` calls it; a test substitutes a fake
        /// to exercise a table that shrinks or grows between the size and fill
        /// calls, or a short/torn fill.
        typealias SysctlCall = (
            _ name: UnsafeMutablePointer<Int32>, _ nameLength: UInt32, _ old: UnsafeMutableRawPointer?,
            _ oldLength: UnsafeMutablePointer<Int>, _ new: UnsafeMutableRawPointer?, _ newLength: Int
        ) -> Int32

        /// Headroom added to the sized buffer so a table that grows a little
        /// between the size and fill calls still fits.
        static let tableHeadroomEntries = 32

        /// The kernel process table, or `nil` when it could not be read — never
        /// an empty table standing in for a failed read. Only the bytes the
        /// fill call actually returned are parsed: a table that shrank between
        /// the two calls yields fewer entries, never zero-filled ones, and a
        /// returned length that is not a whole number of records is unreadable.
        static func readProcessTable() -> [Entry]? {
            readProcessTable(sysctl: { Darwin.sysctl($0, $1, $2, $3, $4, $5) })
        }

        /// How many size+fill rounds one read makes. The kernel reports `ENOMEM`
        /// from the fill call when the table grew past the buffer after it was
        /// sized, which is routine while a loaded host forks heavily; the
        /// documented remedy is to size again and retry. Each round doubles the
        /// headroom, so a burst that outgrows one round still fits the next.
        static let tableFillRounds = 5

        static func readProcessTable(sysctl call: SysctlCall) -> [Entry]? {
            var headroom = tableHeadroomEntries
            for _ in 0 ..< tableFillRounds {
                switch readProcessTableOnce(sysctl: call, headroomEntries: headroom) {
                case let .table(entries): return entries
                case .failed: return nil
                case .grew: headroom *= 2
                }
            }
            return nil
        }

        private enum TableRead {
            case table([Entry])
            case grew
            case failed
        }

        private static func readProcessTableOnce(sysctl call: SysctlCall, headroomEntries: Int) -> TableRead {
            var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
            let stride = MemoryLayout<kinfo_proc>.stride

            var length = 0
            guard call(&name, UInt32(name.count), nil, &length, nil, 0) == 0, length > 0 else { return .failed }

            let capacity = length / stride + headroomEntries
            var buffer = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
            var filled = capacity * stride
            let result = buffer.withUnsafeMutableBytes { raw in
                call(&name, UInt32(name.count), raw.baseAddress, &filled, nil, 0)
            }
            if result != 0 { return errno == ENOMEM ? .grew : .failed }
            guard filled > 0, filled <= capacity * stride, filled % stride == 0 else { return .failed }

            // `p_stat == SZOMB` (5, `<sys/proc.h>`, not imported into Swift by
            // the Darwin module) is the kernel's zombie marker: exited, occupying
            // its table entry only until reaped.
            let zombieState: Int8 = 5
            return .table(buffer.prefix(filled / stride).map {
                Entry(
                    pid: $0.kp_proc.p_pid, ppid: $0.kp_eproc.e_ppid, pgid: $0.kp_eproc.e_pgid,
                    startTimeSeconds: $0.kp_proc.p_starttime.tv_sec, startTimeMicroseconds: Int32($0.kp_proc.p_starttime.tv_usec),
                    isZombie: $0.kp_proc.p_stat == zombieState
                )
            })
        }
    }
#endif
