import ArgumentParser
@testable import CLI
import Foundation
import MutationModel
import MutationPlanner
import Testing

/// Sharding is what lets a one-hour run fit inside a ten-minute CI budget —
/// but only because the assignment is a pure function of the mutation ID. A
/// shard run that landed on different mutants each time it was scheduled would
/// silently change the score; a merge that combined reports from different
@Suite("Plan sharding")
struct PlanShardingTests {
    /// Assignment is `FNV-1a(id) % count`. The same mutant lands in the same
    /// shard every time, for every count — that is what makes a re-run of a
    /// dead shard land on exactly the same mutants.
    @Test("The same mutant always lands in the same shard for a given count")
    func assignmentIsStable() {
        let ids = (0 ..< 50).map { MutationID(rawValue: "mut_\($0)") }

        for count in [2, 3, 5, 8] {
            for id in ids {
                let assignment = PlanSharding.index(of: id, count: count)
                #expect(assignment == PlanSharding.index(of: id, count: count))
                #expect((0 ..< count).contains(assignment))
            }
        }
    }

    @Test("Assignment is uniform-ish across shards")
    func assignmentIsRoughlyBalanced() {
        let ids = (0 ..< 1000).map { MutationID(rawValue: "mut_\($0)") }
        let count = 4

        var buckets = [Int](repeating: 0, count: count)
        for id in ids { buckets[PlanSharding.index(of: id, count: count)] += 1 }

        // Not asking for perfect balance — asking that no shard is empty and no
        // shard holds more than 40% of the mutants. A broken hash that put
        // everything in one bucket would show up immediately.
        #expect(buckets.allSatisfy { $0 > 0 })
        #expect(buckets.allSatisfy { $0 <= ids.count * 4 / 10 })
    }

