import ArgumentParser
@testable import CLI
import Foundation
import MutationModel
import Testing

/// A verdict command must never report success having checked nothing: a gate
/// with no thresholds refuses, and an empty scope is said out loud.
@Suite("VacuousPass")
struct VacuousPassTests {
    private func makeScratchDirectory() throws -> URL {
        let url = TestTemp.root.appendingPathComponent("VacuousPassTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeReport(in dir: URL, outcomes: [MutationOutcome]) throws -> URL {
        let points = try outcomes.indices.map { try makeAnchoredPoint(file: "Sources/F\($0).swift") }
        let results = zip(points, outcomes).map { makeResult(point: $0, outcome: $1) }
        let path = dir.appendingPathComponent("report.json")
        try makeReport(plan: makePlan(mutations: points), results: results).encoded().write(to: path, options: .atomic)
        return path
    }

    @Test("gate with no threshold anywhere fails as an operational error, not a threshold failure")
    func noThresholdsFails() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = try writeReport(in: dir, outcomes: [.killedByAssertion, .survived])
        let command = try GateCommand.parse(["--report", report.path, "--project-root", dir.path])
        #expect(throws: ExitCode(MutantKitExit.operationalError)) { try command.run() }
        #expect(MutantKitExit.operationalError != MutantKitExit.qualityGateFailure)
    }

    @Test("gate --json with no threshold emits the noThresholdsConfigured envelope naming the flags and keys")
    func noThresholdsJSON() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = try writeReport(in: dir, outcomes: [.killedByAssertion, .survived])
        let (exitCode, output) = try Acceptance.run(
            ["gate", "--report", report.path, "--json", "--project-root", dir.path], in: dir
        )
        #expect(exitCode == MutantKitExit.operationalError)
        let json = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], "not JSON: \(output)")
        let error = try #require(json["error"] as? [String: Any])
        #expect(error["code"] as? String == "noThresholdsConfigured")
        let message = try #require(error["message"] as? String)
        #expect(message.contains("--minimum-tested") && message.contains("testedScore.minimum"))
    }

    @Test("every single threshold, by flag, is enough to run the gate")
    func anySingleThresholdSuffices() throws {
        for flags in [["--minimum-tested", "10"], ["--minimum-effective", "10"], ["--maximum-survivors", "9"],
                      ["--regression-maximum-drop", "50"], ["--new-survivors-maximum", "9"]] {
            let dir = try makeScratchDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let report = try writeReport(in: dir, outcomes: [.killedByAssertion, .killedByAssertion])
            let command = try GateCommand.parse(["--report", report.path, "--project-root", dir.path] + flags)
            if flags[0] == "--regression-maximum-drop" || flags[0] == "--new-survivors-maximum" {
                // Evaluated, and failing closed on the missing baseline (4), never refused as "no threshold" (1).
                #expect(throws: ExitCode(MutantKitExit.qualityGateFailure), "\(flags)") { try command.run() }
            } else {
                try command.run()
            }
        }
    }

    @Test("a threshold from mutantkit.yml alone is enough")
    func configThresholdSuffices() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = try writeReport(in: dir, outcomes: [.killedByAssertion, .killedByAssertion])
        try "version: 1\nqualityGate:\n  effectiveScore:\n    minimum: 10\n".write(
            to: dir.appendingPathComponent("mutantkit.yml"), atomically: true, encoding: .utf8
        )
        let command = try GateCommand.parse(["--report", report.path, "--project-root", dir.path])
        try command.run()
    }

    @Test("requireThresholds accepts each field alone and rejects the empty policy")
    func requireThresholdsUnit() throws {
        #expect(throws: VacuousPass.noThresholds) { try VacuousPass.requireThresholds(QualityGateThresholds()) }
        for thresholds in [
            QualityGateThresholds(minimumTested: 0), QualityGateThresholds(minimumEffective: 0),
            QualityGateThresholds(maximumSurvivors: 0), QualityGateThresholds(regressionMaximumDrop: 0),
            QualityGateThresholds(newSurvivorsMaximum: 0)
        ] {
            try VacuousPass.requireThresholds(thresholds)
        }
    }

    @Test("gate on a report with no results still passes but says it checked nothing")
    func emptyScopeIsSaidOutLoud() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = try writeReport(in: dir, outcomes: [])
        let (exitCode, output) = try Acceptance.run(
            ["gate", "--report", report.path, "--maximum-survivors", "0", "--project-root", dir.path], in: dir
        )
        #expect(exitCode == 0, "an empty scope must not change the verdict: \(output)")
        #expect(output.contains("checked nothing"), "expected the empty-scope warning in: \(output)")
    }

    @Test("warnIfEmpty reports only an empty scope")
    func warnIfEmptyUnit() {
        #expect(VacuousPass.warnIfEmpty(count: 0, subject: "The report"))
        #expect(!VacuousPass.warnIfEmpty(count: 1, subject: "The report"))
    }

    /// Structural: a command that can throw a verdict exit must go through
    /// `VacuousPass`, or be listed here with the reason it cannot pass vacuously.
    @Test("every verdict-exit command uses VacuousPass or is exempt with a reason")
    func everyVerdictCommandIsCovered() throws {
        let exempt: [String: String] = [
            "RunCommand.swift": "measures and writes the report; an empty plan is judged by the gate and trust over that report",
            "VerifyRunCommand.swift": "ReportReverification.resultCountCheck already fails a report with no results",
            "TrustCommand.swift": "a report with no results fails re-verification, so it is never called trustworthy",
            "ReproduceCommand+Execution.swift": "runs exactly one named mutant; there is no scope that can be empty",
            "MergeCommand.swift": "prints the merged score report and asserts no quality verdict beyond integrity of the merge"
        ]
        let verdicts = ["integrityFailure", "qualityGateFailure", "notFullyVerified", "survivorsFound"]
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let commands = root.appendingPathComponent("Sources/CLI/Commands")
        let files = try FileManager.default.contentsOfDirectory(at: commands, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        var uncovered: [String] = []
        var verdictFiles = 0
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard verdicts.contains(where: { text.contains("MutantKitExit.\($0)") }) else { continue }
            verdictFiles += 1
            let name = file.lastPathComponent
            let code = text.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            if code.contains(where: { $0.contains("VacuousPass.") }) || exempt[name] != nil { continue }
            uncovered.append(name)
        }
        #expect(verdictFiles >= 6, "the scan must see the verdict commands (saw \(verdictFiles))")
        #expect(uncovered.isEmpty, "verdict commands that never consult VacuousPass: \(uncovered)")
        for name in exempt.keys {
            #expect(files.contains { $0.lastPathComponent == name }, "stale exemption: \(name)")
        }
    }
}
