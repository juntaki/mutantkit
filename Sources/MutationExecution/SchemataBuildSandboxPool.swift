import MutationModel

/// The long-lived build sandboxes a schemata run reuses from one chunk to the next.
///
/// A chunk's build is the whole package: built in a sandbox at a path SwiftPM has never seen it recompiles every
/// module, but built again in the same path after another chunk it recompiles only the files whose bytes changed
/// (the lowering keeps every chunk's declarations identical, so that is a handful of function bodies). The reuse is
/// SwiftPM's own incremental build in a stable absolute path; nothing here caches build output.
///
/// A slot is leased to exactly one chunk at a time. A chunk holds its lease until it has returned, which is after
/// every lane clone of the slot's sandbox is destroyed, so the next chunk can never rewrite a sandbox something is
/// still cloning or running in. That ordering is the lease protocol itself, not timing.
///
/// Fail closed: a slot is reused only when its `Key` equals the chunk's, and any build, receipt, timeout,
/// cancellation or abort failure `taint`s it, which destroys the sandbox on release so the next chunk starts cold.
actor SchemataBuildSandboxPool {
    /// Everything that can change what an incremental build in a slot would reuse.
    struct Key: Hashable, Sendable {
        /// Compiler, Xcode and SDK identity (`ToolchainFingerprint`).
        let toolchainHash: SHA256Digest
        /// Build configuration, flags and arguments (`Configuration.buildIdentityHash`).
        let buildArgumentsHash: SHA256Digest
        /// Digest of the sandbox input closure: Package.swift, Package.resolved, every manifest and source file.
        let inputClosureDigest: String
    }

    struct Lease: Sendable {
        let id: String
        let key: Key
        /// `true` when the slot's sandbox was built in before; `false` when it starts cold.
        let isWarm: Bool
        /// The slot's build-state paths as the previous chunk's build left them (before its tests ran); `nil` when cold.
        let recordedBuildState: Set<String>?
    }

    private enum State { case idle, leased, tainted }

    private struct Slot {
        let key: Key
        var state: State
        /// Build-state paths right after the last chunk build in this slot; `nil` until a build was recorded.
        var recordedBuildState: Set<String>?
    }

    private var slots: [String: Slot] = [:]
    private var nextIndex = 0
    /// Slots whose directory could not be deleted yet.
    private var undestroyed: Set<String> = []
    private let namePrefix: String

    init(namePrefix: String) {
        self.namePrefix = namePrefix
    }

    /// A slot for a chunk with `key`: an idle slot with the same key (warm), else a new one whose directory is
    /// emptied first (cold). Idle slots with another key are destroyed.
    func lease(key: Key, workspaces: WorkspaceManager) async throws -> Lease {
        // Decided and recorded before the first `await`, so another chunk's lease never sees a half-made choice.
        // A slot with no recorded build state cannot say what a test left in it, so it is not reusable either.
        let mismatched = slots.filter {
            $0.value.state == .idle && ($0.value.key != key || $0.value.recordedBuildState == nil)
        }.map(\.key).sorted()
        for id in mismatched { slots[id] = nil }
        let warm = slots.filter { $0.value.state == .idle && $0.value.key == key }.map(\.key).min()
        let id: String
        if let warm {
            id = warm
            slots[id]?.state = .leased
        } else {
            id = "\(namePrefix)-build\(nextIndex)"
            nextIndex += 1
            slots[id] = Slot(key: key, state: .leased, recordedBuildState: nil)
        }
        for stale in mismatched { await destroy(stale, workspaces: workspaces) }
        if warm != nil {
            return Lease(id: id, key: key, isWarm: true, recordedBuildState: slots[id]?.recordedBuildState)
        }
        do {
            // A directory a killed run left under this name carries a build state no key vouches for.
            try await workspaces.destroyExistingSandbox(id: id)
        } catch {
            slots[id] = nil
            undestroyed.insert(id)
            throw error
        }
        return Lease(id: id, key: key, isWarm: false, recordedBuildState: nil)
    }

    /// The slot's build state right after a chunk's build: what the next chunk keeps; anything a test adds is pruned.
    func recordBuildState(_ lease: Lease, _ paths: Set<String>) {
        if slots[lease.id] != nil { slots[lease.id]?.recordedBuildState = paths }
    }

    /// The slot's build state can no longer be trusted: its sandbox is destroyed when the lease is released.
    func taint(_ lease: Lease) {
        if slots[lease.id] != nil { slots[lease.id]?.state = .tainted }
    }

    /// Ends a lease: a clean slot becomes idle, a tainted one is destroyed.
    func release(_ lease: Lease, workspaces: WorkspaceManager) async {
        guard let slot = slots[lease.id] else { return }
        if slot.state == .tainted {
            slots[lease.id] = nil
            await destroy(lease.id, workspaces: workspaces)
        } else {
            slots[lease.id]?.state = .idle
        }
    }

    /// Destroys every slot, and retries every earlier failed deletion; the run is over.
    func drain(workspaces: WorkspaceManager) async {
        let ids = Set(slots.keys).union(undestroyed).sorted()
        slots = [:]
        undestroyed = []
        for id in ids { await destroy(id, workspaces: workspaces) }
    }

    /// Deletes a slot's directory. A failure is remembered, not lost: `drain` tries again.
    private func destroy(_ id: String, workspaces: WorkspaceManager) async {
        do {
            try await workspaces.destroyExistingSandbox(id: id)
            undestroyed.remove(id)
        } catch {
            undestroyed.insert(id)
        }
    }

    /// Slot ids currently held, for tests.
    func slotIDs() -> [String] { slots.keys.sorted() }
}

/// A chunk's slot in the pool: carried by its `ChunkExecutionState` so a recovery rebuild recreates the same slot.
struct SchemataBuildSlot: Sendable {
    let lease: SchemataBuildSandboxPool.Lease
    let pool: SchemataBuildSandboxPool
}

enum SchemataBuildSlotError: Error {
    /// A warm lease that carries no recorded build state; the slot is replaced by a cold one.
    case warmSlotWithoutRecord
}
