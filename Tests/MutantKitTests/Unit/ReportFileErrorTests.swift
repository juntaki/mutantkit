import ArgumentParser
@testable import CLI
import Foundation
import MutationModel
import Testing

/// `--report` / `--baseline` are typed by a person: a missing or non-report
/// file must name the path and the remedy, not a Foundation or Codable
/// description.
@Suite("Report file errors")
struct ReportFileErrorTests {
    private let remedy = "Check --report points at a real report.json written by `mutantkit run`."

    private func message(for underlying: Error) -> String {
        UserFileError(path: "out/report.json", role: "report", remedy: remedy, underlying: underlying).description
    }

    @Test("A missing report is named with its path and the remedy")
    func missingReport() {
        let text = message(for: CocoaError(.fileReadNoSuchFile))

        #expect(text == "No report at out/report.json. \(remedy)")
    }

    @Test("A file that is not report JSON is named instead of surfacing a decoding error")
    func notAReport() {
        let text = message(for: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "x")))

        #expect(text.contains("out/report.json is not a MutantKit report"))
        #expect(text.contains(remedy))
        #expect(!text.contains("DecodingError"))
    }

    @Test("Other read failures keep the file-system reason and the path")
    func unreadable() {
        let text = message(for: CocoaError(.fileReadNoPermission))

        #expect(text.hasPrefix("Could not read the report at out/report.json: "))
    }

    @Test("Loading a missing report on the text path fails with the operational exit code")
    func loadMissingReport() throws {
        let path = TestTemp.root.appendingPathComponent("MutantKit-ReportFileErrorTests-\(UUID().uuidString).json").path

        let error = #expect(throws: ExitCode.self) { try RunReport.load(path: path, json: false) }

        #expect(try #require(error).rawValue == MutantKitExit.operationalError)
    }

    // MARK: - report-consuming commands (real binary, text path)

    private func scratch() throws -> URL {
        let url = TestTemp.root.appendingPathComponent("MutantKit-ReportFileErrorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test(
        "trust and verify-run name a missing report instead of printing a Foundation error",
        arguments: ["trust", "verify-run"]
    )
    func missingReportIsNamed(command: String) throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("nosuch-report.json").path

        let (exitCode, output) = try Acceptance.run(
            command == "trust"
                ? [command, "--report", missing, "--project-root", dir.path]
                : [command, missing, "--project-root", dir.path],
            in: dir
        )

        #expect(exitCode == MutantKitExit.operationalError)
        #expect(output.contains("No report at \(missing)."))
        #expect(!output.contains("NSCocoaErrorDomain"))
        // verify-run takes the report positionally: never tell the user to fix a --report flag it lacks.
        #expect(command == "trust" || !output.contains("--report"))
    }

    @Test("A missing plan on the text path fails with the operational exit code, not a raw error")
    func missingPlanTextPath() throws {
        let path = TestTemp.root.appendingPathComponent("MutantKit-ReportFileErrorTests-\(UUID().uuidString).json").path

        let error = #expect(throws: ExitCode.self) { try PlanFile.load(path: path, json: false) }

        #expect(try #require(error).rawValue == MutantKitExit.operationalError)
    }
}
