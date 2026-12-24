@testable import CLI
import Foundation
import Reporting
import Testing

@Suite("TextTable: one shared column layout")
struct TextTableTests {
    @Test("Widths come from the content and every column lines up with its header")
    func widthsFromContent() {
        var table = TextTable(columns: [.init("NAME"), .init("COUNT", alignment: .right), .init("NOTE")])
        table.addRow(["a", "7", "x"])
        table.addRow(["a-much-longer-name", "12345", "y"])
        let lines = table.render()
        #expect(lines == [
            "NAME                COUNT  NOTE",
            "a                       7  x",
            "a-much-longer-name  12345  y"
        ])
    }

    @Test("Wide characters count as two columns, combining marks as none")
    func wideCharacters() {
        #expect(TextTable.displayWidth("日本語") == 6)
        #expect(TextTable.displayWidth("e\u{0301}") == 1)
        var table = TextTable(columns: [.init("A"), .init("B")])
        table.addRow(["日本語", "x"])
        table.addRow(["abc", "y"])
        let lines = table.render()
        // "日本語" is 6 columns, so "abc" is padded with 3 and B starts in column 8 on both rows.
        #expect(lines[1] == "日本語  x")
        #expect(lines[2] == "abc     y")
    }

    @Test("A column's maxWidth truncates with an ellipsis, by display width")
    func truncation() {
        #expect(TextTable.fit("abcdefghij", to: 5) == "abcd…")
        #expect(TextTable.fit("日本語日本語", to: 5) == "日本…")
        #expect(TextTable.fit("short", to: 5) == "short")
        var table = TextTable(columns: [.init("K", maxWidth: 6), .init("V")])
        table.addRow(["abcdefghij", "1"])
        #expect(table.render() == ["K       V", "abcde…  1"])
    }

    @Test("No rendered line ends in whitespace, and styles do not affect padding")
    func noTrailingWhitespaceAndStyledCells() {
        var table = TextTable(columns: [.init("A"), .init("B")], showsHeader: false)
        table.addRow(cells: [.init("x", style: { "<\($0)>" }), .init("")])
        table.addRow(["longer", "z"])
        let lines = table.render()
        #expect(lines == ["<x>", "longer  z"])
        #expect(lines.allSatisfy { !$0.hasSuffix(" ") })
        #expect(TextTable.displayWidth("⚡✅") == 4)
        // The padding of a styled cell before an empty last cell is dropped too.
        #expect(lines[0] == "<x>")
    }

    @Test("An all-empty row renders as an empty line")
    func emptyRow() {
        var table = TextTable(columns: [.init(), .init()], indent: "  ", showsHeader: false)
        table.addRow(["", ""])
        #expect(table.render() == [""])
    }

    @Test("offset(ofColumn:) is blank text as wide as everything before that column")
    func continuationOffset() {
        var table = TextTable(columns: [.init(), .init(), .init()], indent: "  ", separator: " ", showsHeader: false)
        table.addRow(["✓", "source.anchors", "detail"])
        #expect(table.offset(ofColumn: 2) == String(repeating: " ", count: 2 + 1 + 1 + "source.anchors".count + 1))
    }

    @Test("history: every column of every row ends where its header ends")
    func historyAlignment() throws {
        func record(tested: Double?, killed: Int?, integrity: Bool, scope: String) -> String {
            let score = tested.map { "\($0)" } ?? "null"
            let kills = killed.map { "\($0)" } ?? "null"
            return """
            {"schemaVersion":2,"runID":"r","planID":"p","workUnitID":"w","scope":"\(scope)",
            "finishedAt":"2026-01-02T03:04:05Z","integrityPassed":\(integrity),
            "testedScore":\(score),"effectiveScore":\(score),"killed":\(kills),"survived":\(kills),"noCoverage":\(kills),
            "wallClockSeconds":1234.4,"toolVersion":"t"}
            """
        }
        let json = "[" + [
            record(tested: 0.5, killed: 12345, integrity: true, scope: "whole"),
            record(tested: nil, killed: nil, integrity: false, scope: "partial"),
            record(tested: 1, killed: 7, integrity: true, scope: "diff")
        ].joined(separator: ",") + "]"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = try decoder.decode([RunHistoryRecord].self, from: Data(json.utf8))
        let lines = HistoryCommand.renderTable(records).split(separator: "\n").map(String.init)
        #expect(lines.count == 4)
        let header = lines[0]
        func start(of word: String, in line: String) -> Int? {
            line.range(of: word).map { line.distance(from: line.startIndex, to: $0.lowerBound) }
        }
        func end(of word: String, in line: String) -> Int? {
            line.range(of: word).map { line.distance(from: line.startIndex, to: $0.upperBound) }
        }
        for row in lines.dropFirst() {
            // Right-aligned numeric columns end exactly where their header ends.
            for column in ["TESTED", "EFFECTIVE", "KILLED", "SURVIVED", "NO-COV", "RUNTIME"] {
                let headerEnd = try #require(end(of: column, in: header))
                let character = row[row.index(row.startIndex, offsetBy: headerEnd - 1)]
                #expect(character != " ", "\(column) ends at \(headerEnd) in: \(row)")
                let next = row.index(row.startIndex, offsetBy: min(headerEnd, row.count))
                #expect(headerEnd >= row.count || row[next] == " ", "\(column) overruns in: \(row)")
            }
            // Left-aligned columns start where their header starts.
            for column in ["INTEGRITY", "SCOPE"] {
                let headerStart = try #require(start(of: column, in: header))
                let before = row[row.index(row.startIndex, offsetBy: headerStart - 1)]
                let first = row[row.index(row.startIndex, offsetBy: headerStart)]
                #expect(before == " " && first != " ", "\(column) misaligned in: \(row)")
            }
        }
    }
}
