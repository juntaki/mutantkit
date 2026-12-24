@testable import CLI
import Foundation
@testable import MutationModel
import Testing

/// The shared loader every command uses for a path a person typed.
@Suite("UserFile")
struct UserFileTests {
    private struct Specific: Error, CustomStringConvertible { var description: String { "specific message" } }

    private func scratch() throws -> URL {
        let url = TestTemp.root.appendingPathComponent("MutantKit-UserFileTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("A missing file is named with its role, path and remedy")
    func missing() throws {
        let path = try scratch().appendingPathComponent("nope.yml").path

        let error = #expect(throws: UserFileError.self) { try UserFile.data(at: path, role: "configuration", remedy: "Fix it.") }

        #expect(try #require(error).description == "No configuration at \(path). Fix it.")
    }

    @Test("A directory is called a directory, not a Foundation error")
    func directory() throws {
        let dir = try scratch().path

        let error = #expect(throws: UserFileError.self) { try UserFile.text(at: dir, role: "rules file", remedy: "Fix it.") }

        #expect(try #require(error).description == "\(dir) is a directory, not a rules file. Fix it.")
    }

    @Test("A file that does not decode is named; any other decode error stays specific")
    func decodeErrors() throws {
        let url = try scratch().appendingPathComponent("x.json")
        try Data("{}".utf8).write(to: url)

        let named = #expect(throws: UserFileError.self) {
            try UserFile.decoded(at: url.path, role: "plan", remedy: "Fix it.") { _ in
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "x"))
            }
        }
        #expect(try #require(named).description.hasPrefix("\(url.path) is not a MutantKit plan"))

        let specific = #expect(throws: Specific.self) {
            try UserFile.decoded(at: url.path, role: "plan", remedy: "Fix it.") { _ in throw Specific() }
        }
        #expect(specific != nil)
    }

    @Test("Bytes that are not UTF-8 are reported as unreadable text, not a crash")
    func notUTF8() throws {
        let url = try scratch().appendingPathComponent("bad.txt")
        try Data([0xFF, 0xFE, 0xFD]).write(to: url)

        let error = #expect(throws: UserFileError.self) { try UserFile.text(at: url.path, role: "rules file", remedy: "") }

        #expect(try #require(error).description.hasPrefix("Could not read the rules file at \(url.path)"))
    }

    @Test("A directory passed as --config is named through the configuration loader")
    func configDirectory() throws {
        let dir = try scratch()

        let error = #expect(throws: UserFileError.self) {
            try ConfigurationLoader.load(explicitPath: dir.path, projectRoot: dir)
        }

        #expect(try #require(error).description.contains("is a directory, not a configuration."))
    }

    @Test("--plan failures in trust and verify-run keep distinct --json codes", arguments: ["trust", "verify-run"])
    func planJSONCodes(command: String) throws {
        let dir = try scratch()
        let report = dir.appendingPathComponent("report.json")
        let plan = makePlan(mutations: [try makeAnchoredPoint()])
        try makeReport(plan: plan, results: []).encoded().write(to: report)
        let junk = dir.appendingPathComponent("junk.json")
        try Data("not json".utf8).write(to: junk)
        func code(for plan: String) throws -> String? {
            let args = command == "trust"
                ? [command, "--report", report.path, "--plan", plan, "--json", "--project-root", dir.path]
                : [command, report.path, "--plan", plan, "--json", "--project-root", dir.path]
            let (_, output) = try Acceptance.run(args, in: dir)
            let json = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any], "\(output)")
            return (json["error"] as? [String: Any])?["code"] as? String
        }

        #expect(try code(for: dir.appendingPathComponent("missing.json").path) == "planUnreadable")
        #expect(try code(for: junk.path) == "planMalformed")
    }

    @Test("migrate --from-muter names a missing Muter configuration")
    func migrateMissing() throws {
        let dir = try scratch()
        let missing = dir.appendingPathComponent("muter.conf.yml").path

        let (exitCode, output) = try Acceptance.run(["migrate", "--from-muter", missing, "--dry-run"], in: dir)

        #expect(exitCode == MutantKitExit.operationalError)
        #expect(output.contains("No Muter configuration at \(missing)."))
    }
}
