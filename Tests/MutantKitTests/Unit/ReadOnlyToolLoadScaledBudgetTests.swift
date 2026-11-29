@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// `xcodebuild -list` and `xcresulttool` were held to a fixed 120s and
/// failed baselines on slow hosted runners. Their budget now grows with host
/// load (bounded), the scaled budget and its load are logged, and a tool that
/// still outlives the scaled budget stays a failure.
@Suite("Read-only tool budgets scale with host load")
struct ReadOnlyToolLoadScaledBudgetTests {
    private func temporaryPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("readonly-tool-\(UUID().uuidString).jsonl").path
    }

    private func rows(at path: String) throws -> [[String: Any]] {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return try text.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private func slowToolTimeout(after seconds: Double) -> ProcessResult {
        ProcessResult(
            exitCode: 143, standardOutput: Data(), standardError: Data(),
            durationSeconds: seconds, timedOut: true, terminatingSignal: 15, outputComplete: false
        )
    }

    @Test("Budget is the base when idle, scales with load per core, and is capped")
    func formula() {
        #expect(LoadScaledBudget(base: 120, load1: 0.5, cores: 4).seconds == 120)
        #expect(LoadScaledBudget(base: 120, load1: 8, cores: 4).seconds == 240)
        #expect(LoadScaledBudget(base: 120, load1: 400, cores: 4).seconds == 480)
        #expect(LoadScaledBudget(base: 120, load1: .nan, cores: 4).seconds == 120)
        #expect(LoadScaledBudget(base: 120, load1: 8, cores: 0).seconds == 120)
    }

    @Test("xcodebuild -list runs under the load-scaled budget and logs budget, base and load")
    func schemeListingScaledAndLogged() async throws {
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let seen = BudgetBox()
        let runner: ProcessRunner = { _, _, _, timeout in
            seen.set(timeout)
            return ProcessResult(
                exitCode: 0, standardOutput: Data("{\"project\":{\"name\":\"Demo\",\"schemes\":[\"Demo\"]}}".utf8),
                standardError: Data(), durationSeconds: 130, timedOut: false,
                terminatingSignal: nil, outputComplete: true
            )
        }
        let resolver = XcodeSchemeResolver(
            configuredScheme: nil,
            shape: XcodeInvocationShape(
                kind: .xcodeProject, container: nil, projectRoot: FileManager.default.temporaryDirectory,
                configuredDerivedDataPath: nil
            ),
            processRunner: runner, loadSampler: { (8, 2) }
        )
        let schemes = await resolver.discover(in: FileManager.default.temporaryDirectory, logPath: path)

        #expect(schemes == ["Demo"])
        #expect(seen.value == 480)
        let row = try #require(rows(at: path).first)
        #expect(row["budgetSeconds"] as? Double == 480)
        #expect(row["baseBudgetSeconds"] as? Double == 120)
        #expect(row["load1"] as? Double == 8)
        #expect(row["durationSeconds"] as? Double == 130)
    }

    @Test("A listing that hangs past the scaled budget still fails closed, quoting that budget")
    func schemeListingHangStillFailsClosed() async throws {
        let runner: ProcessRunner = { _, _, _, timeout in self.slowToolTimeout(after: timeout + 0.1) }
        let resolver = XcodeSchemeResolver(
            configuredScheme: nil,
            shape: XcodeInvocationShape(
                kind: .xcodeProject, container: nil, projectRoot: FileManager.default.temporaryDirectory,
                configuredDerivedDataPath: nil
            ),
            processRunner: runner, loadSampler: { (8, 2) }
        )
        let discovery = await resolver.discoverWithDiagnostics(
            in: FileManager.default.temporaryDirectory, logPath: nil
        )
        #expect(discovery.schemes.isEmpty)
        #expect(!discovery.answered)
        #expect(discovery.budgetSeconds == 480)
        do {
            _ = try await resolver.uniqueScheme(in: FileManager.default.temporaryDirectory, logPath: nil)
            Issue.record("expected the hung listing to throw")
        } catch let DestinationResolutionError.schemeProbeTimedOut(_, seconds) {
            #expect(seconds == 480)
        }
    }

    @Test("xcresulttool is scaled and logged; a hang past the scaled budget is an infrastructure failure")
    func xcresultScaledAndFailsClosed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xcr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let seen = BudgetBox()
        let adapter = XCResultAdapter(
            timeoutSeconds: 120,
            runner: { _, _, _, timeout in
                seen.set(timeout)
                return self.slowToolTimeout(after: timeout + 0.1)
            },
            loadSampler: { (12, 3) }, observationLogPath: path
        )
        let outcome = await adapter.classify(resultBundle: dir, workingDirectory: dir)

        #expect(outcome.status == .infrastructureFailure)
        #expect(seen.value == 480)
        let row = try #require(rows(at: path).first)
        #expect(row["tool"] as? String == "xcresulttool")
        #expect(row["budgetSeconds"] as? Double == 480)
        #expect(row["timedOut"] as? Bool == true)
        #expect(row["outcome"] as? String == "did-not-succeed")
    }

    @Test("Test-inventory xcresulttool read is scaled, logged, and a hang stays unproven")
    func inventoryScaledAndFailsClosed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xcri-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let seen = BudgetBox()
        let tool = ScaledReadOnlyTool(
            name: "xcresulttool", baseSeconds: 120,
            runner: { _, _, _, timeout in
                seen.set(timeout)
                return self.slowToolTimeout(after: timeout + 0.1)
            },
            loadSampler: { (12, 3) }, observationLogPath: path
        )
        let inventory = await XcodeBuildAdapter.enumerateTestIdentifiers(inBundle: dir, tool: tool)

        #expect(inventory.tests == nil)
        #expect(seen.value == 480)
        #expect(try #require(rows(at: path).first)["budgetSeconds"] as? Double == 480)
    }

    @Test("Batch xcresulttool reads are scaled, logged and fail closed too")
    func xcresultBatchScaledAndFailsClosed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xcrb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let seen = BudgetBox()
        let adapter = XCResultAdapter(
            timeoutSeconds: 120,
            runner: { _, _, _, timeout in
                seen.set(timeout)
                return self.slowToolTimeout(after: timeout + 0.1)
            },
            loadSampler: { (12, 3) }, observationLogPath: path
        )
        let outcomes = await adapter.classifyBatch(
            resultBundle: dir, workingDirectory: dir, configurationTestIdentifiers: ["cfg": ["T/test"]]
        )

        #expect(outcomes["cfg"]?.status == .infrastructureFailure)
        #expect(seen.value == 480)
        let row = try #require(rows(at: path).first)
        #expect(row["tool"] as? String == "xcresulttool")
        #expect(row["budgetSeconds"] as? Double == 480)
    }
}

private final class BudgetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?
    var value: Double? { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ new: Double) { lock.lock(); stored = new; lock.unlock() }
}
