import Foundation
import MutationModel
import SwiftFrontend
import SwiftSyntax

/// The exact replacement `LogicalConnectorReplacementOperator` itself
/// generates — the isolated operator's own `replacements` table is the
/// single source of truth for which connector maps to which; this type only
/// mirrors it far enough to assert the mirror never drifts (see
/// `LogicalConnectorReplacementSchemataLowererTests
/// .isolatedAndSchemataAgreeOnEveryVariant`). Never hand-written as an
/// independent table for schemata's own use.
public struct LogicalConnectorMutationVariant: Codable, Hashable, Sendable {
    public let originalOperator: String
    public let replacementOperator: String

    public init(originalOperator: String, replacementOperator: String) {
        self.originalOperator = originalOperator
        self.replacementOperator = replacementOperator
    }
}

/// Embeds `swift.core.logical-connector-replacement` points into a schema
/// binary — behind a closed scoring gate (see `SchemataLowererRegistry
/// .builtIn`'s own doc comment: this type is never listed there yet, so it
/// is never reached by `SchemataChunkPlanner` in production, only exercised
/// directly by this file's own tests). Implemented so that when the gate
/// does open, no lowering logic is left to write under time pressure — the
/// same discipline `RelationalOperatorReplacementSchemataLowerer` was built
/// under, and this lowerer's structure mirrors that one almost exactly:
/// `&&`/`||` is the same "operator appears twice in lowered source text,
/// operands must be provably safe to re-reference, only one branch actually
/// evaluates at runtime" shape as a relational comparison, not a new one.
///
/// Short-circuit evaluation is preserved: the ternary selects one whole
/// `lhs && rhs` or `lhs || rhs` branch, and only that branch's own
/// short-circuit rule ever runs — this never turns a short-circuited `rhs`
/// into an eagerly-evaluated one, because the *other* branch (containing the
/// second textual copy of `rhs`) is exactly what a ternary's non-selected
/// arm guarantees stays unevaluated.
///
/// Restricts eligibility (`analyze`) the same way ROR's lowerer does:
/// operands must be syntactically provable to be side-effect-free and
/// idempotent — an identifier reference, `self`, a simple member access
/// chain, a literal, or a parenthesized safe expression, and nothing else.
/// This does exclude the common `isValid() && hasPermission()` shape (both
/// operands are calls) from schemata scoring — that mutation still runs,
/// just under isolated mode, exactly like a relational comparison over a
/// function-call operand does today.
public struct LogicalConnectorReplacementSchemataLowerer: SchemataLowerer {
    public static let lowererID = "swift.core.logical-connector-replacement.schemata"
    public static let lowererVersion = 3
    /// Same v3 runtime protocol every other lowerer uses — one shared
    /// runtime, not a second one invented per operator.
    public static let runtimeABIVersion = BoolLiteralSchemataLowerer.runtimeABIVersion

    public let descriptor = SchemataLowererDescriptor(
        lowererID: lowererID, lowererVersion: lowererVersion, runtimeABIVersion: runtimeABIVersion,
        supportedOperatorIDs: [LogicalConnectorReplacementOperator.descriptor.id]
    )

    public init() {}

    // MARK: - Eligibility

    public func analyze(_ point: MutationPoint, source: Data) -> SchemataEligibility {
        guard point.operatorID == LogicalConnectorReplacementOperator.descriptor.id else {
            return .isolatedOnly(reason: .operatorNotYetLowered(operatorID: point.operatorID))
        }

        let verification = SourceAnchorVerifier.verify(point, against: source, depth: .full)
        guard verification.isValid else {
            return .isolatedOnly(reason: .structuralConflict(reason: verification.diagnosis))
        }
        guard let resolved = Self.resolveInfix(for: point, in: source) else {
            return .isolatedOnly(reason: .structuralConflict(reason: "no InfixOperatorExprSyntax parent resolved at the anchor"))
        }
        guard !OperatorExclusions.isInsideResultBuilderBody(Syntax(resolved.infix)) else {
            return .isolatedOnly(reason: .resultBuilderBody)
        }
        // `while true && true { }` compiles with no trailing return,
        // the same reachability fact `while true` does — see
        // `OperatorExclusions.isInsideLoopConditionExpressionTree`'s own
        // doc comment for the confirmed-empirically-broader hazard this
        // guards against.
        guard !OperatorExclusions.isInsideLoopConditionExpressionTree(Syntax(resolved.infix)) else {
            return .isolatedOnly(reason: .controlFlowConstant)
        }
        if Self.isDirectlyWrappedInTryOrAwait(resolved.infix) {
            return .isolatedOnly(reason: .asyncOrThrowingExpression)
        }
        if let reason = Self.unsafetyReason(for: resolved.infix.leftOperand) {
            return .isolatedOnly(reason: reason)
        }
        if let reason = Self.unsafetyReason(for: resolved.infix.rightOperand) {
            return .isolatedOnly(reason: reason)
        }

        let envelope = ByteRange(
            start: resolved.infix.positionAfterSkippingLeadingTrivia.utf8Offset,
            end: resolved.infix.endPositionBeforeTrailingTrivia.utf8Offset
        )
        return .eligible(loweringKind: .expressionTernary, rewriteEnvelope: envelope, conflictKeys: [])
    }

    /// Resolves `point`'s operator-token anchor to its enclosing
    /// `InfixOperatorExprSyntax` — same resolution `RelationalOperatorReplacementSchemataLowerer`
    /// uses, re-parsed fresh from `source` every call, never a reused tree.
    private static func resolveInfix(for point: MutationPoint, in source: Data) -> (infix: InfixOperatorExprSyntax, operatorNode: Syntax)? {
        guard let operatorNode = SourceAnchorVerifier.matchedNode(for: point, in: source),
              let infix = operatorNode.parent?.as(InfixOperatorExprSyntax.self)
        else { return nil }
        return (infix, operatorNode)
    }

    /// `nil` when `operand` is safe to reference twice in lowered source
    /// text (only one copy ever actually evaluates at runtime, but the
    /// *text* is duplicated, so anything with a side effect or non-trivial
    /// cost is rejected regardless). Deliberately conservative: an operand
    /// kind not explicitly recognized here falls back to isolated, never
    /// assumed safe.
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
        return .unsupportedOperand(reason: "unrecognized operand kind \(unwrapped.kind): \(unwrapped.trimmedDescription)")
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

    private static func unwrapParentheses(_ expr: ExprSyntax) -> ExprSyntax {
        var current = expr
        while let tuple = current.as(TupleExprSyntax.self), tuple.elements.count == 1, tuple.elements.first?.label == nil {
            current = tuple.elements.first!.expression
        }
        return current
    }
}

// MARK: - Lowering

extension LogicalConnectorReplacementSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = LogicalConnectorReplacementOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        try SchemataPointRewrite.infix(point, resolved: resolveInfix(for: point, in: source))
    }
}
