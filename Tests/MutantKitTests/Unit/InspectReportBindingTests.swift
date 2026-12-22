import ArgumentParser
@testable import CLI
import Darwin
import Foundation
@testable import MutationModel
import MutationPlanner
import Testing

/// `MutationID` is content-derived, so one ID can appear in reports of other plans,
/// shards and configurations. `inspect` must show a result only from a report bound
/// to the selected plan, and refuse or withhold anything else.
@Suite("Inspect report binding")
struct InspectReportBindingTests {
    private struct Fixture {
        let point: MutationPoint
        let other: MutationPoint
        let plan: MutationPlan
        let result: MutationResult
        var matched: RunReport { makeReport(plan: plan, results: [result]) }

        func report(
            planID: String? = nil, workUnitID: String?? = nil, configurationHash: String?? = nil, results: [MutationResult]? = nil
        ) -> RunReport {
            let ledger = makeLedger(results ?? [result])
            return RunReport(
                planID: planID ?? plan.planID,
                workUnitID: workUnitID ?? plan.workUnitID,
                configurationHash: configurationHash ?? plan.configurationHash,
                runtimeConfigurationHash: ContentHash.of("runtime"),
                executionImplementationVersion: ExecutionImplementationVersion.current,
                startedAt: Date(timeIntervalSince1970: 1_700_000_000), finishedAt: Date(timeIntervalSince1970: 1_700_000_100),
                projectRoot: plan.projectRoot, toolchain: makeToolchain(), baseline: makeBaseline(), ledger: ledger,
                integrity: IntegrityChecker.check(plan: plan, ledger: ledger, baselinePassed: true)
            )
        }
    }

    private func makeFixture() throws -> Fixture {
        let point = try makeAnchoredPoint(file: "Sources/A.swift")
        let other = try makeAnchoredPoint(file: "Sources/B.swift")
        let plan = makePlan(mutations: [point, other])
        return Fixture(
            point: point, other: other, plan: plan,
            result: makeResult(point: point, outcome: .survived, workUnitID: plan.workUnitID)
        )
    }

    private func bound(_ report: RunReport, _ fixture: Fixture) throws -> InspectReportBinding.Outcome {
        try InspectReportBinding.bind(report: report, plan: fixture.plan, point: fixture.point)
    }

