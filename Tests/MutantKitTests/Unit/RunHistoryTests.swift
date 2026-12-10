import ArgumentParser
@testable import CLI
import Foundation
import MutationModel
import MutationPlanner
import Reporting
import Testing

@Suite("Run history")
struct RunHistoryTests {
    @Test("records and reads newest runs first")
    func recordsNewestFirst() throws {
        let root = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RunHistoryStore(root: root)

        try store.record(report(planID: "older", finishedAt: Date(timeIntervalSince1970: 10)), plan: wholePlan)
        try store.record(report(planID: "newer", finishedAt: Date(timeIntervalSince1970: 20)), plan: wholePlan)

        let records = try store.load()
        #expect(records.map(\.planID) == ["newer", "older"])
        #expect(try records.allSatisfy(\.integrityPassed))
        #expect(records.allSatisfy { $0.schemaVersion == SchemaVersion.runHistoryRecord })
    }

    /// v0.5 Stable Contracts: a `.json` file in the history directory that
    /// fails to decode (corrupt, or a genuinely incompatible future shape)
    /// must not take down `mutantkit history` — every other real record
    /// still surfaces. This does not assert on the stderr warning text
    /// (no established convention in this codebase for capturing it
    /// in-process); it pins the functional guarantee: skip and continue.
    @Test("A corrupt history file is skipped; every other real record still surfaces")
    func corruptHistoryFileIsSkippedNotFatal() throws {
        let root = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RunHistoryStore(root: root)

        try store.record(report(planID: "real", finishedAt: Date(timeIntervalSince1970: 10)), plan: wholePlan)
        try Data("{ this is not a valid history record".utf8)
            .write(to: root.appendingPathComponent("corrupt.json"), options: .atomic)

        let records = try store.load()
        #expect(records.map(\.planID) == ["real"])
    }

    /// A history file written before `schemaVersion` existed has no such
    /// key. Decoding that as a hard failure would silently drop every
    /// history record recorded before this change from `mutantkit
    /// history` — `RunHistoryStore.records()` only ever surfaces what it
    /// can decode (see its own `compactMap`), so a decode failure here
    /// would not even show up as an error, just a shorter list.
    @Test("A history file predating schemaVersion still decodes, defaulting to the current version")
    func preExistingHistoryFileWithoutSchemaVersionStillDecodes() throws {
        let root = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyJSON = """
        {
          "planID": "legacy-plan",
          "finishedAt": "2024-01-01T00:00:00Z",
          "integrityPassed": true,
          "wallClockSeconds": 12.5,
          "toolVersion": "0.1.0"
        }
        """
        try Data(legacyJSON.utf8).write(to: root.appendingPathComponent("legacy.json"), options: .atomic)

        let records = try RunHistoryStore(root: root).load()
        let record = try #require(records.first)
        #expect(record.planID == "legacy-plan")
        #expect(record.schemaVersion == 1)
        #expect(record.scope == .unknown, "a legacy record is kept but its scope is never assumed whole")
        #expect(record.workUnitID == nil)
    }

    private var wholePlan: MutationPlan { makePlan(mutations: []) }

    @Test("Sibling shards finishing in the same millisecond each keep their own record, marked partial")
    func siblingShardsDoNotOverwrite() throws {
        let root = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RunHistoryStore(root: root)
        let points = try (0 ..< 8).map { try makeAnchoredPoint(file: "Sources/F\($0).swift") }
        let whole = makePlan(mutations: points)
        let shards = try PlanSharding.shard(plan: whole, count: 2)
        try #require(shards.allSatisfy { !$0.mutations.isEmpty && $0.mutations.count < points.count })

        for shard in shards {
            try store.record(makeReport(plan: shard, results: []), plan: shard)
        }

        let records = try store.load()
        #expect(records.count == 2, "same planID + same millisecond must not collide")
        #expect(records.allSatisfy { $0.scope == .partial })
        #expect(Set(records.compactMap(\.workUnitID)).count == 2)
        #expect(Set(records.compactMap(\.runID)).count == 2)
    }

