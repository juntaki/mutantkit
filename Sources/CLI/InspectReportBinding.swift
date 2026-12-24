import Foundation
import MutationModel

/// Decides whether a loaded report may supply the outcome, toolchain and
/// evidence `inspect` shows for one point of the selected plan.
///
/// A `MutationID` is content-derived, so the same ID can appear in a report of
/// another plan, shard or configuration. Joining on the ID alone would show that
/// report's verdict as this plan's mutant. The report must instead record the
/// selected plan's identity (`planID`, `workUnitID`, `configurationHash`, all
/// already written by `run`), and its result for the point must carry the same
/// plan identity and point digest. A recorded value that differs is refused; a
/// value a legacy report never recorded is `notVerifiable`, never assumed equal.
enum InspectReportBinding {
    enum Outcome {
        /// The report is bound to the plan; `result` is `nil` when it has no entry for the point yet.
        case bound(report: RunReport, result: MutationResult?)
        /// The report cannot be tied to the plan; nothing from it may be shown.
        case notVerifiable(reason: String)
    }

    enum Failure: Error, CustomStringConvertible {
        case unreadableReport(path: String, detail: String)
        case malformedReport(path: String, detail: String)
        case planMismatch(field: String, report: String, plan: String)
        case duplicateResult(count: Int)
        case pointMismatch

        /// Stable machine-readable code for `--json` error documents.
        var code: String {
            switch self {
            case .unreadableReport: "reportUnreadable"
            case .malformedReport: "reportMalformed"
            case .planMismatch: "reportPlanMismatch"
            case .duplicateResult: "reportDuplicateResult"
            case .pointMismatch: "reportPointMismatch"
            }
        }

        var remedy: String {
            switch self {
            case .unreadableReport, .malformedReport: "Check --report points at a report written by `mutantkit run`."
            default: "Pass the --plan this report ran against, or the --report of a run of this plan."
            }
        }

        var description: String {
            switch self {
            case let .unreadableReport(_, detail): detail
            case let .malformedReport(path, detail): "The report at \"\(path)\" is not a valid MutantKit report: \(detail)"
            case let .planMismatch(field, report, plan):
                "The report does not belong to this plan: its \(field) is \(report), the plan's is \(plan). "
                    + "A shard's report binds only to that shard's plan, a merged report only to the whole plan."
            case let .duplicateResult(count): "The report holds \(count) results for this mutation."
            case .pointMismatch: "The report's result describes different mutation content than the plan's point with the same ID."
            }
        }
    }

    /// Reads the report at `url`. `explicit` reports (named with `--report`) must
    /// exist; the default location may be absent (a plan-only `inspect`), but a
    /// default file that exists and cannot be decoded is still an error.
    static func load(at url: URL, explicit: Bool) throws -> RunReport? {
        guard FileManager.default.fileExists(atPath: url.path) || explicit else { return nil }
        let data: Data
        do {
            // The remedy is carried by `Failure.remedy`, so the detail omits it.
            data = try UserFile.data(at: url.path, role: "report", remedy: "")
        } catch {
            throw Failure.unreadableReport(path: url.path, detail: "\(error)")
        }
        do {
            return try RunReport.decode(from: data)
        } catch {
            throw Failure.malformedReport(path: url.path, detail: "\(error)")
        }
    }

    /// What `inspect` may show from a loaded binding: the result and toolchain only when
    /// bound, the withholding reason when not verifiable.
    struct Shown {
        var result: MutationResult?
        var toolchain: ToolchainFingerprint?
        var notVerifiable: String?
    }

    static func shown(_ outcome: Outcome?) -> Shown {
        switch outcome {
        case let .bound(report, result)?: Shown(result: result, toolchain: result == nil ? nil : report.toolchain)
        case let .notVerifiable(reason)?: Shown(notVerifiable: reason)
        case nil: Shown()
        }
    }

    /// `point` is `nil` when the ID is not a planned mutation (skipped at planning, or unknown):
    /// the report is still validated against the plan, but no result is looked up.
    static func bind(report: RunReport, plan: MutationPlan, point: MutationPoint?) throws -> Outcome {
        guard report.planID == plan.planID else {
            throw Failure.planMismatch(field: "planID", report: report.planID, plan: plan.planID)
        }
        if let workUnitID = report.workUnitID, workUnitID != plan.workUnitID {
            throw Failure.planMismatch(field: "work unit", report: workUnitID, plan: plan.workUnitID)
        }
        if let hash = report.configurationHash, hash != plan.configurationHash {
            throw Failure.planMismatch(field: "configuration hash", report: hash, plan: plan.configurationHash)
        }
        let matching = report.results.filter { $0.id == point?.id }
        if matching.count > 1 { throw Failure.duplicateResult(count: matching.count) }
        if let result = matching.first, let point {
            if result.mutationRef.pointDigest != PlannedMutationRef.pointDigest(for: point)
                || result.mutationRef.pointDigest != PlannedMutationRef.pointDigest(for: result.point) {
                throw Failure.pointMismatch
            }
            // `MutationResult` decodes a placeholder ref for a result written before refs
            // existed: that is a missing binding, not a different plan.
            if result.mutationRef.planID != plan.planID, result.mutationRef.planID != legacyPlaceholder {
                throw Failure.planMismatch(field: "result planID", report: result.mutationRef.planID, plan: plan.planID)
            }
        }
        var missing: [String] = []
        if report.workUnitID == nil { missing.append("work unit") }
        if report.configurationHash == nil { missing.append("configuration hash") }
        if let result = matching.first, result.mutationRef.planID == legacyPlaceholder { missing.append("per-result plan identity") }
        guard missing.isEmpty else {
            return .notVerifiable(
                reason: "the report predates plan binding (no recorded \(missing.joined(separator: ", "))), so it cannot be tied to this plan"
            )
        }
        return .bound(report: report, result: matching.first)
    }

    /// The fabricated plan identity `MutationResult` assigns to a legacy-decoded result.
    private static let legacyPlaceholder = "legacy-report"
}
