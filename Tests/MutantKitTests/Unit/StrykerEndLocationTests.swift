import Foundation
@testable import Reporting
import Testing

@Suite("Stryker end location")
struct StrykerEndLocationTests {
    /// A blank line inside the mutated text is a real line: dropping it would
    /// end the span a line early.
    @Test("A multi-line span keeps blank lines, and a trailing newline ends on the next line")
    func multiLineEndLocationKeepsEmptyLines() {
        let blank = StrykerReporter.endLocation(line: 1, column: 1, originalText: "foo\n\nbaz")
        #expect(blank.line == 3)
        #expect(blank.column == 4)

        let trailing = StrykerReporter.endLocation(line: 7, column: 2, originalText: "foo\n")
        #expect(trailing.line == 8)
        #expect(trailing.column == 1)
    }
}
