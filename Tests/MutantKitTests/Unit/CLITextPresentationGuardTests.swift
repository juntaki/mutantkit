import Foundation
import Testing

/// Column layout is decided in one place, `TextTable`. Hand-written padding
/// (`padding(toLength:)`, `%-12s`, `String(repeating: " ", count: N)`) is what
/// let the `history` header and rows drift apart; this rejects new ones.
@Suite("CLITextPresentationGuard")
struct CLITextPresentationGuardTests {
    /// Directories whose text output is for people.
    private static let scanned = ["Sources/CLI", "Sources/Reporting"]
    /// The formatter itself, and the one indentation helper that is not a table.
    private static let allowedRepeatingSpaces: Set<String> = ["Sources/Reporting/TextTable.swift"]
    private static let allowedIndentationLine = "String(repeating: \" \", count: width) + styled(text)"
    private static let forbiddenPatterns: [(String, String)] = [
        ("padding(toLength:)", #"\.padding\(\s*toLength:"#),
        ("printf-style fixed-width string", #"%-?[1-9][0-9]*(?:\.[0-9]+)?[sSdf@]"#),
        ("leftPadded/rightPadded", #"\b(?:left|right)Padded\("#)
    ]
    private static let repeatingSpacesPattern = #"String\(repeating:\s*" ",\s*count:"#

    @Test("Sources/CLI and Sources/Reporting hand-roll no column padding outside TextTable")
    func noHandRolledTables() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let forbidden = try Self.forbiddenPatterns.map { ($0.0, try NSRegularExpression(pattern: $0.1)) }
        let repeatingSpaces = try NSRegularExpression(pattern: Self.repeatingSpacesPattern)
        var offenders: [String] = []
        var scannedFiles = 0
        for directory in Self.scanned {
            let enumerator = try #require(FileManager.default.enumerator(
                at: root.appendingPathComponent(directory), includingPropertiesForKeys: nil
            ))
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                scannedFiles += 1
                let relative = String(url.path.dropFirst(root.path.count + 1))
                let text = try String(contentsOf: url, encoding: .utf8)
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let code = String(line)
                    if code.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                    let range = NSRange(code.startIndex..., in: code)
                    for (name, regex) in forbidden where regex.firstMatch(in: code, range: range) != nil {
                        offenders.append("\(relative):\(index + 1) \(name)")
                    }
                    if !Self.allowedRepeatingSpaces.contains(relative), !code.contains(Self.allowedIndentationLine),
                       repeatingSpaces.firstMatch(in: code, range: range) != nil {
                        offenders.append("\(relative):\(index + 1) hard-coded space run")
                    }
                }
            }
        }
        #expect(scannedFiles > 30, "the scan must actually see the source (saw \(scannedFiles) files)")
        #expect(offenders.isEmpty, "use TextTable for columns: \(offenders)")
    }
}
