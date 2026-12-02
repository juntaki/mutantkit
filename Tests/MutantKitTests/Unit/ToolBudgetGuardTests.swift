import Foundation
@testable import MutationModel
import Testing

/// Tool timeouts, grace periods and delays are named in one place per purpose
/// (`ToolBudgets`, `BenchmarkBudgets`). A bare number next to such a name
/// elsewhere in `Sources/` is the drift this guard exists to stop.
@Suite("ToolBudgetGuard")
struct ToolBudgetGuardTests {
    /// Not tool budgets: measured cost-model estimates and a validation cap.
    private static let notBudgets: Set<String> = [
        "Sources/BenchmarkRunner/BenchmarkCostEstimate.swift",
        "Sources/MutationModel/ConfigurationValidation.swift"
    ]

    private static let constantsFiles: Set<String> = [
        "Sources/MutationModel/ToolBudgets.swift",
        "Sources/BenchmarkRunner/BenchmarkBudgets.swift"
    ]

    /// `timeoutSeconds: 30`, `timeoutSeconds: Double = 120`, `graceSeconds = 5`,
    /// `baseSeconds: 120`, `delay: 2`, `.now() + 5`, `addingTimeInterval(5)`,
    /// `usleep(50000)`, `Task.sleep(nanoseconds: 500_000_000)`, `.seconds(2)`.
    private static let namePattern =
        #"(?i)(seconds|milliseconds|microseconds|nanoseconds|grace|interval|delay|deadline|allowance|idle|tolerance)\b"#

    private static let patterns: [String] = [
        namePattern + #"\s*(:\s*[A-Za-z0-9]+\??\s*)?([:=]|\?\?|>=|<=)\s*([1-9]|0\.)"#,
        #"\.(milli|micro|nano)?seconds\(\s*[0-9]"#,
        #"forTimeInterval:\s*[0-9]"#,
        #"\.now\(\)\s*\+\s*[0-9]"#,
        #"addingTimeInterval\(\s*[0-9]"#,
        #"usleep\(\s*[0-9]"#,
        #"nanoseconds:\s*[0-9]"#
    ]

    @Test("Sources/ has no bare timeout, grace or sleep literal outside the constants files")
    func noBareBudgetLiterals() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        let regexes = try Self.patterns.map { try NSRegularExpression(pattern: $0) }
        var offenders: [String] = []
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let relative = String(url.resolvingSymlinksInPath().path.dropFirst(root.resolvingSymlinksInPath().path.count + 1))
            if Self.constantsFiles.contains(relative) || Self.notBudgets.contains(relative) { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = String(line).trimmingCharacters(in: .whitespaces)
                // Comments and string-literal content (help and template text) are not code.
                if code.hasPrefix("//") || code.hasPrefix("\"") { continue }
                let range = NSRange(code.startIndex..., in: code)
                if regexes.contains(where: { $0.firstMatch(in: code, range: range) != nil }) {
                    offenders.append("\(relative):\(index + 1): \(code)")
                }
            }
        }
        #expect(scanned > 100, "the scan must actually see the source tree (saw \(scanned) files)")
        #expect(offenders.isEmpty, "bare budget literals; name them in ToolBudgets: \(offenders)")
    }

    @Test("Named budgets keep the values the call sites used before")
    func valuesUnchanged() {
        #expect(ToolBudgets.readOnlyToolSeconds == 120)
        #expect(ToolBudgets.quickProbeSeconds == 30)
        #expect(ToolBudgets.boundedToolSeconds == 60)
        #expect(ToolBudgets.coverageExportSeconds == 300)
        #expect(ToolBudgets.terminationGraceSeconds == 5)
        #expect(ToolBudgets.outputDrainGraceSeconds == 5)
        #expect(ToolBudgets.postKillVerificationSeconds == 5)
        #expect(ToolBudgets.pipeDrainWaitSeconds == 2)
        #expect(ToolBudgets.stallCheckIntervalSeconds == 0.5)
        #expect(ToolBudgets.descendantPollBaselineMicroseconds == 1000)
        #expect(ToolBudgets.descendantPollMaximumMicroseconds == 50000)
        #expect(ToolBudgets.postKillSliceSeconds == 0.05)
        #expect(ToolBudgets.baselineTimeoutSeconds == 600)
        #expect(ToolBudgets.mutantTimeoutMinimumSeconds == 30)
        #expect(ToolBudgets.mutantTimeoutMaximumSeconds == 300)
        #expect(ToolBudgets.mutantTimeoutOverheadAllowanceSeconds == 60)
        #expect(ToolBudgets.nativeTimeoutAllowanceFloorSeconds == 60)
        #expect(ToolBudgets.simulatorBootSeconds == 90)
        #expect(ToolBudgets.simulatorBootRetryDelaySeconds == 5)
        #expect(ToolBudgets.simulatorRestoreRetryDelaySeconds == 2)
        #expect(ToolBudgets.unboundCloneRecordGraceSeconds == 600)
        #expect(ToolBudgets.simctlProbeSeconds == 5)
        #expect(ToolBudgets.progressHeartbeatSeconds == 60)
        #expect(ToolBudgets.orphanLockGraceSeconds == 600)
        #expect(ToolBudgets.legacyDirectoryIdleSeconds == 86400)
        #expect(ToolBudgets.nativeTimeoutDurationToleranceSeconds == 1)
        #expect(ToolBudgets.isolationLockRetryMicroseconds == 50000)
        #expect(ToolBudgets.processTableRetryMicroseconds == 1000)
        #expect(ToolBudgets.postKillSampleMicroseconds == 10000)
        #expect(ToolBudgets.emptySchemeRetryNanoseconds == 500_000_000)
    }
}
