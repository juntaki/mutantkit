import Foundation
import MutationModel
import SwiftFrontend
import SwiftSyntax

/// Embeds `swift.core.nil-coalescing-fallback` points (`a ?? b` → `b`) into a
/// schema binary.
///
/// The operator anchors its `MutationPoint` to the whole folded
/// `InfixOperatorExprSyntax`, with `replacementText` the fallback `b` and
/// `originalText` the whole expression: the same single-node, verbatim-text
/// shape `TernaryBranchSwapSchemataLowerer` has, lowered to
/// `(selector ? (b) : (a ?? b))`.
///
/// Unlike the operand-duplicating lowerers there is nothing to prove about
/// evaluation: the mutated arm evaluates only `b`, exactly what the isolated
/// mutant does (`a` is dropped with the `??`), and the original arm evaluates
/// `a ?? b` untouched, so each runs once, in its original order, whatever `a`
/// and `b` are. Only `b`'s *text* is duplicated, which costs compile time and
/// nothing else. What stays isolated is therefore limited to places where the
/// rewrite is not a plain expression substitution: result-builder bodies,
/// loop conditions, a `try`/`await` that covers the whole expression, and a
/// `try`/`await` inside either operand.
public struct NilCoalescingFallbackSchemataLowerer: SchemataLowerer {
    public static let lowererID = "swift.core.nil-coalescing-fallback.schemata"
    public static let lowererVersion = 1
    public static let runtimeABIVersion = BoolLiteralSchemataLowerer.runtimeABIVersion

    public let descriptor = SchemataLowererDescriptor(
        lowererID: lowererID, lowererVersion: lowererVersion, runtimeABIVersion: runtimeABIVersion,
        supportedOperatorIDs: [NilCoalescingFallbackOperator.descriptor.id]
    )

    public init() {}

    // MARK: - Eligibility

    public func analyze(_ point: MutationPoint, source: Data) -> SchemataEligibility {
        guard point.operatorID == NilCoalescingFallbackOperator.descriptor.id else {
            return .isolatedOnly(reason: .operatorNotYetLowered(operatorID: point.operatorID))
        }

        let verification = SourceAnchorVerifier.verify(point, against: source, depth: .full)
        guard verification.isValid else {
            return .isolatedOnly(reason: .structuralConflict(reason: verification.diagnosis))
        }
        guard let node = SourceAnchorVerifier.matchedNode(for: point, in: source),
              let infix = node.as(InfixOperatorExprSyntax.self)
        else {
            return .isolatedOnly(reason: .structuralConflict(reason: "no InfixOperatorExprSyntax resolved at the anchor"))
        }
        guard !OperatorExclusions.isInsideResultBuilderBody(Syntax(infix)) else {
            return .isolatedOnly(reason: .resultBuilderBody)
        }
        guard !OperatorExclusions.isInsideLoopConditionExpressionTree(Syntax(infix)) else {
            return .isolatedOnly(reason: .controlFlowConstant)
        }
        if Self.isDirectlyWrappedInTryOrAwait(infix) || Self.containsTryOrAwait(infix) {
            return .isolatedOnly(reason: .asyncOrThrowingExpression)
        }

        return .eligible(loweringKind: .expressionTernary, rewriteEnvelope: point.utf8Range, conflictKeys: [])
    }

    private static func containsTryOrAwait(_ infix: InfixOperatorExprSyntax) -> Bool {
        final class Finder: SyntaxVisitor {
            var found = false
            override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind {
                found = true
                return .skipChildren
            }

            override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind {
                found = true
                return .skipChildren
            }
        }
        let finder = Finder(viewMode: .sourceAccurate)
        finder.walk(infix)
        return finder.found
    }

    private static func isDirectlyWrappedInTryOrAwait(_ infix: InfixOperatorExprSyntax) -> Bool {
        var current = Syntax(infix)
        while let parent = current.parent {
            if parent.is(LabeledExprSyntax.self) || parent.is(LabeledExprListSyntax.self) {
                current = parent
                continue
            }
            if let tuple = parent.as(TupleExprSyntax.self), tuple.elements.count == 1, tuple.elements.first?.label == nil {
                current = parent
                continue
            }
            if parent.is(TryExprSyntax.self) || parent.is(AwaitExprSyntax.self) { return true }
            return false
        }
        return false
    }
}

// MARK: - Lowering

extension NilCoalescingFallbackSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = NilCoalescingFallbackOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        SchemataPointRewrite.parenthesized(point)
    }
}
