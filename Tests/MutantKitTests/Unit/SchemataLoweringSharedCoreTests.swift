import Foundation
import MutationModel
@testable import SwiftCoreOperators
import SwiftFrontend
import Testing

/// Behaviour the shared lowering core gives every lowerer identically.
@Suite("SchemataLoweringSharedCore")
struct SchemataLoweringSharedCoreTests {
    private static let lowerers: [(any CoreSchemataLowerer.Type, any SchemataLowerer)] = [
        (BoolLiteralSchemataLowerer.self, BoolLiteralSchemataLowerer()),
        (ArithmeticOperatorReplacementSchemataLowerer.self, ArithmeticOperatorReplacementSchemataLowerer()),
        (RelationalOperatorReplacementSchemataLowerer.self, RelationalOperatorReplacementSchemataLowerer()),
        (LogicalConnectorReplacementSchemataLowerer.self, LogicalConnectorReplacementSchemataLowerer()),
        (NilCoalescingFallbackSchemataLowerer.self, NilCoalescingFallbackSchemataLowerer()),
        (ReturnValueReplacementSchemataLowerer.self, ReturnValueReplacementSchemataLowerer()),
        (TernaryBranchSwapSchemataLowerer.self, TernaryBranchSwapSchemataLowerer()),
        (UnaryNotRemovalSchemataLowerer.self, UnaryNotRemovalSchemataLowerer())
    ]

    @Test("each lowerer accepts exactly the operator its descriptor declares")
    func operatorIDMatchesDescriptor() {
        for (type, lowerer) in Self.lowerers {
            #expect(lowerer.descriptor.supportedOperatorIDs == [type.loweredOperatorID])
            #expect(lowerer.descriptor.lowererID == type.lowererID)
        }
    }

    @Test("every lowerer rejects an empty chunk and a foreign-operator chunk through the shared validation")
    func sharedValidation() throws {
        let source = "func f() -> Bool { true }"
        let points = try discover(source, path: "Sample.swift", using: Operators.boolLiteral)
        let point = try #require(points.first)
        for (type, lowerer) in Self.lowerers {
            let empty = SchemataChunk(chunkID: "c", points: [], projectIdentity: "P", target: "T", module: "M", product: "Prod")
            #expect(throws: SchemataLoweringError.emptyChunk) { try lowerer.lower(empty, sources: []) }
            guard type.loweredOperatorID != point.operatorID else { continue }
            let foreign = SchemataChunk(chunkID: "c", points: [point], projectIdentity: "P", target: "T", module: "M", product: "Prod")
            let sources = [SchemataSourceFile(relativePath: "Sample.swift", contents: source, prependedLineCount: 0)]
            #expect(throws: SchemataLoweringError.unsupportedOperator(operatorID: point.operatorID)) {
                try lowerer.lower(foreign, sources: sources)
            }
        }
    }
}
