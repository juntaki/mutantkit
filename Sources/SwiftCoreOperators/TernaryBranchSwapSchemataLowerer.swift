import Foundation
import MutationModel
import SwiftFrontend
import SwiftSyntax

/// Embeds `swift.core.ternary-branch-swap` points into a schema binary —
/// behind a closed scoring gate (see `SchemataLowererRegistry.builtIn`'s own
/// doc comment: this type is never listed there yet).
///
/// `TernaryBranchSwapOperator` anchors its `MutationPoint` to the whole
/// `TernaryExprSyntax` (`a ? b : c`), with `replacementText` already the
/// complete swapped text (`a ? c : b`) — same single-node-anchor,
/// verbatim-text shape `UnaryNotRemovalSchemataLowerer` has, not the
/// infix-with-parent-lookup shape ROR's/logical-connector's lowerers need.
///
/// The lowered ternary embeds both the original and swapped text as whole
/// units: `(selector ? (a ? c : b) : (a ? b : c))`. That duplicates `a`
/// (the condition), `b`, and `c` each twice across the two outer arms — the
/// same duplication shape ROR's lhs/rhs have — so `analyze` applies the
/// identical conservative operand-safety check to all three of
/// condition/then/else, not just the condition: each is textually
/// duplicated the same way, so each gets the same defense-in-depth
/// treatment, even though only one outer arm (and, within it, only one of
/// `b`/`c`, per the ternary's own inherent short-circuit) ever actually
/// evaluates at runtime.
public struct TernaryBranchSwapSchemataLowerer: SchemataLowerer {
    public static let lowererID = "swift.core.ternary-branch-swap.schemata"
    public static let lowererVersion = 3
    public static let runtimeABIVersion = BoolLiteralSchemataLowerer.runtimeABIVersion

    public let descriptor = SchemataLowererDescriptor(
        lowererID: lowererID, lowererVersion: lowererVersion, runtimeABIVersion: runtimeABIVersion,
        supportedOperatorIDs: [TernaryBranchSwapOperator.descriptor.id]
    )

    public init() {}

    // MARK: - Eligibility

    public func analyze(_ point: MutationPoint, source: Data) -> SchemataEligibility {
        guard point.operatorID == TernaryBranchSwapOperator.descriptor.id else {
            return .isolatedOnly(reason: .operatorNotYetLowered(operatorID: point.operatorID))
        }

        let verification = SourceAnchorVerifier.verify(point, against: source, depth: .full)
        guard verification.isValid else {
            return .isolatedOnly(reason: .structuralConflict(reason: verification.diagnosis))
        }
        guard let node = SourceAnchorVerifier.matchedNode(for: point, in: source),
              let ternary = node.as(TernaryExprSyntax.self)
        else {
            return .isolatedOnly(reason: .structuralConflict(reason: "no TernaryExprSyntax resolved at the anchor"))
        }
        guard !OperatorExclusions.isInsideResultBuilderBody(Syntax(ternary)) else {
            return .isolatedOnly(reason: .resultBuilderBody)
        }
        // `while true ? true : true { }` compiles with no trailing
        // return, the same reachability fact `while true` does — see
        // `OperatorExclusions.isInsideLoopConditionExpressionTree`'s own
        // doc comment for the confirmed-empirically-broader hazard this
        // guards against.
        guard !OperatorExclusions.isInsideLoopConditionExpressionTree(Syntax(ternary)) else {
            return .isolatedOnly(reason: .controlFlowConstant)
        }
        if Self.isDirectlyWrappedInTryOrAwait(ternary) {
            return .isolatedOnly(reason: .asyncOrThrowingExpression)
        }
        if let reason = Self.unsafetyReason(for: ternary.condition) {
            return .isolatedOnly(reason: reason)
        }
        if let reason = Self.unsafetyReason(for: ternary.thenExpression) {
            return .isolatedOnly(reason: reason)
        }
        if let reason = Self.unsafetyReason(for: ternary.elseExpression) {
            return .isolatedOnly(reason: reason)
        }

        return .eligible(loweringKind: .expressionTernary, rewriteEnvelope: point.utf8Range, conflictKeys: [])
    }

