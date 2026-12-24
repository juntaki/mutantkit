@testable import CLI
import Foundation
import MutationModel
import Testing

/// `plan --diff-base` overrides a setting `run` and `verify` have no flag for,
/// so the plan has to carry it or every diff-scoped plan reads as stale.
@Suite("Plan --diff-base compatibility")
struct PlanDiffBaseCompatibilityTests {
    @Test("A plan made with a CLI diff base matches the unchanged configuration", arguments: ["--diff-base", "--since"])
    func commandLineDiffBaseIsNotAMismatch(flag: String) async throws {
        let repo = try GitFixture.makeRepository(named: "MutantKit-PlanDiffBase")
        defer { try? FileManager.default.removeItem(at: repo) }
        try GitFixture.write("let enabled = true\n", at: repo.appendingPathComponent("Sources/App/Flag.swift"))
        try GitFixture.write("{}\n", at: repo.appendingPathComponent("mutantkit.yml"))
        try GitFixture.run(["add", "."], in: repo)
        try GitFixture.run(["commit", "-m", "baseline"], in: repo)
        let output = repo.appendingPathComponent("plan.json")

        let command = try PlanCommand.parse(["--project-root", repo.path, "-o", output.path, flag, "HEAD"])
        try await command.run()

        let plan = try MutationPlan.decode(from: Data(contentsOf: output))
        let configuration = try ConfigurationLoader.load(explicitPath: nil, projectRoot: repo)
        for candidate in [plan, plan.narrowed(mutations: [], skipped: [])] {
            let reloaded = try MutationPlan.decode(from: candidate.encoded())
            let issues = PlanCompatibilityValidator.check(reloaded, against: configuration, toolchain: plan.toolchain)
            #expect(issues.isEmpty)
        }

        var changed = configuration
        changed.sources.include = ["Sources/Only/**"]
        let issues = PlanCompatibilityValidator.check(plan, against: changed, toolchain: plan.toolchain)
        #expect(issues.contains { $0.path == "plan.planningHash" })
    }
}

/// `plan --max-mutants` is likewise a plan flag `run` and `verify` do not take.
@Suite("Plan --max-mutants compatibility")
struct PlanMaxMutantsCompatibilityTests {
    @Test("A plan made with a CLI mutant limit matches the unchanged configuration")
    func commandLineMaxMutantsIsNotAMismatch() async throws {
        let repo = try GitFixture.makeRepository(named: "MutantKit-PlanMaxMutants")
        defer { try? FileManager.default.removeItem(at: repo) }
        try GitFixture.write("let enabled = true\nlet other = false\n", at: repo.appendingPathComponent("Sources/App/Flag.swift"))
        try GitFixture.write("{}\n", at: repo.appendingPathComponent("mutantkit.yml"))
        try GitFixture.run(["add", "."], in: repo)
        try GitFixture.run(["commit", "-m", "baseline"], in: repo)
        let output = repo.appendingPathComponent("plan.json")

        let command = try PlanCommand.parse(["--project-root", repo.path, "-o", output.path, "--max-mutants", "1"])
        try await command.run()

        let plan = try MutationPlan.decode(from: Data(contentsOf: output))
        let configuration = try ConfigurationLoader.load(explicitPath: nil, projectRoot: repo)
        for candidate in [plan, plan.narrowed(mutations: [], skipped: [])] {
            let reloaded = try MutationPlan.decode(from: candidate.encoded())
            let issues = PlanCompatibilityValidator.check(reloaded, against: configuration, toolchain: plan.toolchain)
            #expect(issues.isEmpty)
        }

        var changed = configuration
        changed.sources.include = ["Sources/Only/**"]
        let issues = PlanCompatibilityValidator.check(plan, against: changed, toolchain: plan.toolchain)
        #expect(issues.contains { $0.path == "plan.planningHash" })
    }
}
