import Foundation
import MutationModel
import Reporting
import Testing

/// An interruption is a statement about how far the run got, not a broken invariant: every report format says
/// "partial result, no score, N of M did not run" and none of them asks the reader to fix violations.
@Suite("Interrupted report wording")
struct InterruptedReportBannerTests {
    private func interrupted(baselinePassed: Bool = true) throws -> RunReport {
        let done = try makeAnchoredPoint(file: "Sources/Done.swift")
        let pending = try makeAnchoredPoint(file: "Sources/Pending.swift")
        let plan = makePlan(mutations: [done, pending])
        return makeReport(
            plan: plan, results: [makeResult(point: done, outcome: .killedByAssertion)], baselinePassed: baselinePassed,
            interruption: RunInterruption(signal: "SIGTERM", completedMutants: 1, plannedMutants: 2)
        )
    }

    private func allOutputs(_ report: RunReport) throws -> [String: String] {
        [
            "console": try ConsoleReporter(colorEnabled: false).render(report),
            "ci": try CISummaryReporter().render(report),
            "html": try HTMLReporter().render(report),
            "github": try GitHubActionsReporter().render(report),
            "xcode": try XcodeReporter().render(report),
            "sarif": try SarifReporter().render(report),
            "stryker": try StrykerReporter().render(report)
        ]
    }

    @Test("No format tells the reader to fix violations or calls the run an integrity failure")
    func noIntegrityFailureWording() throws {
        let report = try interrupted()
        #expect(report.isInterruptionOnly)
        for (name, text) in try allOutputs(report) {
            #expect(!text.contains("INTEGRITY CHECK FAILED"), "\(name)")
            #expect(!text.localizedCaseInsensitiveContains("fix the violations"), "\(name)")
            #expect(!text.contains("Violations to fix"), "\(name)")
            #expect(!text.contains("[!CAUTION]\n> **NO MUTATION SCORE"), "\(name)")
        }
    }

    @Test("The partial statement keeps the no-score guarantee and names what did not run")
    func partialStatement() throws {
        let outputs = try allOutputs(try interrupted())
        for name in ["console", "ci", "html"] {
            let text = try #require(outputs[name])
            #expect(text.contains("NO MUTATION SCORE"), "\(name)")
            #expect(text.contains("PARTIAL RESULT"), "\(name)")
            #expect(text.contains("1 of 2"), "\(name)")
        }
        let ci = try #require(outputs["ci"])
        #expect(!ci.contains("[!CAUTION]"))
    }

    @Test("Annotations are warnings, not errors, for an interrupted run")
    func annotationsAreWarnings() throws {
        let outputs = try allOutputs(try interrupted())
        #expect(try #require(outputs["github"]).contains("::warning"))
        #expect(!(try #require(outputs["github"]).contains("::error")))
        #expect(!(try #require(outputs["xcode"]).contains(": error:")))
        #expect(!(try #require(outputs["sarif"]).contains("\"error\"")))
        #expect(try #require(outputs["html"]).contains("interrupted"))
    }

    @Test("A real violation next to an interruption keeps the integrity wording")
    func realViolationStaysLoud() throws {
        let report = try interrupted(baselinePassed: false)
        #expect(!report.isInterruptionOnly)
        #expect(try ConsoleReporter(colorEnabled: false).render(report).contains("INTEGRITY CHECK FAILED"))
        #expect(try CISummaryReporter().render(report).contains("INTEGRITY CHECK FAILED"))
        #expect(try GitHubActionsReporter().render(report).contains("::error"))
        #expect(try XcodeReporter().render(report).contains(": error:"))
        #expect(try SarifReporter().render(report).contains("\"error\""))
        #expect(try HTMLReporter().render(report).contains("failed"))
    }

    @Test("Every report kind states the partial result or declares it is not written; none reads as a failure")
    func everyKindHandlesInterruption() throws {
        let report = try interrupted()
        let rendered = try ReporterRegistry.renderAll(report, kinds: ReportKind.allCases)
        for kind in ReportKind.allCases {
            let text = try #require(rendered[kind], "\(kind)")
            #expect(!text.contains("plannedMutationWithoutResult") || kind == .json, "\(kind) shows the raw invariant code")
            switch kind.partialResultHandling {
            case .statesPartial:
                #expect(text.localizedCaseInsensitiveContains("interrupt"), "\(kind) has no partial marker")
            case .notWritten:
                break
            }
        }
        let html = try #require(rendered[.html])
        #expect(!html.contains(#"class="card fail-closed""#))
        #expect(!html.contains(#"badge bad">interrupted"#))
        #expect(!html.contains("<strong>plannedMutationWithoutResult"))
        #expect(ReportKind.sonar.partialResultHandling == .notWritten)
        #expect(ReportKind.strykerJSON.partialResultHandling == .notWritten)
    }
}