    @Test("Shard count 1 returns the original plan untouched")
    func shardCountOneIsIdentity() throws {
        let plan = PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 5))

        let shards = try PlanSharding.shard(plan: plan, count: 1)

        #expect(shards.count == 1)
        #expect(shards[0].mutations == plan.mutations)
        #expect(shards[0].skipped == plan.skipped)
    }

    @Test("Shard count 0 is refused")
    func shardCountZeroIsRefused() {
        let plan = PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 5))

        #expect(throws: ShardingError.self) {
            try PlanSharding.shard(plan: plan, count: 0)
        }
    }

    /// The union of shards' mutations equals the original plan's mutations, and
    /// the union is disjoint: no mutant appears in two shards. This is the
    /// property that makes merge a concatenation rather than a reconciliation.
    @Test("Shards partition the parent's mutations")
    func shardsPartitionMutations() throws {
        let points = PlanShardingTests.points(count: 20)
        let plan = PlanShardingTests.plan(mutations: points)

        let shards = try PlanSharding.shard(plan: plan, count: 4)

        // Union equals parent.
        let union = Set(shards.flatMap { $0.mutations.map(\.id) })
        #expect(union == Set(plan.mutations.map(\.id)))

        // Disjoint across shards.
        var seen: Set<MutationID> = []
        for shard in shards {
            for id in shard.mutations.map(\.id) {
                #expect(seen.insert(id).inserted, "\(id) appeared in two shards")
            }
        }
    }

    /// Skipped records shard by the same rule, so the union of the shards'
    /// skips equals the parent's skips — and not, as the simpler choice would
    /// have it, the parent's skips duplicated `count` times.
    @Test("Shards partition skipped records by the same rule")
    func shardsPartitionSkipped() throws {
        let skippedPoints = PlanShardingTests.points(count: 10)
        let skipped = skippedPoints.map {
            SkippedMutation(id: $0.id, file: $0.file, reason: .budgetExceeded)
        }
        let plan = PlanShardingTests.plan(mutations: [], skipped: skipped)

        let shards = try PlanSharding.shard(plan: plan, count: 3)

        let union = Set(shards.flatMap { $0.skipped.map(\.id) })
        #expect(union == Set(skipped.map(\.id)))

        var seen: Set<MutationID> = []
        for shard in shards {
            for record in shard.skipped {
                #expect(seen.insert(record.id).inserted, "\(record.id) skipped in two shards")
            }
        }
    }

    /// Shards share the parent's `planID`. This is deliberate, and the source
    /// of the checkpoint isolation hazard the regression tests guard against:
    /// `planID` cannot be a checkpoint key because every shard has it.
    @Test("Shards share the parent's plan ID")
    func shardsShareParentPlanID() throws {
        let plan = PlanShardingTests.plan(id: "plan_shared", mutations: PlanShardingTests.points(count: 6))
        let shards = try PlanSharding.shard(plan: plan, count: 3)

        #expect(shards.allSatisfy { $0.planID == "plan_shared" })
        #expect(shards.allSatisfy { $0.planID == plan.planID })
    }

    /// Each shard keeps the full `sourceFileHashes` and the full `operators`
    /// list, so a shard's report stays interpretable on its own and a shard
    /// can still detect a file that changed under it.
    @Test("Each shard keeps the parent's source hashes and operators")
    func shardsKeepParentMetadata() throws {
        let plan = MutationPlan(
            planID: "plan_a",
            createdAt: Date(timeIntervalSince1970: 0),
            projectRoot: "/p",
            toolchain: PlanShardingTests.toolchain,
            configurationHash: ContentHash.of("config"),
            sourceFileHashes: [
                "Sources/A.swift": ContentHash.of("a"),
                "Sources/B.swift": ContentHash.of("b")
            ],
            mutations: PlanShardingTests.points(count: 3),
            skipped: [],
            operators: []
        )

        let shards = try PlanSharding.shard(plan: plan, count: 3)

        #expect(shards.count == 3)
        for shard in shards {
            #expect(shard.sourceFileHashes == plan.sourceFileHashes)
            #expect(shard.operators == plan.operators)
        }
    }

    // MARK: - Fixtures

    fileprivate static let toolchain = ToolchainFingerprint(
        toolVersion: "0.1.0",
        toolCommitSHA: nil,
        swiftVersion: "6.3.3",
        swiftSyntaxVersion: "603.0.2",
        xcodeVersion: nil
    )

    static func points(count: Int) -> [MutationPoint] {
        (0 ..< count).map { index in
            point(id: "mut_\(String(format: "%04d", index))", file: "Sources/File\(index % 3).swift")
        }
    }

    /// Like `points(count:)`, but with a distinct file per point (so every
    /// point's ID preimage is unique) and each `id` set to its own
    /// `recomputedID` rather than a synthetic placeholder — required for any
    /// test that exercises `MutationPlan.decode`, since `decode` (unlike raw
    /// JSON parsing) runs `IntegrityChecker.validatePlan` and rejects both a
    /// declared ID that does not reproduce from its own components and a
    /// duplicate ID within one plan.
    fileprivate static func decodablePoints(count: Int) -> [MutationPoint] {
        (0 ..< count).map { index in
            let base = point(id: "mut_placeholder", file: "Sources/File\(index).swift")
            return MutationPoint(
                id: base.recomputedID(under: .current),
                file: base.file,
                enclosingDeclaration: base.enclosingDeclaration,
                operatorID: base.operatorID,
                operatorVersion: base.operatorVersion,
                occurrenceIndex: base.occurrenceIndex,
                utf8Range: base.utf8Range,
                originalText: base.originalText,
                replacementText: base.replacementText,
                prefixTokenFingerprint: base.prefixTokenFingerprint,
                suffixTokenFingerprint: base.suffixTokenFingerprint,
                sourceFileHash: base.sourceFileHash,
                expectedSyntaxKind: base.expectedSyntaxKind,
                confidence: base.confidence,
                executionMode: base.executionMode,
                line: base.line,
                column: base.column
            )
        }
    }

    fileprivate static func point(id: String, file: String) -> MutationPoint {
        MutationPoint(
            id: MutationID(rawValue: id),
            file: file,
            enclosingDeclaration: DeclarationIdentity(path: ["Q", "f()"]),
            operatorID: "swift.core.bool-literal-inversion",
            operatorVersion: 1,
            occurrenceIndex: 0,
            utf8Range: ByteRange(start: 0, end: 4),
            originalText: "true",
            replacementText: "false",
            prefixTokenFingerprint: "prefix",
            suffixTokenFingerprint: "suffix",
            sourceFileHash: ContentHash.of(file),
            expectedSyntaxKind: "booleanLiteralExpr",
            confidence: .high,
            executionMode: .isolated,
            line: 1,
            column: 1
        )
    }

    static func plan(
        id: String = "plan_test",
        mutations: [MutationPoint],
        skipped: [SkippedMutation] = []
    ) -> MutationPlan {
        MutationPlan(
            planID: id,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            projectRoot: "/p",
            toolchain: toolchain,
            configurationHash: ContentHash.of("config"),
            sourceFileHashes: ["Sources/Foo.swift": ContentHash.of("foo")],
            mutations: mutations,
            skipped: skipped,
            operators: []
        )
    }

    fileprivate static func result(point: MutationPoint, outcome: MutationOutcome) -> MutationResult {
        makeResult(
            point: point,
            outcome: outcome,
            evidence: MutationEvidence(
                sourceBeforeHash: ContentHash.of("before"),
                sourceAfterHash: ContentHash.of("after"),
                sourceDiff: "--- a\n+++ b\n@@ -1,1 +1,1 @@\n-true\n+false\n",
                buildProductHash: ContentHash.of("mutant"),
                applicationEvidence: .isolated(.buildProductDiffersFromBaseline(
                    mutantHash: ContentHash.of("mutant"),
                    baselineHash: ContentHash.of("baseline")
                ))
            ),
            testSummary: TestOutcomeSummary(
                total: 1, passed: 1, failed: 0, failingTests: [], durationSeconds: 0.1
            ),
            diagnosis: "test",
            durationSeconds: 0.5
        )
    }

    static func report(
        plan: MutationPlan,
        results: [MutationResult],
        baselinePassed: Bool = true,
        toolchain: ToolchainFingerprint = toolchain,
        configurationHash: String? = nil,
        runtimeConfigurationHash: String = ContentHash.of("runtime"),
        implementationVersion: Int = ExecutionImplementationVersion.current,
        batchExecution: BatchExecutionSummary? = nil,
        executionStrategy: ExecutionStrategyReport? = nil,
        interruption: RunInterruption? = nil
    ) -> RunReport {
        let baseline = BaselineRecord(
            passed: baselinePassed,
            testSummary: TestOutcomeSummary(
                total: 1, passed: baselinePassed ? 1 : 0,
                failed: baselinePassed ? 0 : 1,
                failingTests: baselinePassed ? [] : ["X/y()"],
                durationSeconds: 0.5
            ),
            durationSeconds: 0.5,
            buildProductHash: ContentHash.of("baseline"),
            buildCommand: nil,
            testCommand: nil
        )

        return RunReport(
            planID: plan.planID,
            workUnitID: plan.workUnitID,
            resultWorkUnitIDs: [plan.workUnitID],
            configurationHash: configurationHash ?? plan.configurationHash,
            runtimeConfigurationHash: runtimeConfigurationHash,
            executionImplementationVersion: implementationVersion,
            startedAt: Date(timeIntervalSince1970: 0),
            finishedAt: Date(timeIntervalSince1970: 100),
            projectRoot: plan.projectRoot,
            toolchain: toolchain,
            baseline: baseline,
            ledger: makeLedger(results),
            integrity: IntegrityChecker.check(
                plan: plan, ledger: makeLedger(results), baselinePassed: baselinePassed
            ),
            batchExecution: batchExecution,
            executionStrategy: executionStrategy,
            interruption: interruption
        )
    }
}

