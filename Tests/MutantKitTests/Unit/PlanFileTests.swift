@testable import CLI
import Foundation
@testable import MutationModel
import Testing

/// `--plan` is typed by a person, so every way it can be wrong must name the
/// path and say what to do, not surface a Foundation or Codable description.
@Suite("Plan file loading")
struct PlanFileTests {
    private func scratch() throws -> URL {
        let url = TestTemp.root.appendingPathComponent("MutantKit-PlanFileTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("A missing plan names the path and says how to create one")
    func missingPlan() throws {
        let path = try scratch().appendingPathComponent("plan.json").path

        let error = #expect(throws: UserFileError.self) { try PlanFile.load(path: path) }

        let message = try #require(error).description
        #expect(message.contains(path))
        #expect(message.contains("mutantkit plan"))
        #expect(!message.contains("NSCocoaErrorDomain"))
    }

    @Test("A file that is not a plan names the path instead of a decoding error")
    func nonPlanFile() throws {
        let url = try scratch().appendingPathComponent("rules.txt")
        try "file:Sources/Foo.swift\n".write(to: url, atomically: true, encoding: .utf8)

        let error = #expect(throws: UserFileError.self) { try PlanFile.load(path: url.path) }

        let message = try #require(error).description
        #expect(message.contains(url.path))
        #expect(!message.contains("DecodingError"))
    }

    @Test("A directory passed as the plan is reported as unreadable with its path")
    func directoryAsPlan() throws {
        let directory = try scratch()

        let error = #expect(throws: UserFileError.self) { try PlanFile.load(path: directory.path) }

        #expect(try #require(error).description.contains(directory.path))
    }

    @Test("A real plan loads")
    func validPlan() throws {
        let point = try makeAnchoredPoint()
        let plan = makePlan(mutations: [point])
        let url = try scratch().appendingPathComponent("plan.json")
        try plan.encoded().write(to: url)

        #expect(try PlanFile.load(path: url.path).planID == plan.planID)
    }
}
