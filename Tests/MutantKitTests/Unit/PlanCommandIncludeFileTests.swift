import ArgumentParser
@testable import CLI
import Foundation
import MutationPlanner
import Testing

@Suite("plan --include-file")
struct PlanCommandIncludeFileTests {
    @Test("A file without rules is an operational error; rules load relative to the project root")
    func includeFileLoading() throws {
        let root = TestTemp.root.appendingPathComponent("include-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("# only a comment\n\n".utf8).write(to: root.appendingPathComponent("empty.txt"))
        try Data("decl:Cart\n".utf8).write(to: root.appendingPathComponent("some.txt"))

        #expect(throws: ExitCode(MutantKitExit.operationalError)) {
            _ = try PlanCommand.loadIncludeFilter("empty.txt", root: root)
        }
        let filter = try PlanCommand.loadIncludeFilter("some.txt", root: root)
        #expect(filter.source == "some.txt")
        #expect(filter.rules.rules == [.declaration(["Cart"])])
    }
}