/// Merging shard reports back into the unsharded report, and what the merge refuses.
@Suite("Plan sharding: merge")
struct PlanShardingMergeTests {
    // MARK: - merge

    /// Merging the shard reports for a plan reproduces the unsharded report:
    /// same mutation IDs, same outcomes, no mutant added and none dropped.
    @Test("Merge reconstructs the unsharded report exactly")
    func mergeReconstructsUnsharded() throws {
        let points = PlanShardingTests.points(count: 12)
        let plan = PlanShardingTests.plan(mutations: points)
        let unshardedReport = PlanShardingTests.report(
            plan: plan,
            results: points.map { PlanShardingTests.result(point: $0, outcome: .killedByAssertion) }
        )

        let shards = try PlanSharding.shard(plan: plan, count: 4)
        let shardReports = shards.map { shard in
            PlanShardingTests.report(
                plan: shard,
                results: shard.mutations.map { PlanShardingTests.result(point: $0, outcome: .killedByAssertion) }
            )
        }

        let merged = try PlanSharding.merge(reports: shardReports, plan: plan)

        let byID = Dictionary(uniqueKeysWithValues: merged.results.map { ($0.id, $0.outcome) })
        let originalByID = Dictionary(uniqueKeysWithValues: unshardedReport.results.map { ($0.id, $0.outcome) })
        #expect(byID == originalByID)
        #expect(merged.integrity.passed == unshardedReport.integrity.passed)
        #expect(merged.score == unshardedReport.score)
    }

