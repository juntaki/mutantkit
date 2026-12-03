@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import MutationModel
import Testing

/// `xcodebuild -showBuildSettings` (target resolution) was held to a fixed 120s: on a host at
/// load 28 on 3 cores it was killed, the failure message was empty, and the whole run
/// degraded to isolated mode ("no mutation embeddable"). It now runs under the shared
/// load-scaled budget, and a timeout is always named in the diagnosis.
@Suite("showBuildSettings budget scales with host load and a timeout is named")
struct ShowBuildSettingsLoadScaledBudgetTests {
    private func makeProject() throws -> URL {
        let root = TestTemp.root.appendingPathComponent("sbs-\(UUID().uuidString)")
        let xcodeproj = root.appendingPathComponent("App.xcodeproj")
        try FileManager.default.createDirectory(at: xcodeproj, withIntermediateDirectories: true)
        let pbxproj = """
        // !$*UTF8*$!
        {
            archiveVersion = 1; classes = {}; objectVersion = 77;
            objects = {
                PROJ = { isa = PBXProject; mainGroup = MAIN; targets = (APP); };
                MAIN = { isa = PBXGroup; children = (); sourceTree = "<group>"; };
                APP = { isa = PBXNativeTarget; name = App; buildPhases = (); dependencies = (); };
            };
            rootObject = PROJ;
        }
        """
        try Data(pbxproj.utf8).write(to: xcodeproj.appendingPathComponent("project.pbxproj"))
        return xcodeproj
    }

    private func timedOut(after seconds: Double) -> ProcessResult {
        ProcessResult(
            exitCode: 143, standardOutput: Data(), standardError: Data(),
            durationSeconds: seconds, timedOut: true, terminatingSignal: 15, outputComplete: true
        )
    }

    private func tool(runner: @escaping ProcessRunner, load: (Double, Int)) -> ScaledReadOnlyTool {
        ScaledReadOnlyTool(
            name: "xcodebuild -showBuildSettings", baseSeconds: 120, runner: runner,
            loadSampler: { load }, observationLogPath: nil
        )
    }

    @Test("The per-target query is held to the load-scaled budget, not a fixed 120s")
    func budgetScalesWithLoad() async throws {
        let xcodeproj = try makeProject()
        let seen = BudgetBox()
        let runner: ProcessRunner = { _, _, _, timeout in
            seen.set(timeout)
            return self.timedOut(after: timeout)
        }
        await #expect(throws: XcodeTargetResolver.ResolutionError.self) {
            _ = try await XcodeTargetResolver.resolveMembership(
                xcodeprojURL: xcodeproj, relativeTo: xcodeproj.deletingLastPathComponent(), scheme: nil,
                extraSchemeDirectories: [], tool: self.tool(runner: runner, load: (28, 3))
            )
        }
        #expect(seen.value == 480)
    }

    @Test("A timed-out query is diagnosed with its duration and budget, never an empty message")
    func timeoutIsNamed() async throws {
        let xcodeproj = try makeProject()
        let runner: ProcessRunner = { _, _, _, timeout in self.timedOut(after: timeout + 0.2) }
        do {
            _ = try await XcodeTargetResolver.resolveMembership(
                xcodeprojURL: xcodeproj, relativeTo: xcodeproj.deletingLastPathComponent(), scheme: nil,
                extraSchemeDirectories: [], tool: tool(runner: runner, load: (0.5, 4))
            )
            Issue.record("expected a resolution failure")
        } catch let error as XcodeTargetResolver.ResolutionError {
            #expect("\(error)".contains("target App"))
            #expect(error.description.hasSuffix("timed out after 120s at its 120s budget"))
        }
    }

    @Test("The production tool is the load-scaled one, named and based on the caller's budget")
    func productionToolIsScaled() {
        let production = XcodeTargetResolver.showBuildSettingsTool(baseSeconds: 600)
        #expect(production.name == "xcodebuild -showBuildSettings")
        #expect(production.baseSeconds == 600)
    }

    @Test("failureDiagnosis is never empty")
    func diagnosisNeverEmpty() {
        let blank = ProcessResult(
            exitCode: 65, standardOutput: Data(), standardError: Data(),
            durationSeconds: 1, timedOut: false, terminatingSignal: nil, outputComplete: true
        )
        #expect(blank.failureDiagnosis() == "exited with status 65 with no stderr")
        #expect(timedOut(after: 130).failureDiagnosis() == "timed out after 130s")
        #expect(timedOut(after: 130).failureDiagnosis(budgetSeconds: 480) == "timed out after 130s at its 480s budget")
    }
}

private final class BudgetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?
    var value: Double? { lock.withLock { stored } }
    func set(_ newValue: Double) { lock.withLock { stored = newValue } }
}
