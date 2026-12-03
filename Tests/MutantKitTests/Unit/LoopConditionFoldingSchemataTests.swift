import Foundation
import MutationModel
import SwiftCoreOperators
import SwiftFrontend
import Testing

/// A site inside a `while`/`repeat` condition stays isolated only when the compiler could fold the whole
/// condition to a constant (then a runtime selector would turn an "infinite loop" into a "missing return"
/// build error). Each row was measured with `swiftc -emit-sil`: rows marked folds produce no
/// "missing return" for a function that ends in the loop, the others do.
@Suite("Loop condition folding and schemata eligibility")
struct LoopConditionFoldingSchemataTests {
    private let lowerer = RelationalOperatorReplacementSchemataLowerer()

    private func reason(_ condition: String, repeatWhile: Bool = false) throws -> SchemataUnsupportedReason? {
        let loop = repeatWhile ? "repeat { if r() == 9 { return 1 } } while \(condition)" : "while \(condition) { if r() == 9 { return 1 } }"
        let source = """
        func r() -> Int { 0 }
        func f(_ t: [Int], _ n: Int) -> Int {
            var i = 0
            let k = 5
            let tup = (1, 2)
            let lt = (a: 1, b: 2)
            let lt2 = lt
            let nt = (p: (a: 1, b: 2), q: 3)
            let lo: Int? = 3
            \(loop)
        }
        """
        let points = try discover(source, path: "Sample.swift", using: Operators.relational)
        let mutation = try #require(points.first { $0.line == 10 && $0.replacementText != "" }, "no candidate in \(condition)")
        if case let .isolatedOnly(reason) = lowerer.analyze(mutation, source: Data(source.utf8)) { return reason }
        return nil
    }

    @Test("a loop condition that reads through a member, call or subscript is eligible",
          arguments: ["i < t.count", "t.count > i", "i < t[0]", "i < abs(n)", "k < t.count", "k < 10, t.count > 0",
                      "k < 10 || t.count > 0", "(i < t.count)", "(k < 10) && (i < t.count)"])
    func opaqueReadIsEligible(_ condition: String) throws {
        #expect(try reason(condition) == nil)
        if !condition.contains(", ") { #expect(try reason(condition, repeatWhile: true) == nil) }
    }

    @Test("a loop condition the compiler can fold stays isolated",
          arguments: ["5 < 10", "(5 < 10)", "k < 10", "k < n", "i < 5", "tup.0 < 10", "lt.a < 10", "k < Int(10)", "k < Int.max",
                      "k < 10, k > 1", "(k < 10)", "lt2.a < 10", "nt.p.a < 10", "k < Swift.Int.max", "k < size_t.max",
                      "k < 10, let _ = lo", "5 < 10 ? true : i < n", "i < n ? true : t.count > 2"])
    func foldableConditionStaysIsolated(_ condition: String) throws {
        #expect(try reason(condition) == .controlFlowConstant)
    }

    private func loop(_ condition: String) -> String {
        """
        func r() -> Int { 0 }
        func f(_ t: [Int], _ x: Bool) -> Int {
            var i = 0
            let k = 5
            while \(condition) { if r() == 9 { return 1 } }
        }
        """
    }

    private func reason(of lowerer: some SchemataLowerer, operators: [any MutationOperator], source: String) throws
        -> SchemataUnsupportedReason? {
        let points = try discover(source, path: "Sample.swift", using: operators)
        let mutation = try #require(points.first { $0.line == 5 })
        if case let .isolatedOnly(reason) = lowerer.analyze(mutation, source: Data(source.utf8)) { return reason }
        return nil
    }

    @Test("the logical-connector and unary-not lowerers apply the same rule")
    func otherLowerersApplySameRule() throws {
        let logical = LogicalConnectorReplacementSchemataLowerer()
        let unary = UnaryNotRemovalSchemataLowerer()
        #expect(try reason(of: logical, operators: Operators.logicalConnector, source: loop("i < t.count && x")) == nil)
        #expect(try reason(of: logical, operators: Operators.logicalConnector, source: loop("k < 10 && x")) == .controlFlowConstant)
        #expect(try reason(of: unary, operators: Operators.unaryNotRemoval, source: loop("!t.isEmpty")) == nil)
        #expect(try reason(of: unary, operators: Operators.unaryNotRemoval, source: loop("!(k < 10)")) == .controlFlowConstant)
    }
}
