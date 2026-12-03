import Foundation
import MutationModel
import SwiftFrontend
import SwiftSyntax

/// The exact replacement `RelationalOperatorReplacementOperator` itself
/// generates — the isolated operator's own `replacements` table is the
/// single source of truth for which operator maps to which; this type only
/// mirrors it far enough to assert the mirror never drifts (see
/// `RelationalOperatorReplacementSchemataLowererTests
/// .isolatedAndSchemataAgreeOnEveryVariant`). Never hand-written as an
/// independent table for schemata's own use.
public struct RelationalMutationVariant: Codable, Hashable, Sendable {
    public let originalOperator: String
    public let replacementOperator: String

    public init(originalOperator: String, replacementOperator: String) {
        self.originalOperator = originalOperator
        self.replacementOperator = replacementOperator
    }
}

/// Embeds `swift.core.relational-operator-replacement` points into a schema
/// binary — behind a closed scoring gate (see `SchemataLowererRegistry
/// .builtIn`'s own doc comment: this type is never listed there yet, so it
/// is never reached by `SchemataChunkPlanner` in production, only exercised
/// directly by this file's own tests). Implemented so that when the gate
/// does open, no lowering logic is left to write under time pressure.
///
/// Unlike `BoolLiteralSchemataLowerer`'s `.literalSelection` shape (replace
/// one literal with another of the identical type — no risk to operand
/// evaluation, since there are no operands), a relational comparison's
/// `lhs`/`rhs` appear twice in the lowered source text (once per operator
/// branch). This lowerer restricts eligibility (`analyze`) to operands
/// syntactically provable to be side-effect-free and idempotent — an
/// identifier reference, `self`, a simple (non-computed-property-risking)
/// member access chain, a literal, or a parenthesized safe expression, and
/// nothing else (no calls, subscripts, `await`, `try`, closures,
/// autoclosures, optional chaining, force-unwraps, macros, key paths, or
/// ownership-sensitive bindings — see `isSafeOperand`) — so textual
/// duplication is never a *behavioral* hazard even before considering
/// evaluation count.
///
/// It then lowers directly to a ternary conditional expression selecting
/// between the two operator applications, each applied to `lhs`/`rhs`
/// verbatim — no intermediate closure, no local bindings, no shared generic
/// type parameter forcing both operands to unify. Swift's `?:` only
/// evaluates the selected branch, so `lhs`/`rhs` are each evaluated exactly
/// once at runtime despite appearing twice in the source text (see
/// `RelationalOperatorReplacementSchemataLowererTests
/// .ternarySelectsOnlyOneBranchAtRuntime`). Letting the compiler see `lhs
/// op rhs` directly (rather than through a helper that first binds both
/// operands to one common type) is what lets `Decimal`-vs-literal
/// contextual typing, heterogeneous `BinaryInteger` comparisons (`Int >=
/// UInt32`), and custom/generic `Comparable` overloads all type-check
/// exactly as the original, unmutated expression does.
public struct RelationalOperatorReplacementSchemataLowerer: SchemataLowerer {
    public static let lowererID = "swift.core.relational-operator-replacement.schemata"
    public static let lowererVersion = 4
    /// Same v3 runtime protocol `BoolLiteralSchemataLowerer` already uses —
    /// one shared runtime, not a second one invented for this operator.
    public static let runtimeABIVersion = BoolLiteralSchemataLowerer.runtimeABIVersion

    public let descriptor = SchemataLowererDescriptor(
        lowererID: lowererID, lowererVersion: lowererVersion, runtimeABIVersion: runtimeABIVersion,
        supportedOperatorIDs: [RelationalOperatorReplacementOperator.descriptor.id]
    )

    public init() {}

    // MARK: - Eligibility