    @Test("A repeated run of the same plan appends a second record; a whole plan is scope whole")
    func repeatedRunsAppend() throws {
        let root = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RunHistoryStore(root: root)
        let r = report(planID: "p", finishedAt: Date(timeIntervalSince1970: 5))
        try store.record(r, plan: wholePlan)
        try store.record(r, plan: wholePlan)
        let records = try store.load()
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.scope == .whole })
    }

    @Test("`history` fails (exit 1), not empty output, when the history directory is unreadable")
    func historyCommandFailsOnUnreadable() throws {
        let base = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent(".mutantkit"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data().write(to: base.appendingPathComponent(".mutantkit/history"))
        let command = try HistoryCommand.parse(["--project-root", base.path, "--json"])
        #expect(throws: ExitCode.self) { try command.run() }
    }

    @Test("A subset that keeps every mutant is the whole work set, not partial")
    func fullSubsetIsWhole() throws {
        let points = [try makeAnchoredPoint(file: "Sources/A.swift"), try makeAnchoredPoint(file: "Sources/B.swift")]
        let plan = makePlan(mutations: points)
        let all = try PlanSharding.subset(of: plan, mutationIDs: points.map(\.id))
        #expect(RunHistoryScope(plan: all) == .whole)
    }

    @Test("A budget-sampled plan is labelled partial, never whole")
    func budgetSampledPlanIsPartial() throws {
        let point = try makeAnchoredPoint(file: "Sources/A.swift")
        let dropped = try makeAnchoredPoint(file: "Sources/B.swift")
        let skipped = SkippedMutation(id: dropped.id, file: "Sources/B.swift", reason: .budgetExceeded, detail: "x")
        let plan = makePlan(mutations: [point], skipped: [skipped])
        #expect(RunHistoryScope(plan: plan) == .partial)
    }

    @Test("A plan both diff-narrowed and budget-sampled is partial: the sample is not complete for the diff")
    func diffAndBudgetIsPartial() throws {
        let point = try makeAnchoredPoint(file: "Sources/A.swift")
        let outside = try makeAnchoredPoint(file: "Sources/B.swift")
        let dropped = try makeAnchoredPoint(file: "Sources/C.swift")
        let skipped = [
            SkippedMutation(id: outside.id, file: "Sources/B.swift", reason: .outsideDiff, detail: "x"),
            SkippedMutation(id: dropped.id, file: "Sources/C.swift", reason: .budgetExceeded, detail: "x")
        ]
        let plan = makePlan(mutations: [point], skipped: skipped)
        #expect(RunHistoryScope(plan: plan) == .partial)
    }

    @Test("An include-narrowed plan is partial, even inside a diff")
    func includeNarrowedPlanIsPartial() throws {
        let point = try makeAnchoredPoint(file: "Sources/A.swift")
        let outside = try makeAnchoredPoint(file: "Sources/B.swift")
        let excluded = try makeAnchoredPoint(file: "Sources/C.swift")
        let skipped = [
            SkippedMutation(id: outside.id, file: "Sources/B.swift", reason: .outsideDiff, detail: "x"),
            SkippedMutation(id: excluded.id, file: "Sources/C.swift", reason: .notIncluded, detail: "x")
        ]
        let plan = makePlan(mutations: [point], skipped: skipped)
        #expect(RunHistoryScope(plan: plan) == .partial)
    }

    @Test("A diff-scoped plan is labelled diff")
    func diffScopeLabelled() throws {
        let point = try makeAnchoredPoint(file: "Sources/A.swift")
        let outside = try makeAnchoredPoint(file: "Sources/B.swift")
        let skipped = SkippedMutation(id: outside.id, file: "Sources/B.swift", reason: .outsideDiff, detail: "x")
        let plan = makePlan(mutations: [point], skipped: [skipped])
        #expect(RunHistoryScope(plan: plan) == .diff)
    }

    @Test("A record from a newer schema or with out-of-range values is rejected, not guessed at")
    func malformedAndUnsupportedRejected() throws {
        let root = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func json(version: Int, tested: String) -> Data {
            Data("""
            {"schemaVersion":\(version),"scope":"whole","planID":"p","finishedAt":"2024-01-01T00:00:00Z",
             "integrityPassed":true,"testedScore":\(tested),"wallClockSeconds":1,"toolVersion":"t"}
            """.utf8)
        }
        try json(version: 99, tested: "0.5").write(to: root.appendingPathComponent("future.json"))
        try json(version: 2, tested: "7").write(to: root.appendingPathComponent("badscore.json"))
        try json(version: 2, tested: "0.5").write(to: root.appendingPathComponent("good.json"))
        #expect(try RunHistoryStore(root: root).load().count == 1)
    }

    @Test("A missing directory is empty history; an unreadable one is an error, not empty")
    func unreadableIsNotEmpty() throws {
        let base = TestTemp.root
            .appendingPathComponent("MutantKit-RunHistoryTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(try RunHistoryStore(root: base.appendingPathComponent("none")).load().isEmpty)
        try Data().write(to: base) // a file where the directory should be
        #expect(throws: RunHistoryReadError.self) { try RunHistoryStore(root: base).load() }
    }

    private func report(planID: String, finishedAt: Date) -> RunReport {
        RunReport(
            planID: planID,
            startedAt: finishedAt.addingTimeInterval(-5),
            finishedAt: finishedAt,
            projectRoot: "/tmp/fixture",
            toolchain: ToolchainFingerprint(
                toolVersion: "test",
                toolCommitSHA: nil,
                swiftVersion: "test",
                swiftSyntaxVersion: "test",
                xcodeVersion: nil
            ),
            baseline: BaselineRecord(
                passed: true,
                testSummary: nil,
                durationSeconds: 1,
                buildProductHash: nil,
                buildCommand: nil,
                testCommand: nil
            ),
            ledger: ResultLedger<MutationResult>(),
            integrity: IntegrityReport(
                discovered: 0,
                planned: 0,
                sourceApplied: 0,
                buildObserved: 0,
                buildFailures: 0,
                executed: 0,
                classified: 0,
                reported: 0,
                explicitlySkipped: 0,
                violations: []
            )
        )
    }
}
