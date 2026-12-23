import ArgumentParser
import MutationModel

// Foundation is needed off Darwin only.
#if !canImport(Darwin)
    import Foundation
#endif

/// One option rule that was broken. `description` is the complete message the
/// user sees, always naming the flag.
struct OptionRuleViolation: Error, Equatable, CustomStringConvertible {
    let description: String
}

/// Shared validation for command-line options, so every command answers the
/// same two questions the same way:
///
/// - **Size**: a count or limit outside its bounds is rejected with the flag,
///   the value and the bound — never clamped or ignored quietly.
/// - **Effect**: an option that cannot change anything in the combination
///   given is rejected with the reason — never accepted and dropped.
///
/// The checks are pure (they return the violation); `enforce` is the single
/// place that prints and exits, so commands cannot disagree on exit code or
/// wording.
enum OptionRules {
    /// `flag`'s integer `value` must lie within `minimum...maximum`.
    /// `maximumReason` says where an upper bound comes from, e.g. "the number of mutants in the plan".
    static func integer(
        _ flag: String, _ value: Int, atLeast minimum: Int? = nil, atMost maximum: Int? = nil, maximumReason: String? = nil
    ) -> OptionRuleViolation? {
        if let minimum, value < minimum {
            return OptionRuleViolation(description: "\(flag) must be at least \(minimum) (got \(value)).")
        }
        if let maximum, value > maximum {
            let source = maximumReason.map { ", \($0)" } ?? ""
            return OptionRuleViolation(description: "\(flag) must be at most \(maximum)\(source) (got \(value)).")
        }
        return nil
    }

    /// `flag` was passed (`wasGiven`) but, in this combination, `noEffectBecause` is true, so nothing would read it.
    /// `remedy` says how to make it count or to drop it.
    static func ignored(
        _ flag: String, wasGiven: Bool, noEffectBecause isIgnored: Bool, reason: String, remedy: String
    ) -> OptionRuleViolation? {
        guard wasGiven, isIgnored else { return nil }
        return OptionRuleViolation(description: "\(flag) has no effect \(reason). \(remedy)")
    }

    /// Prints every violation to standard error and fails as bad input; returns when there are none.
    static func enforce(_ violations: OptionRuleViolation?...) throws {
        try enforce(asJSON: false, violations)
    }

    /// As `enforce`, but a command that promises JSON on stdout under `--json` reports the violations as its JSON error.
    static func enforce(asJSON: Bool, _ violations: [OptionRuleViolation?]) throws {
        let found = violations.compactMap { $0 }
        guard !found.isEmpty else { return }
        if asJSON {
            try JSONOutput.emitError(
                code: "invalidOptions", message: found.map(\.description).joined(separator: " "),
                remedy: "Fix the option combination and re-run."
            )
        } else {
            for violation in found { StderrDiagnostics.note(violation.description) }
        }
        throw ExitCode(MutantKitExit.operationalError)
    }
}
