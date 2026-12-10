import Foundation
import MutationModel

public enum EvidenceArchiveError: Error, CustomStringConvertible {
    case unwritable(path: String, underlying: String)
    /// The archive's manifest is already published: its observation set is
    /// frozen, so nothing more may be recorded or sealed.
    case sealed(runID: String)
    /// The observation belongs to another plan or work unit than the one this
    /// archive is bound to; archiving it would produce an archive the reader
    /// can only reject.
    case foreignObservation(runID: String, expected: String, actual: String)
    /// An observation for this mutation ID is already archived; the first one stands.
    case duplicate(runID: String, mutationID: String)
    /// Another live writer holds this archive.
    case writerActive(runID: String)

    public var description: String {
        switch self {
        case let .duplicate(runID, mutationID):
            "The evidence archive \(runID) already holds an observation for \(mutationID); refusing to overwrite it"

        case let .writerActive(runID):
            "The evidence archive \(runID) is being written by another run"

        case let .sealed(runID):
            "The evidence archive \(runID) is already sealed; nothing more can be written to it"

        case let .foreignObservation(runID, expected, actual):
            "The evidence archive \(runID) is bound to \(expected); refusing an observation for \(actual)"

        case let .unwritable(path, underlying):
            "Could not write the evidence archive file \(path): \(underlying)"
        }
    }
}

/// Writes the opt-in evidence archive for one run:
/// `.mutantkit/evidence/<run-id>/observations/<digest>.json` per evaluated
/// mutant, then `manifest.json` (hashes of every observation file, the
/// confirmation policy and the versions the run used) when the run is sealed.
///
/// A `runID` that is not a plain identifier (see
/// `EvidenceArchiveCodec.isValidRunID`) is replaced by a fresh one.
///
/// Every file is written atomically. A failure is thrown to the caller, which
/// reports it as an operational issue; nothing here can change a verdict, and
/// the run carries on without the archived observation.
public final class EvidenceArchiveWriter: @unchecked Sendable {
    public let runID: String
    public let directory: URL
    private let evidenceRoot: URL
    public let planID: String
    public let workUnitID: String
    private let policy: MutationVerdictVerifier.VerdictVerificationPolicy
    private let lock = NSLock()
    private var entries: [String: EvidenceArchiveManifest.Entry] = [:]
    private var isSealed = false
    private var writerLock: EvidenceArchiveLock?

    public init(
        evidenceRoot: URL, runID: String = UUID().uuidString.lowercased(), plan: MutationPlan,
        policy: MutationVerdictVerifier.VerdictVerificationPolicy
    ) {
        // A run ID that is not a single plain path component would let the
        // archive be written elsewhere; fall back to a fresh one.
        let safeRunID = EvidenceArchiveCodec.isValidRunID(runID) ? runID : UUID().uuidString.lowercased()
        self.runID = safeRunID
        self.evidenceRoot = evidenceRoot
        directory = evidenceRoot.appendingPathComponent(safeRunID)
        planID = plan.planID
        workUnitID = plan.workUnitID
        self.policy = policy
    }

    /// The archive holds full observations (working directories, test output,
    /// source diffs), so it is readable by the owner only.
    static let directoryPermissions = 0o700
    static let filePermissions = 0o600

