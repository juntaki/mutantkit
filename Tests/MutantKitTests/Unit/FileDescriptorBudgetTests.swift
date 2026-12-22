import ArgumentParser
@testable import CLI
import Foundation
import MutationExecution
import MutationModel
import Testing

/// The open-file limit raise and the worker budget, driven through an injected limit so no test touches the real
/// `RLIMIT_NOFILE` of the test process.
@Suite("File descriptor budget")
struct FileDescriptorBudgetTests {
    /// A fake limit table: reads return the current pair, `setSoft` applies unless `refuse` is set.
    private final class FakeLimits: @unchecked Sendable {
        private let lock = NSLock()
        private var limits: FileDescriptorBudget.Limits
        private var refuse: Bool
        private(set) var setCalls: [UInt64] = []

        init(soft: UInt64?, hard: UInt64?, refuse: Bool = false) {
            limits = .init(soft: soft, hard: hard)
            self.refuse = refuse
        }

        var host: FileDescriptorBudget.Host {
            .init(
                read: { self.lock.withLock { self.limits } },
                setSoft: { value in
                    self.lock.withLock {
                        self.setCalls.append(value)
                        if self.refuse { return false }
                        self.limits.soft = value
                        return true
                    }
                }
            )
        }
    }

    @Test("A low soft limit is raised to the hard limit and the effective value is the raised one")
    func raisesToHard() {
        let fake = FakeLimits(soft: 256, hard: 8192)
        let outcome = FileDescriptorBudget.raiseSoftLimitToHard(host: fake.host)
        #expect(outcome.effectiveSoft == 8192 && outcome.known && outcome.initialSoft == 256 && !outcome.raiseFailed)
        #expect(fake.setCalls == [8192])
    }

    @Test("An unlimited hard limit raises to the platform ceiling, never to infinity")
    func unlimitedHardUsesCeiling() {
        let fake = FakeLimits(soft: 256, hard: nil)
        let outcome = FileDescriptorBudget.raiseSoftLimitToHard(host: fake.host, ceiling: 10240)
        #expect(outcome.effectiveSoft == 10240)
    }

    @Test("A raise the kernel refuses is reported as the unchanged limit, not the requested one")
    func refusedRaiseReportsWhatIsInForce() {
        let fake = FakeLimits(soft: 256, hard: 8192, refuse: true)
        let outcome = FileDescriptorBudget.raiseSoftLimitToHard(host: fake.host)
        #expect(outcome.effectiveSoft == 256)
        #expect(outcome.raiseFailed)
    }

    @Test("A soft limit already at the hard limit is left alone")
    func alreadyAtHard() {
        let fake = FakeLimits(soft: 4096, hard: 4096)
        let outcome = FileDescriptorBudget.raiseSoftLimitToHard(host: fake.host)
        #expect(fake.setCalls.isEmpty)
        #expect(outcome.effectiveSoft == 4096 && !outcome.raiseFailed)
    }

    @Test("An unreadable limit is unknown, not zero")
    func unreadable() {
        let host = FileDescriptorBudget.Host(read: { nil }, setSoft: { _ in false })
        let outcome = FileDescriptorBudget.raiseSoftLimitToHard(host: host)
        #expect(!outcome.known && outcome.effectiveSoft == nil)
    }

    @Test("The common 1024 limit carries a normal run; a small one caps it; unlimited carries any")
    func workerCapFollowsLimit() {
        // The common Linux default of 1024 must not throttle a normal run: (1024 - 80) / 44.
        #expect(FileDescriptorBudget.maxWorkers(softLimit: 1024) == 21)
        // Nor does the macOS default of 256 when the raise is refused: (256 - 80) / 44.
        #expect(FileDescriptorBudget.maxWorkers(softLimit: 256) == 4)
        #expect(FileDescriptorBudget.maxWorkers(softLimit: 10240) == 230)
        #expect(FileDescriptorBudget.maxWorkers(softLimit: 220) == 3)
        #expect(FileDescriptorBudget.maxWorkers(softLimit: nil) == nil)
        // Never below one: a run that cannot be budgeted still runs (fail-closed cleanup applies if it overruns).
        #expect(FileDescriptorBudget.maxWorkers(softLimit: 64) == 1)
        #expect(FileDescriptorBudget.workers(requested: 16, softLimit: 220) == 3)
        #expect(FileDescriptorBudget.workers(requested: 2, softLimit: 220) == 2)
        #expect(FileDescriptorBudget.workers(requested: 16, softLimit: nil) == 16)
    }

