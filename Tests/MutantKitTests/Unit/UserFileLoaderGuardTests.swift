import Foundation
import Testing

/// Every path a person types on the command line is read through `UserFile`,
/// so a missing, unreadable, directory or wrong-format file always yields the
/// same named message. A CLI source that reads a file directly must be listed
/// here with the reason it is not a user-supplied path.
@Suite("UserFileLoaderGuard")
struct UserFileLoaderGuardTests {
    /// File -> the exact expressions allowed there, each a read of something
    /// that is not a path the user typed. A new read in the same file is not
    /// covered; "*" exempts the whole file (the loader itself).
    private static let allowed: [String: [String]] = [
        "Sources/CLI/UserFile.swift": ["*"],
        // reads /proc/meminfo
        "Sources/CLI/ResourceSnapshot.swift": ["contentsOfFile: \"/proc/meminfo\""],
        // MutantKit's own run manifest under .mutantkit/
        "Sources/CLI/RunManifest.swift": ["from: Data(contentsOf: url)"],
        // MutantKit's own `<checkpoint>.inputs.json` sidecar next to a checkpoint under .mutantkit/ (best-effort, try?)
        "Sources/CLI/CheckpointInputsRecord.swift": ["try? Data(contentsOf: url(forCheckpoint: checkpointURL))"],
        // best-effort probe of default plan locations (try?)
        "Sources/CLI/PlanLocator.swift": ["try? Data(contentsOf: candidate)"],
        // line-counts untracked files git reported
        "Sources/CLI/GitDiff.swift": ["let data = try Data(contentsOf: url)"],
        // project sources named by plan points, under the project root
        "Sources/CLI/Commands/VerifyRunCommand+SourceEvidence.swift": ["Data(contentsOf: root.appendingPathComponent(point.file))"],
        "Sources/CLI/Commands/SchemataRunOrchestration.swift": ["Data(contentsOf: projectRoot.appendingPathComponent(file))"],
        "Sources/CLI/Commands/VerifyCommand.swift": ["Data(contentsOf: root.appendingPathComponent(point.file))"],
        "Sources/CLI/Commands/RunCommand+Reports.swift": ["String(contentsOf: root.appendingPathComponent(relativePath)"],
        "Sources/CLI/Commands/InspectCommand.swift": ["let contents = try? String(contentsOf: url, encoding: .utf8)"]
    ]

    /// Any spelling of a file read. (`append(contentsOf:)` on an array is not one.)
    private static let forbidden = [
        "Data(contentsOf", "String(contentsOf", "NSData(contentsOf", "NSString(contentsOf",
        ".init(contentsOf", "contents(atPath", "forReadingAtPath", "forReadingFrom", "InputStream("
    ]

    /// A call wrapped onto the next line starts with the label itself.
    private static func readsFile(_ code: String) -> Bool {
        forbidden.contains(where: code.contains) || code.hasPrefix("contentsOf:") || code.hasPrefix("contentsOfFile:")
    }

    @Test("Sources/CLI reads user-supplied files only through UserFile")
    func noDirectUserFileReads() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let cli = root.appendingPathComponent("Sources/CLI")
        let enumerator = try #require(FileManager.default.enumerator(at: cli, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let exemptions = Self.allowed[relative] ?? []
            if exemptions.contains("*") { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                if Self.readsFile(code), !exemptions.contains(where: code.contains) {
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }
        #expect(scanned > 30, "the scan must actually see Sources/CLI (saw \(scanned) files)")
        #expect(offenders.isEmpty, "read user paths through UserFile (or list the file with a reason): \(offenders)")
    }

    @Test("Every allow-listed file still exists, so the list cannot rot")
    func allowListIsCurrent() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for path in Self.allowed.keys {
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path), "\(path)")
        }
    }
}
