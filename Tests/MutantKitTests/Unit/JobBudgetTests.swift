@testable import AppleBuildAdapters
import Foundation
import MutationModel
import Testing

@Suite("Job budget")
struct JobBudgetTests {
    private func configuration(workers: Int?, coverageWorkers: Int?) -> Configuration {
        var configuration = Configuration()
        configuration.execution.workers = workers
        configuration.execution.coverageWorkers = coverageWorkers
        return configuration
    }

    @Test("Mutant builds split the cores across workers, at least one each; the one coverage build gets every core")
    func splitsCoresAcrossWorkers() {
        let budget = JobBudget(cores: 8, workers: 4)
        #expect(budget.jobsPerInvocation(coverage: false) == 2)
        #expect(budget.jobsPerInvocation(coverage: true) == 8)
        #expect(JobBudget(cores: 8, workers: 1).jobsPerInvocation(coverage: false) == 8)
        #expect(JobBudget(cores: 4, workers: 16).jobsPerInvocation(coverage: false) == 1)
        #expect(budget.swiftArguments(coverage: false) == ["-j", "2"])
        #expect(budget.xcodebuildArguments(coverage: false) == ["-jobs", "2"])
    }

    @Test("Unset workers default to half the cores, or one per eight cores for a schemata run")
    func defaults() {
        let budget = JobBudget(execution: ExecutionSettings(), cores: 16)
        #expect(budget == JobBudget(cores: 16, workers: 8))
        // Measured on 16 vCPU, 80 mutants: 1 worker 1835 s, 2 workers 1375 s, 4 1606 s, 8 2112 s, 16 2967 s.
        func schemata(_ cores: Int, workers: Int? = nil) -> Int {
            var execution = ExecutionSettings(strategy: .schemata)
            execution.workers = workers
            return execution.resolvedWorkerCount(cores: cores)
        }
        #expect(schemata(16) == 2)
        #expect(schemata(8) == 1)
        #expect(schemata(4) == 1)
        #expect(schemata(1) == 1)
        #expect(schemata(32) == 4)
        #expect(schemata(16, workers: 8) == 8, "an explicit worker count is never overridden")
        #expect(ExecutionSettings(strategy: .isolated).resolvedWorkerCount(cores: 16) == 8)
    }

    @Test("A phase that runs fewer invocations than workers divides the cores by that many; coverage is unchanged")
    func concurrencyOverride() async {
        let budget = JobBudget(cores: 16, workers: 8)
        #expect(budget.jobsPerInvocation(coverage: false) == 2)
        await JobBudget.withConcurrency(1) {
            #expect(budget.jobsPerInvocation(coverage: false) == 16, "alone: every core")
            #expect(budget.jobsPerInvocation(coverage: true) == 16)
        }
        await JobBudget.withConcurrency(4) { #expect(budget.jobsPerInvocation(coverage: false) == 4) }
        await JobBudget.withConcurrency(0) { #expect(budget.jobsPerInvocation(coverage: false) == 16, "never fewer than one") }
        // More invocations than workers never gives a build more than its worker's share.
        await JobBudget.withConcurrency(100) { #expect(budget.jobsPerInvocation(coverage: false) == 2) }
        // Child tasks see the phase they were started in; a task outside does not.
        await JobBudget.withConcurrency(2) {
            await withTaskGroup(of: Int.self) { group in
                group.addTask { budget.jobsPerInvocation(coverage: false) }
                #expect(await group.next() == 8)
            }
        }
        #expect(budget.jobsPerInvocation(coverage: false) == 2)
    }

    @Test("The baseline's test run keeps a mutant run's jobs even though its build ran alone")
    func baselineTestKeepsMutantRunJobs() async {
        let adapter = SwiftPackageMacOSAdapter(
            configuration: configuration(workers: 4, coverageWorkers: 2), sandboxLayout: nil, cores: 8
        )
        await JobBudget.withConcurrency(1) {
            #expect(Self.value(after: "-j", in: adapter.buildArguments(extraArguments: [])) == "8", "the baseline build is alone")
            await adapter.atMutantRunJobs {
                #expect(Self.value(after: "-j", in: adapter.testArgumentsPrefix(enableCoverage: false)) == "2")
                let coverage = adapter.testArgumentsPrefix(enableCoverage: true)
                #expect(Self.value(after: "-j", in: coverage) == "8", "coverage: every core, as ever")
            }
        }
    }

    @Test("The SwiftPM adapter's build and test lines follow the phase they run in")
    func adapterFollowsThePhase() async {
        let adapter = SwiftPackageMacOSAdapter(
            configuration: configuration(workers: 4, coverageWorkers: 2), sandboxLayout: nil, cores: 8
        )
        #expect(Self.value(after: "-j", in: adapter.buildArguments(extraArguments: [])) == "2")
        await JobBudget.withConcurrency(1) {
            #expect(Self.value(after: "-j", in: adapter.buildArguments(extraArguments: [])) == "8")
            #expect(Self.value(after: "-j", in: adapter.testArgumentsPrefix(enableCoverage: false)) == "8")
        }
    }

    @Test("Every swift build and swift test the SwiftPM adapter makes carries -j for its phase")
    func swiftPackageInvocationsCarryJobs() {
        let adapter = SwiftPackageMacOSAdapter(
            configuration: configuration(workers: 4, coverageWorkers: 2), sandboxLayout: nil, cores: 8
        )
        let build = adapter.buildArguments(extraArguments: ["--extra"])
        #expect(Self.value(after: "-j", in: build) == "2")
        #expect(build.contains("--extra"))
        #expect(Self.value(after: "-j", in: adapter.testArgumentsPrefix(enableCoverage: false)) == "2")
        #expect(Self.value(after: "-j", in: adapter.testArgumentsPrefix(enableCoverage: true)) == "8")
    }

    @Test("xcodebuild build-for-testing carries -jobs for its phase")
    func xcodebuildCarriesJobs() {
        var driver = XcodeBuildAdapter(
            configuration: configuration(workers: 4, coverageWorkers: 2),
            kind: .xcodeProject, projectFile: nil, projectRoot: URL(fileURLWithPath: "/w")
        ).buildDriver
        driver.cores = 8
        let plain = driver.buildForTestingArguments(
            in: URL(fileURLWithPath: "/w"), scheme: "S", buildDestination: "d", derivedData: URL(fileURLWithPath: "/dd"),
            enableCoverage: false, extraArguments: ["A=B"]
        )
        let coverage = driver.buildForTestingArguments(
            in: URL(fileURLWithPath: "/w"), scheme: "S", buildDestination: "d", derivedData: URL(fileURLWithPath: "/dd"),
            enableCoverage: true, extraArguments: []
        )
        #expect(Self.value(after: "-jobs", in: plain) == "2")
        #expect(Self.value(after: "-jobs", in: coverage) == "8")
        #expect(plain.last == "A=B")
    }

    private static func value(after flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
}
