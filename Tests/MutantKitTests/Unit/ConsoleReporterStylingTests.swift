import Foundation
import MutationModel
@testable import Reporting
import Testing

private let esc = "\u{1B}"

/// Pins the exact ANSI styling and text-layout helpers of the console reporter:
/// which element gets which colour, and the width boundaries of wrapping and
/// padding. Plain-text assertions elsewhere cannot see any of these.
@Suite("Console reporter styling")
struct ConsoleReporterStylingTests {
    private func render(
        results: [(String, MutationOutcome)] = [("Sources/Killed.swift", .killedByAssertion), ("Sources/Survived.swift", .survived)],
        baselinePassed: Bool = true
    ) throws -> String {
        let points = try results.map { try makeAnchoredPoint(file: $0.0) }
        let plan = makePlan(mutations: points)
        let report = makeReport(
            plan: plan,
            results: zip(points, results).map { makeResult(point: $0, outcome: $1.1) },
            baselinePassed: baselinePassed
        )
        return try ConsoleReporter(colorEnabled: true).render(report)
    }

    @Test("The baseline status is green when passed and red when failed")
    func baselineStatusColour() throws {
        #expect(try render().contains("\(esc)[32mPASSED\(esc)[0m"))
        let failed = try render(baselinePassed: false)
        #expect(failed.contains("\(esc)[31mFAILED\(esc)[0m"))
        #expect(!failed.contains("PASSED"))
    }

    @Test("Zero-count outcomes are dim; non-zero ones are coloured by kind")
    func outcomeRowColours() throws {
        let output = try render(results: [
            ("Sources/A.swift", .killedByAssertion),
            ("Sources/B.swift", .survived),
            ("Sources/C.swift", .noCoverage),
            ("Sources/D.swift", .baselineMismatch),
            ("Sources/E.swift", .unviable)
        ])
        #expect(output.contains("\(esc)[32mkilled (assertion)"))
        #expect(output.contains("\(esc)[2mkilled (crash)"))
        #expect(output.contains("\(esc)[31msurvived"))
        #expect(output.contains("\(esc)[33mno coverage"))
        #expect(output.contains("\(esc)[31mbaseline mismatch"))
        // A non-zero outcome with no colour of its own is plain, not dim.
        #expect(output.contains("\n  unviable"))
        #expect(!output.contains("\(esc)[2munviable"))
        #expect(output.contains("\(esc)[2mflaky"))
    }

    @Test("Diff lines are coloured by their marker; file headers stay dim")
    func diffLineColours() throws {
        let output = try render()
        #expect(output.contains("\(esc)[2m--- a/Sources/Example.swift\(esc)[0m"))
        #expect(output.contains("\(esc)[2m+++ b/Sources/Example.swift\(esc)[0m"))
        #expect(output.contains("\(esc)[2m@@ "))
        #expect(output.contains("\(esc)[31m-true\(esc)[0m"))
        #expect(output.contains("\(esc)[32m+false\(esc)[0m"))
        #expect(!output.contains("\(esc)[31m---"))
        #expect(!output.contains("\(esc)[32m+++"))
    }

    @Test("The infrastructure label is red only past the threshold")
    func infrastructureLabelColour() throws {
        let over = try render(results: [("Sources/A.swift", .infrastructureFailure)])
        #expect(over.contains("\(esc)[31m\(esc)[1mInfrastructure: "))
        var many: [(String, MutationOutcome)] = (0 ..< 30).map { ("Sources/K\($0).swift", .killedByAssertion) }
        many.append(("Sources/I.swift", .infrastructureFailure))
        let under = try render(results: many)
        #expect(under.contains("\(esc)[1mInfrastructure: "))
        #expect(!under.contains("\(esc)[31m\(esc)[1mInfrastructure: "))
    }

    @Test("The default colour policy follows whether stdout is a terminal", .enabled(if: isatty(1) == 0))
    func defaultColourFollowsTTY() throws {
        let point = try makeAnchoredPoint()
        let report = makeReport(plan: makePlan(mutations: [point]), results: [makeResult(point: point, outcome: .survived)])
        #expect(!(try ConsoleReporter().render(report)).contains(esc))
    }

    @Test("wrapped(at:) keeps a line of exactly the width and breaks one past it")
    func wrapBoundary() {
        #expect("aa bb".wrapped(at: 5) == ["aa bb"])
        #expect("aa bb".wrapped(at: 4) == ["aa", "bb"])
        #expect("aa    bb  cc".wrapped(at: 20) == ["aa bb cc"])
        #expect("".wrapped(at: 10) == [""])
        #expect("   ".wrapped(at: 10) == [""])
        #expect("word".wrapped(at: 1) == ["word"])
    }

    @Test("a right-aligned TextTable column pads to the width and never truncates")
    func padBoundary() {
        func cell(_ text: String, minWidth: Int) -> String {
            var table = TextTable(columns: [.init(alignment: .right, minWidth: minWidth)], showsHeader: false)
            table.addRow([text])
            return table.rendered()
        }
        #expect(cell("ab", minWidth: 2) == "ab")
        #expect(cell("ab", minWidth: 3) == " ab")
        #expect(cell("abc", minWidth: 2) == "abc")
        #expect(cell("", minWidth: 0) == "")
    }
}
