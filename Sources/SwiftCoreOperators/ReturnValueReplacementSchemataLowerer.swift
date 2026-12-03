import Foundation
import MutationModel
import SwiftFrontend

/// Embeds `swift.core.return-value-replacement` points into a schema
/// binary — behind a closed scoring gate (see `SchemataLowererRegistry
/// .builtIn`'s own doc comment: this type is never listed there yet).
///
/// Has `BoolLiteralSchemataLowerer`'s exact shape, not ROR's/logical-
/// connector's/ternary-branch-swap's: `ReturnValueReplacementOperator`'s
/// `MutationPoint` anchors the returned expression itself, and
/// `replacementText` is always a fixed, type-appropriate neutral literal —
/// `"0"`, `"\"\""`, `"[]"`, `"[:]"`, or `"nil"` — never a differently-shaped
/// expression built from an operand. Both arms of the lowered ternary are
/// therefore trivially and identically typed regardless of which the
/// runtime selects, with nothing duplicated that could carry a side effect:
/// `.literalSelection`, no operand-safety analysis needed, same reasoning
/// `BoolLiteralSchemataLowerer`'s own doc comment gives for `true`/`false`.
public struct ReturnValueReplacementSchemataLowerer: SchemataLowerer {
    public static let lowererID = "swift.core.return-value-replacement.schemata"
    public static let lowererVersion = 1
    public static let runtimeABIVersion = BoolLiteralSchemataLowerer.runtimeABIVersion

    public let descriptor = SchemataLowererDescriptor(
        lowererID: lowererID, lowererVersion: lowererVersion, runtimeABIVersion: runtimeABIVersion,
        supportedOperatorIDs: [ReturnValueReplacementOperator.descriptor.id]
    )

    public init() {}

    // MARK: - Eligibility

    public func analyze(_ point: MutationPoint, source: Data) -> SchemataEligibility {
        guard point.operatorID == ReturnValueReplacementOperator.descriptor.id else {
            return .isolatedOnly(reason: .operatorNotYetLowered(operatorID: point.operatorID))
        }

        let verification = SourceAnchorVerifier.verify(point, against: source, depth: .full)
        guard verification.isValid else {
            return .isolatedOnly(reason: .structuralConflict(reason: verification.diagnosis))
        }
        guard let node = SourceAnchorVerifier.matchedNode(for: point, in: source) else {
            return .isolatedOnly(reason: .structuralConflict(reason: "no syntax node resolved at the anchor"))
        }
        guard !OperatorExclusions.isInsideResultBuilderBody(node) else {
            return .isolatedOnly(reason: .resultBuilderBody)
        }

        return .eligible(loweringKind: .literalSelection, rewriteEnvelope: point.utf8Range, conflictKeys: [])
    }
}

// MARK: - Lowering

extension ReturnValueReplacementSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = ReturnValueReplacementOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        SchemataPointRewrite.verbatim(point)
    }
}
