import ArgumentParser
@testable import CLI
import Foundation
import MutationModel
import Reporting
import Testing

@Suite("Option rules: size and effect")
struct OptionRulesTests {
    @Test("A value below its minimum names the flag, the bound and the value")
    func belowMinimum() {
        #expect(OptionRules.integer("--workers", 0, atLeast: 1)?.description == "--workers must be at least 1 (got 0).")
    }

    @Test("A value above its maximum names the flag, the bound, where it comes from and the value")
    func aboveMaximum() {
        let violation = OptionRules.integer("--count", 99, atLeast: 1, atMost: 6, maximumReason: "the number of mutants in the plan")
        #expect(violation?.description == "--count must be at most 6, the number of mutants in the plan (got 99).")
    }

    @Test("A value inside its bounds passes")
    func insideBounds() {
        #expect(OptionRules.integer("--count", 6, atLeast: 1, atMost: 6) == nil)
    }

    @Test("An option with no effect is reported only when given and ignored")
    func ignoredOption() {
        func check(given: Bool, ignored: Bool) -> OptionRuleViolation? {
            OptionRules.ignored("--x", wasGiven: given, noEffectBecause: ignored, reason: "here", remedy: "Drop it.")
        }
        #expect(check(given: true, ignored: true)?.description == "--x has no effect here. Drop it.")
        #expect(check(given: true, ignored: false) == nil)
        #expect(check(given: false, ignored: true) == nil)
    }

    @Test("enforce fails as bad input only when there is a violation")
    func enforceExits() throws {
        try OptionRules.enforce(nil, nil)
        #expect(throws: ExitCode.self) { try OptionRules.enforce(nil, OptionRuleViolation(description: "--x bad.")) }
    }

    // run --output (the shard -> merge flow)

    @Test("--output alone adds the JSON report to a configuration that lacks it")
    func outputHonouredWhenConfigOmitsJSON() throws {
        let reports = try RunCommand.resolvedFinalReports(configured: [.console], report: [], alsoReport: [], output: "r.json")
        #expect(reports.contains(.json))
        #expect(reports.contains(.console))
    }

    @Test("--output with an explicit --report that omits json is a contradiction")
    func outputConflictsWithExplicitReport() {
        #expect(RunCommand.outputConflict(output: "r.json", report: ["console"]) != nil)
        #expect(RunCommand.outputConflict(output: "r.json", report: ["console", "json"]) == nil)
        #expect(RunCommand.outputConflict(output: "r.json", report: []) == nil)
        #expect(RunCommand.outputConflict(output: nil, report: ["console"]) == nil)
        #expect(RunCommand.outputConflict(output: "r.json", report: ["console"], alsoReport: ["json"]) == nil)
    }

    @Test("Without --output the reports are unchanged")
    func noOutputNoChange() throws {
        #expect(try RunCommand.resolvedFinalReports(configured: [.console], report: [], alsoReport: [], output: nil) == [.console])
    }

    // Structural guard: bounds are stated through OptionRules, never as one-off messages.

    @Test("No command states a flag bound with its own message")
    func noAdHocBoundMessages() throws {
        let cli = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CLI")
        let files = try #require(FileManager.default.enumerator(at: cli, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" && url.lastPathComponent != "OptionRules.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("\"--") && line.contains("must be at") {
                offenders.append("\(url.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(offenders.isEmpty, "use OptionRules.integer: \(offenders)")
    }
}