    private static func unsafetyReason(for operand: ExprSyntax) -> SchemataUnsupportedReason? {
        let unwrapped = Self.unwrapParentheses(operand)

        if let sequence = unwrapped.as(SequenceExprSyntax.self) {
            return .structuralConflict(reason: "unexpected unfolded SequenceExprSyntax: \(sequence.trimmedDescription)")
        }
        if Self.isSafeLeafOperand(unwrapped) {
            return nil
        }
        if let member = unwrapped.as(MemberAccessExprSyntax.self) {
            guard let base = member.base else { return nil }
            return Self.unsafetyReason(for: base)
        }
        if let nested = unwrapped.as(TernaryExprSyntax.self) {
            // A nested ternary in one branch is its own independent
            // mutation site (`TernaryBranchSwapOperator`'s own doc comment)
            // — safe to reference twice in *this* site's lowered text only
            // if it is itself, recursively.
            if let reason = Self.unsafetyReason(for: nested.condition) { return reason }
            if let reason = Self.unsafetyReason(for: nested.thenExpression) { return reason }
            return Self.unsafetyReason(for: nested.elseExpression)
        }
        if ComposedBooleanOperand.isComposed(unwrapped) {
            return ComposedBooleanOperand.unsafetyReason(for: unwrapped, recurse: Self.unsafetyReason(for:))
        }
        if ComposedBooleanOperand.isAcceptedCall(unwrapped) { return nil }
        return Self.unsafeOperandReason(for: unwrapped)
    }

    private static func isSafeLeafOperand(_ unwrapped: ExprSyntax) -> Bool {
        unwrapped.is(DeclReferenceExprSyntax.self) || unwrapped.is(IntegerLiteralExprSyntax.self)
            || unwrapped.is(FloatLiteralExprSyntax.self) || unwrapped.is(StringLiteralExprSyntax.self)
            || unwrapped.is(BooleanLiteralExprSyntax.self) || unwrapped.is(NilLiteralExprSyntax.self)
    }

    private static func unsafeOperandReason(for unwrapped: ExprSyntax) -> SchemataUnsupportedReason {
        if unwrapped.is(FunctionCallExprSyntax.self) {
            return .unsupportedOperand(reason: "function call operand: \(unwrapped.trimmedDescription)")
        }
        if unwrapped.is(SubscriptCallExprSyntax.self) {
            return .unsupportedOperand(reason: "subscript operand: \(unwrapped.trimmedDescription)")
        }
        if unwrapped.is(AwaitExprSyntax.self) || unwrapped.is(TryExprSyntax.self) {
            return .asyncOrThrowingExpression
        }
        if unwrapped.is(ClosureExprSyntax.self) {
            return .unsupportedOperand(reason: "closure operand: \(unwrapped.trimmedDescription)")
        }
        if unwrapped.is(OptionalChainingExprSyntax.self) {
            return .unsupportedOperand(reason: "optional-chaining operand: \(unwrapped.trimmedDescription)")
        }
        if unwrapped.is(ForceUnwrapExprSyntax.self) {
            return .unsupportedOperand(reason: "force-unwrap operand: \(unwrapped.trimmedDescription)")
        }
        if unwrapped.is(MacroExpansionExprSyntax.self) {
            return .unsupportedOperand(reason: "macro-expansion operand: \(unwrapped.trimmedDescription)")
        }
        if unwrapped.is(KeyPathExprSyntax.self) {
            return .unsupportedOperand(reason: "key-path operand: \(unwrapped.trimmedDescription)")
        }
        if unwrapped.is(InOutExprSyntax.self) {
            return .ownershipSensitiveExpression
        }
        if unwrapped.is(PrefixOperatorExprSyntax.self) {
            return .unsupportedOperand(reason: "prefix operator operand: \(unwrapped.trimmedDescription)")
        }
        return .unsupportedOperand(reason: "unrecognized operand kind \(unwrapped.kind): \(unwrapped.trimmedDescription)")
    }

    private static func isDirectlyWrappedInTryOrAwait(_ ternary: TernaryExprSyntax) -> Bool {
        var current = Syntax(ternary)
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

    private static func unwrapParentheses(_ expr: ExprSyntax) -> ExprSyntax {
        var current = expr
        while let tuple = current.as(TupleExprSyntax.self), tuple.elements.count == 1, tuple.elements.first?.label == nil {
            current = tuple.elements.first!.expression
        }
        return current
    }
}

// MARK: - Lowering

extension TernaryBranchSwapSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = TernaryBranchSwapOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        SchemataPointRewrite.parenthesized(point)
    }
}