    /// Merge refuses reports from different plans. The two reports would
    /// otherwise be stitched into a number for a project state that never
    /// existed.
    @Test("Merge refuses reports from different plans")
    func mergeRefusesDifferentPlans() throws {
        let planA = PlanShardingTests.plan(id: "plan_a", mutations: PlanShardingTests.points(count: 3))
        let planB = PlanShardingTests.plan(id: "plan_b", mutations: PlanShardingTests.points(count: 3))

        let reportA = PlanShardingTests.report(plan: planA, results: [])
        let reportB = PlanShardingTests.report(plan: planB, results: [])

        #expect(throws: ShardingError.planMismatch(expected: "plan_a", found: "plan_b")) {
            try PlanSharding.merge(reports: [reportA, reportB], plan: planA)
        }
    }

    /// Merge refuses a toolchain mismatch. Numbers measured against different
    /// compilers are not comparable.
    @Test("Merge refuses reports from different toolchains")
    func mergeRefusesDifferentToolchains() throws {
        let plan = PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 3))
        let otherToolchain = ToolchainFingerprint(
            toolVersion: "0.1.0",
            toolCommitSHA: nil,
            swiftVersion: "6.0.0",
            swiftSyntaxVersion: "600.0.0",
            xcodeVersion: nil
        )

        let a = PlanShardingTests.report(plan: plan, results: [], toolchain: PlanShardingTests.toolchain)
        let b = PlanShardingTests.report(plan: plan, results: [], toolchain: otherToolchain)

        #expect(throws: ShardingError.toolchainMismatch) {
            try PlanSharding.merge(reports: [a, b], plan: plan)
        }
    }

    /// A duplicate result — the same mutant reported by two shards — is
    /// refused. A merge that quietly took the first would let a re-run of one
    /// shard double-count its mutants and silently widen its share of the score.
    @Test("Merge refuses duplicate results across shards")
    func mergeRefusesDuplicates() throws {
        let points = PlanShardingTests.points(count: 3)
        let plan = PlanShardingTests.plan(mutations: points)

        let firstShard = try PlanSharding.shard(plan: plan, count: 2)[0]
        let firstShardReport = PlanShardingTests.report(
            plan: firstShard,
            results: firstShard.mutations.map { PlanShardingTests.result(point: $0, outcome: .killedByAssertion) }
        )

        // The second shard is set up to report one mutant the first already
        // reported — exactly what would happen if a checkpoint let a shard
        // resume its sibling's results.
        let duplicatedPoint = firstShard.mutations.first!
        let secondShard = try PlanSharding.shard(plan: plan, count: 2)[1]
        let secondReport = PlanShardingTests.report(
            plan: secondShard,
            results: [PlanShardingTests.result(point: duplicatedPoint, outcome: .survived)]
        )

        #expect(throws: ShardingError.duplicateResult(duplicatedPoint.id)) {
            try PlanSharding.merge(reports: [firstShardReport, secondReport], plan: plan)
        }
    }

    /// A failed baseline in any shard invalidates the merged report. A baseline
    /// that passed everywhere carries the (shared) passing record; a baseline
    /// that failed somewhere carries the failing one so the reader sees the
    /// actual failure rather than a silent pass.
    @Test("A failed baseline in one shard fails the merged report")
    func failedBaselineIsCarriedThroughMerge() throws {
        let points = PlanShardingTests.points(count: 4)
        let plan = PlanShardingTests.plan(mutations: points)

        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let passing = PlanShardingTests.report(
            plan: shards[0],
            results: shards[0].mutations.map { PlanShardingTests.result(point: $0, outcome: .killedByAssertion) },
            baselinePassed: true
        )
        let failing = PlanShardingTests.report(
            plan: shards[1],
            results: [],
            baselinePassed: false
        )

        let merged = try PlanSharding.merge(reports: [passing, failing], plan: plan)

        #expect(!merged.baseline.passed)
        #expect(merged.score == nil, "a red baseline anywhere withholds the merged score")
    }

    // MARK: - shard identity

    static func shardReports(
        _ plan: MutationPlan, count: Int
    ) throws -> [RunReport] {
        try PlanSharding.shard(plan: plan, count: count).map { shard in
            PlanShardingTests.report(
                plan: shard,
                results: shard.mutations.map { PlanShardingTests.result(point: $0, outcome: .killedByAssertion) }
            )
        }
    }

    static func mergePlan() -> MutationPlan {
        PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 12))
    }

    @Test("A shard reported twice, replacing another, is refused as a duplicate work unit")
    func mergeRefusesDuplicateShard() throws {
        let plan = Self.mergePlan()
        let reports = try Self.shardReports(plan, count: 3)
        let shards = try PlanSharding.shard(plan: plan, count: 3)
        #expect(throws: ShardingError.duplicateWorkUnit(shards[0].workUnitID)) {
            try PlanSharding.merge(reports: [reports[0], reports[0], reports[1]], plan: plan)
        }
    }

    @Test("A missing shard is refused even though the rest look complete")
    func mergeRefusesMissingShard() throws {
        let plan = Self.mergePlan()
        // Shard reports produced for 3 shards, but one never arrived and the
        // two others are merged as if the run were 2-way.
        let reports = try Self.shardReports(plan, count: 3)
        // Re-sharded as a 2-way split the survivors are not the plan's shards.
        #expect(throws: ShardingError.foreignWorkUnit(reports[0].workUnitID!)) {
            try PlanSharding.merge(reports: Array(reports.prefix(2)), plan: plan)
        }
    }

    @Test("A report for a work unit outside the plan's shards is refused as foreign")
    func mergeRefusesForeignShard() throws {
        let plan = Self.mergePlan()
        let reports = try Self.shardReports(plan, count: 2)
        let foreign = PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 5))
        let foreignShard = try PlanSharding.shard(plan: foreign, count: 2)[0]
        let foreignReport = PlanShardingTests.report(plan: foreignShard, results: [])
        // Same planID, different mutation set.
        #expect(throws: ShardingError.foreignWorkUnit(foreignShard.workUnitID)) {
            try PlanSharding.merge(reports: [reports[0], foreignReport], plan: plan)
        }
    }

    @Test("A shard run under a different configuration is refused")
    func mergeRefusesConfigurationMismatch() throws {
        let plan = Self.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let a = PlanShardingTests.report(plan: shards[0], results: [])
        let b = PlanShardingTests.report(plan: shards[1], results: [], configurationHash: "other")
        #expect(throws: ShardingError.configurationMismatch(expected: plan.configurationHash, found: "other")) {
            try PlanSharding.merge(reports: [a, b], plan: plan)
        }
    }

    @Test("Shards run under different execution settings are refused")
    func mergeRefusesRuntimeConfigurationMismatch() throws {
        let plan = Self.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let a = PlanShardingTests.report(plan: shards[0], results: [], runtimeConfigurationHash: "fast")
        let b = PlanShardingTests.report(plan: shards[1], results: [], runtimeConfigurationHash: "slow")
        #expect(throws: ShardingError.runtimeConfigurationMismatch("fast", "slow")) {
            try PlanSharding.merge(reports: [a, b], plan: plan)
        }
    }

    @Test("A report without a run-time identity is unknown, not equal: refused; matching shards merge and carry it")
    func runtimeIdentityLegacyAndMerged() throws {
        let plan = Self.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let a = PlanShardingTests.report(plan: shards[0], results: [])
        let b = PlanShardingTests.report(plan: shards[1], results: [])
        let legacy = RunReport(
            planID: plan.planID, workUnitID: shards[1].workUnitID, configurationHash: plan.configurationHash,
            executionImplementationVersion: ExecutionImplementationVersion.current, startedAt: a.startedAt,
            finishedAt: a.finishedAt, projectRoot: a.projectRoot, toolchain: a.toolchain, baseline: a.baseline,
            ledger: makeLedger([]), integrity: a.integrity
        )
        #expect(throws: ShardingError.missingProvenance(reportIndex: 1, field: "run-time configuration hash")) {
            try PlanSharding.merge(reports: [a, legacy], plan: plan)
        }
        let merged = try PlanSharding.merge(reports: [a, b], plan: plan)
        #expect(merged.runtimeConfigurationHash == a.runtimeConfigurationHash)
        let decoded = try RunReport.decode(from: merged.encoded())
        #expect(decoded.runtimeConfigurationHash == a.runtimeConfigurationHash)
        #expect(a.attachingEvidenceArchive(nil).runtimeConfigurationHash == a.runtimeConfigurationHash)
        #expect(legacy.recordingRuntimeConfigurationHash("x").runtimeConfigurationHash == "x")
    }

    @Test("Shards from different execution implementation versions are refused")
    func mergeRefusesImplementationVersionMismatch() throws {
        let plan = Self.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let a = PlanShardingTests.report(plan: shards[0], results: [], implementationVersion: 10)
        let b = PlanShardingTests.report(plan: shards[1], results: [], implementationVersion: 11)
        #expect(throws: ShardingError.implementationVersionMismatch(10, 11)) {
            try PlanSharding.merge(reports: [a, b], plan: plan)
        }
    }

    @Test("A report with no recorded provenance cannot be verified and is refused")
    func mergeRefusesLegacyReport() throws {
        let plan = Self.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let a = PlanShardingTests.report(plan: shards[0], results: [])
        let legacy = RunReport(
            planID: plan.planID, startedAt: a.startedAt, finishedAt: a.finishedAt, projectRoot: a.projectRoot,
            toolchain: a.toolchain, baseline: a.baseline, ledger: makeLedger([]), integrity: a.integrity
        )
        #expect(throws: ShardingError.missingProvenance(reportIndex: 1, field: "work unit")) {
            try PlanSharding.merge(reports: [a, legacy], plan: plan)
        }
    }

    @Test("Legacy reports lacking the configuration hash or implementation version are refused; the fields round-trip")
    func legacyProvenanceAndRoundTrip() throws {
        let plan = Self.mergePlan()
        let shards = try PlanSharding.shard(plan: plan, count: 2)
        let a = PlanShardingTests.report(plan: shards[0], results: [])
        func bare(_ shard: MutationPlan, configuration: String?, version: Int?) -> RunReport {
            RunReport(
                planID: plan.planID, workUnitID: shard.workUnitID, configurationHash: configuration,
                executionImplementationVersion: version, startedAt: a.startedAt, finishedAt: a.finishedAt,
                projectRoot: a.projectRoot, toolchain: a.toolchain, baseline: a.baseline,
                ledger: makeLedger([]), integrity: a.integrity
            )
        }
        #expect(throws: ShardingError.missingProvenance(reportIndex: 1, field: "configuration hash")) {
            try PlanSharding.merge(
                reports: [a, bare(shards[1], configuration: nil, version: 11)], plan: plan
            )
        }
        #expect(throws: ShardingError.missingProvenance(reportIndex: 1, field: "execution implementation version")) {
            try PlanSharding.merge(
                reports: [a, bare(shards[1], configuration: plan.configurationHash, version: nil)], plan: plan
            )
        }
        let decoded = try RunReport.decode(from: a.encoded())
        #expect(decoded.configurationHash == a.configurationHash)
        #expect(decoded.executionImplementationVersion == ExecutionImplementationVersion.current)
        let archived = a.attachingEvidenceArchive(nil)
        #expect(archived.configurationHash == a.configurationHash)
        #expect(archived.executionImplementationVersion == a.executionImplementationVersion)
    }

    @Test("More shards than mutations: empty shards share a work unit and still merge")
    func mergeAcceptsEmptyShards() throws {
        let plan = PlanShardingTests.plan(mutations: PlanShardingTests.points(count: 2))
        let reports = try Self.shardReports(plan, count: 6)
        let merged = try PlanSharding.merge(reports: reports, plan: plan)
        #expect(merged.results.count == 2)
        #expect(merged.workUnitID == plan.workUnitID)
    }

    @Test("Merging an empty set is refused")
    func mergingEmptyIsRefused() throws {
        let plan = PlanShardingTests.plan(mutations: [])
        #expect(throws: ShardingError.self) {
            try PlanSharding.merge(reports: [], plan: plan)
        }
    }
}