    public func analyze(_ point: MutationPoint, source: Data) -> SchemataEligibility {
        guard point.operatorID == RelationalOperatorReplacementOperator.descriptor.id else {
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
        // `while 5 < 10 { }` compiles with no trailing return, the
        // same reachability fact `while true` does — see
        // `OperatorExclusions.isInsideLoopConditionExpressionTree`'s own
        // doc comment for the confirmed-empirically-broader hazard this
        // guards against.
        guard !OperatorExclusions.isInsideLoopConditionExpressionTree(Syntax(resolved.infix)) else {
            return .isolatedOnly(reason: .controlFlowConstant)
        }
        // `try`/`await` can wrap the *whole* comparison (`try (a < throwingB())`)
        // rather than sitting inside either operand — an operand-only check
        // would miss that shape. Checked here, at the infix level, in
        // addition to (never instead of) each operand's own check below,
        // which still catches the far more common case of a throwing/
        // awaiting call as one of the operands themselves.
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
    /// `InfixOperatorExprSyntax` — the operator token alone (what
    /// `MutationPoint.utf8Range` anchors to) carries no operand
    /// information; the infix parent is where `leftOperand`/`rightOperand`
    /// live. Re-parses from `source` fresh — never reuses a tree from an
    /// earlier call, the same discipline `SourceAnchorVerifier` itself
    /// applies, so a stale tree can never be mistaken for a fresh one.
    private static func resolveInfix(for point: MutationPoint, in source: Data) -> (infix: InfixOperatorExprSyntax, operatorNode: Syntax)? {
        guard let operatorNode = SourceAnchorVerifier.matchedNode(for: point, in: source),
              let infix = operatorNode.parent?.as(InfixOperatorExprSyntax.self)
        else { return nil }
        return (infix, operatorNode)
    }

    /// `nil` when `operand` is safe to evaluate a second time (bind to a
    /// local exactly once and reference the local twice, never the
    /// original expression text twice) — the specific hazard this lowering
    /// exists to never introduce. Deliberately conservative: an operand
    /// kind not explicitly recognized here falls back to isolated, never
    /// assumed safe.
    private static func unsafetyReason(for operand: ExprSyntax) -> SchemataUnsupportedReason? {
        let unwrapped = Self.unwrapParentheses(operand)

        if let sequence = unwrapped.as(SequenceExprSyntax.self) {
            // A folded tree should never actually contain an un-folded
            // SequenceExprSyntax at this point (the parser output was
            // already run through `SyntaxFolding.fold` before `analyze`
            // ever sees it) — treated as unsafe rather than assumed
            // foldable, since trusting an unfolded sequence's shape here
            // would be exactly the kind of unproven assumption this
            // lowerer exists to avoid.
            return .structuralConflict(reason: "unexpected unfolded SequenceExprSyntax: \(sequence.trimmedDescription)")
        }
        if Self.isSafeLeafOperand(unwrapped) {
            return nil
        }
        if let member = unwrapped.as(MemberAccessExprSyntax.self) {
            // A member access chain is only safe if its own base is safe,
            // recursively — `a.b.c` is safe iff `a` is (a plain identifier
            // or `self`), and the access itself is a property/case
            // reference, never a call. `MemberAccessExprSyntax` alone
            // (no trailing `()`) can never be a function *call* — a call
            // is a distinct `FunctionCallExprSyntax` node wrapping it —
            // but the base could still itself be unsafe (e.g.
            // `foo().bar`), which recursion below catches.
            guard let base = member.base else {
                // An implicit-member `.foo` (base inferred from context) —
                // no operand to recurse into; the reference itself cannot
                // be a call or have a side effect.
                return nil
            }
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

    /// Every recognized-but-unsafe operand kind, and the conservative
    /// default reject for anything not recognized at all — split out of
    /// `unsafetyReason` purely to keep each function's branch count
    /// reviewable; the classification itself is unchanged.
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
        // Anything else (ternary, array/dictionary literal, binary
        // expression, type expression, etc.) is not on the recognized-safe
        // list — conservatively rejected, never assumed safe by omission.
        return .unsupportedOperand(reason: "unrecognized operand kind \(unwrapped.kind): \(unwrapped.trimmedDescription)")
    }

    /// Whether `infix`'s own immediate parent chain (through parentheses
    /// only — never further, to avoid flagging an unrelated `try`
    /// somewhere earlier in the same statement) is a `try`/`await`
    /// expression directly wrapping this comparison.
    private static func isDirectlyWrappedInTryOrAwait(_ infix: InfixOperatorExprSyntax) -> Bool {
        var current = Syntax(infix)
        while let parent = current.parent {
            // A single-parenthesized expression `(...)` is three real
            // syntax levels, not one: `TupleExprSyntax` ->
            // `LabeledExprListSyntax` -> `LabeledExprSyntax` ->
            // `.expression`. All three are transparently skipped as "just
            // parentheses" here, the same way `unwrapParentheses` skips
            // them from the other direction (down into an operand).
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

extension RelationalOperatorReplacementSchemataLowerer: CoreSchemataLowerer {
    static let loweredOperatorID = RelationalOperatorReplacementOperator.descriptor.id

    public func lower(_ chunk: SchemataChunk, sources: [SchemataSourceFile]) throws -> SchemataProgram {
        try SchemataLoweringCore.lower(self, chunk, sources: sources)
    }

    static func rewrite(_ point: MutationPoint, in source: Data) throws -> SchemataPointRewrite {
        try SchemataPointRewrite.infix(point, resolved: resolveInfix(for: point, in: source))
    }
}
