import ArgumentParser
import MutationModel

// Foundation is needed off Darwin only.
#if !canImport(Darwin)
    import Foundation
#endif

enum PlanFile {
    /// Reads and validates the plan at `path`. File-system and JSON-shape
    /// failures become `UserFileError`; a well-formed plan that fails
    /// `MutationPlan.decode`'s own checks (schema version, identity) keeps
    /// its specific `PlanError`.
    static func load(path: String) throws -> MutationPlan {
        try UserFile.decoded(
            at: path, role: "plan",
            remedy: "Run `mutantkit plan` first, or pass --plan <path to a plan.json>.",
            expected: "JSON `mutantkit plan` writes"
        ) { try MutationPlan.decode(from: $0) }
    }

    /// `load(path:)` for the report-consuming commands: on `--json` a failure
    /// becomes one structured error document (`planUnreadable` /
    /// `planMalformed`); on the text path the prose error is printed with the
    /// operational-error exit code.
    static func load(path: String, json: Bool) throws -> MutationPlan {
        do {
            return try load(path: path)
        } catch {
            guard json else {
                return try MutantKitExit.onFailure { throw error }
            }
            var isNotAPlan = false
            if (error as? UserFileError)?.underlying is DecodingError { isNotAPlan = true }
            try JSONOutput.emitError(
                code: isNotAPlan ? "planMalformed" : "planUnreadable",
                message: "Could not read the plan at \"\(path)\" as a MutantKit JSON plan: \(error)",
                remedy: "Check --plan points at a real plan.json written by `mutantkit plan`."
            )
            throw ExitCode(MutantKitExit.operationalError)
        }
    }
}
