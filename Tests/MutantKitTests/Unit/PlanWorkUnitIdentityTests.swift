@testable import CLI
import Foundation
@testable import MutationModel
import MutationPlanner
import Testing

/// `planID` names the parent plan; every shard and subset shares it. These pin
/// that report-to-plan lookup and the v2 inclusion-reason invariant are keyed
/// on the exact work set / recorded selection policy instead.
@Suite("Plan work-unit identity")
struct PlanWorkUnitIdentityTests {
    private struct Layout {
        let dir: URL
        let full: MutationPlan
        let shardA: MutationPlan
        let shardB: MutationPlan
        /// Contains both A and B, but not the third mutant `full` also holds.
        let pair: MutationPlan
        let reportA: RunReport
        func cleanup() { try? FileManager.default.removeItem(at: dir) }
        var reportPath: String { dir.appendingPathComponent("report.json").path }
        func write(_ plan: MutationPlan, to directory: String) throws {
            let target = dir.appendingPathComponent(directory)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try plan.encoded().write(to: target.appendingPathComponent("plan.json"))
        }

        func discover(_ report: RunReport) -> PlanLocator.Outcome {
            PlanLocator.discover(
                for: report, reportPath: reportPath, root: dir.appendingPathComponent("root"),
                workingDirectory: dir.appendingPathComponent("cwd")
            )
        }
    }

    private func makeLayout() throws -> Layout {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("work-unit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pointA = try makeAnchoredPoint(file: "Sources/A.swift")
        let pointB = try makeAnchoredPoint(file: "Sources/B.swift")
        let pointC = try makeAnchoredPoint(file: "Sources/C.swift")
        let full = makePlan(mutations: [pointA, pointB, pointC])
        let pair = try PlanSharding.subset(of: full, mutationIDs: [pointA.id, pointB.id])
        let shardA = try PlanSharding.subset(of: full, mutationIDs: [pointA.id])
        let shardB = try PlanSharding.subset(of: full, mutationIDs: [pointB.id])
        let result = makeResult(point: pointA, outcome: .killedByAssertion, evidence: anchoredEvidence(pointA))
        return Layout(
            dir: dir, full: full, shardA: shardA, shardB: shardB, pair: pair,
            reportA: makeReport(plan: shardA, results: [result])
        )
    }

    @Test("Shards share the parent planID but have distinct work-unit identities, which the report records")
    func workSetIdentityIsSeparateFromParent() throws {
        let layout = try makeLayout()
        defer { layout.cleanup() }
        #expect(layout.shardA.planID == layout.full.planID)
        #expect(Set([layout.full.workUnitID, layout.shardA.workUnitID, layout.shardB.workUnitID]).count == 3)
        #expect(layout.reportA.workUnitID == layout.shardA.workUnitID)
        let decoded = try RunReport.decode(from: layout.reportA.encoded())
        #expect(decoded.workUnitID == layout.shardA.workUnitID)
    }

    @Test("A conflicting same-parent plan earlier in the search order does not shadow the exact later match")
    func exactMatchBeatsSearchOrder() throws {
        let layout = try makeLayout()
        defer { layout.cleanup() }
        try layout.write(layout.full, to: ".")
        try layout.write(layout.shardB, to: "root")
        try layout.write(layout.shardA, to: "root/.mutantkit")
        let found = try #require(layout.discover(layout.reportA).found)
        #expect(found.plan.workUnitID == layout.shardA.workUnitID)
    }

    @Test("Only other work sets of the same parent: incompatible, not a silent pick")
    func incompatibleCandidates() throws {
        let layout = try makeLayout()
        defer { layout.cleanup() }
        try layout.write(layout.full, to: ".")
        try layout.write(layout.shardB, to: "root")
        guard case let .incompatible(paths) = layout.discover(layout.reportA) else {
            Issue.record("expected incompatible")
            return
        }
        #expect(paths.count == 2)
    }

    @Test("No plan for the parent at all is absent")
    func absentCandidates() throws {
        let layout = try makeLayout()
        defer { layout.cleanup() }
        guard case .absent = layout.discover(layout.reportA) else {
            Issue.record("expected absent")
            return
        }
    }

    @Test("A legacy report (no work-unit ID): one work set is taken, several are ambiguous unless the results pin one")
    func legacyReport() throws {
        let layout = try makeLayout()
        defer { layout.cleanup() }
        let legacy = try legacyCopy(layout.reportA)
        #expect(legacy.workUnitID == nil)

        // The only plan lacks the reported mutant: not this report's plan.
        try layout.write(layout.shardB, to: ".")
        guard case .incompatible = layout.discover(legacy) else {
            Issue.record("expected incompatible")
            return
        }
        try layout.write(layout.full, to: ".")
        #expect(layout.discover(legacy).found?.plan.workUnitID == layout.full.workUnitID)

        // Two work sets that both contain the reported mutant, neither covering it exactly.
        try layout.write(layout.pair, to: "root")
        guard case .ambiguous = layout.discover(legacy) else {
            Issue.record("expected ambiguous")
            return
        }

        // Once exactly one candidate covers precisely the reported mutants, it is the one.
        try layout.write(layout.shardA, to: "root/.mutantkit")
        #expect(layout.discover(legacy).found?.plan.workUnitID == layout.shardA.workUnitID)
    }

    @Test("A merged report names the whole plan's work set and finds the parent plan, not a shard")
    func mergedReport() throws {
        let layout = try makeLayout()
        defer { layout.cleanup() }
        // The reports must be the plan's real shards: merge refuses any other set.
        let shardReports = try PlanSharding.shard(plan: layout.full, count: 2).map { shard in
            makeReport(plan: shard, results: shard.mutations.map {
                makeResult(point: $0, outcome: .killedByAssertion, evidence: anchoredEvidence($0))
            })
        }
        let merged = try PlanSharding.merge(reports: shardReports, plan: layout.full)
        #expect(merged.workUnitID == layout.full.workUnitID)
        try layout.write(layout.shardA, to: ".")
        try layout.write(layout.full, to: "root")
        #expect(layout.discover(merged).found?.plan.workUnitID == layout.full.workUnitID)
    }

    // MARK: - Selection policy

    private func v2Plan() throws -> MutationPlan {
        let point = try makeAnchoredPoint()
        let reason = InclusionReason(
            mutationID: point.id, reasonCode: .minimumReservation, stratumPath: [point.operatorID], selectionOrdinal: 0
        )
        return makePlan(mutations: [point]).with(reasons: [reason], selection: .v2)
    }

    @Test("A v2 plan whose inclusion reasons were all deleted fails integrity")
    func deletedReasonsDoNotBypass() throws {
        let plan = try v2Plan()
        #expect(IntegrityChecker.validatePlan(plan).isEmpty)
        // Decode runs the plan integrity check, so the tampered file is refused outright.
        #expect(throws: Error.self) {
            try mutatePlanJSON(plan) { $0.removeValue(forKey: "budgetInclusionReasons") }
        }
        let hollow = plan.with(reasons: [], selection: .v2)
        #expect(!IntegrityChecker.validatePlan(hollow).isEmpty)
    }