    private func expectMismatch(_ report: RunReport, _ fixture: Fixture, field: String) {
        do {
            _ = try bound(report, fixture)
            Issue.record("a report with a different \(field) was accepted")
        } catch let InspectReportBinding.Failure.planMismatch(found, _, _) {
            #expect(found == field)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("A report bound to the selected plan supplies the point's result and toolchain")
    func matchedReportIsBound() throws {
        let fixture = try makeFixture()
        guard case let .bound(report, result) = try bound(fixture.matched, fixture) else {
            Issue.record("a matching report was not bound")
            return
        }
        #expect(result?.outcome == .survived)
        #expect(report.planID == fixture.plan.planID)
    }

    @Test("A bound report with no entry for the point is bound with no result")
    func boundReportWithoutEntry() throws {
        let fixture = try makeFixture()
        let report = fixture.report(results: [makeResult(point: fixture.other, outcome: .survived, workUnitID: fixture.plan.workUnitID)])
        guard case let .bound(_, result) = try bound(report, fixture) else {
            Issue.record("not bound")
            return
        }
        #expect(result == nil)
    }

    @Test("A report of another plan with the same mutation ID is refused")
    func otherPlanIDRefused() throws {
        let fixture = try makeFixture()
        let foreign = makeResult(point: fixture.point, outcome: .killedByAssertion, planID: "plan-other", workUnitID: "plan-other")
        expectMismatch(fixture.report(planID: "plan-other", results: [foreign]), fixture, field: "planID")
    }

    @Test("A report of another work unit of the same parent plan is refused")
    func otherWorkUnitRefused() throws {
        let fixture = try makeFixture()
        let shard = try PlanSharding.subset(of: fixture.plan, mutationIDs: [fixture.point.id])
        let report = makeReport(plan: shard, results: [fixture.result])
        #expect(shard.planID == fixture.plan.planID)
        expectMismatch(report, fixture, field: "work unit")
    }

    @Test("A report of the same plan under another configuration is refused")
    func otherConfigurationRefused() throws {
        let fixture = try makeFixture()
        expectMismatch(fixture.report(configurationHash: "other-configuration"), fixture, field: "configuration hash")
    }

    @Test("shown() hands over the toolchain only together with a bound result")
    func shownWithholdsToolchainWithoutResult() throws {
        let fixture = try makeFixture()
        let report = fixture.matched

        let withResult = InspectReportBinding.shown(.bound(report: report, result: fixture.result))
        #expect(withResult.result != nil)
        #expect(withResult.toolchain == report.toolchain)
        #expect(withResult.notVerifiable == nil)

        let withoutResult = InspectReportBinding.shown(.bound(report: report, result: nil))
        #expect(withoutResult.result == nil)
        #expect(withoutResult.toolchain == nil)

        let withheld = InspectReportBinding.shown(.notVerifiable(reason: "legacy report"))
        #expect(withheld.notVerifiable == "legacy report")
        #expect(withheld.result == nil && withheld.toolchain == nil)

        let none = InspectReportBinding.shown(nil)
        #expect(none.result == nil && none.toolchain == nil && none.notVerifiable == nil)
    }

    @Test("A result whose point content differs from the plan's point with the same ID is refused")
    func differentPointContentRefused() throws {
        let fixture = try makeFixture()
        let changed = fixture.point.with(replacementText: "somethingElse")
        let report = fixture.report(results: [makeResult(point: changed, outcome: .killedByAssertion, workUnitID: fixture.plan.workUnitID)])
        #expect(throws: InspectReportBinding.Failure.self) { try bound(report, fixture) }
    }

    @Test("A report holding two results for the point is refused")
    func duplicateResultRefused() throws {
        let fixture = try makeFixture()
        let object = try #require(JSONSerialization.jsonObject(with: fixture.matched.encoded()) as? [String: Any])
        var edited = object
        let results = try #require(object["results"] as? [Any])
        edited["results"] = results + results
        let report = try RunReport.decode(from: JSONSerialization.data(withJSONObject: edited))
        do {
            _ = try bound(report, fixture)
            Issue.record("duplicate results were accepted")
        } catch let InspectReportBinding.Failure.duplicateResult(count) {
            #expect(count == 2)
        }
    }

    @Test("A legacy report without a recorded work unit or configuration is not verifiable, and shows nothing")
    func legacyReportNotVerifiable() throws {
        let fixture = try makeFixture()
        let legacy = fixture.report(workUnitID: .some(nil), configurationHash: .some(nil))
        guard case let .notVerifiable(reason) = try bound(legacy, fixture) else {
            Issue.record("a report with no binding was trusted")
            return
        }
        #expect(reason.contains("work unit"))
        #expect(reason.contains("configuration hash"))
    }

    @Test("A legacy result with a placeholder plan identity is not verifiable")
    func legacyResultNotVerifiable() throws {
        let fixture = try makeFixture()
        let legacy = makeResult(point: fixture.point, outcome: .survived, planID: "legacy-report", workUnitID: "legacy-report")
        guard case .notVerifiable = try bound(fixture.report(results: [legacy]), fixture) else {
            Issue.record("a legacy result was trusted")
            return
        }
    }

    @Test("Loading: absent default report is no report; explicit missing and malformed reports are typed errors")
    func loadingDistinguishesAbsentFromInvalid() throws {
        let dir = TestTemp.root.appendingPathComponent("inspect-binding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.json")
        #expect(try InspectReportBinding.load(at: missing, explicit: false) == nil)
        #expect(throws: InspectReportBinding.Failure.self) { try InspectReportBinding.load(at: missing, explicit: true) }
        let malformed = dir.appendingPathComponent("report.json")
        try Data("{not json".utf8).write(to: malformed)
        for explicit in [true, false] {
            do {
                _ = try InspectReportBinding.load(at: malformed, explicit: explicit)
                Issue.record("a malformed report was treated as absent")
            } catch let InspectReportBinding.Failure.malformedReport(path, _) {
                #expect(path == malformed.path)
            }
        }
    }

    @Test("--json: a notVerifiable report reports no verdict and the reason notVerifiable")
    func notVerifiableJSON() throws {
        let fixture = try makeFixture()
        let report = InspectCommand.agentEvidenceReport(
            point: fixture.point, descriptor: nil, result: nil, toolchain: nil,
            projectRoot: TestTemp.root, notVerifiable: true
        )
        #expect(report.verdict == nil)
        #expect(report.verdictUnavailableReason == "notVerifiable")
    }

    /// Runs `body` with stdout redirected to a file and returns what it printed.
    private func capturedStdout(_ body: () async -> Void) async throws -> String {
        let url = TestTemp.root.appendingPathComponent("inspect-stdout-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        fflush(stdout)
        let saved = dup(STDOUT_FILENO)
        try #require(saved >= 0 && dup2(handle.fileDescriptor, STDOUT_FILENO) >= 0)
        await body()
        fflush(stdout)
        dup2(saved, STDOUT_FILENO)
        close(saved)
        try handle.close()
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Skipped and unknown IDs both used to exit 1 on a bad report, but an unknown ID did so for the wrong
    /// reason ("No mutation"). The error document must name the report failure, not a missing mutation.
    @Test("An unknown ID with an invalid explicit --report reports the report failure, not 'No mutation'")
    func unknownIDReportsTheReportFailure() async throws {
        let dir = TestTemp.root.appendingPathComponent("inspect-unknown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = try makeFixture()
        let planURL = dir.appendingPathComponent("plan.json")
        try MutationPlan.encoder().encode(fixture.plan).write(to: planURL)
        let malformed = dir.appendingPathComponent("malformed.json")
        try Data("{not json".utf8).write(to: malformed)
        let foreign = dir.appendingPathComponent("foreign.json")
        try fixture.report(planID: "another-plan").encoded().write(to: foreign)
        let cases = [
            (dir.appendingPathComponent("missing.json"), "reportUnreadable"),
            (malformed, "reportMalformed"),
            (foreign, "reportPlanMismatch")
        ]
        for (report, code) in cases {
            var command = try InspectCommand.parse([
                "mut_unknown000000ff", "--plan", planURL.path, "--report", report.path, "--project-root", dir.path, "--json"
            ])
            let output = try await capturedStdout {
                await #expect(throws: ExitCode.self) { try await command.run() }
            }
            #expect(output.contains("\"\(code)\""), "\(report.lastPathComponent): \(output)")
            #expect(!output.contains("No mutation"), "\(report.lastPathComponent): \(output)")
        }
        // Control: with a valid report the unknown ID is still the plain "No mutation" error.
        let valid = dir.appendingPathComponent("valid.json")
        try makeReport(plan: fixture.plan, results: []).encoded().write(to: valid)
        var command = try InspectCommand.parse([
            "mut_unknown000000ff", "--plan", planURL.path, "--report", valid.path, "--project-root", dir.path, "--json"
        ])
        let output = try await capturedStdout {
            await #expect(throws: ExitCode.self) { try await command.run() }
        }
        #expect(output.contains("No mutation"), "\(output)")
    }

    /// An explicit `--report` is validated whatever the mutant's planning state: a skipped or
    /// unknown ID must not let a missing, malformed or foreign report pass silently.
    @Test("An invalid explicit --report is an error for planned, skipped and unknown mutation IDs")
    func explicitReportIsValidatedForEveryPlanningState() async throws {
        let dir = TestTemp.root.appendingPathComponent("inspect-explicit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = try makeFixture()
        let skipped = SkippedMutation(id: MutationID(rawValue: "mut_skipped0000000a"), file: "Sources/C.swift", reason: .budgetExceeded)
        let plan = makePlan(mutations: [fixture.point], skipped: [skipped])
        let planURL = dir.appendingPathComponent("plan.json")
        try MutationPlan.encoder().encode(plan).write(to: planURL)
        let malformed = dir.appendingPathComponent("malformed.json")
        try Data("{not json".utf8).write(to: malformed)
        let foreign = dir.appendingPathComponent("foreign.json")
        try fixture.report(planID: "another-plan").encoded().write(to: foreign)
        // A valid report bound to the plan is accepted for a skipped ID (positive control).
        let valid = dir.appendingPathComponent("valid.json")
        try makeReport(plan: plan, results: []).encoded().write(to: valid)
        var accepted = try InspectCommand.parse([
            skipped.id.rawValue, "--plan", planURL.path, "--report", valid.path, "--project-root", dir.path, "--json"
        ])
        try await accepted.run()
        let ids = [fixture.point.id.rawValue, skipped.id.rawValue, "mut_unknown000000ff"]
        for id in ids {
            for report in [dir.appendingPathComponent("missing.json"), malformed, foreign] {
                var command = try InspectCommand.parse([id, "--plan", planURL.path, "--report", report.path, "--project-root", dir.path])
                command.json = true
                await #expect(throws: ExitCode.self, "\(id) with \(report.lastPathComponent)") { try await command.run() }
            }
        }
    }
}
