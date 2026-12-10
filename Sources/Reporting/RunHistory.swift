import Foundation
import MutationModel

/// What part of a plan one history record's score covers. A trend over "the
/// project" may only use `.whole` records of one plan family; every other
/// scope is a different population and must be labelled, never averaged in.
public enum RunHistoryScope: String, Codable, Sendable, Hashable, CaseIterable {
    /// The plan's full work set (a plain run, or a merge of all shards).
    case whole
    /// The plan was narrowed to a diff (`outsideDiff` mutants were skipped at
    /// planning time): complete for that diff, not for the project.
    case diff
    /// A narrowed work unit of a larger plan (a shard or a subset), or a plan
    /// whose mutant budget or include filter dropped candidates.
    case partial
    /// A record written before scope was recorded; never assumed whole.
    case unknown

    /// Scope of a report produced from `plan`. A narrowed plan, or one whose
    /// budget or include filter dropped candidates (`.budgetExceeded` or
    /// `.notIncluded` skips), is `.partial`
    /// whatever else it is; otherwise a plan with diff-skipped mutants is
    /// `.diff`. A shard written before `parentWorkUnitID` existed carries no
    /// marker and cannot be told from a whole plan.
    public init(plan: MutationPlan) {
        if let parent = plan.parentWorkUnitID, parent != plan.workUnitID {
            self = .partial
        } else if plan.skipped.contains(where: { $0.reason == .budgetExceeded || $0.reason == .notIncluded }) {
            self = .partial
        } else if plan.skipped.contains(where: { $0.reason == .outsideDiff }) {
            self = .diff
        } else {
            self = .whole
        }
    }
}

/// Why a history directory could not be read. An absent directory is NOT an
/// error (no run has recorded yet); anything else is, and must not be shown
/// as an empty history.
public struct RunHistoryReadError: Error, CustomStringConvertible, Sendable {
    public let directory: String
    public let underlying: String
    public var description: String { "could not read run history at \(directory): \(underlying)" }
}

public struct RunHistoryRecord: Codable, Sendable, Hashable {
    /// `SchemaVersion.runHistoryRecord` for records written now. A record with
    /// no such key predates it (version 1 shape: no identity or scope) and is
    /// kept, with `scope == .unknown`. A version newer than this build knows is
    /// rejected, not guessed at.
    public let schemaVersion: Int
    /// Unique per recorded run (also the file's identity); `nil` for a legacy
    /// record.
    public let runID: String?
    public let planID: String
    /// `MutationPlan.workUnitID` of the work this score covers; `nil` for a
    /// legacy record.
    public let workUnitID: String?
    public let scope: RunHistoryScope
    public let finishedAt: Date
    public let integrityPassed: Bool
    public let testedScore: Double?
    public let effectiveScore: Double?
    public let killed: Int?
    public let survived: Int?
    public let noCoverage: Int?
    public let wallClockSeconds: Double
    public let toolVersion: String
    public let toolCommitSHA: String?

    /// `plan` is the plan the report ran against (a merge's whole plan, a
    /// shard's own plan): the only source of the record's scope.
    public init(report: RunReport, plan: MutationPlan, runID: String = UUID().uuidString.lowercased()) {
        schemaVersion = SchemaVersion.runHistoryRecord
        self.runID = runID
        planID = report.planID
        workUnitID = report.workUnitID ?? plan.workUnitID
        scope = RunHistoryScope(plan: plan)
        finishedAt = report.finishedAt
        integrityPassed = report.integrity.passed
        testedScore = report.score?.tested
        effectiveScore = report.score?.effective
        killed = report.score?.killed
        survived = report.score?.survived
        noCoverage = report.score?.noCoverage
        wallClockSeconds = max(0, report.finishedAt.timeIntervalSince(report.startedAt))
        toolVersion = report.toolchain.toolVersion
        toolCommitSHA = report.toolchain.toolCommitSHA
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, runID, planID, workUnitID, scope, finishedAt, integrityPassed
        case testedScore, effectiveScore
        case killed, survived, noCoverage, wallClockSeconds, toolVersion, toolCommitSHA
    }

