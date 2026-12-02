import Foundation

/// How much of a run may be infrastructure results before the run no longer counts as a measurement.
///
/// An `.infrastructureFailure` result is a fact about the tool run (toolchain, simulator, missing
/// runtime), never about the test suite, so it is excluded from every score denominator. That is
/// right for a stray flake and wrong for a run where most mutants never reached a test: the score
/// is then computed from the few that did, and the run looks complete. `mutantkit run` and
/// `mutantkit gate` therefore apply this one rule to the same report.
public struct InfrastructureResultPolicy: Sendable, Hashable {
    /// A run fails when MORE than this share of its attempted mutants ended as infrastructure
    /// results. 10% tolerates an occasional transient failure and nothing close to a broken setup.
    public static let maximumShare = 0.10

    /// Infrastructure results.
    public let infrastructure: Int
    /// Results that were attempted: every result except `.skipped` (excluded before execution).
    public let attempted: Int

    public init(infrastructure: Int, attempted: Int) {
        self.infrastructure = infrastructure
        self.attempted = attempted
    }

    public init(report: RunReport) {
        let attempted = report.results.filter { $0.outcome != .skipped }
        self.init(
            infrastructure: attempted.filter { $0.outcome == .infrastructureFailure }.count,
            attempted: attempted.count
        )
    }

    public var share: Double { attempted > 0 ? Double(infrastructure) / Double(attempted) : 0 }

    /// True when infrastructure results exceed `maximumShare` of the attempted mutants.
    public var exceedsThreshold: Bool { infrastructure > 0 && share > Self.maximumShare }

    /// One line that leads a summary, or nil when there is no infrastructure result.
    public var headline: String? {
        guard infrastructure > 0 else { return nil }
        let percent = String(format: "%.1f%%", share * 100)
        let limit = String(format: "%.0f%%", Self.maximumShare * 100)
        let counts = "\(infrastructure) of \(attempted) mutants (\(percent)) ended as infrastructure failures"
        if exceedsThreshold {
            return "\(counts), above the \(limit) limit: this run is not a trustworthy measurement. "
                + "Its scores cover only the mutants that reached a test."
        }
        return "\(counts), within the \(limit) limit. They are excluded from every score."
    }
}
