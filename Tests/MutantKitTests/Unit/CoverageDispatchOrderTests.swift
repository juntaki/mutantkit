import Foundation
@testable import MutationExecution
import Testing

/// The order the concurrent per-test coverage pass hands units to its workers: longest first by the
/// baseline's durations, which only changes how well the workers are kept busy, never what is measured.
@Suite("Coverage unit dispatch order")
struct CoverageDispatchOrderTests {
    private let tests = (0 ..< 6).map { TestIdentifier(target: "T", qualifiedName: "S/t\($0)") }
    /// t4 and t5 have no duration.
    private let durations: [String: Double] = ["T.S/t0": 5, "T.S/t1": 1, "T.S/t2": 9, "T.S/t3": 3]

    private func dispatch(durations: [String: Double]?) async throws -> (order: [String], map: PerTestCoverageMap) {
        let log = OrderLog()
        let map = try #require(await PerTestCoverageAttribution.attributeConcurrently(
            tests: tests, source: "test", workers: 2, baselineTestDurations: durations,
            groupKey: { $0.qualifiedName },
            // One slot only: the units run one after another, in exactly the order they were dispatched.
            prepareSlot: { _ in false },
            attempt: { test, _, _ in
                await log.append(test.qualifiedName)
                return CoverageMap(executedLines: ["Sources/A.swift": [Int(test.qualifiedName.dropFirst(3)) ?? 0]], source: "test")
            }
        ))
        return (await log.names, map)
    }

    @Test("The longest units go first after the shortest, which warms the slots up; unmeasured ones go last in given order")
    func longestFirst() async throws {
        let order = try await dispatch(durations: durations).order

        #expect(order == ["S/t1", "S/t2", "S/t0", "S/t3", "S/t4", "S/t5"])
    }

    @Test("Without durations the given order is kept")
    func givenOrderWithoutDurations() async throws {
        #expect(try await dispatch(durations: nil).order == tests.map(\.qualifiedName))
    }

    @Test("The coverage map is the same whatever the dispatch order")
    func mapIsOrderIndependent() async throws {
        let ordered = try await dispatch(durations: durations).map
        let given = try await dispatch(durations: nil).map

        #expect(ordered == given)
    }

    @Test("A group is as long as its tests together, and a parameterised test answers for its cases")
    func groupDurationIsTheSumOfItsTests() {
        let groups = [
            [TestIdentifier(target: "T", qualifiedName: "A/a")],
            [TestIdentifier(target: "T", qualifiedName: "B/b"), TestIdentifier(target: "T", qualifiedName: "B/c")],
            [TestIdentifier(target: "T", qualifiedName: "C/p(x:)")],
            [TestIdentifier(target: "T", qualifiedName: "D/d")]
        ]
        let order = PerTestCoverageAttribution.dispatchOrder(
            groups, baselineTestDurations: ["T.A/a": 1, "T.B/b": 4, "T.B/c": 4, "T.C/p(x:)/1": 3, "T.C/p(x:)/2": 3, "T.D/d": 7]
        )

        #expect(order.map { $0.first?.qualifiedName } == ["A/a", "B/b", "D/d", "C/p(x:)"])
    }

    @Test("A group that took no time cannot be ranked, so it is never the one measured first")
    func zeroDurationGroupIsUnranked() {
        let groups = ["a", "b", "c", "d"].map { [TestIdentifier(target: "T", qualifiedName: "S/\($0)")] }
        let order = PerTestCoverageAttribution.dispatchOrder(
            groups, baselineTestDurations: ["T.S/a": 0, "T.S/b": 2, "T.S/c": 5, "T.S/d": .nan]
        )

        #expect(order.map { $0.first?.qualifiedName } == ["S/b", "S/c", "S/a", "S/d"])
    }
}

private actor OrderLog {
    private(set) var names: [String] = []
    func append(_ name: String) { names.append(name) }
}
