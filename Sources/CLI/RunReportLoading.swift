import ArgumentParser
import MutationModel

// Foundation is needed off Darwin only.
#if !canImport(Darwin)
    import Foundation
#endif

extension RunReport {
    /// Reads and decodes a report from disk for the report-consuming commands.
    ///
    /// On `--json` a missing or malformed file becomes one structured error
    /// document (`reportUnreadable` / `reportMalformed`) and the
    /// operational-error exit code; on the text path `MutantKitExit.onFailure`
    /// prints the thrown prose and maps it to the same exit code.
    /// `role` names the file in the message ("report", "baseline report") and
    /// `remedy` is the matching hint, so every command shares one error shape.
    static func load(
        path: String,
        json: Bool,
        role: String = "report",
        remedy: String = "Check --report points at a real report.json written by `mutantkit run`."
    ) throws -> RunReport {
        do {
            return try UserFile.decoded(
                at: path, role: role, remedy: remedy, expected: "JSON `mutantkit run` writes"
            ) { try RunReport.decode(from: $0) }
        } catch {
            guard json else {
                return try MutantKitExit.onFailure {
                    throw error
                }
            }
            let code = (error as? UserFileError)?.underlying is DecodingError ? "reportMalformed" : "reportUnreadable"
            try JSONOutput.emitError(
                code: code,
                message: "Could not read the \(role) at \"\(path)\" as a MutantKit JSON report: \(error)",
                remedy: remedy
            )
            throw ExitCode(MutantKitExit.operationalError)
        }
    }
}