    @Test("Applying the budget lowers workers and coverageWorkers and says so; a roomy limit changes nothing")
    func applyBudget() {
        var execution = ExecutionSettings(workers: 12, coverageWorkers: 8)
        let note = FileDescriptorBudget.applyBudget(to: &execution, softLimit: 220)
        #expect(execution.workers == 3 && execution.coverageWorkers == 3)
        #expect(note?.contains("workers 12 -> 3") == true)
        #expect(note?.contains("coverageWorkers 8 -> 3") == true)

        var roomy = ExecutionSettings(workers: 12, coverageWorkers: 8)
        #expect(FileDescriptorBudget.applyBudget(to: &roomy, softLimit: 65536) == nil)
        #expect(roomy.workers == 12 && roomy.coverageWorkers == 8)

        var auto = ExecutionSettings()
        #expect(FileDescriptorBudget.applyBudget(to: &auto, softLimit: nil) == nil)
        #expect(auto.workers == nil)
    }

    @Test("An unset coverageWorkers is clamped too: 16 cores would default to 8, a limit of 256 carries 4")
    func applyBudgetClampsDefaultCoverageWorkers() {
        var execution = ExecutionSettings(workers: 2)
        let note = FileDescriptorBudget.applyBudget(to: &execution, softLimit: 256, cores: 16)
        #expect(execution.coverageWorkers == 4)
        #expect(note?.contains("coverageWorkers 8 -> 4") == true)

        var fits = ExecutionSettings(workers: 2)
        #expect(FileDescriptorBudget.applyBudget(to: &fits, softLimit: 256, cores: 8) == nil)
        #expect(fits.coverageWorkers == nil)
    }

    @Test("The live host reads a sane limit (read only: the raise itself is driven through a fake)")
    func liveHost() throws {
        let before = try #require(FileDescriptorBudget.Host.live.read())
        if let soft = before.soft, let hard = before.hard { #expect(soft <= hard) }
        #expect(before.soft == nil || before.soft! > 0)
    }

    @Test("The run's configuration is budgeted in place, which the adapter built from it then sees")
    func runCommandBudgetsConfiguration() {
        var configuration = Configuration()
        configuration.execution.coverageWorkers = 8
        configuration.execution.workers = 10
        RunCommand.budgetWorkers(&configuration, softLimit: 220)
        #expect(configuration.execution.workers == 3 && configuration.execution.coverageWorkers == 3)
    }

    @Test("Workers beyond the mutant count are capped to it, and at least one worker remains")
    func workersCappedToMutantCount() throws {
        var configuration = Configuration()
        configuration.execution.workers = 99999
        let hashBefore = try configuration.configurationHash
        RunCommand.capWorkersToMutantCount(&configuration, mutantCount: 6)
        #expect(configuration.execution.workers == 6)
        #expect(try configuration.configurationHash == hashBefore)

        configuration.execution.workers = 3
        RunCommand.capWorkersToMutantCount(&configuration, mutantCount: 6)
        #expect(configuration.execution.workers == 3)

        configuration.execution.workers = 4
        RunCommand.capWorkersToMutantCount(&configuration, mutantCount: 0)
        #expect(configuration.execution.workers == 1)
    }

    @Test("A non-positive --workers or --max-mutants is rejected as the flag, before any config key is touched")
    func overrideFlagsValidated() throws {
        var configuration = Configuration()
        var options = try OverrideOptions.parse(["--workers", "0"])
        #expect(throws: ExitCode(MutantKitExit.operationalError)) { try options.apply(to: &configuration) }
        options = try OverrideOptions.parse(["--max-mutants", "0"])
        #expect(throws: ExitCode(MutantKitExit.operationalError)) { try options.apply(to: &configuration) }
        #expect(configuration.execution.workers == nil && configuration.execution.budget.maxMutants == nil)
    }

    @Test("The resource snapshot records the effective limit and reads old manifests as unknown")
    func snapshotRecordsLimit() throws {
        let root = TestTemp.root.appendingPathComponent("fdbudget-\(UUID().uuidString)")
        let snapshot = ResourceSnapshot.capture(
            lockRoot: root, memory: nil, fileLimits: .init(soft: 8192, hard: 8192)
        )
        #expect(snapshot.openFileSoftLimit == 8192 && snapshot.openFileLimitKnown)

        let encoder = JSONEncoder()
        let decoded = try JSONDecoder().decode(ResourceSnapshot.self, from: encoder.encode(snapshot))
        #expect(decoded.openFileSoftLimit == 8192 && decoded.openFileLimitKnown)

        var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as? [String: Any])
        object.removeValue(forKey: "openFileSoftLimit")
        object.removeValue(forKey: "openFileLimitKnown")
        let legacy = try JSONDecoder().decode(ResourceSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.openFileSoftLimit == nil && !legacy.openFileLimitKnown)

        let unreadable = ResourceSnapshot.capture(lockRoot: root, memory: nil, fileLimits: nil)
        #expect(unreadable.openFileSoftLimit == nil && !unreadable.openFileLimitKnown)
    }
}
