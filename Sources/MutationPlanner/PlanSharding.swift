import MutationModel

/// Everything sharding and merging can refuse to do.
public enum ShardingError: Error, Equatable, CustomStringConvertible {
    case invalidShardCount(Int)
    case noReports
    case planMismatch(expected: String, found: String)
    case toolchainMismatch
    case duplicateResult(MutationID)
    /// A report lacks provenance the merge must check (written before the
    /// field existed). Unknown is never assumed to match.
    case missingProvenance(reportIndex: Int, field: String)
    /// Two reports claim the same shard's work unit, or one claims a work unit
    /// the plan's shards do not contain twice.
    case duplicateWorkUnit(String)
    /// A report's work unit is not one of this plan's shards.
    case foreignWorkUnit(String)
    case configurationMismatch(expected: String, found: String)
    case implementationVersionMismatch(Int, Int)
    /// Shards executed under different as-configured settings (timeouts,
    /// verification policy, ...), so their verdicts are not comparable.
    case runtimeConfigurationMismatch(String, String)
    /// Shards recorded different requested execution strategies.
    /// `reportIndexes` are the positions of the reports that differ from the
    /// first report that recorded one.
    case executionShapeMismatch(field: String, reportIndexes: [Int])

    public var description: String {
        switch self {
        case let .invalidShardCount(count):
            "Shard count must be at least 1, got \(count)."
        case .noReports:
            "Cannot merge an empty set of reports."
        case let .planMismatch(expected, found):
            """
            These reports come from different plans (\(expected) and \(found)). Merging them \
            would produce a score for a project state that never existed.
            """
        case .toolchainMismatch:
            """
            The reports were produced by different toolchains. Results measured against \
            different compilers are not comparable, so they will not be merged.
            """
        case let .duplicateResult(id):
            "Mutation \(id) has a result in more than one shard."
        case let .missingProvenance(index, field):
            "Report #\(index) does not record its \(field), so it cannot be verified as a shard of this plan."
        case let .duplicateWorkUnit(id):
            "Work unit \(id) was reported by more than one shard report."
        case let .foreignWorkUnit(id):
            "Work unit \(id) is not a shard of this plan: a shard is missing (the reports are re-sharded by their own count) " +
                "or the report belongs to a different plan or shard count."
        case let .configurationMismatch(expected, found):
            "A shard ran under configuration \(found), but the plan's is \(expected)."
        case let .implementationVersionMismatch(a, b):
            "Shards were produced by different execution implementations (\(a) and \(b))."
        case let .runtimeConfigurationMismatch(a, b):
            "Shards ran under different execution settings (\(a) and \(b)); their verdicts are not comparable."
        case let .executionShapeMismatch(field, indexes):
            "Shards were executed differently: report(s) at position \(indexes.map(String.init).joined(separator: ", ")) " +
                "disagree with the first recording report on \(field), so their results are not one run's."
        }
    }
}

/// Everything `PlanSharding.subset` can refuse to do.
public enum PlanSubsetError: Error, CustomStringConvertible {
    /// A `MutationID` named more than once in the requested subset. Silently
    /// de-duplicating would make the derived plan's membership depend on
    /// caller sloppiness rather than being an exact, auditable echo of what
    /// was asked for.
    case duplicateRequestedID(MutationID)
    /// A requested `MutationID` that is not present in the parent plan's own
    /// `mutations`. Silently dropping it would make the derived plan smaller
    /// than the caller intended without any signal that anything was lost.
    case missingFromParent([MutationID])

    public var description: String {
        switch self {
        case let .duplicateRequestedID(id):
            "MutationID \(id) was requested more than once; a subset selection must name each mutation exactly once."
        case let .missingFromParent(ids):
            """
            \(ids.count) requested MutationID(s) are not present in the parent plan: \
            \(ids.map(\.rawValue).sorted().joined(separator: ", "))
            """
        }
    }
}

/// Splits a plan across machines and puts the results back together.
///
/// Sharding is a pure function of the plan. No shard knows about any other, no
/// coordinator hands out work, and a shard that dies can be re-run on a
/// different machine and land on exactly the same mutants.
public enum PlanSharding {
    /// Splits a plan into `count` plans.
    ///
    /// Assignment is `FNV-1a(mutation ID) % count`, so a given mutant always
    /// lands in the same shard for a given count — the assignment survives
    /// re-planning, re-ordering and re-running, and it needs no shared state to
    /// compute. Skipped records shard by the same rule, which keeps the union of
    /// the shards exactly equal to the original plan rather than duplicating
    /// every skip `count` times.
    ///
    /// Each shard keeps the full `operators` list and the full
    /// `sourceFileHashes` map: a shard's report has to stay interpretable on its
    /// own, and a shard must be able to detect a source file that changed under
    /// it even for a file it was not assigned any mutant in.
    ///
    /// Shards share the parent's `planID`. They are views of one plan, not new
    /// plans, and the shared ID is what lets `merge` refuse to combine reports
    /// that came from different planning runs.
    public static func shard(plan: MutationPlan, count: Int) throws -> [MutationPlan] {
        guard count >= 1 else { throw ShardingError.invalidShardCount(count) }
        guard count > 1 else { return [plan] }

        var mutations = [[MutationPoint]](repeating: [], count: count)
        var skipped = [[SkippedMutation]](repeating: [], count: count)

        for point in plan.mutations {
            mutations[index(of: point.id, count: count)].append(point)
        }
        for record in plan.skipped {
            skipped[index(of: record.id, count: count)].append(record)
        }
        return (0 ..< count).map { shardIndex in
            plan.narrowed(mutations: mutations[shardIndex], skipped: skipped[shardIndex])
        }
    }

