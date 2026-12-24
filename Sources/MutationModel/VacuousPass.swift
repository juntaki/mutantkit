// Foundation is needed off Darwin only.
#if !canImport(Darwin)
    import Foundation
#endif

/// The one rule for a verdict command that would otherwise report success
/// having checked nothing. Two shapes, kept deliberately different:
///
/// - `noThresholds`: a policy check with no policy. Nothing could ever fail, so
///   the command refuses (operational error) instead of printing "passed".
/// - `nothingMeasured`: the policy or the report is fine but its scope is empty
///   (zero mutants, zero results). An empty scope is legitimate (a diff-scoped
///   run that touches no mutable line), so the verdict is unchanged and the
///   command says on stderr that the pass covers nothing.
///
/// Every command that can throw a verdict exit (`MutantKitExit.integrityFailure`,
/// `qualityGateFailure`, `notFullyVerified`, `survivorsFound`) goes through this type
/// or is listed, with a reason, in `VacuousPassTests`. `verify-run` and `trust` need
/// neither: they already fail a report with no results.
public enum VacuousPass: Error, Equatable, CustomStringConvertible {
    case noThresholds
    case nothingMeasured(subject: String)

    public var description: String {
        switch self {
        case .noThresholds:
            "No quality-gate thresholds are configured, so nothing would be checked. "
                + "Set at least one of --minimum-tested, --minimum-effective, --maximum-survivors, "
                + "--regression-maximum-drop, --new-survivors-maximum, or a qualityGate key in mutantkit.yml "
                + "(testedScore.minimum, effectiveScore.minimum, regression.maximumDrop, survived.newMaximum)."
        case let .nothingMeasured(subject):
            "\(subject) is empty (0 mutants), so this pass checked nothing."
        }
    }

    public var jsonCode: String {
        switch self {
        case .noThresholds: "noThresholdsConfigured"
        case .nothingMeasured: "nothingMeasured"
        }
    }

    /// Throws `.noThresholds` when no threshold of any kind is set.
    public static func requireThresholds(_ thresholds: QualityGateThresholds) throws {
        if thresholds == QualityGateThresholds() { throw VacuousPass.noThresholds }
    }

    /// Writes the empty-scope warning when `count` is zero; returns whether it did.
    @discardableResult
    public static func warnIfEmpty(count: Int, subject: String) -> Bool {
        guard count == 0 else { return false }
        StderrDiagnostics.warning(VacuousPass.nothingMeasured(subject: subject).description)
        return true
    }
}
