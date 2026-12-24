import Foundation
import MutationModel
import Reporting
import Testing

/// Pins the branch decisions of `CISummaryReporter` that a PR reader relies on:
/// which alert level the infrastructure note gets, how outcomes are labelled,
/// when the "more issues" and "…" hints appear, and what the footer says
/// about the baseline.
@Suite("CISummaryReporter rendering decisions")
struct CISummaryReporterRenderingTests {
    private func evidence(narrowedTo tests: [String]) -> MutationEvidence {
        MutationEvidence(
            sourceBeforeHash: ContentHash.of("before"),
            sourceAfterHash: ContentHash.of("after"),
            sourceDiff: "diff",
            buildProductHash: ContentHash.of("mutant-binary"),
            applicationEvidence: .isolated(.buildProductDiffersFromBaseline(
                mutantHash: ContentHash.of("mutant-binary"), baselineHash: ContentHash.of("baseline-binary")
            )),
            testAttempts: [
                TestAttemptEvidence(
                    selectedTests: tests, status: "passed", summary: makeTestSummary(failed: 0),
                    command: nil, resultArtifact: nil, waveIndex: 0
                )
            ]
        )
    }

    /// `count` bool literals, each in its own function, so each survivor is its own row.
    private func points(_ count: Int) throws -> [MutationPoint] {
        var source = "struct Example {\n"
        for index in 0 ..< count {
            source += "    func f\(index)() -> Bool { return true }\n"
        }
        source += "}\n"
        return try discover(source, using: Operators.boolLiteral)
    }

    private func survivorReport(
        _ points: [MutationPoint], tests: [String], limit: Int = 10
    ) throws -> String {
        let results = points.map { makeResult(point: $0, outcome: .survived, evidence: evidence(narrowedTo: tests)) }
        return try CISummaryReporter(survivorLimit: limit)
            .render(makeReport(plan: makePlan(mutations: points), results: results))
    }

    private func infrastructureReport(infrastructure: Int, killed: Int) throws -> RunReport {
        let all = try points(infrastructure + killed)
        let results = all.enumerated().map { index, point in
            makeResult(point: point, outcome: index < infrastructure ? .infrastructureFailure : .killedByAssertion)
        }
        return makeReport(plan: makePlan(mutations: all), results: results)
    }

    // MARK: Infrastructure alert

    @Test("Infrastructure results over the threshold are a CAUTION, under it a NOTE")
    func infrastructureAlertLevel() throws {
        let over = try CISummaryReporter().render(infrastructureReport(infrastructure: 1, killed: 1))
        #expect(over.contains("> [!CAUTION]\n> **Infrastructure:**"))
        #expect(!over.contains("> [!NOTE]\n> **Infrastructure:**"))

        let under = try CISummaryReporter().render(infrastructureReport(infrastructure: 1, killed: 19))
        #expect(under.contains("> [!NOTE]\n> **Infrastructure:**"))
        #expect(!under.contains("> [!CAUTION]\n> **Infrastructure:**"))
    }

    // MARK: Outcome table and exclusions

    @Test("Scorable outcomes are 'in denominator' and tool-run outcomes are 'excluded' in the breakdown")
    func outcomeScoringColumn() throws {
        let output = try CISummaryReporter().render(infrastructureReport(infrastructure: 1, killed: 1))
        let rows = output.split(separator: "\n").filter { $0.hasPrefix("| ") }
        let killed = try #require(rows.first { $0.contains(MutationOutcome.killedByAssertion.displayName) })
        let infra = try #require(rows.first { $0.contains(MutationOutcome.infrastructureFailure.displayName) })
        #expect(killed.hasSuffix("| in denominator |"))
        #expect(infra.hasSuffix("| excluded |"))
    }

    @Test("Excluded outcomes get their own line, and a run without any does not")
    func excludedSectionPresence() throws {
        let with = try CISummaryReporter().render(infrastructureReport(infrastructure: 1, killed: 1))
        #expect(with.contains("**Excluded from every denominator (1):**"))

        let without = try CISummaryReporter().render(infrastructureReport(infrastructure: 0, killed: 2))
        #expect(!without.contains("Excluded from every denominator"))
    }

    // MARK: No-survivor messages

    @Test("A clean run says no mutants survived, and an integrity-failed run says neither")
    func noSurvivorMessage() throws {
        let clean = try CISummaryReporter().render(infrastructureReport(infrastructure: 0, killed: 1))
        #expect(clean.contains("No mutants survived."))
        #expect(!clean.contains("No mutants were executed."))

        // A plan mutation with no recorded result breaks integrity: no score, no verdict line.
        let point = try makeAnchoredPoint()
        let broken = try CISummaryReporter().render(makeReport(plan: makePlan(mutations: [point]), results: []))
        #expect(!broken.contains("No mutants survived."))
        #expect(!broken.contains("No mutants were executed."))
    }

    @Test("A scored run that executed nothing says so instead of claiming no survivors")
    func nothingExecutedMessage() throws {
        let output = try CISummaryReporter().render(makeReport(plan: makePlan(mutations: []), results: []))
        #expect(!output.contains("No mutants survived."))
        #expect(output.contains("No mutants were executed."))
    }

    // MARK: Survivor table

    @Test("A single-mutant row has no multiplicity suffix; a clustered row does")
    func countSuffix() throws {
        let single = try survivorReport(points(1), tests: ["T/a"])
        #expect(!single.contains("(×"))

        let twoInOneDeclaration = try discover("struct E { func f() -> (Bool, Bool) { (true, false) } }", using: Operators.boolLiteral)
        #expect(twoInOneDeclaration.count == 2)
        let clustered = try survivorReport(twoInOneDeclaration, tests: ["T/a"])
        #expect(clustered.contains("(×2)"))
    }

    @Test("The 'more issues' line appears only when rows exceed the limit")
    func survivorLimitHint() throws {
        let atLimit = try survivorReport(points(2), tests: ["T/a"], limit: 2)
        #expect(!atLimit.contains("more issue(s) in the full report"))

        let overLimit = try survivorReport(points(3), tests: ["T/a"], limit: 2)
        #expect(overLimit.contains("_1 more issue(s) in the full report._"))
    }

    @Test("Tests-run cell lists up to two tests and adds an ellipsis only beyond two")
    func testsRunLabelEllipsis() throws {
        let one = try survivorReport(points(1), tests: ["T/a"])
        #expect(one.contains("| T/a |"))

        let two = try survivorReport(points(1), tests: ["T/a", "T/b"])
        #expect(two.contains("| T/a, T/b |"))

        let three = try survivorReport(points(1), tests: ["T/a", "T/b", "T/c"])
        #expect(three.contains("| T/a, T/b, … |"))
        #expect(!three.contains("T/c"))
    }

    // MARK: Footer

    @Test("The footer names the baseline as green or red")
    func footerBaseline() throws {
        let point = try makeAnchoredPoint()
        let plan = makePlan(mutations: [point])
        let results = [makeResult(point: point, outcome: .killedByAssertion)]

        let green = try CISummaryReporter().render(makeReport(plan: plan, results: results))
        #expect(green.contains("baseline green"))
        #expect(!green.contains("**red**"))

        let red = try CISummaryReporter().render(makeReport(plan: plan, results: results, baselinePassed: false))
        #expect(red.contains("baseline **red**"))
        #expect(!red.contains("baseline green"))
    }
}
