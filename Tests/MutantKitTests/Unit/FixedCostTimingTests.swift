import Foundation
import MutationModel
import Reporting
import Testing

/// The fixed-cost spans are observation only: they must group chunk builds into waves without double counting
/// overlap, survive a report round trip, and shrink `perf`'s "other / unaccounted" bucket by the chunk build wall.
@Suite("Fixed-cost timing")
struct FixedCostTimingTests {
    private func build(_ start: Double, _ duration: Double, target: String = "App") -> GateTimingRecorder.Span {
        .init(name: FixedCostTiming.chunkBuildSpan, startOffsetSeconds: start, durationSeconds: duration, chunkID: "c", target: target)
    }

    @Test("Overlapping chunk builds of one target are one wave; a later build is the next wave")
    func wavesGroupByOverlap() throws {
        let timing = try #require(FixedCostTiming(spans: [build(0, 100), build(10, 90), build(200, 30)]))

        #expect(timing.chunkBuilds.count == 2)
        #expect(timing.chunkBuilds[0] == .init(target: "App", wave: 0, chunkCount: 2, sumSeconds: 190, wallSeconds: 100))
        #expect(timing.chunkBuilds[1] == .init(target: "App", wave: 1, chunkCount: 1, sumSeconds: 30, wallSeconds: 30))
        #expect(timing.chunkBuildCount == 3)
        #expect(timing.chunkBuildSumSeconds == 220)
        #expect(timing.chunkBuildWallSeconds == 130)
    }

    @Test("Targets are grouped separately and the wall is the union across them")
    func targetsAreSeparateWallIsUnion() throws {
        let timing = try #require(FixedCostTiming(spans: [build(0, 50, target: "B"), build(25, 50, target: "A")]))

        #expect(timing.chunkBuilds.map(\.target) == ["A", "B"])
        #expect(timing.chunkBuildWallSeconds == 75)
    }

    @Test("The coverage rebuild span is surfaced; spans of neither kind yield nothing")
    func rebuildSurfacedAndEmptyIsNil() throws {
        let rebuild = GateTimingRecorder.Span(name: FixedCostTiming.coverageRebuildSpan, startOffsetSeconds: 5, durationSeconds: 85)
        let timing = try #require(FixedCostTiming(spans: [rebuild]))
        #expect(timing.coverageRebuildSeconds == 85)
        #expect(timing.chunkBuilds.isEmpty)

        let other = GateTimingRecorder.Span(name: "baseline.test", startOffsetSeconds: 0, durationSeconds: 1)
        #expect(FixedCostTiming(spans: [other]) == nil)
    }

    @Test("perf subtracts the chunk build wall from other and prints the rebuild and waves")
    func perfShowsSpans() throws {
        let point = try makeAnchoredPoint(file: "Sources/Fixed.swift")
        let plan = makePlan(mutations: [point])
        let result = makeResult(point: point, outcome: .survived)
        let base = RunReport(
            planID: plan.planID, startedAt: Date(timeIntervalSince1970: 0), finishedAt: Date(timeIntervalSince1970: 1000),
            projectRoot: plan.projectRoot, toolchain: makeToolchain(),
            baseline: BaselineRecord(
                passed: true, testSummary: makeTestSummary(), durationSeconds: 10, buildProductHash: "h",
                buildCommand: nil, testCommand: nil, buildDurationSeconds: 5, testDurationSeconds: 5
            ),
            ledger: makeLedger([result]),
            integrity: IntegrityChecker.check(plan: plan, ledger: makeLedger([result]), baselinePassed: true)
        )
        let timing = try #require(FixedCostTiming(spans: [
            GateTimingRecorder.Span(name: FixedCostTiming.coverageRebuildSpan, startOffsetSeconds: 0, durationSeconds: 85),
            build(0, 40), build(10, 40)
        ]))
        let report = base.recordingFixedCostTiming(timing)

        let without = try #require(PerformanceSummary(report: base).otherSeconds)
        let summary = PerformanceSummary(report: report)
        let with = try #require(summary.otherSeconds)

        #expect(without > 900)
        #expect(with == without - 50)
        #expect(summary.chunkBuildWallSeconds == 50)
        #expect(summary.chunkBuildCount == 2)
        #expect(summary.coverageRebuildSeconds == 85)
        let text = try PerformanceReporter().render(report)
        #expect(text.contains("coverage rebuild:  85.00s"))
        #expect(text.contains("chunk builds (wall):   50.00s"))
        #expect(text.contains("App wave 0: 2 chunks, sum 80.00s, wall 50.00s"))
    }

    @Test("The timing survives a report round trip and an older report decodes without it")
    func roundTrip() throws {
        let point = try makeAnchoredPoint(file: "Sources/Fixed2.swift")
        let plan = makePlan(mutations: [point])
        let timing = try #require(FixedCostTiming(spans: [build(0, 40)]))
        let report = makeReport(plan: plan, results: [makeResult(point: point, outcome: .survived)]).recordingFixedCostTiming(timing)

        let decoded = try RunReport.decode(from: report.encoded())
        #expect(decoded.fixedCostTiming == timing)

        var object = try #require(JSONSerialization.jsonObject(with: report.encoded()) as? [String: Any])
        object.removeValue(forKey: "fixedCostTiming")
        let older = try RunReport.decode(from: JSONSerialization.data(withJSONObject: object))
        #expect(older.fixedCostTiming == nil)
    }
}
