import Foundation
import MutationExecution
import MutationModel

extension VerifyRunCommand {
    /// Re-checks every preserved result bundle a report cites: the file is retained, still has
    /// the digest recorded with its reference, and was published by a run of the report's own
    /// plan and work unit. A file missing from a retained run, changed content or another run's
    /// record is a `fail`. `notVerifiable`, never a pass: a reference that records no digest
    /// (legacy) or is not in the current layout, a run whose artifacts retention has removed, a
    /// run record that cannot link it to the report, and a resumed or cache-served result (it
    /// names an earlier run). `nil` when the report cites no bundle.
    ///
    /// Not among `ReportReverifier.requiredCheckNames`: bundles are optional and subject to
    /// retention, so a report without them is not less trustworthy; a cited one that fails is.
    static func resultArtifactsCheck(report: RunReport, root: URL) -> ReverificationCheck? {
        let name = "evidence.resultArtifacts"
        let artifactsRoot = root.appendingPathComponent(".mutantkit/artifacts")
        var failed: [String: String] = [:]
        var unverifiable: [String: String] = [:]
        var checked = 0
        for result in report.results {
            guard let evidence = result.evidence else { continue }
            var cited: [(String, String?)] = evidence.resultArtifact.map { [($0, evidence.resultArtifactDigest)] } ?? []
            cited += evidence.testAttempts.compactMap { attempt in attempt.resultArtifact.map { ($0, attempt.resultArtifactDigest) } }
            var seen = Set<String>()
            for (reference, digest) in cited where seen.insert(reference).inserted {
                checked += 1
                switch ResultArtifactStore.verify(
                    reference, digest: digest, under: artifactsRoot, planID: report.planID, workUnitID: report.workUnitID,
                    fresh: result.origin == .fresh
                ) {
                case .verified: break
                case let .failed(reason): failed[result.id.rawValue] = failed[result.id.rawValue] ?? reason
                case let .notVerifiable(reason): unverifiable[result.id.rawValue] = unverifiable[result.id.rawValue] ?? reason
                }
            }
        }
        guard checked > 0 else { return nil }
        if !failed.isEmpty {
            return ReverificationCheck(
                name: name, status: .fail,
                detail: "\(failed.count) result(s) cite a result bundle that cannot be trusted; first: \(first(failed)).",
                mutationIDs: failed.keys.sorted()
            )
        }
        if !unverifiable.isEmpty {
            return ReverificationCheck(
                name: name, status: .notVerifiable,
                detail: "\(unverifiable.count) result(s) cite a result bundle that cannot be verified; first: \(first(unverifiable)).",
                mutationIDs: unverifiable.keys.sorted()
            )
        }
        return ReverificationCheck(
            name: name, status: .pass,
            detail: "\(checked) cited result bundle(s) are retained, match their recorded digest and belong to this report's run."
        )
    }

    private static func first(_ reasons: [String: String]) -> String {
        reasons.sorted { $0.key < $1.key }.first?.value ?? ""
    }
}
