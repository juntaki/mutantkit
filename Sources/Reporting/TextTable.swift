// Foundation is needed off Darwin only.
#if !canImport(Darwin)
    import Foundation
#endif

/// The single place column layout for human-readable text is decided.
///
/// Column widths come from the *content* (header and every cell), measured
/// in terminal display columns — so East Asian wide characters and combining
/// marks line up — never from a literal. Hand-rolling `padding(toLength:)`,
/// `String(format: "%-8s")` or `String(repeating: " ", count: N)` in output
/// code is what let the `history` header and its rows drift apart; the
/// structural guard `CLITextPresentationGuardTests` rejects new occurrences.
///
/// Truncation rule: a column may set `maxWidth`. A cell wider than that is
/// cut to `maxWidth` display columns, ending in `…`. Nothing is truncated
/// unless a column asks for it.
public struct TextTable {
    public enum Alignment: Sendable { case left, right }

    public struct Column: Sendable {
        public var header: String
        public var alignment: Alignment
        public var minWidth: Int
        public var maxWidth: Int?

        public init(_ header: String = "", alignment: Alignment = .left, minWidth: Int = 0, maxWidth: Int? = nil) {
            self.header = header
            self.alignment = alignment
            self.minWidth = minWidth
            self.maxWidth = maxWidth
        }
    }

    /// One cell. `style` (e.g. an ANSI colour) is applied to the already
    /// padded text, so escape codes never take part in width measurement.
    public struct Cell {
        public var text: String
        public var style: ((String) -> String)?

        public init(_ text: String, style: ((String) -> String)? = nil) {
            self.text = text
            self.style = style
        }
    }

    public var columns: [Column]
    public var rows: [[Cell]] = []
    /// Printed before every line.
    public var indent: String
    public var separator: String
    /// When false the header line is omitted (label/value lists).
    public var showsHeader: Bool

    public init(columns: [Column], indent: String = "", separator: String = "  ", showsHeader: Bool = true) {
        self.columns = columns
        self.indent = indent
        self.separator = separator
        self.showsHeader = showsHeader
    }

    public mutating func addRow(_ cells: [String]) {
        rows.append(cells.map { Cell($0) })
    }

    public mutating func addRow(cells: [Cell]) {
        rows.append(cells)
    }

    /// Lines without a trailing newline. The last column is never padded, so
    /// no line ends in whitespace.
    public func render() -> [String] {
        let widths = columns.indices.map(width(ofColumn:))
        var lines: [String] = []
        if showsHeader {
            lines.append(line(columns.indices.map { Cell(Self.fit(columns[$0].header, to: widths[$0])) }, widths: widths))
        }
        for row in rows {
            lines.append(line(columns.indices.map { index in
                index < row.count ? row[index] : Cell("")
            }, widths: widths))
        }
        return lines
    }

    /// Blank text as wide as everything left of column `index` (indent,
    /// earlier columns and separators): continuation lines that must sit under
    /// that column use this instead of a literal count.
    public func offset(ofColumn index: Int) -> String {
        var total = Self.displayWidth(indent)
        for earlier in 0 ..< index { total += width(ofColumn: earlier) + Self.displayWidth(separator) }
        return String(repeating: " ", count: total)
    }

    public func rendered() -> String { render().joined(separator: "\n") }

    // MARK: - Layout

    private func width(ofColumn index: Int) -> Int {
        let column = columns[index]
        var width = max(column.minWidth, showsHeader ? Self.displayWidth(column.header) : 0)
        for row in rows where index < row.count {
            width = max(width, Self.displayWidth(Self.fit(row[index].text, to: column.maxWidth)))
        }
        if let maxWidth = column.maxWidth { width = min(width, maxWidth) }
        return width
    }

    private func line(_ cells: [Cell], widths: [Int]) -> String {
        var out = ""
        // Trailing empty cells print nothing, not a separator or padding.
        let lastPrinted = cells.lastIndex { !$0.text.isEmpty } ?? -1
        if lastPrinted < 0 { return "" }
        for index in columns.indices where index <= lastPrinted {
            let column = columns[index]
            let cell = cells[index]
            let isLast = index == lastPrinted || index == columns.indices.last
            let text = Self.fit(cell.text, to: widths[index])
            var padded = text
            let gap = widths[index] - Self.displayWidth(text)
            if gap > 0, !(isLast && column.alignment == .left) {
                let fill = String(repeating: " ", count: gap)
                padded = column.alignment == .right ? fill + text : text + fill
            }
            if let style = cell.style, !text.isEmpty { padded = style(padded) }
            out += (index == 0 ? "" : separator) + padded
        }
        return indent + out
    }

    // MARK: - Measurement (also used by callers that wrap text)

    /// Cuts `text` to at most `limit` display columns, ending in `…` when it
    /// had to be cut. `nil` limit leaves it unchanged.
    public static func fit(_ text: String, to limit: Int?) -> String {
        guard let limit, displayWidth(text) > limit else { return text }
        guard limit > 0 else { return "" }
        var out = ""
        var used = 0
        for character in text {
            let w = displayWidth(of: character)
            if used + w > limit - 1 { break }
            out.append(character)
            used += w
        }
        return out + "…"
    }

    public static func displayWidth(_ text: String) -> Int {
        text.reduce(0) { $0 + displayWidth(of: $1) }
    }

    private static func displayWidth(of character: Character) -> Int {
        var width = 0
        for scalar in character.unicodeScalars {
            let v = scalar.value
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .format, .control:
                continue
            default:
                break
            }
            if v == 0x200D || (0xFE00 ... 0xFE0F).contains(v) { continue }
            width = max(width, isWide(v) ? 2 : 1)
        }
        // An emoji cluster (ZWJ sequence, VS16) is one two-column glyph.
        if character.unicodeScalars.count > 1, character.unicodeScalars.contains(where: { $0.value == 0xFE0F || $0.value == 0x200D }) {
            return 2
        }
        return width
    }

    private static func isWide(_ v: UInt32) -> Bool {
        switch v {
        case 0x231A ... 0x231B, 0x23E9 ... 0x23F3, 0x2705 ... 0x2705, 0x26A1 ... 0x26A1, 0x274C ... 0x274C,
             0x2753 ... 0x2755, 0x2B50 ... 0x2B50, 0x1F680 ... 0x1F6FF, 0x1FA70 ... 0x1FAFF,
             0x1100 ... 0x115F, 0x2E80 ... 0x303E, 0x3041 ... 0x33FF, 0x3400 ... 0x4DBF,
             0x4E00 ... 0x9FFF, 0xA000 ... 0xA4CF, 0xAC00 ... 0xD7A3, 0xF900 ... 0xFAFF,
             0xFE30 ... 0xFE6F, 0xFF00 ... 0xFF60, 0xFFE0 ... 0xFFE6,
             0x1F300 ... 0x1F64F, 0x1F900 ... 0x1F9FF, 0x20000 ... 0x3FFFD:
            return true
        default:
            return false
        }
    }
}
