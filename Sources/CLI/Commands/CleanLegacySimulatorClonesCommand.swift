import AppleBuildAdapters
import ArgumentParser
import Foundation

/// Removes simulator clones left by MutantKit versions that predate the clone ownership
/// ledger. Those clones carry no proof of who created them, so nothing deletes them
/// automatically; this command is the explicit opt-in. It lists what it would delete and
/// deletes only with `--delete`.
struct CleanLegacySimulatorClonesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clean-legacy-simulator-clones",
        abstract: "List (and with --delete, remove) simulator clones left by older MutantKit versions.",
        discussion: """
        Matches devices named like the clones older versions created \
        ("mutantkit-clone-…") that are not booted and not recorded by the current \
        clone ledger. Without --delete nothing is changed.
        """
    )

    @OptionGroup var common: CommonOptions

    @Flag(name: .long, help: "Delete the listed clones. Without it, only list them.")
    var delete = false

    func run() async throws {
        let pool = SimulatorPool(workingDirectory: common.resolvedProjectRoot)
        let report: SimulatorPool.LegacyCloneReport
        do {
            report = try await pool.cleanLegacyClones(delete: delete)
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            throw ExitCode(MutantKitExit.operationalError)
        }
        for clone in report.candidates {
            print("\(delete ? "deleting" : "would delete"): \(clone.name) (\(clone.udid))")
        }
        for line in report.skipped { print("skipped: \(line)") }
        if report.candidates.isEmpty { print("No legacy simulator clones found.") }
        if delete {
            print("Deleted \(report.deleted.count) of \(report.candidates.count) legacy clone(s).")
        } else if !report.candidates.isEmpty {
            print("Nothing deleted. Re-run with --delete to remove the \(report.candidates.count) clone(s) above.")
        }
        if !report.failures.isEmpty {
            FileHandle.standardError.write(Data(("error: could not delete: " + report.failures.joined(separator: "; ") + "\n").utf8))
            throw ExitCode(MutantKitExit.operationalError)
        }
    }
}