    @Test("A non-v2 plan carrying reasons fails integrity")
    func v1PlanWithReasons() throws {
        let plan = try v2Plan()
        let relabeled = try mutatePlanJSON(plan) { $0.removeValue(forKey: "budgetSelection") }
        // Legacy decode infers v2 from the reasons, so force v1 explicitly.
        let forced = plan.with(reasons: plan.budgetInclusionReasons, selection: .v1)
        #expect(relabeled.budgetSelection == .v2)
        #expect(!IntegrityChecker.validatePlan(forced).isEmpty)
    }

    @Test("Policy bytes: v1 plans omit the key; shards and subsets keep v2")
    func policySerializationAndCarry() throws {
        let v1 = makePlan(mutations: [try makeAnchoredPoint()])
        #expect(try String(data: v1.encoded(), encoding: .utf8)?.contains("budgetSelection") == false)
        let plan = try v2Plan()
        #expect(try String(data: plan.encoded(), encoding: .utf8)?.contains("\"budgetSelection\"") == true)
        let empty = plan.narrowed(mutations: [], skipped: [])
        #expect(empty.budgetSelection == .v2)
        #expect(IntegrityChecker.validatePlan(empty).isEmpty)
        let same = plan.narrowed(mutations: plan.mutations, skipped: plan.skipped)
        #expect(same.budgetInclusionReasons == plan.budgetInclusionReasons)
        #expect(IntegrityChecker.validatePlan(same).isEmpty)
    }

    // MARK: - Helpers

    private func anchoredEvidence(_ point: MutationPoint) -> MutationEvidence {
        MutationEvidence(
            sourceBeforeHash: point.sourceFileHash,
            sourceAfterHash: ContentHash.of("after"),
            sourceDiff: "--- a/Sources/Example.swift\n+++ b/Sources/Example.swift\n@@ -1 +1 @@\n-true\n+false\n",
            buildProductHash: ContentHash.of("mutant"),
            applicationEvidence: .isolated(
                .buildProductDiffersFromBaseline(mutantHash: ContentHash.of("mutant"), baselineHash: ContentHash.of("baseline-binary"))
            )
        )
    }

    private func legacyCopy(_ report: RunReport) throws -> RunReport {
        var json = try #require(JSONSerialization.jsonObject(with: report.encoded()) as? [String: Any])
        json.removeValue(forKey: "workUnitID")
        return try RunReport.decode(from: JSONSerialization.data(withJSONObject: json))
    }

    private func mutatePlanJSON(_ plan: MutationPlan, _ change: (inout [String: Any]) -> Void) throws -> MutationPlan {
        var json = try #require(JSONSerialization.jsonObject(with: plan.encoded()) as? [String: Any])
        change(&json)
        return try MutationPlan.decode(from: JSONSerialization.data(withJSONObject: json))
    }
}

private extension MutationPlan {
    func with(reasons: [InclusionReason], selection: BudgetSelectionAlgorithm) -> MutationPlan {
        MutationPlan(
            planID: planID, createdAt: createdAt, projectRoot: projectRoot, toolchain: toolchain,
            configurationHash: configurationHash, sourceFileHashes: sourceFileHashes, mutations: mutations,
            skipped: skipped, operators: operators, budgetInclusionReasons: reasons, budgetSelection: selection,
            planningHash: planningHash, identityVersion: identityVersion
        )
    }
}
