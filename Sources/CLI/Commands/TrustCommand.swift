import ArgumentParser
import Foundation
import MutationModel
import Reporting

/// Prints an evidence-grounded trust summary of an already-produced
/// `report.json` — and fails loudly, with a non-zero exit code, when that
/// report cannot be trusted.
///
/// The verdict never rests on the report's stored `integrity.passed` alone:
/// `TrustReport.build(from:verifyingAgainst:)` re-verifies the report through
/// `ReportReverifier` (the checks `verify-run` runs, which stays the detailed
/// view) and any failed check makes the report untrustworthy. Claims a report
/// cannot prove by itself are listed as not verifiable and never counted as
/// verified. Pass `--plan` so the plan-dependent checks, including the
/// integrity recompute, can run; without `--plan` the plan the report names is
/// looked for next to the report and in the project root. A report whose
/// required checks cannot all be verified is never `trustworthy`: it exits
/// `MutantKitExit.notFullyVerified`, distinct from the `integrityFailure` of a
/// mismatch. Nothing here re-runs a test or decides a
/// verdict; that authority stays with `MutationVerdictVerifier`.
struct TrustCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trust",
        abstract: "Print an evidence-grounded trust summary of a finished report, and fail if it cannot be trusted."
    )

    @OptionGroup var common: CommonOptions

    @Option(name: .long, help: "A report to summarize and check.")
    var report = ".mutantkit/report.json"

    @Option(
        name: .long,
        help: """
        The plan the report was produced from. Without it the plan named by the report is looked for next \
        to the report and in the project root; if none is found the report is not fully verified.
        """
    )
    var plan: String?

    @Option(
        name: .long,
        help: "The evidence archive directory. Default: the archive the report records, under .mutantkit/evidence/."
    )
    var evidence: String?

    @Flag(name: .long, help: "Emit the trust summary as JSON instead of the text summary below.")
    var json = false

    func run() throws {
        let runReport = try RunReport.load(path: report, json: json)
        var loadedPlan = try plan.map { path in try PlanFile.load(path: path, json: json) }
        var planSource = loadedPlan == nil ? TrustReport.VerificationSection.PlanSource.none : .supplied
        var planPath = plan
        if loadedPlan == nil {
            switch PlanLocator.discover(for: runReport, reportPath: report, root: common.resolvedProjectRoot) {
            case let .found(found):
                loadedPlan = found.plan
                planSource = .discovered
                planPath = found.path
            case .absent:
                break
            case let .incompatible(paths):
                StderrDiagnostics.write(
                    "No plan matches this report's work set (parent plan found in \(paths.joined(separator: ", ")), "
                        + "but none is the plan this report ran); pass --plan.\n"
                )
            case let .ambiguous(paths):
                StderrDiagnostics.note(
                    "Several plans fit this report (\(paths.joined(separator: ", "))); pass --plan."
                )
            }
        }
        let archive = try EvidenceArchiveLocator.resolve(
            for: runReport, explicit: evidence, root: common.resolvedProjectRoot, json: json
        )
        let trust = TrustReport.build(
            from: runReport, verifyingAgainst: loadedPlan, evidence: archive, planSource: planSource, planPath: planPath,
            expectedPolicy: archive == nil ? nil : EvidenceArchiveLocator.policyBoundToPlan(
                loadedPlan, configPath: common.configPath, root: common.resolvedProjectRoot
            )
        )

        if json {
            try JSONOutput.emit(trust)
        } else {
            printText(trust, report: runReport)
        }

        switch trust.trustStatus {
        case .trustworthy: return
        case .mismatch: throw ExitCode(MutantKitExit.integrityFailure)
        case .notFullyVerified: throw ExitCode(MutantKitExit.notFullyVerified)
        }
    }

    private func printText(_ trust: TrustReport, report: RunReport) {
        print("Trust summary for \(trust.planID) — \(trust.mutationCount) mutation(s)\n")

        var statusRows = TextTable(columns: [.init(), .init(), .init()], separator: " ", showsHeader: false)
        var extras: [Int: [String]] = [:]
        if trust.integrity.passed {
            statusRows.addRow(["✓", "Integrity", "no violations — every invariant reconciled"])
        } else {
            statusRows.addRow(["✗", "Integrity", "FAILED (\(trust.integrity.violationCount) violation(s))"])
            extras[0] = trust.integrity.violations.map { violation in
                let location = violation.mutationID.map { " [\($0)]" } ?? ""
                return "  └─ \(violation.kind.rawValue)\(location): \(violation.detail)"
            }
        }

        let sa = trust.sourceApplication
        if sa.withoutEvidence == 0 {
            statusRows.addRow(["✓", "Source application", "\(sa.withEvidence)/\(sa.total) mutation(s) carry real source-diff evidence"])
        } else {
            statusRows.addRow(["✗", "Source application", "\(sa.withEvidence)/\(sa.total) — \(sa.withoutEvidence) mutation(s) have no proof of a real source edit"])
        }

        if trust.phantomMutantCount == 0 {
            statusRows.addRow(["✓", "Phantom mutants", "0 — no reported result claims a mutation that never touched the source"])
        } else {
            statusRows.addRow(["✗", "Phantom mutants", "\(trust.phantomMutantCount) — see Integrity violations above"])
        }
        printRows(statusRows, extras: extras)

        if let verification = trust.verification {
            printVerification(verification)
        }

        let ae = trust.activationEvidence
        print("")
        print("Activation evidence (does each mutant's edit provably reach the tested binary?)")
        var activation = TextTable(columns: [.init(), .init(), .init()], indent: "  ", showsHeader: false)
        activation.addRow(["isolated, proven", "\(ae.isolatedProven)", ""])
        activation.addRow(["isolated, NOT proven", "\(ae.isolatedNotProven)", "(build product identical to baseline — no-op)"])
        activation.addRow(["schemata (verified)", "\(ae.schemataPresent)", ""])
        activation.addRow(["no evidence recorded", "\(ae.noEvidence)", "(e.g. build failure before any binary existed)"])
        printRows(activation)

        print("")
        print("Independent re-confirmation of a kill")
        var confirmation = TextTable(columns: [.init(), .init()], indent: "  ", showsHeader: false)
        confirmation.addRow(["killed by crash", confirmationText(trust.crashKills)])
        confirmation.addRow(["killed by verified timeout", confirmationText(trust.timeoutKills)])
        var confirmationExtras: [Int: [String]] = [:]
        if let assertionKills = trust.assertionKills {
            confirmation.addRow(["killed by assertion", confirmationText(assertionKills)])
            confirmationExtras[2] = [confirmation.offset(ofColumn: 1) + trust.assertionKillConfirmationLimitation]
        } else {
            confirmation.addRow(["killed by assertion", trust.assertionKillConfirmationLimitation])
        }
        printRows(confirmation, extras: confirmationExtras)

        if let kills = trust.killEvidence {
            printKillEvidence(kills)
        }

        print("")
        if let score = trust.score {
            let tested = score.killed + score.survived
            let effective = tested + score.noCoverage
            print("Score (as stored in the report; see re-verification above)")
            var scores = TextTable(columns: [.init(), .init()], indent: "  ", showsHeader: false)
            scores.addRow([
                "Tested Mutation Score",
                "\(score.killed)/\(tested) = " + (score.tested.map { String(format: "%.2f%%", $0 * 100) } ?? "n/a")
            ])
            scores.addRow([
                "Effective Mutation Score",
                "\(score.killed)/\(effective) = " + (score.effective.map { String(format: "%.2f%%", $0 * 100) } ?? "n/a")
            ])
            printRows(scores)
        } else {
            print("Score: WITHHELD — the report did not hold up, so it makes no score claim")
        }

        if trust.operationalIssueCount > 0 {
            print("\n\(trust.operationalIssueCount) operational issue(s) recorded (best-effort; never affected score or integrity) — see report.json's operationalIssues.")
        }

        print("")
        printVerdict(trust)
        if trust.trustStatus != .trustworthy, let notice = Self.olderVerifierNotice(for: report) {
            print(notice)
        }
    }

    private func printVerdict(_ trust: TrustReport) {
        switch trust.trustStatus {
        case .mismatch:
            print("This report is NOT trustworthy: at least one check above failed. No score claim stands.")
        case .notFullyVerified:
            let missing = trust.verification?.unverifiedRequiredChecks ?? []
            print(
                "This report is NOT FULLY VERIFIED, so it is not called trustworthy. No mismatch was found, but required " +
                    "check(s) could not be verified" + (missing.isEmpty ? "" : ": " + missing.joined(separator: ", ")) +
                    ". Pass --plan (or keep plan.json next to the report) to verify them."
            )
        case .trustworthy:
            print("This report is trustworthy: every required check re-verified and its own invariants reconciled.")
            if let verification = trust.verification, verification.notVerifiableCount > 0 {
                print(
                    "\(verification.notVerifiableCount) other check(s) could not be verified and are not counted as verified."
                )
            }
        }
    }

    private func printVerification(_ verification: TrustReport.VerificationSection) {
        print("")
        print("Re-verification (recomputed from the report, not read from its own claims)")
        if let path = verification.planPath {
            print("  Plan (\(verification.planSource.rawValue)): \(path)")
        }
        print("  \(verification.passCount) passed, \(verification.failCount) failed, \(verification.notVerifiableCount) not verifiable" +
            (verification.passed && !verification.complete ? " (PARTIAL: not fully verified)" : ""))
        for check in verification.checks where check.status != .pass {
            let mark = check.status == .fail ? "✗" : "?"
            print("  \(mark) \(check.name): \(check.detail)")
        }
        if let tierB = verification.tierB {
            print(
                "  Tier B (archived raw observations re-run through the verifier): \(tierB.reverifiedCount) re-verified, " +
                    "\(tierB.matchedCount) matched, \(tierB.mismatchedCount) mismatched, " +
                    "\(tierB.notVerifiableCount) without usable observations"
            )
        } else {
            let archiveChecked = verification.checks.contains { $0.name.hasPrefix("archive.") }
            print(
                archiveChecked
                    ? "  Tier B not performed: the evidence archive was not usable or is not bound to the report (see above)."
                    : "  Tier B not performed: no usable evidence archive (set evidence.archive for a run to write one)."
            )
        }
        if !verification.planSupplied {
            print("  No plan found: integrity was not recomputed. `mutantkit verify-run` shows every check.")
        }
    }

    private func printKillEvidence(_ kills: TrustReport.KillEvidenceSection) {
        print("")
        print("Which tests credited the assertion kills (\(kills.assertionKills) total)")
        var evidence = TextTable(columns: [.init(), .init(), .init()], indent: "  ", showsHeader: false)
        evidence.addRow(["inside the run's selection", "\(kills.withinSelection)", ""])
        evidence.addRow(["whole suite ran, tests named", "\(kills.wholeSuiteRan)", ""])
        evidence.addRow(["no failing test named", "\(kills.failingTestsUnnamed)", "(accepted on the run status alone)"])
        evidence.addRow(["attribution not recorded", "\(kills.attributionNotRecorded)", "(not shown to be inside the selection)"])
        evidence.addRow(["failure from a shared batch run", "\(kills.batchAttributed)", ""])
        printRows(evidence)
        if kills.cascadeConfirmations > 0 {
            print("  results with a cascade of confirmations: \(kills.cascadeConfirmations)")
        }
        if let tests = kills.killingTests, !tests.isEmpty {
            print("")
            print("Killing tests (top \(tests.count) by mutants failed; from recorded kill evidence)")
            for row in tests {
                print(
                    "  \(row.mutantCount) mutants / \(row.fileCount) files  (sole failing: \(row.soleFailingCount), " +
                        "not confirmed: \(row.notConfirmedCount))  \(row.test)"
                )
            }
        }
        for suspect in kills.suspectTests ?? [] {
            print("  WARNING: \(suspect.test.test): \(suspect.warning). Diagnostic only; verdicts and score are unchanged.")
        }
    }

    private func confirmationText(_ section: TrustReport.ConfirmationSection) -> String {
        guard section.killed > 0 else { return "none this run" }
        return "\(section.killed) total — " +
            "\(section.confirmed) independently reconfirmed, \(section.unconfirmed) accepted on a single observation"
    }

    /// Prints a table; `extras[row]` are whole lines printed right after that row.
    private func printRows(_ table: TextTable, extras: [Int: [String]] = [:]) {
        for (index, line) in table.render().enumerated() {
            print(line)
            for extra in extras[index] ?? [] { print(extra) }
        }
    }
}
