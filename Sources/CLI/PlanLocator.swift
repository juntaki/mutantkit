import Foundation
import MutationModel

/// Finds the plan a report names when none was passed explicitly.
///
/// `planID` names only the parent plan: every shard and subset of it carries
/// the same one. A candidate `plan.json` therefore has to match the report's
/// work set, not just its parent:
/// - a report that records its `workUnitID` takes only a plan with exactly
///   that `workUnitID`, wherever in the search order it sits;
/// - a legacy report (no `workUnitID`) takes the single distinct work set among
///   the parent's candidates, or, when several differ, the one whose mutation
///   IDs equal the IDs the report has results for. A plan missing a mutant the
///   report has a result for is never a candidate. Anything left undecided is
///   `ambiguous`, never an arbitrary pick: the caller must name the plan.
/// A file that does not decode, or names another parent, is not a candidate.
enum PlanLocator {
    struct Found {
        let plan: MutationPlan
        let path: String
    }

    enum Outcome {
        /// No plan.json for the report's parent plan exists in the search path.
        case absent
        /// Plans for the parent exist but none is this report's work set.
        case incompatible(paths: [String])
        /// More than one distinct work set fits; an explicit plan is required.
        case ambiguous(paths: [String])
        case found(Found)

        var found: Found? {
            if case let .found(found) = self { return found }
            return nil
        }
    }

    static func narrowedPlanFileName(workUnitID: String) -> String { "plan-\(workUnitID).json" }

    /// Looks beside the report, then in the project root and its
    /// `.mutantkit` directory, then in the working directory and the root the
    /// report records. The search path is fixed; it is not widened to resolve
    /// an ambiguity.
    static func discover(for report: RunReport, reportPath: String, root: URL, workingDirectory: URL? = nil) -> Outcome {
        let reportDirectory = URL(fileURLWithPath: reportPath).deletingLastPathComponent()
        let cwd = workingDirectory ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let recordedRoot = URL(fileURLWithPath: report.projectRoot)
        let directories = [
            reportDirectory,
            root, root.appendingPathComponent(".mutantkit"),
            cwd, cwd.appendingPathComponent(".mutantkit"),
            recordedRoot, recordedRoot.appendingPathComponent(".mutantkit")
        ]
        var seen = Set<String>()
        var candidates: [Found] = []
        var files = directories.map { $0.appendingPathComponent("plan.json") }
        // The plan `run` saved when a mutant limit narrowed the supplied one.
        if let workUnitID = report.workUnitID {
            let name = narrowedPlanFileName(workUnitID: workUnitID)
            files += directories.map { $0.appendingPathComponent(name) }
        }
        for file in files {
            let candidate = file.standardizedFileURL
            guard seen.insert(candidate.path).inserted,
                  let data = try? Data(contentsOf: candidate),
                  let plan = try? MutationPlan.decode(from: data),
                  plan.planID == report.planID
            else { continue }
            candidates.append(Found(plan: plan, path: candidate.path))
        }
        guard !candidates.isEmpty else { return .absent }
        return select(from: candidates, for: report)
    }

    private static func select(from candidates: [Found], for report: RunReport) -> Outcome {
        let paths = candidates.map(\.path)
        if let workUnitID = report.workUnitID {
            // Same work set in two places is the same plan; first wins.
            guard let exact = candidates.first(where: { $0.plan.workUnitID == workUnitID }) else {
                return .incompatible(paths: paths)
            }
            return .found(exact)
        }
        let reported = Set(report.results.map(\.id))
        // A plan that lacks a mutant the report has a result for cannot be its plan.
        let candidates = candidates.filter { reported.isSubset(of: Set($0.plan.mutations.map(\.id))) }
        guard !candidates.isEmpty else { return .incompatible(paths: paths) }
        let distinct = Dictionary(grouping: candidates, by: { $0.plan.workUnitID })
        if distinct.count == 1 { return .found(candidates[0]) }
        let covering = candidates.filter { Set($0.plan.mutations.map(\.id)) == reported }
        if Set(covering.map { $0.plan.workUnitID }).count == 1 { return .found(covering[0]) }
        return .ambiguous(paths: paths)
    }
}
