@testable import CLI
import Foundation
import MutationModel
import MutationPlanner
import Reporting
import Testing

@Suite("run: mutant limit")
struct RunMutantLimitTests {
    private let root = TestTemp.root.appendingPathComponent("mutantkit-run-limit-\(UUID().uuidString)")
    private let toolchain = ToolchainFingerprint(
        toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3",
        swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
    )

    private var runDirectory: URL { root.appendingPathComponent(".mutantkit") }

    private func configuration(_ budget: BudgetSettings) -> Configuration {
        Configuration(execution: ExecutionSettings(budget: budget))
    }

    private func makePlan(_ budget: BudgetSettings = BudgetSettings()) async throws -> MutationPlan {
        let sources = root.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        for name in ["A", "B"] {
            try Data("""
            struct \(name) {
                var enabled = true
                var ready = false
                func check(_ value: Int) -> Bool { value > 0 && value < 10 }
            }
            """.utf8).write(to: sources.appendingPathComponent("\(name).swift"))
        }
        return try await MutationPlanner().makePlan(
            configuration: configuration(budget), projectRoot: root, toolchain: toolchain
        )
    }

    @Test("narrowing picks what planning under the same budget picks", arguments: [
        BudgetSettings(maxMutants: 3),
        BudgetSettings(maxMutants: 3, seed: 7),
        BudgetSettings(maxMutants: 3, seed: 7, stratifyBy: .subtype),
        BudgetSettings(maxMutants: 3, seed: 7, stratifyBy: .operatorSubtype)
    ])
    func matchesPlanning(budget: BudgetSettings) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let whole = try await makePlan()
        let planned = try await makePlan(budget)

        let narrowed = try RunCommand.applyingMutantLimit(budget, fromCommandLine: true, to: whole, runDirectory: runDirectory)
        let again = try RunCommand.applyingMutantLimit(budget, fromCommandLine: true, to: whole, runDirectory: runDirectory)

        #expect(narrowed.mutations.map(\.id) == planned.mutations.map(\.id))
        #expect(again.workUnitID == narrowed.workUnitID)
        #expect(narrowed.planID == whole.planID)
        #expect(narrowed.workUnitID != whole.workUnitID)
        #expect(narrowed.parentWorkUnitID == whole.workUnitID)
        #expect(narrowed.discoveredCount == whole.discoveredCount)
        #expect(narrowed.skipped.filter { $0.reason == .budgetExceeded }.count == whole.mutations.count - 3)
        #expect(RunHistoryScope(plan: narrowed) == .partial)
    }

    @Test("a limit the plan is within changes nothing and writes nothing")
    func withinLimit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let whole = try await makePlan()

        for limit in [nil, whole.mutations.count, whole.mutations.count + 1] {
            let result = try RunCommand.applyingMutantLimit(
                BudgetSettings(maxMutants: limit), fromCommandLine: true, to: whole, runDirectory: runDirectory
            )
            #expect(result.workUnitID == whole.workUnitID)
            #expect(result.skipped == whole.skipped)
        }
        #expect(!FileManager.default.fileExists(atPath: runDirectory.path))
    }

    @Test("the configuration file's limit leaves an already budgeted plan alone")
    func budgetedPlan() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let budgeted = try await makePlan(BudgetSettings(maxMutants: 5))
        let unbudgeted = try await makePlan()
        let limit = BudgetSettings(maxMutants: 2)

        func run(_ plan: MutationPlan, fromCommandLine: Bool) throws -> Int {
            try RunCommand.applyingMutantLimit(
                limit, fromCommandLine: fromCommandLine, to: plan, runDirectory: runDirectory
            ).mutations.count
        }

        #expect(try run(budgeted, fromCommandLine: false) == 5)
        #expect(try run(budgeted, fromCommandLine: true) == 2)
        #expect(try run(unbudgeted, fromCommandLine: false) == 2)
    }

    @Test("the saved plan is the one a report of the narrowed run is bound to")
    func savedPlanIsDiscovered() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let whole = try await makePlan()
        let supplied = root.appendingPathComponent("plan.json")
        try whole.encoded().write(to: supplied)

        let narrowed = try RunCommand.applyingMutantLimit(
            BudgetSettings(maxMutants: 2), fromCommandLine: true, to: whole, runDirectory: runDirectory
        )
        let report = makeReport(plan: narrowed, results: [])
        let found = PlanLocator.discover(
            for: report, reportPath: root.appendingPathComponent("elsewhere/report.json").path,
            root: root, workingDirectory: root
        ).found

        #expect(found?.plan.workUnitID == narrowed.workUnitID)
        #expect(try MutationPlan.decode(from: Data(contentsOf: supplied)).workUnitID == whole.workUnitID)
    }

    @Test("a limit given to run is not reported as a changed planning setting")
    func compatibility() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let unbudgeted = try await makePlan()
        let budgeted = try await makePlan(BudgetSettings(maxMutants: 5))

        func warns(_ plan: MutationPlan, limit: Int?, others: [Int?]) -> Bool {
            PlanCompatibilityValidator.check(
                plan, against: configuration(BudgetSettings(maxMutants: limit)),
                toolchain: toolchain, otherMaxMutants: others
            ).contains { $0.path == "plan.planningHash" }
        }

        #expect(!warns(unbudgeted, limit: 2, others: [nil, nil]))
        #expect(!warns(budgeted, limit: 2, others: [nil, 5]))
        #expect(!warns(budgeted, limit: 5, others: [nil, nil]))
        #expect(warns(budgeted, limit: nil, others: []))
    }
}
