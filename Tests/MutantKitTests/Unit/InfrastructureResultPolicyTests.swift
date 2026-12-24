import ArgumentParser
@testable import CLI
import Foundation
import MutationModel
import Reporting
import Testing

/// A run dominated by infrastructure results must not look green: summary, run exit, gate and the
/// schemata-runtime preflight all follow one rule.
@Suite("Infrastructure results: exit and summary contract")
struct InfrastructureResultPolicyTests {
    private func report(infrastructure: Int, killed: Int, skipped: Int = 0) -> RunReport {
        QualityGateTests().report(
            outcomes: Array(repeating: .infrastructureFailure, count: infrastructure)
                + Array(repeating: .killedByAssertion, count: killed)
                + Array(repeating: .skipped, count: skipped)
        )
    }

    @Test("a healthy run has no headline and does not exceed the threshold")
    func healthyRun() {
        let policy = InfrastructureResultPolicy(report: report(infrastructure: 0, killed: 10))
        #expect(policy.headline == nil)
        #expect(!policy.exceedsThreshold)
    }

    @Test("the limit is strict: exactly 10% passes, above it fails; skipped mutants are not attempted")
    func threshold() {
        #expect(!InfrastructureResultPolicy(report: report(infrastructure: 1, killed: 9)).exceedsThreshold)
        #expect(InfrastructureResultPolicy(report: report(infrastructure: 2, killed: 9)).exceedsThreshold)
        #expect(!InfrastructureResultPolicy(report: report(infrastructure: 1, killed: 9, skipped: 50)).exceedsThreshold)
    }

    @Test("a run with no attempted mutants has a share of exactly 0, not NaN")
    func emptyRunShare() {
        let policy = InfrastructureResultPolicy(infrastructure: 0, attempted: 0)
        #expect(policy.share == 0)
        #expect(!policy.exceedsThreshold)
        #expect(policy.headline == nil)
    }

    @Test("run exits infrastructureDominated for a dominated report and 0 for healthy or tolerable ones")
    func runExit() throws {
        try RunCommand.enforceInfrastructurePolicy(report(infrastructure: 0, killed: 10))
        try RunCommand.enforceInfrastructurePolicy(report(infrastructure: 1, killed: 9))
        #expect(throws: ExitCode(MutantKitExit.infrastructureDominated)) {
            try RunCommand.enforceInfrastructurePolicy(report(infrastructure: 95, killed: 5))
        }
    }

    @Test("gate fails a dominated report even with no thresholds, and passes a healthy one")
    func gate() {
        let dominated = QualityGate.evaluate(report: report(infrastructure: 95, killed: 5), thresholds: QualityGateThresholds())
        #expect(!dominated.passed)
        #expect(dominated.violations.contains { $0.kind == .infrastructureResults })
        #expect(QualityGate.evaluate(report: report(infrastructure: 0, killed: 5), thresholds: QualityGateThresholds()).passed)
    }

    @Test("both summaries lead with the infrastructure count, before the score")
    func summariesLeadWithInfrastructure() throws {
        let dominated = report(infrastructure: 95, killed: 5)
        let console = try ConsoleReporter(colorEnabled: false).render(dominated)
        let ci = try CISummaryReporter().render(dominated)
        for output in [console, ci] {
            let infra = try #require(output.range(of: "95 of 100 mutants (95.0%) ended as infrastructure failures"))
            let score = try #require(output.range(of: "Tested Mutation Score"))
            #expect(infra.lowerBound < score.lowerBound)
        }
        let healthy = try ConsoleReporter(colorEnabled: false).render(report(infrastructure: 0, killed: 5))
        #expect(!healthy.contains("Infrastructure:"))
        #expect(!(try CISummaryReporter().render(report(infrastructure: 0, killed: 5))).contains("Infrastructure"))
        #expect(try ConsoleReporter(colorEnabled: false).render(report(infrastructure: 1, killed: 9)).contains("within the 10% limit"))
    }

    @Test("a missing schemata runtime is a preflight error that names the remedy")
    func missingRuntime() throws {
        let install = TestTemp.root
            .appendingPathComponent("schemata-preflight-\(UUID().uuidString)/mutantkit")
        #expect(throws: ExitCode(MutantKitExit.operationalError)) {
            try RunCommand.requireSchemataRuntime(destination: nil, environment: [:], executableURL: install)
        }
        #expect(throws: ExitCode(MutantKitExit.operationalError)) {
            try RunCommand.requireSchemataRuntime(
                destination: "platform=iOS Simulator,name=iPhone 16", environment: [:], executableURL: install
            )
        }
        // A destination with no runtime platform is the build's own error, not the preflight's.
        try RunCommand.requireSchemataRuntime(destination: "platform=tvOS Simulator,name=x", environment: [:], executableURL: install)
    }
}
