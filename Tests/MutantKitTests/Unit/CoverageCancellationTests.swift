@testable import CLI
import Foundation
import MutationExecution
@testable import MutationModel
import os
import Testing

/// A cancelled per-test coverage pass stops starting units and yields no map. Before, a cancelled
/// attempt looked like any other failed measurement: the loop went on to retry it and to start every
/// remaining test (each spawning a test process), and the pass ended in a partial map that was reported
/// and cached as if it were a measurement.
@Suite("Coverage pass cancellation")
struct CoverageCancellationTests {
    private let tests = (0 ..< 40).map { TestIdentifier(target: "T", qualifiedName: "S\($0 / 4)/t\($0)") }

    private static func started(_ counter: OSAllocatedUnfairLock<Int>) -> Int {
        counter.withLock { value in
            value += 1
            return value
        }
    }

    @Test("The serial pass starts no unit after cancellation and attributes nothing")
    func serialPassStopsOnCancellation() async {
        let launched = OSAllocatedUnfairLock(initialState: 0)
        let task = Task {
            await PerTestCoverageAttribution.attribute(tests: tests, source: "test") { _, _ in
                // The third launch is the one the user's signal lands on: its measurement is cut short.
                if Self.started(launched) == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                return nil
            }
        }
        let map = await task.value

        #expect(map == nil)
        #expect(launched.withLock { $0 } == 3, "nothing may be launched once the pass is cancelled")
    }

    @Test("The serial pass does not keep a partial map from a cancelled pass")
    func serialPassDropsPartialMap() async {
        let launched = OSAllocatedUnfairLock(initialState: 0)
        let task = Task {
            await PerTestCoverageAttribution.attribute(tests: tests, source: "test") { _, _ in
                if Self.started(launched) == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                return CoverageMap(executedLines: ["Sources/A.swift": [1]], source: "test")
            }
        }

        #expect(await task.value == nil, "a partial attribution of a cancelled pass is not a measurement")
        #expect(launched.withLock { $0 } == 3)
    }

    @Test("The concurrent pass starts no unit after cancellation and attributes nothing")
    func concurrentPassStopsOnCancellation() async {
        let launched = OSAllocatedUnfairLock(initialState: 0)
        let task = Task {
            await PerTestCoverageAttribution.attributeConcurrently(
                tests: tests, source: "test", workers: 3,
                groupKey: { $0.qualifiedName.split(separator: "/").first.map(String.init) ?? "" },
                prepareSlot: { _ in true },
                attempt: { _, _, _ in
                    if Self.started(launched) == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                    return nil
                }
            )
        }
        let map = await task.value

        #expect(map == nil)
        // Units already in flight on the other slots may finish; none starts after the cancel.
        #expect(launched.withLock { $0 } <= 3 + 2, "started \(launched.withLock { $0 }) of \(tests.count * 2)")
    }
}

/// A strategy with no per-mutant checkpoint has nothing to wait for: its first signal cancels the run.
@Suite("Run signals without a graceful stage")
struct RunSignalNoGracefulStageTests {
    @Test("The first signal forces, the second exits")
    func firstSignalForces() {
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let stop = RunStopRequest()
        let handler = RunSignalHandler(
            stop: stop, hasGracefulStage: false,
            onForce: { events.withLock { $0.append("force") } }, onAbort: { events.withLock { $0.append("abort") } },
            log: { _ in }, now: SteppingClock.pastWindow
        )

        handler.handle(signalName: "SIGINT")
        #expect(stop.isForced)
        #expect(events.withLock { $0 } == ["force"])

        handler.handle(signalName: "SIGINT")
        #expect(events.withLock { $0 } == ["force", "abort"])
    }

    @Test("A cancelled run says nothing was recorded and names the signal")
    func cancelledSummaryNamesSignal() {
        let text = RunCommand.cancelledSummary(signalName: "SIGINT", checkpointed: false)
        #expect(text.contains("SIGINT"))
        #expect(text.contains("nothing was recorded"))
        #expect(RunCommand.cancelledSummary(signalName: "SIGINT", checkpointed: true).contains("resume"))
    }
}
