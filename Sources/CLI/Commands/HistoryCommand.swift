import ArgumentParser
import Foundation
import MutationModel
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
        try OptionRules.enforce(OptionRules.integer("--limit", limit, atLeast: 1))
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
                StderrDiagnostics.error("\(error)")
            }
            throw ExitCode(MutantKitExit.operationalError)
        }
        let records = Array(all.filter { scope == nil || $0.scope == scope }.prefix(limit))

        if json {
            try JSONOutput.emit(records)
            return
        }

        guard !records.isEmpty else {
            print(all.isEmpty ? "No mutation run history recorded yet." : "No recorded runs match --scope \(scope?.rawValue ?? "").")
            return
        }

        print(Self.renderTable(records))
        if Set(records.map(\.scope)).count > 1 {
            print("\nNote: these runs cover different scopes; scores are not comparable across scope (whole = full plan).")
        }
    }

    static func renderTable(_ records: [RunHistoryRecord]) -> String {
        let formatter = ISO8601DateFormatter()
        var table = TextTable(columns: [
            .init("DATE"), .init("TESTED", alignment: .right), .init("EFFECTIVE", alignment: .right),
            .init("KILLED", alignment: .right), .init("SURVIVED", alignment: .right),
            .init("NO-COV", alignment: .right), .init("RUNTIME", alignment: .right),
            .init("INTEGRITY"), .init("SCOPE")
        ])
        for record in records {
            table.addRow([
                formatter.string(from: record.finishedAt),
                record.testedScore.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a",
                record.effectiveScore.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a",
                record.killed.map { String($0) } ?? "-",
                record.survived.map { String($0) } ?? "-",
                record.noCoverage.map { String($0) } ?? "-",
                String(format: "%.0fs", record.wallClockSeconds),
                record.integrityPassed ? "passed" : "FAILED",
                record.scope.rawValue
            ])
        }
        return table.rendered()
    }
}

extension RunHistoryScope: ExpressibleByArgument {}