    public enum DecodingFailure: Error, CustomStringConvertible {
        case unsupportedSchemaVersion(Int)
        case invalidValue(String)
        public var description: String {
            switch self {
            case let .unsupportedSchemaVersion(version):
                "schemaVersion \(version) is newer than this build understands (\(SchemaVersion.runHistoryRecord))"
            case let .invalidValue(field): "invalid value for \(field)"
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard (1 ... SchemaVersion.runHistoryRecord).contains(version) else {
            throw DecodingFailure.unsupportedSchemaVersion(version)
        }
        schemaVersion = version
        // Scope and identity exist only from version 2: an older record's work
        // set is unknown and stays marked so, whatever its file claims.
        runID = version >= 2 ? try container.decodeIfPresent(String.self, forKey: .runID) : nil
        workUnitID = version >= 2 ? try container.decodeIfPresent(String.self, forKey: .workUnitID) : nil
        scope = version >= 2 ? try container.decode(RunHistoryScope.self, forKey: .scope) : .unknown
        planID = try container.decode(String.self, forKey: .planID)
        finishedAt = try container.decode(Date.self, forKey: .finishedAt)
        integrityPassed = try container.decode(Bool.self, forKey: .integrityPassed)
        testedScore = try container.decodeIfPresent(Double.self, forKey: .testedScore)
        effectiveScore = try container.decodeIfPresent(Double.self, forKey: .effectiveScore)
        killed = try container.decodeIfPresent(Int.self, forKey: .killed)
        survived = try container.decodeIfPresent(Int.self, forKey: .survived)
        noCoverage = try container.decodeIfPresent(Int.self, forKey: .noCoverage)
        wallClockSeconds = try container.decode(Double.self, forKey: .wallClockSeconds)
        toolVersion = try container.decode(String.self, forKey: .toolVersion)
        toolCommitSHA = try container.decodeIfPresent(String.self, forKey: .toolCommitSHA)
        try validate()
    }

    private func validate() throws {
        for (name, score) in [("testedScore", testedScore), ("effectiveScore", effectiveScore)] {
            if let score, !(0 ... 1).contains(score) { throw DecodingFailure.invalidValue(name) }
        }
        for (name, count) in [("killed", killed), ("survived", survived), ("noCoverage", noCoverage)] {
            if let count, count < 0 { throw DecodingFailure.invalidValue(name) }
        }
        guard wallClockSeconds.isFinite, wallClockSeconds >= 0 else {
            throw DecodingFailure.invalidValue("wallClockSeconds")
        }
    }
}

/// Stores one JSON file per run. Separate files make concurrent writers safe:
/// there is no shared JSON array to truncate or rewrite, and a partially-written
/// file is ignored by readers rather than corrupting the whole history.
public struct RunHistoryStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Writes one new file named by the record's own `runID`, published whole
    /// (never a truncated record under its final name). Never replaces an
    /// existing file: two runs (e.g. sibling shards finishing in the same
    /// millisecond) have distinct run IDs and so distinct files, and a run ID
    /// that is somehow recorded twice fails loudly instead of overwriting.
    public func record(_ report: RunReport, plan: MutationPlan) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let record = RunHistoryRecord(report: report, plan: plan)
        let timestamp = Int(record.finishedAt.timeIntervalSince1970 * 1000)
        let url = root.appendingPathComponent("\(timestamp)-\(record.runID ?? "").json")
        let data = try MutationPlan.encoder().encode(record)
        // Complete-then-publish: the final name never holds a partial file, and
        // `moveItem` refuses to replace an existing record.
        let staging = root.appendingPathComponent(".staging-\(record.runID ?? "")")
        try data.write(to: staging)
        do {
            try FileManager.default.moveItem(at: staging, to: url)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// Newest first. An absent directory is an empty history; an existing
    /// directory that cannot be listed throws `RunHistoryReadError`.
    public func load(limit: Int? = nil) throws -> [RunHistoryRecord] {
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch {
            throw RunHistoryReadError(directory: root.path, underlying: "\(error)")
        }

        var records = entries.compactMap { url -> RunHistoryRecord? in
            guard url.pathExtension == "json" else { return nil }
            do {
                return try MutationPlan.decoder().decode(RunHistoryRecord.self, from: Data(contentsOf: url))
            } catch {
                // Best-effort history: a record this build cannot read does
                // not fail the command, but it is never silent.
                StderrDiagnostics.warning("could not read history record \(url.lastPathComponent), skipping it (\(error))")
                return nil
            }
        }
        records.sort { $0.finishedAt > $1.finishedAt }
        if let limit { return Array(records.prefix(max(0, limit))) }
        return records
    }
}
