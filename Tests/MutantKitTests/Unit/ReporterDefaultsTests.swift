import Foundation
import MutationModel
@testable import Reporting
import Testing

@Suite("Reporter defaults and history validation")
struct ReporterDefaultsTests {
    @Test("Survivor warnings use absolute paths by default and relative ones on request")
    func absolutePathsByDefault() throws {
        let point = try makeAnchoredPoint(file: "Sources/Survived.swift")
        let report = makeReport(plan: makePlan(mutations: [point]), results: [makeResult(point: point, outcome: .survived)])
        let root = report.projectRoot
        #expect(try XcodeReporter().render(report).hasPrefix("\(root)/Sources/Survived.swift:"))
        #expect(try XcodeReporter(useAbsolutePaths: true).render(report).hasPrefix("\(root)/Sources/Survived.swift:"))
        #expect(try XcodeReporter(useAbsolutePaths: false).render(report).hasPrefix("Sources/Survived.swift:"))
    }

    @Test("History keeps a zero wall clock and skips a negative one")
    func zeroWallClockAccepted() throws {
        let root = TestTemp.root.appendingPathComponent("MutantKit-RunHistoryZero-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (name, seconds) in [("zero", "0"), ("negative", "-1")] {
            try Data("""
            {"schemaVersion":2,"scope":"whole","planID":"\(name)","finishedAt":"2024-01-01T00:00:00Z",
             "integrityPassed":true,"testedScore":0.5,"wallClockSeconds":\(seconds),"toolVersion":"t"}
            """.utf8).write(to: root.appendingPathComponent("\(name).json"))
        }
        let loaded = try RunHistoryStore(root: root).load()
        #expect(loaded.count == 1)
        #expect(loaded.first?.wallClockSeconds == 0)
    }
}
