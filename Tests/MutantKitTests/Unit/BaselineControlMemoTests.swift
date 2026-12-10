import Foundation
@testable import MutationExecution
@testable import MutationModel
import Testing

/// The control run is shared by every kill with the same selection, so the extra
/// cost is one execution per distinct selection rather than one per kill.
@Suite("Baseline control sharing")
struct BaselineControlMemoTests {
    private actor Counter {
        private(set) var count = 0
        func increment() { count += 1 }
    }

    @Test("Concurrent kills with the same selection share one control run; a different selection runs its own")
    func sameKeyRunsOnce() async {
        let memo = BaselineControlMemo()
        let counter = Counter()
        let produced = makePassingBaselineControl()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    _ = await memo.observation(key: "whole-suite") {
                        await counter.increment()
                        try? await Task.sleep(nanoseconds: 5_000_000)
                        return produced
                    }
                }
            }
        }
        #expect(await counter.count == 1)
        _ = await memo.observation(key: "A") {
            await counter.increment()
            return produced
        }
        #expect(await counter.count == 2)
        #expect(await memo.startedCount == 2)
    }

    private func control(status: TestRunStatus) -> BaselineControlObservation {
        BaselineControlObservation(
            method: .unmutatedBuildProducts,
            run: TestRunResult(
                status: status, summary: status == .passed ? makeTestSummary() : nil,
                command: CommandRecord(executable: "", arguments: [], workingDirectory: ""),
                resultArtifactPath: nil, diagnosis: "control"
            ),
            selectedTests: nil
        )
    }

    @Test("A control that could not be established is retried on the next request, not kept for the run")
    func transientFailureIsRetried() async {
        let memo = BaselineControlMemo()
        let counter = Counter()
        func request() async -> BaselineControlObservation? {
            await memo.observation(key: "whole-suite") {
                await counter.increment()
                return await counter.count == 1 ? self.control(status: .infrastructureFailure) : self.control(status: .passed)
            }
        }
        let first = await request()
        #expect(first?.run.status == .infrastructureFailure)
        let second = await request()
        #expect(second?.run.status == .passed)
        // A good control is then shared as before.
        _ = await request()
        #expect(await counter.count == 2)
    }

    @Test("Retries are bounded; the last observation then stands")
    func retriesAreBounded() async {
        let memo = BaselineControlMemo()
        let counter = Counter()
        for _ in 0 ..< 6 {
            _ = await memo.observation(key: "k") {
                await counter.increment()
                return self.control(status: .timedOut)
            }
        }
        #expect(await counter.count == BaselineControlMemo.maximumAttempts)
        #expect(await memo.startedCount == BaselineControlMemo.maximumAttempts)
    }

    @Test("A crash or a failing control is a result and is kept")
    func definiteResultsAreKept() async {
        for status in [TestRunStatus.crashed, .failed] {
            let memo = BaselineControlMemo()
            let counter = Counter()
            for _ in 0 ..< 3 {
                _ = await memo.observation(key: "k") {
                    await counter.increment()
                    return self.control(status: status)
                }
            }
            #expect(await counter.count == 1)
        }
    }

    /// Stands in for a control run: waits until cancelled (or gives up) and reports which happened.
    private func cancellableRun(_ counter: Counter) async -> BaselineControlObservation {
        await counter.increment()
        do {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return control(status: .passed)
        } catch {
            return control(status: .infrastructureFailure)
        }
    }

    @Test("Cancelling the caller cancels the control run it is waiting on, and the cut-short run is not kept")
    func cancellationReachesTheRun() async {
        let memo = BaselineControlMemo()
        let counter = Counter()
        // Definite statuses are memoized, so a kept cancelled run would show up below as `.failed`.
        let caller = Task {
            await memo.observation(key: "k") {
                await counter.increment()
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    return self.control(status: .passed)
                } catch {
                    return self.control(status: .failed)
                }
            }
        }
        while await counter.count == 0 { await Task.yield() }
        caller.cancel()
        #expect(await caller.value == nil, "a cut-short run is not a control")
        #expect(await memo.startedCount == 0)

        let next = await memo.observation(key: "k") { self.control(status: .passed) }
        #expect(next?.run.status == .passed)
    }

    @Test("A waiter that was not cancelled gets its own run, not the one another caller's cancellation cut short")
    func uncancelledWaiterRunsAgain() async {
        let memo = BaselineControlMemo()
        let counter = Counter()
        let first = Task { await memo.observation(key: "k") { await self.cancellableRun(counter) } }
        while await counter.count == 0 { await Task.yield() }
        let second = Task {
            await memo.observation(key: "k") {
                await counter.increment()
                return self.control(status: .passed)
            }
        }
        // Let `second` join the run in flight before it is cut short.
        try? await Task.sleep(nanoseconds: 50_000_000)
        first.cancel()
        #expect(await second.value?.run.status == .passed)
        #expect(await first.value == nil)
        #expect(await counter.count == 2)
        #expect(await memo.startedCount == 1, "the cancelled run is not counted")
    }
}
