import Foundation
import Testing

@Suite("ReadinessHandshake: waits end on the fact, never on a wall-clock budget")
struct ReadinessHandshakeTests {
    private func tempPath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("mkit-handshake-\(UUID().uuidString)").path
    }

    @Test("A producer that is slow (longer than a poll tick, many times over) is waited for, not failed")
    func slowProducerIsWaitedFor() throws {
        let path = tempPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let writer = Thread {
            usleep(400_000)
            try? "4242".write(toFile: path, atomically: true, encoding: .utf8)
        }
        writer.start()
        // The producer is alive until its thread has finished; a failed write ends the wait too.
        let pid = try ReadinessHandshake.waitForPID(at: path) { !writer.isFinished }
        #expect(pid == 4242)
    }

    @Test("A producer that is gone without writing fails promptly instead of waiting out any budget")
    func goneProducerFailsPromptly() {
        let path = tempPath()
        let started = Date()
        #expect(throws: ReadinessHandshakeFailure.self) {
            try ReadinessHandshake.waitForPID(at: path) { false }
        }
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test("A write that lands just before the producer ends is still honoured")
    func lastMomentWriteIsHonoured() throws {
        let path = tempPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        var calls = 0
        let pid = try ReadinessHandshake.waitForPID(at: path) {
            calls += 1
            try? "77".write(toFile: path, atomically: true, encoding: .utf8)
            return false
        }
        #expect(pid == 77)
        #expect(calls == 1)
    }

    @Test("CompletionFlag is set when the wrapped task ends, including by throwing")
    func completionFlagMarksThrowingTask() async {
        struct Boom: Error {}
        let flag = CompletionFlag()
        let task = CompletionFlag.task(flag) { () async throws -> Int in throw Boom() }
        _ = try? await task.value
        #expect(flag.isDone)
    }
}
