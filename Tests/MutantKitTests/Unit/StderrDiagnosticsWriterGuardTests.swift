import Foundation
@testable import MutationModel
import Testing

/// Every human-facing stderr write goes through `StderrDiagnostics`, so a
/// severity prefix cannot drift site by site again.
@Suite("StderrDiagnosticsWriterGuard")
struct StderrDiagnosticsWriterGuardTests {
    /// Files allowed to name `standardError.write`: the writer itself, and
    /// a standalone probe executable that by design imports no MutantKit
    /// module (so it cannot reach `StderrDiagnostics`).
    private static let allowed: Set<String> = [
        "Sources/MutationModel/StderrDiagnostics.swift",
        "Sources/DirectXCTestInvokeProbe/main.swift"
    ]

    @Test("Sources/ has no raw FileHandle.standardError.write outside the writer")
    func noRawStandardErrorWrites() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let relative = String(url.path.dropFirst(root.path.count + 1))
            if Self.allowed.contains(relative) { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                if code.contains("standardError.write") { offenders.append("\(relative):\(index + 1)") }
            }
        }
        #expect(scanned > 100, "the scan must actually see the source tree (saw \(scanned) files)")
        #expect(offenders.isEmpty, "raw stderr writes; use StderrDiagnostics: \(offenders)")
    }

    @Test("StderrDiagnostics prefixes warning and error, and leaves note and write unprefixed")
    func prefixes() {
        #expect(StderrDiagnostics.formatted(.warning, "x") == "warning: x\n")
        #expect(StderrDiagnostics.formatted(.error, "x") == "error: x\n")
        #expect(StderrDiagnostics.formatted(.note, "x") == "x\n")
    }
}
