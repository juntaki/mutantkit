@testable import CLI
import Foundation
import MutationModel
import Testing

/// A detection that failed has to say why: two containers, an unreadable
/// directory and an unrecognized one are different problems with different fixes.
@Suite("Project detection failures are reported, not collapsed into 'not detected'")
struct ProjectDetectionFailureReportTests {
    private func makeDirectory(_ entries: [String]) throws -> URL {
        let directory = TestTemp.root.appendingPathComponent("detection-report-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for entry in entries {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(entry), withIntermediateDirectories: true
            )
        }
        return directory
    }

    private func summary(of root: URL) async -> String {
        await ProjectDetectionPlan.detect(root: root).summaryLines.joined(separator: "\n")
    }

    @Test("init/setup name the ambiguous containers")
    func ambiguous() async throws {
        let directory = try makeDirectory(["A.xcodeproj", "B.xcodeproj"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = await summary(of: directory)
        #expect(text.contains("more than one .xcodeproj (A.xcodeproj, B.xcodeproj)"))
    }

    @Test("init/setup report an unreadable directory as such")
    func unreadable() async {
        let missing = TestTemp.root.appendingPathComponent("missing-\(UUID().uuidString)")
        let text = await summary(of: missing)
        #expect(text.contains("Could not list \(missing.path)"))
    }

    @Test("init/setup keep 'nothing recognized' distinct from ambiguity")
    func nothingRecognized() async throws {
        let directory = try makeDirectory([])
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = await summary(of: directory)
        #expect(text.contains("No Swift project found in"))
        #expect(!text.contains("ambiguous"))
    }

    @Test("The failed-resolution remedy names the ambiguous containers")
    func readinessRemedy() async throws {
        let directory = try makeDirectory(["A.xcodeproj", "B.xcodeproj"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let outcome = try await ReadinessCheck.run(root: directory, configuration: Configuration(), skipBuild: true)
        let remedies = outcome.diagnosis.items.filter { $0.status == .failure }.compactMap(\.remedy)
        #expect(remedies.contains { $0.contains("A.xcodeproj, B.xcodeproj") })
    }
}
