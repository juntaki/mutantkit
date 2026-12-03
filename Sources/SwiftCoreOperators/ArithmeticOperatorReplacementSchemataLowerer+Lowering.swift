import Foundation
import MutationModel
import SwiftFrontend

// MARK: - Lowering

extension ArithmeticOperatorReplacementSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = ArithmeticOperatorReplacementOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        try SchemataPointRewrite.infix(point, resolved: resolveInfix(for: point, in: source))
    }
}
