import ArgumentParser
import Foundation
import MutationModel
import MutationPlanner
import Reporting

struct MergeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "merge",
        abstract: "Combine shard reports into one report."
    )

    @OptionGroup var common: CommonOptions

    @Argument(help: "The shard reports to merge.")
    var reports: [String]

    @Option(name: .long, help: "The original, unsharded plan. Needed to check that every mutant came back.")
    var plan = "plan.json"

    @Option(name: [.customLong("output"), .customShort("o")], help: "Where to write the merged JSON report.")
    var output = "report.json"

    func run() async throws {
        let loadedPlan = try MutantKitExit.onFailure {
            try PlanFile.load(path: plan)
        }
        let loaded = try MutantKitExit.onFailure {
            try reports.map { path in
                try RunReport.load(
                    path: path, json: false, role: "shard report",
                    remedy: "Pass the report.json files written by each shard's `mutantkit run`."
                )
            }
        }

        // Merging re-runs the integrity check against the *whole* plan, which is
        // the only place a mutant lost between shards can be caught: each shard
        // reconciled perfectly against its own subset while the run as a whole
        // silently dropped it.
        let merged: RunReport
        do {
            merged = try PlanSharding.merge(reports: loaded, plan: loadedPlan)
        } catch let error as ShardingError {
            throw MergeSourceError(error: error, paths: reports, reports: loaded)
        }

        try merged.encoded().write(to: URL(fileURLWithPath: output), options: .atomic)
        print(try ConsoleReporter().render(merged))
        print("\nWrote \(output)")

        // The one point in a sharded CI pipeline that knows the real,
        // whole-project score: each shard's own `mutantkit run` records only
        // its partial slice (or, with `--no-history`, nothing at all — see
        // RunCommand), so this is the only history record such a pipeline
        // ever produces that reflects the whole plan. Best-effort, like
        // RunCommand's own history write: a failure here should not fail an
        // otherwise-successful merge, but must not vanish either.
        do {
            try RunHistoryStore(
                root: common.resolvedProjectRoot.appendingPathComponent(".mutantkit/history")
            ).record(merged, plan: loadedPlan)
        } catch {
            let diagnosis = "history write failed for \(merged.planID): \(error)"
            StderrDiagnostics.warning("\(diagnosis)")
        }

        guard merged.integrity.passed else {
            throw ExitCode(MutantKitExit.integrityFailure)
        }
    }
}

/// A `ShardingError` that names the shard report file(s) it is about. The
/// planner only knows reports by position and by internal ids (work unit,
/// plan, configuration hash), which tell a user nothing about which file to
/// fix; the command knows the paths.
struct MergeSourceError: Error, CustomStringConvertible {
    let error: ShardingError
    let paths: [String]
    let reports: [RunReport]

    /// Positions (into `paths`) of the reports the error is about.
    var affectedIndexes: [Int] {
        let all = reports.indices
        switch error {
        case let .foreignWorkUnit(id), let .duplicateWorkUnit(id):
            return all.filter { reports[$0].workUnitID == id }
        case let .duplicateResult(id):
            return all.filter { index in reports[index].results.contains { $0.id == id } }
        case let .missingProvenance(index, _):
            return [index]
        case let .planMismatch(_, found):
            return all.filter { reports[$0].planID == found }
        case let .configurationMismatch(_, found):
            return all.filter { reports[$0].configurationHash == found }
        case let .executionShapeMismatch(_, indexes):
            return indexes
        case .toolchainMismatch:
            guard let first = reports.first else { return [] }
            return all.filter { reports[$0].toolchain != first.toolchain }
        case .implementationVersionMismatch:
            guard let first = reports.first?.executionImplementationVersion else { return [] }
            return all.filter { reports[$0].executionImplementationVersion != first }
        case .runtimeConfigurationMismatch:
            guard let first = reports.first?.runtimeConfigurationHash else { return [] }
            return all.filter { reports[$0].runtimeConfigurationHash != first }
        case .invalidShardCount, .noReports:
            return []
        }
    }

    var description: String {
        let named = affectedIndexes.filter { paths.indices.contains($0) }.map { paths[$0] }
        guard !named.isEmpty else { return "\(error)" }
        var text = "\(error)\nShard report(s) concerned: \(named.joined(separator: ", "))"
        if case .foreignWorkUnit = error {
            text += "\nIf a shard report was not passed, merge needs all of them: " +
                "the listed files may only look foreign because the others are missing."
        }
        return text
    }
}
