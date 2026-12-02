import Foundation
import MutationModel
import SwiftFrontend
import SwiftSyntax

/// Embeds `swift.core.unary-not-removal` points into a schema binary —
/// behind a closed scoring gate (see `SchemataLowererRegistry.builtIn`'s own
/// doc comment: this type is never listed there yet, so it is never reached
/// by `SchemataChunkPlanner` in production, only exercised directly by this
/// file's own tests).
///
/// Structurally simpler than `RelationalOperatorReplacementSchemataLowerer`/
/// `LogicalConnectorReplacementSchemataLowerer`: `!x` -> `x` has one operand,
/// not two, and — unlike those two infix lowerers, whose `MutationPoint`
/// anchors only the operator token and needs re-resolving to the enclosing
/// `InfixOperatorExprSyntax` to find the real rewrite envelope —
/// `UnaryNotRemovalOperator` anchors its `MutationPoint` to the *whole*
/// `PrefixOperatorExprSyntax` (`!x`) already, exactly the same shape
/// `BoolLiteralSchemataLowerer` has for its own single-node literal anchor.
/// `point.utf8Range` is already the correct rewrite envelope; no parent
/// lookup needed. `point.originalText`/`point.replacementText` are used
/// verbatim in the lowered ternary, same as `BoolLiteralSchemataLowerer`
/// does, rather than reconstructed from an operand pair.
///
/// Still needs the one thing `BoolLiteralSchemataLowerer` never had to
/// worry about: an operand. `x` appears twice in the lowered source text
/// (once per ternary branch: `x` and `!x`), so `analyze` restricts
/// eligibility to operands syntactically provable to be side-effect-free
/// and idempotent — same conservative operand-safety analysis ROR's and
/// logical-connector's lowerers already apply, since only one of the two
/// textual copies ever actually evaluates at runtime (Swift's `?:` only
/// evaluates its selected branch) but a re-evaluation hazard would exist if
/// that were ever untrue.
public struct UnaryNotRemovalSchemataLowerer: SchemataLowerer {
    public static let lowererID = "swift.core.unary-not-removal.schemata"
    public static let lowererVersion = 3
    /// Same v3 runtime protocol every other lowerer uses.
    public static let runtimeABIVersion = BoolLiteralSchemataLowerer.runtimeABIVersion

    public let descriptor = SchemataLowererDescriptor(
        lowererID: lowererID, lowererVersion: lowererVersion, runtimeABIVersion: runtimeABIVersion,
        supportedOperatorIDs: [UnaryNotRemovalOperator.descriptor.id]
    )

    public init() {}

    // MARK: - Eligibility

    public func analyze(_ point: MutationPoint, source: Data) -> SchemataEligibility {
        guard point.operatorID == UnaryNotRemovalOperator.descriptor.id else {
            return .isolatedOnly(reason: .operatorNotYetLowered(operatorID: point.operatorID))
        }

        let verification = SourceAnchorVerifier.verify(point, against: source, depth: .full)
        guard verification.isValid else {
            return .isolatedOnly(reason: .structuralConflict(reason: verification.diagnosis))
        }
        guard let node = SourceAnchorVerifier.matchedNode(for: point, in: source),
              let prefix = node.as(PrefixOperatorExprSyntax.self)
        else {
            return .isolatedOnly(reason: .structuralConflict(reason: "no PrefixOperatorExprSyntax resolved at the anchor"))
        }
        guard !OperatorExclusions.isInsideResultBuilderBody(Syntax(prefix)) else {
            return .isolatedOnly(reason: .resultBuilderBody)
        }
        // `while !false { }` compiles with no trailing return, the
        // same reachability fact `while true` does — see
        // `OperatorExclusions.isInsideLoopConditionExpressionTree`'s own
        // doc comment for the confirmed-empirically-broader hazard this
        // guards against.
        guard !OperatorExclusions.isInsideLoopConditionExpressionTree(Syntax(prefix)) else {
            return .isolatedOnly(reason: .controlFlowConstant)
        }
        if Self.isDirectlyWrappedInTryOrAwait(prefix) {
            return .isolatedOnly(reason: .asyncOrThrowingExpression)
        }
        if let reason = Self.unsafetyReason(for: prefix.expression) {
            return .isolatedOnly(reason: reason)
        }

        return .eligible(loweringKind: .expressionTernary, rewriteEnvelope: point.utf8Range, conflictKeys: [])
    }

    /// `nil` when `operand` is safe to reference twice in lowered source
    /// text. Same recognized-safe set ROR's/logical-connector's lowerers
    /// use: an identifier, `self`, a literal, a safe member-access chain
    /// (recursively), or a parenthesized wrapping of one of those — anything
    /// else falls back to isolated, never assumed safe by omission.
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
        // A nested `!` (`!(!flag)`) is itself a distinct, independently-
        // discovered mutation site — safe to reference twice in *this*
        // site's lowered text only if its own operand is, which recursion
        // proves the same way member-access bases are proven above.
        if let nestedPrefix = unwrapped.as(PrefixOperatorExprSyntax.self) {
            return Self.unsafetyReason(for: nestedPrefix.expression)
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

    private static func isDirectlyWrappedInTryOrAwait(_ prefix: PrefixOperatorExprSyntax) -> Bool {
        var current = Syntax(prefix)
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

extension UnaryNotRemovalSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = UnaryNotRemovalOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        SchemataPointRewrite.parenthesized(point)
    }
}
