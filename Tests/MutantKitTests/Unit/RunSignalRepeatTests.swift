@testable import CLI
import Foundation
@testable import MutationModel
import os
import Testing

/// A plain `timeout -s TERM N` signals the child and then its process group, so one stop request reaches
/// the process twice. The repeat must not be read as the next escalation step.
@Suite("Run signal repeats")
struct RunSignalRepeatTests {
    @Test("The same signal repeated inside the window is one request; after it, or a different signal, escalates")
    func repeatedSignalIsOneRequest() {
        let clock = OSAllocatedUnfairLock(initialState: 100.0)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let stop = RunStopRequest()
        let handler = RunSignalHandler(
            stop: stop,
            onForce: { events.withLock { $0.append("force") } },
            onAbort: { events.withLock { $0.append("abort") } },
            log: { text in events.withLock { $0.append(text) } },
            now: { clock.withLock { $0 } }
        )

        handler.handle(signalName: "SIGTERM")
        clock.withLock { $0 += RunSignalHandler.repeatWindow / 2 }
        handler.handle(signalName: "SIGTERM") // `timeout` signals the child, then its process group
        #expect(stop.phase == .graceful)
        #expect(events.withLock { $0 }.count == 1)

        clock.withLock { $0 += RunSignalHandler.repeatWindow / 2 + 0.01 } // past the window since the first
        handler.handle(signalName: "SIGTERM")
        #expect(stop.phase == .forced)

        handler.handle(signalName: "SIGINT") // a different signal is never a repeat
        #expect(events.withLock { $0 }.last == "abort")
    }

    @Test("SIGINT then SIGTERM inside the window escalates")
    func differentSignalInsideWindowEscalates() {
        let stop = RunStopRequest()
        let handler = RunSignalHandler(stop: stop, onForce: {}, onAbort: {}, log: { _ in }, now: { 0 })
        handler.handle(signalName: "SIGINT")
        handler.handle(signalName: "SIGTERM")
        #expect(stop.phase == .forced)
    }

    @Test("Without a graceful stage a repeat inside the window does not abort; at the window edge it escalates")
    func repeatWithoutGracefulStage() {
        let clock = OSAllocatedUnfairLock(initialState: 0.0)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let stop = RunStopRequest()
        let handler = RunSignalHandler(
            stop: stop, hasGracefulStage: false,
            onForce: { events.withLock { $0.append("force") } },
            onAbort: { events.withLock { $0.append("abort") } },
            log: { _ in }, now: { clock.withLock { $0 } }
        )
        handler.handle(signalName: "SIGTERM")
        clock.withLock { $0 = 0.1 }
        handler.handle(signalName: "SIGTERM")
        #expect(events.withLock { $0 } == ["force"])

        clock.withLock { $0 = RunSignalHandler.repeatWindow } // exactly the window: no longer a repeat
        handler.handle(signalName: "SIGTERM")
        #expect(events.withLock { $0 } == ["force", "abort"])
    }
}
