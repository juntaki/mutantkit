@testable import AppleBuildAdapters
import Foundation
import MutationExecution
import Testing

/// A lease is owned: only its holder frees the device, a freed device goes
/// straight to the first waiter that wants it, and a cancelled waiter leaves
/// the queue without waiting for anyone's release.
@Suite("Simulator pool: lease ownership and waiters")
struct SimulatorPoolLeaseOwnershipTests {
    private static let runtimes = SimctlFixtures.iOS18RuntimesJSON

    private actor Gate {
        private var open = false
        private var parked: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivals = 0
        func wait() async {
            arrivals += 1
            if !open { await withCheckedContinuation { parked.append($0) } }
        }

        func release() {
            open = true
            parked.forEach { $0.resume() }
            parked = []
        }
    }

    private actor Flag {
        private(set) var isSet = false
        func set() { isSet = true }
    }

    private func pool(_ names: [String] = ["X"], shutdownGate: Gate? = nil) -> SimulatorPool {
        let devices = SimctlFixtures.devicesJSON([SimctlFixtures.prefix + "iOS-18-0": names.map { ($0, "device-\($0)") }])
        return SimulatorPool(workingDirectory: TestTemp.root, processRunner: { _, arguments, _, _ in
            if arguments.contains("shutdown") { await shutdownGate?.wait() }
            let body = arguments.contains("runtimes") ? Self.runtimes : arguments.contains("list") ? devices : ""
            return ProcessResult(
                exitCode: 0, standardOutput: Data(body.utf8), standardError: Data(),
                durationSeconds: 0.01, timedOut: false, terminatingSignal: nil, outputComplete: true
            )
        })
    }

    /// A child task whose completion is observed through a flag, never by awaiting it unbounded:
    /// a hang is an Issue, not a stuck test run.
    private struct Spawned<T: Sendable>: Sendable {
        let task: Task<T, Error>
        let done: Flag

        var isDone: Bool { get async { await done.isSet } }

        /// The outcome, or `nil` (after cancelling the task) if it is not done within `seconds`.
        func result(within seconds: Double = 5) async -> Result<T, Error>? {
            for _ in 0 ..< Int(seconds * 1000) {
                if await done.isSet { return await task.result }
                try? await Task.sleep(for: .milliseconds(1))
            }
            Issue.record("task did not finish within \(seconds)s")
            task.cancel()
            return nil
        }
    }