    /// Creates `directory` and every directory between the evidence root and
    /// it owner-only, tightening ones an earlier run left more open.
    private func makePrivateDirectories(_ directory: URL) throws {
        var chain: [URL] = []
        var current = directory.standardizedFileURL
        let root = evidenceRoot.standardizedFileURL
        while current.path.count >= root.path.count {
            chain.append(current)
            if current.path == root.path { break }
            current.deleteLastPathComponent()
        }
        for url in chain.reversed() {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: Self.directoryPermissions]
            )
            try makePrivate(url, permissions: Self.directoryPermissions)
        }
    }

    private func makePrivate(_ url: URL, permissions: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    private var writeFailures = 0
    private var firstWriteFailure: String?

    /// Notes a failed `record`. Returns `true` for the first one, so the
    /// caller warns once instead of once per mutant.
    public func noteWriteFailure(_ description: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        writeFailures += 1
        if firstWriteFailure == nil { firstWriteFailure = description }
        return writeFailures == 1
    }

    /// How many observations could not be archived, and the first reason.
    public var writeFailureSummary: (count: Int, first: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (writeFailures, firstWriteFailure)
    }

    public var recordedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// Writes one mutant's raw observations and remembers its content hash.
    public func record(_ observations: MutationObservations) throws {
        let ref = observations.plannedMutation
        guard ref.planID == planID, ref.workUnitID == workUnitID else {
            throw EvidenceArchiveError.foreignObservation(
                runID: runID, expected: "work unit \(workUnitID) of plan \(planID)",
                actual: "work unit \(ref.workUnitID) of plan \(ref.planID)"
            )
        }
        let id = observations.plannedMutation.mutationID.rawValue
        let file = EvidenceArchiveCodec.fileName(forMutationID: id)
        let url = directory
            .appendingPathComponent(EvidenceArchiveCodec.observationsDirectoryName)
            .appendingPathComponent(file)
        let data: Data
        do {
            data = try EvidenceArchiveCodec.encode(EvidenceArchiveEntry(runID: runID, planID: planID, observations: observations))
        } catch {
            throw EvidenceArchiveError.unwritable(path: url.path, underlying: error.localizedDescription)
        }
        // The seal check, the file write and the bookkeeping are one step
        // under the lock, so a record cannot land after `seal` has taken its
        // snapshot of the entries.
        lock.lock()
        defer { lock.unlock() }
        try requireUnsealed()
        if entries[id] != nil || FileManager.default.fileExists(atPath: url.path) {
            throw EvidenceArchiveError.duplicate(runID: runID, mutationID: id)
        }
        do { try makePrivateDirectories(url.deletingLastPathComponent()) } catch {
            throw EvidenceArchiveError.unwritable(path: url.path, underlying: error.localizedDescription)
        }
        try acquireWriterLock()
        do {
            try data.write(to: url, options: .atomic)
            try makePrivate(url, permissions: Self.filePermissions)
        } catch {
            throw EvidenceArchiveError.unwritable(path: url.path, underlying: error.localizedDescription)
        }
        entries[id] = EvidenceArchiveManifest.Entry(mutationID: id, file: file, hash: ContentHash.of(data))
    }

    /// Withdraws a mutation's observation: a backend that hands the mutation to another one has no
    /// result for it, and the archive must describe the result the report holds.
    public func discard(mutationID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try requireUnsealed()
        guard let entry = entries[mutationID] else { return }
        let url = directory
            .appendingPathComponent(EvidenceArchiveCodec.observationsDirectoryName)
            .appendingPathComponent(entry.file)
        do { try FileManager.default.removeItem(at: url) } catch {
            throw EvidenceArchiveError.unwritable(path: url.path, underlying: error.localizedDescription)
        }
        entries[mutationID] = nil
    }

    /// Takes the archive's liveness lock before the first file lands, so an archive whose run
    /// dies unsealed is provably abandoned (`EvidenceArchivePruner`). Caller holds `lock`.
    private func acquireWriterLock() throws {
        guard writerLock == nil else { return }
        let acquired: EvidenceArchiveLock?
        do { acquired = try EvidenceArchiveLock.acquire(directory: directory, runID: runID) } catch {
            throw EvidenceArchiveError.unwritable(path: directory.path, underlying: error.localizedDescription)
        }
        guard let acquired else { throw EvidenceArchiveError.writerActive(runID: runID) }
        writerLock = acquired
    }

    /// Refuses once this writer has sealed, or when a manifest is already on
    /// disk (another writer for the same run ID sealed it). Caller holds `lock`.
    private func requireUnsealed() throws {
        let manifest = directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName)
        if isSealed || FileManager.default.fileExists(atPath: manifest.path) {
            throw EvidenceArchiveError.sealed(runID: runID)
        }
    }

    /// Writes `manifest.json`, freezing the archive, and returns what the report
    /// should record. Refuses (`EvidenceArchiveError.sealed`) a second seal.
    public func seal() throws -> EvidenceArchiveReference {
        lock.lock()
        defer { lock.unlock() }
        try requireUnsealed()
        let recorded = Array(entries.values)
        let url = directory.appendingPathComponent(EvidenceArchiveCodec.manifestFileName)
        let data: Data
        do {
            data = try EvidenceArchiveCodec.encode(EvidenceArchiveManifest(
                runID: runID, planID: planID, workUnitID: workUnitID, policy: policy, entries: recorded,
                sealedAtMilliseconds: Int64((Date().timeIntervalSince1970 * 1000).rounded())
            ))
            try makePrivateDirectories(directory)
        } catch {
            throw EvidenceArchiveError.unwritable(path: url.path, underlying: error.localizedDescription)
        }
        try acquireWriterLock()
        do {
            try data.write(to: url, options: .atomic)
            try makePrivate(url, permissions: Self.filePermissions)
        } catch {
            throw EvidenceArchiveError.unwritable(path: url.path, underlying: error.localizedDescription)
        }
        isSealed = true
        writerLock?.release()
        return EvidenceArchiveReference(
            runID: runID, workUnitID: workUnitID, manifestHash: ContentHash.of(data), entryCount: recorded.count
        )
    }
}