    /// Which shard a mutation belongs to, for a given shard count.
    public static func index(of id: MutationID, count: Int) -> Int {
        precondition(count >= 1, "Shard count must be at least 1.")
        return Int(StableHash.fnv1a64(id.rawValue) % UInt64(count))
    }

    /// Derives a plan containing exactly `mutationIDs`' mutations, in the same
    /// `planID`/`toolchain`/`configurationHash`/`sourceFileHashes`/`operators`
    /// context as `plan` — a subset plan is a view of `plan`, not a new plan,
    /// on the same terms a shard is (see `shard`'s doc comment): same
    /// provenance identity, same operator/source-file context, so a real
    /// `mutantkit run`/`verify` against the derived plan is genuinely
    /// standalone-runnable rather than partial.
    ///
    /// Unlike `shard`, a subset is not required to partition the parent:
    /// everything not named in `mutationIDs` is simply dropped from
    /// `mutations`/`skipped`/`budgetInclusionReasons`, not preserved in some
    /// complementary plan.
    ///
    /// Fails closed on either malformed input, rather than silently producing
    /// a plan smaller or differently-shaped than the caller asked for:
    /// - a duplicate ID in `mutationIDs` (`.duplicateRequestedID`)
    /// - an ID not present in `plan.mutations` (`.missingFromParent`, naming
    ///   every offending ID so the caller can tell exactly which)
    ///
    /// Does not mutate `plan` — a fresh `MutationPlan` is constructed and
    /// returned, the same way `shard` never mutates its input.
    public static func subset(of plan: MutationPlan, mutationIDs: [MutationID]) throws -> MutationPlan {
        var requested = Set<MutationID>()
        for id in mutationIDs {
            guard requested.insert(id).inserted else {
                throw PlanSubsetError.duplicateRequestedID(id)
            }
        }

        let parentIDs = Set(plan.mutations.map(\.id))
        let missing = requested.subtracting(parentIDs)
        guard missing.isEmpty else {
            throw PlanSubsetError.missingFromParent(missing.sorted { $0.rawValue < $1.rawValue })
        }

        return plan.narrowed(
            mutations: plan.mutations.filter { requested.contains($0.id) },
            skipped: plan.skipped.filter { requested.contains($0.id) }
        )
    }

    /// Combines shard reports into one report for the whole plan.
    ///
    /// The unsharded `plan` is required rather than reconstructed from the
    /// reports, because reconciliation is the point: only the original plan
    /// knows about a mutant whose shard never reported at all. Rebuilding the
    /// plan from the reports would make a lost shard look like a smaller run
    /// that succeeded.
    public static func merge(reports: [RunReport], plan: MutationPlan) throws -> RunReport {
        guard let first = reports.first else { throw ShardingError.noReports }

        for report in reports {
            guard report.planID == plan.planID else {
                throw ShardingError.planMismatch(expected: plan.planID, found: report.planID)
            }
            guard report.toolchain == first.toolchain else {
                throw ShardingError.toolchainMismatch
            }
        }

        try validateShardIdentity(reports: reports, plan: plan)
        let execution = try mergedExecutionShape(of: reports)

        // Deduplicated by `MutationID`, not by `ResultLedger`'s own
        // `PlannedMutationRef` key: each shard's `MutationPlan.workUnitID`
        // is computed from that shard's own mutation subset (see
        // `MutationPlan.workUnitID`'s doc comment), so the *same* mutation
        // appearing in two shards — the real bug this guards against — would
        // carry two different `workUnitID`s and therefore two different
        // refs, which `ResultLedger.insert` would not catch as a collision.
        // `MutationID` is the one identity that is stable across shards.
        var seen: Set<MutationID> = []
        var results: [MutationResult] = []
        for report in reports {
            for result in report.results {
                guard seen.insert(result.id).inserted else {
                    throw ShardingError.duplicateResult(result.id)
                }
                results.append(result)
            }
        }
        var ledger = ResultLedger<MutationResult>()
        for result in results {
            try ledger.insert(result)
        }

        // A failed baseline anywhere invalidates every shard's numbers, so the
        // merged report carries the failing record rather than an arbitrary
        // passing one — the reader should see what actually went wrong.
        let baselinePassed = reports.allSatisfy { $0.baseline.passed }
        let baseline = reports.first { !$0.baseline.passed }?.baseline ?? first.baseline

        let completed = Set(ledger.mutationIDs).intersection(plan.mutations.map(\.id)).count
        let interruption = mergedInterruption(of: reports, completed: completed, planned: plan.mutations.count)
        let integrity = IntegrityChecker.check(
            plan: plan,
            ledger: ledger,
            baselinePassed: baselinePassed,
            interruptedBy: interruption
        )

        return RunReport(
            planID: plan.planID,
            workUnitID: plan.workUnitID,
            resultWorkUnitIDs: mergedResultWorkUnitIDs(of: reports),
            configurationHash: plan.configurationHash,
            runtimeConfigurationHash: first.runtimeConfigurationHash,
            executionImplementationVersion: first.executionImplementationVersion,
            startedAt: reports.map(\.startedAt).min() ?? first.startedAt,
            finishedAt: reports.map(\.finishedAt).max() ?? first.finishedAt,
            projectRoot: first.projectRoot,
            toolchain: first.toolchain,
            baseline: baseline,
            ledger: ledger,
            integrity: integrity,
            batchExecution: execution.batch,
            executionStrategy: execution.strategy,
            operationalIssues: reports.flatMap(\.operationalIssues),
            interruption: interruption
        )
    }