/// Deriving an arbitrary subset of a plan by `MutationID`.
@Suite("Plan sharding: subset")
struct PlanShardingSubsetTests {
    // MARK: - subset

    /// An arbitrary subset survives encode -> decode: `MutationPlan.decode`
    /// (the real, model-level API — not raw JSON parsing) accepts the
    /// derived plan and reports it as internally consistent, the same way it
    /// would for a plan produced by real discovery.
    @Test("An arbitrary subset survives encode -> decode round-trip")
    func subsetSurvivesRoundTrip() throws {
        let points = PlanShardingTests.decodablePoints(count: 20)
        let plan = PlanShardingTests.plan(mutations: points)
        let requested = Array(points.prefix(7).map(\.id))

        let derived = try PlanSharding.subset(of: plan, mutationIDs: requested)
        let redecoded = try MutationPlan.decode(from: derived.encoded())

        #expect(redecoded.mutations.count == 7)
    }

    /// The selected IDs in the round-tripped plan are exactly what was
    /// requested — no more, no fewer.
    @Test("The subset contains exactly the requested MutationIDs")
    func subsetContainsExactlyRequestedIDs() throws {
        let points = PlanShardingTests.decodablePoints(count: 20)
        let plan = PlanShardingTests.plan(mutations: points)
        let requested = Set(points.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.id))

