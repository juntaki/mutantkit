import Foundation
import MutationExecution
import MutationModel
import MutationPlanner
import SwiftFrontend
import SwiftPMToolchain
import Testing

/// A timeout under a narrowed limit (`TimeoutController.mutantLimitSeconds(selectedTests:)`) is evidence of a
/// hang only if the same selection, unmutated, finishes with the rule's headroom under that limit. A suite whose
/// setup no test is charged with exceeds a narrowed limit even without a mutation, and a test long on its own leaves
/// a slowed survivor no headroom; a confirmation under the same limit would then confirm a timeout that is not the
/// mutant's.
@Suite("Narrowed limit guard")
struct NarrowedLimitGuardTests {
    private let root = TestTemp.root.appendingPathComponent("narrowed-guard-project-\(UUID().uuidString)")
    private let scratchRoot = TestTemp.root.appendingPathComponent("narrowed-guard-scratch-\(UUID().uuidString)")
    private let toolchain = ToolchainFingerprint(
        toolVersion: "0.1.0", toolCommitSHA: nil, swiftVersion: "6.3.3", swiftSyntaxVersion: "603.0.2", xcodeVersion: nil
    )
    private let test = TestIdentifier(target: "FakeTests", qualifiedName: "SomeClass/testSomething")

    fileprivate enum Fixture {
        /// Every run under 122 s times out, mutated or not (about 120 s of setup nothing is charged with).
        case setupHeavy
        /// Only the mutant hangs, at any limit.
        case hangingMutant
        /// The run is cancelled (SIGINT) while the mutant's run is in flight, which reports a timeout.
        case cancelledMutant
        /// The baseline ran its tests concurrently (`XUnitParser`), and the selected test is the one that is long on
        /// its own: its share of the run (0.1 of 1 s) underestimates it, and any run of it under 120.6 s times out,
        /// mutated or not. The mutant does not change its outcome.
        case longTestInConcurrentSuite
        /// The same concurrent baseline under a rule with no flat allowance, so the narrowed limit is 3 * 0.1 = 0.3 s.
        /// The selected test takes 0.2 s alone: the unmutated control passes under the narrowed limit, but with less
        /// than the rule's headroom (3 * 0.2 = 0.6 s). The mutant slows it to 0.32 s: a survivor that times out under
        /// 0.3 s and would be confirmed there.
        case slowedTestUnderShareLimit
    }

    fileprivate func run(_ fixture: Fixture, onAdapter: (FixtureAdapter) -> Void = { _ in }) async throws -> (RunReport, FixtureAdapter) {
        let url = root.appendingPathComponent("Sources/A.swift")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("struct A { var enabled = true }".utf8).write(to: url)
        // A 120 s allowance, so the whole-suite limit (about 123 s) is above the fixture's setup and the narrowed one (120.3 s) below it.
        let noAllowance = fixture == .slowedTestUnderShareLimit
        let configuration = Configuration(
            execution: ExecutionSettings(retestKilledMutants: true, confirmTimedOutMutants: true, selectCoveringTests: true),
            timeouts: TimeoutSettings(mutant: MutantTimeoutSettings(
                strategy: .adaptive, multiplier: 3, minimumSeconds: noAllowance ? 0.1 : 30, maximumSeconds: 300,
                overheadAllowanceSeconds: noAllowance ? 0 : 120
            ))
        )
        let plan = try await MutationPlanner().makePlan(
            configuration: configuration, projectRoot: root, toolchain: toolchain, diffScope: nil
        )
        let point = try #require(plan.mutations.first)
        let coverage = PerTestCoverageMap(coveringTests: [point.file: [point.line: [test]]], source: "test")
        let adapter = FixtureAdapter(fixture: fixture, perTestCoverage: coverage, test: test)
        onAdapter(adapter)
        let runner = MutationRunner(
            plan: plan, configuration: configuration, projectRoot: root, build: StubBuild(), test: adapter,
            workspaces: try WorkspaceManager(projectRoot: root, scratchRoot: scratchRoot)
        )
        return (try await runner.run(), adapter)
    }

    @Test("Setup no test is charged with: the narrowed limit is retired and the mutant runs under the whole-suite limit")
    func setupHeavySuiteIsNotAHang() async throws {
        let (report, adapter) = try await run(.setupHeavy)
        let limits = await adapter.limits
        #expect(limits.contains { $0 > 122 }, "the mutant ran again under the whole-suite limit: \(limits)")
        #expect(report.results.first?.outcome == .survived, "a suite that is slow to start is not a hang: \(report.results.first?.outcome as Any)")
    }

    @Test("A cancelled run does not start an unmutated control run")
    func cancellationStartsNoControl() async throws {
        nonisolated(unsafe) var captured: FixtureAdapter?
        _ = try? await run(.cancelledMutant) { captured = $0 }
        let hashes = await captured?.hashes ?? []
        #expect(hashes.contains("mutant-hash"))
        #expect(!hashes.contains("baseline-hash"), "no control or rerun after cancellation: \(hashes)")
    }

    @Test("A mutant that hangs where the unmutated selection finishes keeps its timeout under the narrowed limit")
    func hangingMutantStaysATimeout() async throws {
        let (report, adapter) = try await run(.hangingMutant)
        let limits = await adapter.limits
        #expect(limits.allSatisfy { $0 < 122 }, "no rerun under the whole-suite limit: \(limits)")
        #expect(report.results.first?.outcome == .verifiedTimeout)
    }

