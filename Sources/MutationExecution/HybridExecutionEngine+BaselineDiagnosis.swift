import MutationModel

extension HybridExecutionEngine {
    /// The run's own account of why its baseline failed, for the one `baselineMismatch` violation;
    /// `nil` when neither portion recorded one (the checker then words it generically).
    static func checkIntegrity(
        _ context: Context, _ ledger: ResultLedger<MutationResult>, _ baselinePassed: Bool, _ interruption: RunInterruption?,
        _ schemataPortion: SchemataPortionResult, _ sharedBaseline: SharedBaselineEstablisher.Outcome
    ) -> IntegrityReport {
        IntegrityChecker.check(
            plan: context.plan, ledger: ledger, baselinePassed: baselinePassed,
            baselineDiagnosis: baselineDiagnosis(schemataPortion, sharedBaseline), interruptedBy: interruption
        )
    }

    private static func baselineDiagnosis(
        _ schemataPortion: SchemataPortionResult, _ sharedBaseline: SharedBaselineEstablisher.Outcome
    ) -> String? {
        switch (schemataPortion, sharedBaseline) {
        case let (.baselineFailed(_, diagnosis), _), let (_, .failed(_, diagnosis)): diagnosis
        default: nil
        }
    }
}