        let derived = try PlanSharding.subset(of: plan, mutationIDs: Array(requested))
        let redecoded = try MutationPlan.decode(from: derived.encoded())

        #expect(Set(redecoded.mutations.map(\.id)) == requested)
        #expect(redecoded.mutations.count == requested.count)
    }

    /// Source/operator context for each retained mutation is preserved
    /// byte-for-byte, not just its ID — a real `mutantkit run`/`verify`
    /// against the derived plan needs the full `MutationPoint`, not a stub.
    @Test("Source and operator context is preserved for each retained mutation")
    func subsetPreservesSourceAndOperatorContext() throws {
        let points = PlanShardingTests.decodablePoints(count: 10)
        let plan = PlanShardingTests.plan(mutations: points)
        let requested = [points[2].id, points[5].id]

        let derived = try PlanSharding.subset(of: plan, mutationIDs: requested)
        let redecoded = try MutationPlan.decode(from: derived.encoded())

        let byID = Dictionary(uniqueKeysWithValues: redecoded.mutations.map { ($0.id, $0) })
        for original in [points[2], points[5]] {
            #expect(byID[original.id] == original)
        }
        #expect(redecoded.operators == plan.operators)
        #expect(redecoded.sourceFileHashes == plan.sourceFileHashes)
        #expect(redecoded.planID == plan.planID)
    }

    /// The parent plan itself is never mutated by deriving a subset from it —
    /// `subset` returns a fresh `MutationPlan`, and the parent's own
    /// `mutations` are exactly what they were before the call.
    @Test("Deriving a subset does not mutate the parent plan")
    func subsetDoesNotMutateParent() throws {
        let points = PlanShardingTests.points(count: 10)
        let plan = PlanShardingTests.plan(mutations: points)
        let parentMutationsBefore = plan.mutations

        _ = try PlanSharding.subset(of: plan, mutationIDs: [points[0].id, points[1].id])

        #expect(plan.mutations == parentMutationsBefore)
        #expect(plan.mutations.count == 10)
    }

    /// Requesting a `MutationID` that is not in the parent plan fails closed
    /// — a silent skip would make the derived plan smaller than the caller
    /// asked for with no signal anything was lost.
    @Test("Requesting a nonexistent MutationID fails closed")
    func subsetRefusesUnknownID() throws {
        let points = PlanShardingTests.points(count: 5)
        let plan = PlanShardingTests.plan(mutations: points)
        let unknown = MutationID(rawValue: "mut_does_not_exist")

        #expect(throws: PlanSubsetError.self) {
            try PlanSharding.subset(of: plan, mutationIDs: [points[0].id, unknown])
        }
    }

    /// Requesting the same `MutationID` twice fails closed rather than
    /// silently de-duplicating.
    @Test("Requesting a duplicate MutationID fails closed")
    func subsetRefusesDuplicateRequest() throws {
        let points = PlanShardingTests.points(count: 5)
        let plan = PlanShardingTests.plan(mutations: points)

        #expect(throws: PlanSubsetError.self) {
            try PlanSharding.subset(of: plan, mutationIDs: [points[0].id, points[0].id])
        }
    }

    /// History scope labelling keys on this: a narrowed plan remembers the
    /// whole plan's work unit (even narrowed twice), survives a round trip,
    /// and an unnarrowed plan has none.
    @Test("A shard or subset records the whole plan's work unit; the whole plan records none")
    func narrowedPlanRemembersWholeWorkUnit() throws {
        let points = PlanShardingTests.decodablePoints(count: 6)
        let plan = PlanShardingTests.plan(mutations: points)
        #expect(plan.parentWorkUnitID == nil)

        let shard = try PlanSharding.shard(plan: plan, count: 2)[0]
        #expect(shard.parentWorkUnitID == plan.workUnitID)

        let subset = try PlanSharding.subset(of: shard, mutationIDs: [shard.mutations[0].id])
        #expect(subset.parentWorkUnitID == plan.workUnitID, "narrowing twice still names the whole plan")

        let decoded = try MutationPlan.decode(from: shard.encoded())
        #expect(decoded.parentWorkUnitID == plan.workUnitID)
        #expect(try String(decoding: plan.encoded(), as: UTF8.self).contains("parentWorkUnitID") == false)
    }
}