    @Test("A test whose share of a concurrent baseline underestimates it: the guard retires the limit, the verdict stands")
    func underestimatedLongTestKeepsItsVerdict() async throws {
        let (report, adapter) = try await run(.longTestInConcurrentSuite)
        let limits = await adapter.limits
        #expect(limits.contains { abs($0 - 120.3) < 0.01 }, "the mutant first ran under the narrowed limit: \(limits)")
        #expect(limits.contains { $0 > 122 }, "and again under the whole-suite limit once the control failed it: \(limits)")
        #expect(await adapter.hashes.contains("baseline-hash"), "the unmutated control ran")
        #expect(report.results.first?.outcome == .survived, "\(report.results.first?.outcome as Any)")
    }

    /// The case a control that merely passes lets through: the selection takes between a third of the narrowed
    /// limit and all of it, so a mutant (or a loaded host) that slows it a little times out under the narrowed limit
    /// in both the primary and the confirmation. The control's measured time retires the limit to 3 * 0.2 = 0.6 s.
    @Test("A control that passes without the rule's headroom retires the limit to the measured one: a slowed survivor stays a survivor")
    func controlWithoutHeadroomRetiresToTheMeasuredLimit() async throws {
        let (report, adapter) = try await run(.slowedTestUnderShareLimit)
        let limits = await adapter.limits
        #expect(limits.contains { abs($0 - 0.3) < 0.001 }, "the mutant first ran under the narrowed limit: \(limits)")
        #expect(limits.contains { abs($0 - 0.6) < 0.001 }, "and again under the limit measured from the control: \(limits)")
        #expect(await adapter.hashes.contains("baseline-hash"), "the unmutated control ran")
        #expect(report.results.first?.outcome == .survived, "\(report.results.first?.outcome as Any)")
    }
}

private struct StubBuild: BuildAdapter {
    func diagnose() async throws -> BuildDiagnosis { BuildDiagnosis(items: []) }

    func buildBaseline(in workspace: URL) async throws -> BuildArtifact { artifact("baseline-hash", workspace) }

    func buildMutant(_ mutation: AppliedMutation, in workspace: URL) async throws -> BuildArtifact { artifact("mutant-hash", workspace) }

    private func artifact(_ hash: String, _ workspace: URL) -> BuildArtifact {
        BuildArtifact(
            productsDirectory: workspace, productHash: hash, xctestrunPath: nil,
            command: CommandRecord(executable: "swift", arguments: ["build"], workingDirectory: workspace.path)
        )
    }
}

private actor FixtureAdapter: TestSelecting {
    private let fixture: NarrowedLimitGuardTests.Fixture
    private let perTestCoverage: PerTestCoverageMap
    private let test: TestIdentifier
    private(set) var limits: [Double] = []
    private(set) var hashes: [String] = []

    init(fixture: NarrowedLimitGuardTests.Fixture, perTestCoverage: PerTestCoverageMap, test: TestIdentifier) {
        self.fixture = fixture
        self.perTestCoverage = perTestCoverage
        self.test = test
    }

    func runBaseline(_ artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double) async throws -> TestRunResult {
        // About as long as the test itself, so the narrowed limit is below the whole-suite one.
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        var run = Self.result(.passed)
        if fixture == .longTestInConcurrentSuite || fixture == .slowedTestUnderShareLimit {
            // Ten tests that each spanned the whole 1 s run; the selected one is among them.
            let others = (0 ..< 9).map { #"<testcase classname="FakeTests.Other" name="t\#($0)" time="1"/>"# }.joined()
            let xml = #"<testsuites><testsuite name="TestResults" tests="10" time="1">"#
                + #"<testcase classname="FakeTests.SomeClass" name="testSomething" time="1"/>\#(others)</testsuite></testsuites>"#
            run.testDurations = try? XUnitParser.parse(Data(xml.utf8)).get().testDurations
        } else {
            run.testDurations = ["\(test.target).\(test.qualifiedName)": 0.1, "FakeTests.Other/testOther": 0.9]
        }
        return run
    }

    func measurePerTestCoverage(
        artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double, scope: Set<String>?, baselineTestDurations: [String: Double]?
    ) async -> PerTestCoverageMap? { perTestCoverage }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double
    ) async throws -> TestRunResult {
        try await runMutant(point, artifact: artifact, in: workspace, timeoutSeconds: timeoutSeconds, selectedTests: nil)
    }

    func runMutant(
        _ point: MutationPoint, artifact: BuildArtifact, in workspace: URL, timeoutSeconds: Double,
        selectedTests: Set<TestIdentifier>?
    ) async throws -> TestRunResult {
        limits.append(timeoutSeconds)
        hashes.append(artifact.productHash ?? "")
        if fixture == .cancelledMutant, artifact.productHash == "mutant-hash" {
            withUnsafeCurrentTask { $0?.cancel() }
            return Self.result(.timedOut, limit: timeoutSeconds)
        }
        let mutated = artifact.productHash == "mutant-hash"
        // What the run takes, mutated or not; `nil` never finishes.
        let needs: Double? = switch fixture {
        case .setupHeavy: 122
        case .hangingMutant: mutated ? nil : 0.1
        case .cancelledMutant: 0.1
        case .longTestInConcurrentSuite: 120.6
        case .slowedTestUnderShareLimit: mutated ? 0.32 : 0.2
        }
        guard let needs, needs <= timeoutSeconds else { return Self.result(.timedOut, limit: timeoutSeconds) }
        return Self.result(.passed, seconds: needs)
    }

    private static func result(_ status: TestRunStatus, limit: Double? = nil, seconds: Double? = nil) -> TestRunResult {
        TestRunResult(
            status: status, summary: nil,
            command: CommandRecord(
                executable: "swift", arguments: ["test"], workingDirectory: "/t", durationSeconds: seconds ?? limit
            ),
            resultArtifactPath: nil, diagnosis: "scripted \(status.rawValue)",
            timeoutOrigin: status == .timedOut ? .process : nil, timeoutLimitSeconds: status == .timedOut ? limit : nil,
            cleanupVerified: true
        )
    }
}
