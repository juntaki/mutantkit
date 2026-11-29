import ArgumentParser
import Foundation
import Reporting

struct HistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "history",
        abstract: "Show mutation score and runtime history recorded by previous runs."
    )

    @OptionGroup var common: CommonOptions

    @Option(name: .long, help: "Maximum number of recent runs to show.")
    var limit = 20

    @Option(name: .long, help: "Only show runs of this scope: whole, diff, partial or unknown (default: all, each labelled).")
    var scope: RunHistoryScope?

    @Flag(name: .long, help: "Emit history as JSON instead of a text table.")
    var json = false

    func run() throws {
        let store = RunHistoryStore(
            root: common.resolvedProjectRoot.appendingPathComponent(".mutantkit/history")
        )
        let all: [RunHistoryRecord]
        do {
            all = try store.load()
        } catch {
            // Unreadable is not empty: say so and fail.
            if json {
                try JSONOutput.emitError(
                    code: "historyUnreadable", message: "\(error)",
                    remedy: "Check that .mutantkit/history is a readable directory."
                )
            } else {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            }
            throw ExitCode(MutantKitExit.operationalError)
        }
        let records = Array(all.filter { scope == nil || $0.scope == scope }.prefix(max(0, limit)))

        if json {
            try JSONOutput.emit(records)
            return
        }

        guard !records.isEmpty else {
            print(all.isEmpty ? "No mutation run history recorded yet." : "No recorded runs match --scope \(scope?.rawValue ?? "").")
            return
        }

        let formatter = ISO8601DateFormatter()
        print("DATE                         TESTED   EFFECTIVE  KILLED  SURVIVED  NO-COV  RUNTIME  INTEGRITY  SCOPE")
        for record in records {
            let tested = record.testedScore.map { String(format: "%6.1f%%", $0 * 100) } ?? "   n/a "
            let effective = record.effectiveScore.map { String(format: "%6.1f%%", $0 * 100) } ?? "   n/a "
            let killed = record.killed.map { String($0) } ?? "-"
            let survived = record.survived.map { String($0) } ?? "-"
            let noCoverage = record.noCoverage.map { String($0) } ?? "-"
            let runtime = String(format: "%.0fs", record.wallClockSeconds)
            print("\(formatter.string(from: record.finishedAt))  \(tested)  \(effective)  \(killed)  \(survived)  \(noCoverage)  \(runtime)  \(record.integrityPassed ? "passed" : "FAILED")  \(record.scope.rawValue)")
        }
        if Set(records.map(\.scope)).count > 1 {
            print("\nNote: these runs cover different scopes; scores are not comparable across scope (whole = full plan).")
        }
    }
}

extension RunHistoryScope: ExpressibleByArgument {}
