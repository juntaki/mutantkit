@testable import AppleBuildAdapters
import Foundation
import MutationModel
import Testing

struct XCTestRunLocatorTests {
    @Test("A variant left by an earlier build in the same directory is not a second test run file")
    func ignoresOwnVariants() throws {
        let directory = TestTemp.root.appendingPathComponent("xctestrun-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = directory.appendingPathComponent("Probe_iphonesimulator-arm64.xctestrun")
        try #require((["Target": [String: Any]()] as NSDictionary).write(to: base, atomically: true))
        _ = try XCTestRunLocator.writingVariant(mergingEnvironment: ["A": "1"], into: base)

        let command = CommandRecord(executable: "xcodebuild", arguments: [], workingDirectory: directory.path)
        let found = try XCTestRunLocator.locate(in: directory, command: command)
        #expect(found.lastPathComponent == base.lastPathComponent)
    }
}
