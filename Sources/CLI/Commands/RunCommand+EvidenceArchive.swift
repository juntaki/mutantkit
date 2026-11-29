import Foundation
import MutationExecution
import MutationModel

extension RunCommand {
    /// Closes the run's evidence archive and records it in the report.
    ///
    /// Adds the archive reference and any archive problems as operational
    /// issues; every verdict, the integrity record and the score are carried
    /// over unchanged. A failure to write the manifest is reported, not
    /// thrown: the run's results stand without an archive.
    static func sealEvidenceArchive(
        _ archive: EvidenceArchiveWriter?, in report: RunReport, retention: EvidenceSettings? = nil
    ) -> RunReport {
        guard let archive else { return report }
        var issues: [OperationalIssue] = []
        var reference: EvidenceArchiveReference?
        do {
            reference = try archive.seal()
        } catch {
            let diagnosis = "evidence archive manifest could not be written: \(error)"
            FileHandle.standardError.write(Data("warning: \(diagnosis)\n".utf8))
            issues.append(OperationalIssue(severity: .warning, kind: .evidenceArchiveWriteFailed, mutationID: nil, diagnosis: diagnosis))
        }
        let failures = archive.writeFailureSummary
        if failures.count > 0 {
            issues.append(OperationalIssue(
                severity: .warning, kind: .evidenceArchiveWriteFailed, mutationID: nil,
                diagnosis: "evidence archive write failed for \(failures.count) mutation(s); first: \(failures.first ?? "unknown")"
            ))
        }
        let archived = archive.recordedCount
        if archived < report.results.count {
            issues.append(OperationalIssue(
                severity: .warning, kind: .evidenceArchiveIncomplete, mutationID: nil,
                diagnosis: """
                evidence archive holds observations for \(archived) of \(report.results.count) result(s); the rest were \
                resumed from a checkpoint, served from the cache, or embedded by the schemata strategy, and cannot be \
                re-verified from it
                """
            ))
        }
        if let reference {
            print("Evidence archive: \(archive.directory.path) (\(reference.entryCount) observation file(s))")
            if let keep = retention?.keep {
                issues += pruneOldArchives(of: archive, keep: keep, pruneLegacy: retention?.pruneLegacy ?? false)
            }
        }
        return report.attachingEvidenceArchive(reference, additionalIssues: issues)
    }

    /// Applies `evidence.keep` once the run's own archive is sealed. Failures and legacy
    /// archives left in place come back as operational issues, not only as stderr.
    private static func pruneOldArchives(of archive: EvidenceArchiveWriter, keep: Int, pruneLegacy: Bool) -> [OperationalIssue] {
        let outcome = EvidenceArchivePruner.prune(
            root: archive.directory.deletingLastPathComponent(), keep: keep, current: archive.runID, removeLegacy: pruneLegacy
        )
        if !outcome.removed.isEmpty {
            print("Evidence archives: removed \(outcome.removed.count) older than the newest \(keep) (evidence.keep)")
        }
        var issues: [OperationalIssue] = []
        for failure in outcome.failures {
            FileHandle.standardError.write(Data("warning: evidence archive retention: \(failure)\n".utf8))
            issues.append(OperationalIssue(
                severity: .warning, kind: .evidenceRetentionIncomplete, mutationID: nil,
                diagnosis: "evidence archive retention: \(failure)"
            ))
        }
        if !outcome.legacy.isEmpty {
            let diagnosis = "\(outcome.legacy.count) legacy evidence archive(s) of unknown age were kept, not pruned by evidence.keep "
                + "(set evidence.pruneLegacy to remove them): "
                + outcome.legacy.prefix(5).joined(separator: ", ") + (outcome.legacy.count > 5 ? ", ..." : "")
            FileHandle.standardError.write(Data("warning: \(diagnosis)\n".utf8))
            issues.append(OperationalIssue(severity: .warning, kind: .evidenceRetentionIncomplete, mutationID: nil, diagnosis: diagnosis))
        }
        return issues
    }

    /// Applies `evidence.keep` to the work unit's result artifacts, after every runner has sealed its token.
    /// Retention failures come back in the returned report as one operational issue with a count,
    /// not only as stderr; every verdict, the integrity record and the score are carried over unchanged.
    static func pruneResultArtifacts(in root: URL, plan: MutationPlan, keep: Int?, report: RunReport) -> RunReport {
        guard let keep else { return report }
        let workUnitID = plan.workUnitID
        // A resumed or cache-served result still names the earlier run's bundle; that run stays while the report cites it.
        let references = report.results.compactMap(\.evidence).flatMap { [$0.resultArtifact] + $0.testAttempts.map(\.resultArtifact) }
        let cited = Set(references.compactMap { $0?.split(separator: "/").map(String.init) }
            .filter { $0.count == 4 && $0[0] == workUnitID }.map { $0[1] })
        let outcome = ResultArtifactPruner.prune(root: root, workUnitID: workUnitID, keep: keep, protecting: cited)
        if !outcome.removed.isEmpty {
            print("Result artifacts: removed \(outcome.removed.count) run(s) older than the newest \(keep) (evidence.keep): \(outcome.removed.joined(separator: ", "))")
        }
        for failure in outcome.failures {
            FileHandle.standardError.write(Data("warning: result artifact retention: \(failure)\n".utf8))
        }
        guard let first = outcome.failures.first else { return report }
        return report.appendingOperationalIssues([OperationalIssue(
            severity: .warning, kind: .evidenceRetentionIncomplete, mutationID: nil,
            diagnosis: "result artifact retention failed for \(outcome.failures.count) item(s); first: \(first)"
        )])
    }
}