    /// The union of the shards' admissible result work units, or `nil` when any
    /// shard predates the field (its set is unknown, so the union is too).
    private static func mergedResultWorkUnitIDs(of reports: [RunReport]) -> [String]? {
        var union = Set<String>()
        for report in reports {
            guard let ids = report.resultWorkUnitIDs else { return nil }
            union.formUnion(ids)
        }
        return union.sorted()
    }

    /// An interrupted shard makes the merged report interrupted, naming which
    /// shard reports were. Counts are the merged report's own, not the shards'.
    private static func mergedInterruption(of reports: [RunReport], completed: Int, planned: Int) -> RunInterruption? {
        let interrupted = reports.indices.filter { reports[$0].interruption != nil }
        guard !interrupted.isEmpty else { return nil }
        let signals = Set(interrupted.compactMap { reports[$0].interruption?.signal }).sorted()
        return RunInterruption(
            signal: signals.joined(separator: ", "), completedMutants: completed, plannedMutants: planned,
            shardReportIndexes: interrupted
        )
    }

    private static func validateProvenance(of report: RunReport, at index: Int, plan: MutationPlan) throws {
        guard report.workUnitID != nil else { throw ShardingError.missingProvenance(reportIndex: index, field: "work unit") }
        guard let configuration = report.configurationHash else {
            throw ShardingError.missingProvenance(reportIndex: index, field: "configuration hash")
        }
        guard report.executionImplementationVersion != nil else {
            throw ShardingError.missingProvenance(reportIndex: index, field: "execution implementation version")
        }
        guard report.runtimeConfigurationHash != nil else {
            throw ShardingError.missingProvenance(reportIndex: index, field: "run-time configuration hash")
        }
        guard configuration == plan.configurationHash else {
            throw ShardingError.configurationMismatch(expected: plan.configurationHash, found: configuration)
        }
    }

    /// The reports must be exactly the plan's shards: every report records its
    /// work unit, configuration and implementation version; the work units
    /// are the ones `shard(plan:count: reports.count)` produces, each exactly
    /// once. Compared as a multiset because shards with no mutations share one
    /// work-unit ID.
    private static func validateShardIdentity(reports: [RunReport], plan: MutationPlan) throws {
        for (index, report) in reports.enumerated() {
            try validateProvenance(of: report, at: index, plan: plan)
        }
        let versions = Set(reports.compactMap(\.executionImplementationVersion))
        if versions.count > 1 {
            let sorted = versions.sorted()
            throw ShardingError.implementationVersionMismatch(sorted[0], sorted[sorted.count - 1])
        }

        let runtime = Set(reports.compactMap(\.runtimeConfigurationHash))
        if runtime.count > 1 {
            let sorted = runtime.sorted()
            throw ShardingError.runtimeConfigurationMismatch(sorted[0], sorted[sorted.count - 1])
        }

        var expected: [String: Int] = [:]
        for shard in try Self.shard(plan: plan, count: reports.count) {
            expected[shard.workUnitID, default: 0] += 1
        }
        var actual: [String: Int] = [:]
        for report in reports {
            if let id = report.workUnitID { actual[id, default: 0] += 1 }
        }
        for id in actual.keys.sorted() where expected[id] == nil {
            throw ShardingError.foreignWorkUnit(id)
        }
        for id in actual.keys.sorted() where actual[id, default: 0] > expected[id, default: 0] {
            throw ShardingError.duplicateWorkUnit(id)
        }
        // No missing-shard case: the expected shards are derived from `reports.count`, so with no foreign and no
        // over-counted work unit the two multisets have equal totals and are therefore equal. A dropped shard shows up
        // as a foreign work unit (the survivors no longer match an N-1 way split).
    }
}
