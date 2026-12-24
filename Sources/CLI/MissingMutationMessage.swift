import MutationModel

/// The one wording for "this id is not in the plan I searched". A bare
/// "No mutation X in plan.json" left three questions open: which plan was
/// actually searched (a `--report` never changes that), whether a shortened
/// id was the problem (ids match in full), and how to fix it.
enum MissingMutationMessage {
    static func text(id: MutationID, plan: MutationPlan, planPath: String, reportPath: String?) -> String {
        var text = "No mutation \(id) in plan \(planPath) (\(plan.mutations.count) planned)."
        let candidates = plan.mutations.map(\.id.rawValue).filter { !id.rawValue.isEmpty && $0.hasPrefix(id.rawValue) }
        if !candidates.isEmpty {
            let shown = candidates.sorted().prefix(5).joined(separator: ", ")
            let more = candidates.count > 5 ? ", and \(candidates.count - 5) more" : ""
            text += " Ids are matched in full, not by prefix; \(candidates.count) id(s) start with that: \(shown)\(more)."
        }
        if let reportPath {
            text += " --report \(reportPath) only supplies outcomes; the mutation is looked up in the plan." +
                " Pass --plan <the plan that report was produced from> (a shard report needs its own shard plan)."
        } else {
            text += " Pass --plan <path> if the mutation belongs to another plan."
        }
        return text
    }
}
