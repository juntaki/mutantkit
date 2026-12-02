import MutationExecution

public extension SimulatorPool {
    /// A device whose name matches the pattern pre-ledger versions gave their clones.
    struct LegacyClone: Sendable, Equatable {
        public let udid: String
        public let name: String
    }

    /// What `cleanLegacyClones(delete:)` found and did.
    struct LegacyCloneReport: Sendable, Equatable {
        /// Devices that match the old pattern, are not booted and not recorded by any
        /// ledger session: the ones a delete removes.
        public var candidates: [LegacyClone] = []
        /// Matching devices left alone, with the reason.
        public var skipped: [String] = []
        /// UDIDs actually deleted (always empty unless `delete` was asked for).
        public var deleted: [String] = []
        public var failures: [String] = []

        public init() {}
    }

    enum LegacyCloneCleanupError: Error, CustomStringConvertible, Sendable {
        case anotherCleanupRunning
        case ledgerUnreadable(String)

        public var description: String {
            switch self {
            case .anotherCleanupRunning:
                "another legacy clone cleanup is already running; nothing was deleted"
            case let .ledgerUnreadable(detail):
                "cannot rule out that a ledger-owned clone matches (\(detail)); nothing was deleted"
            }
        }
    }

    /// Finds — and, only when `delete` is true, removes — the clones left by versions that
    /// predate the ownership ledger. Those carry no proof of creation, so this is never
    /// part of a normal run: it exists for an explicit, opt-in command.
    ///
    /// A device is a candidate only if its name matches the old pattern (`clonePrefix`), it
    /// is shut down, no ledger session of any owner records it (those are recovered or
    /// released through the ledger), and, for the pid-stamped names of the oldest versions,
    /// the stamped process is gone. Two cleanups never run at once (a cross-process lock).
    func cleanLegacyClones(delete: Bool) async throws -> LegacyCloneReport {
        guard let guardLock = try SimulatorCleanupGuard.acquire(in: cloneLedgerDirectory) else {
            throw LegacyCloneCleanupError.anotherCleanupRunning
        }
        defer { withExtendedLifetime(guardLock) {} }

        // Listed *before* the ledgers are read: a clone is recorded before it exists, so a
        // device in this listing is always covered by the names read next.
        invalidate()
        try await loadIfNeeded()
        let listed = devices.filter { $0.name.hasPrefix(Self.clonePrefix) }
        let recorded: Set<String>
        do {
            recorded = try SimulatorCloneLedger.recordedNames(in: cloneLedgerDirectory)
        } catch {
            throw LegacyCloneCleanupError.ledgerUnreadable("\(error)")
        }

        var report = LegacyCloneReport()
        for device in listed {
            if recorded.contains(device.name) {
                report.skipped.append("\(device.name) (\(device.udid)): recorded by a ledger session")
            } else if device.state != "Shutdown" {
                // Booting / Shutting Down / Creating are as live as Booted: only a settled
                // Shutdown device is safe to remove.
                report.skipped.append("\(device.name) (\(device.udid)): \(device.state), not Shutdown")
            } else if let pid = Self.legacyOwnerPID(of: device.name), Self.isOwnerRunning(pid) {
                report.skipped.append("\(device.name) (\(device.udid)): created by running process \(pid)")
            } else {
                report.candidates.append(LegacyClone(udid: device.udid, name: device.name))
            }
        }
        guard delete else { return report }

        for clone in report.candidates {
            await deleteLegacy(clone, into: &report)
        }
        return report
    }

    /// Deletes one candidate, settling its state again first: the listing is stale by now
    /// (earlier deletes took time). What remains is only the window of the delete itself.
    internal func deleteLegacy(_ clone: LegacyClone, into report: inout LegacyCloneReport) async {
        invalidate()
        if (try? await loadIfNeeded()) != nil {
            guard let current = devices.first(where: { $0.udid == clone.udid }) else {
                report.deleted.append(clone.udid)
                return
            }
            guard current.state == "Shutdown" else {
                report.skipped.append("\(clone.name) (\(clone.udid)): \(current.state) just before delete")
                return
            }
        }
        do {
            try await deleteDevice(udid: clone.udid)
            report.deleted.append(clone.udid)
        } catch {
            // Someone else (a recovery, a releasing run) may have removed it first.
            invalidate()
            if (try? await loadIfNeeded()) != nil, !devices.contains(where: { $0.udid == clone.udid }) {
                report.deleted.append(clone.udid)
            } else {
                report.failures.append("\(clone.name) (\(clone.udid)): \(error)")
            }
        }
    }

    /// Simulators exist only on macOS; elsewhere there is no process table to ask, and an owner that cannot be
    /// checked is treated as running so its clone is never removed.
    private static func isOwnerRunning(_ pid: Int32) -> Bool {
        #if canImport(Darwin)
            ProcessTree.isRunning(pid: pid)
        #else
            true
        #endif
    }

    /// The pid the oldest versions stamped after the prefix (`<prefix><pid>-<label>`).
    internal static func legacyOwnerPID(of name: String) -> Int32? {
        let rest = name.dropFirst(clonePrefix.count)
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int32(rest[rest.startIndex ..< dash])
    }
}