@Suite("shard command: --count bounds")
struct ShardCommandCountTests {
    private func writePlan(mutations: Int) throws -> (directory: URL, plan: URL) {
        let directory = TestTemp.root.appendingPathComponent("shard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let planURL = directory.appendingPathComponent("plan.json")
        let plan = PlanShardingTests.plan(mutations: PlanShardingTests.decodablePoints(count: mutations))
        try plan.encoded().write(to: planURL, options: .atomic)
        return (directory, planURL)
    }

    @Test("A count above the mutant count is refused and writes no shard files")
    func countAboveMutantCountIsRefused() async throws {
        let (directory, planURL) = try writePlan(mutations: 6)
        defer { try? FileManager.default.removeItem(at: directory) }
        let out = directory.appendingPathComponent("sh")
        let command = try ShardCommand.parse([planURL.path, "--count", "99", "--output-directory", out.path])

        await #expect(throws: ExitCode.self) { try await command.run() }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    @Test("A count equal to the mutant count is accepted")
    func countAtMutantCountIsAccepted() async throws {
        let (directory, planURL) = try writePlan(mutations: 6)
        defer { try? FileManager.default.removeItem(at: directory) }
        let out = directory.appendingPathComponent("sh")
        let command = try ShardCommand.parse([planURL.path, "--count", "6", "--output-directory", out.path])

        try await command.run()
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).count == 6)
    }
}