    private func spawn<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) -> Spawned<T> {
        let done = Flag()
        let task = Task<T, Error> {
            do {
                let value = try await operation()
                await done.set()
                return value
            } catch {
                await done.set()
                throw error
            }
        }
        return Spawned(task: task, done: done)
    }

    private func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0 ..< 5000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("condition not reached")
    }

    private func waiter(_ pool: SimulatorPool, udid: String) -> Spawned<SimulatorLease> {
        spawn { try await pool.lease(udid: udid) }
    }

    /// Releases a waiter's lease if it got one; a waiter that did not finish is left cancelled.
    private func settle(_ pool: SimulatorPool, _ waiter: Spawned<SimulatorLease>) async {
        if case let .success(lease)? = await waiter.result() { await pool.release(lease) }
    }

    @Test("A cancelled queued waiter throws at once while the holder keeps its lease")
    func cancelledWaiterDoesNotWaitForARelease() async throws {
        let pool = pool()
        let held = try await pool.lease(udid: "X")
        let queued = waiter(pool, udid: "X")
        await waitUntil { await pool.waiters.count == 1 }

        queued.task.cancel()
        let outcome = await queued.result(within: 2) // the holder has not released
        await pool.release(held) // unblocks the waiter if it never noticed
        if outcome == nil { await settle(pool, queued) }
        guard case let .failure(error)? = outcome else {
            Issue.record("the cancelled waiter must throw while the holder still holds the device")
            return
        }
        #expect(error is CancellationError)
        let remaining = await pool.waiters.count
        #expect(remaining == 0)
    }

    @Test("A stale second release does not free the device its next holder has")
    func staleReleaseIsIgnored() async throws {
        let pool = pool()
        let first = try await pool.lease(udid: "X")
        await pool.release(first)
        let second = try await pool.lease(udid: "X")
        let third = waiter(pool, udid: "X")
        await waitUntil { await pool.waiters.count == 1 }

        await pool.release(first)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !third.isDone, "the second holder still has the device")

        await pool.release(second)
        await settle(pool, third)
    }

    @Test("A lease from another pool does not free this pool's device")
    func foreignReleaseIsIgnored() async throws {
        let pool = pool()
        let other = self.pool()
        let held = try await pool.lease(udid: "X")
        let foreign = try await other.lease(udid: "X")
        let queued = waiter(pool, udid: "X")
        await waitUntil { await pool.waiters.count == 1 }

        await pool.release(foreign)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !queued.isDone)

        await pool.release(held)
        await settle(pool, queued)
    }

    @Test("A release goes to the first waiter that wants that device, and wakes no other")
    func handoffIsFIFOAmongEligibleWaiters() async throws {
        let pool = pool(["X", "Y"])
        let x = try await pool.lease(udid: "X")
        let y = try await pool.lease(udid: "Y")
        let wantsY = waiter(pool, udid: "Y")
        await waitUntil { await pool.waiters.count == 1 }
        let firstX = waiter(pool, udid: "X")
        await waitUntil { await pool.waiters.count == 2 }
        let secondX = waiter(pool, udid: "X")
        await waitUntil { await pool.waiters.count == 3 }

        await pool.release(x)
        guard case let .success(next)? = await firstX.result(within: 2) else {
            Issue.record("the first X waiter must receive the released device")
            await pool.release(y)
            for w in [wantsY, secondX] { await settle(pool, w) }
            return
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !secondX.isDone, "the second X waiter is still queued behind the first")
        #expect(await !wantsY.isDone, "a release of X does not serve the Y waiter")

        await pool.release(next)
        await settle(pool, secondX)
        await pool.release(y)
        await settle(pool, wantsY)
    }

    @Test("A waiter whose only candidate is deleted fails; a cancelled one throws; neither stays queued", arguments: [false, true])
    func deletionResolvesWaiters(cancel: Bool) async throws {
        let gate = Gate()
        let pool = pool(["X"], shutdownGate: gate)
        _ = try await pool.availableDevices()
        let delete = spawn { try await pool.deleteDevice(udid: "X") }
        await waitUntil { await gate.arrivals == 1 }
        let queued = spawn { try await pool.lease(matching: "device-X") }
        await waitUntil { await pool.waiters.count == 1 }

        if cancel { queued.task.cancel() }
        await gate.release()
        _ = await delete.result()

        guard let outcome = await queued.result() else { return }
        switch outcome {
        case .success: Issue.record("the device was deleted; nothing can be leased")
        case let .failure(error):
            if cancel, error is CancellationError { break }
            if !cancel, case .noneAvailable = error as? SimulatorPoolError { break }
            Issue.record("unexpected error \(error) (cancel: \(cancel))")
        }
        let remaining = await pool.waiters.count
        #expect(remaining == 0)
    }

    @Test("Cancellation racing a release never loses the device")
    func cancellationRacingReleaseKeepsCapacity() async throws {
        let pool = pool()
        for round in 0 ..< 300 {
            let held = try await pool.lease(udid: "X")
            let queued = waiter(pool, udid: "X")
            await waitUntil { await pool.waiters.count == 1 }

            queued.task.cancel()
            await pool.release(held)
            guard let outcome = await queued.result() else { return }
            switch outcome {
            case let .success(lease): await pool.release(lease)
            case let .failure(error): #expect(error is CancellationError)
            }
            let idle = await pool.states.isEmpty
            guard idle else {
                Issue.record("round \(round): the device was not returned")
                return
            }
        }
    }

    @Test("Many lanes contending for one device all complete and leave nothing held")
    func contentionDrains() async throws {
        let pool = pool()
        let lanes = (0 ..< 32).map { _ in
            spawn { try await pool.withLease(udid: "X") { _ in await Task.yield() } }
        }
        for lane in lanes {
            guard let outcome = await lane.result(within: 20) else { return }
            if case let .failure(error) = outcome { Issue.record("lane failed: \(error)") }
        }
        let idle = await pool.states.isEmpty
        #expect(idle)
        let waiting = await pool.waiters.count
        #expect(waiting == 0)
    }
}
