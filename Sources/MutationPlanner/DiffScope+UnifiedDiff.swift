import Foundation

public extension DiffScope {
    /// Why a patch could not be read into a scope. A diff the parser cannot
    /// account for in full is an error, never a smaller scope: a scope that
    /// silently drops a file or hunk plans a PR run that skips changed code.
    struct ParseError: Error, Equatable, CustomStringConvertible, Sendable {
        /// 1-based line of the patch text the problem was found on.
        public let line: Int
        public let reason: String

        public var description: String { "Unreadable diff at line \(line): \(reason)" }
    }

    /// Parses `git diff --unified=0 --src-prefix=a/ --dst-prefix=b/` output.
    ///
    /// The one patch reader. Text in, data out — no subprocess. It reads the
    /// post-image side only, because a mutation can only be planned against
    /// lines that still exist.
    ///
    /// The reader tracks explicit patch state: inside a hunk it consumes exactly
    /// the line counts the header declared, so an added source line that looks
    /// like a header (`++ x` becomes `+++ x`) is content, not a file. Paths are
    /// decoded losslessly (git's C-style quoting with octal escapes) and must
    /// carry the `b/` post-image prefix; deletion-only hunks and deleted files
    /// are valid and contribute nothing. Truncated hunks, malformed or
    /// overflowing hunk headers, hunks without a file, a `---`/`+++` pair with no
    /// hunk, combined diffs and unknown lines throw `ParseError`.
    static func parse(unifiedDiff text: String) throws -> DiffScope {
        var reader = UnifiedDiffReader()
        var lines = Array(text.utf8).split(separator: 0x0A, omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        for (index, line) in lines.enumerated() {
            try reader.consume(line, number: index + 1)
        }
        return try DiffScope(changedLines: reader.finish(lineCount: lines.count))
    }
}

private struct UnifiedDiffReader {
    private struct HunkHeader {
        let oldCount: Int
        let newStart: Int
        let newCount: Int
    }

    private enum Target { case none, deleted, file(String) }

    private var changed: [String: [Range<Int>]] = [:]
    private var target = Target.none
    private var sawMinusHeader = false
    /// A `---`/`+++` pair was read and no hunk has followed yet. git never
    /// emits one without a hunk (mode-only, rename-only, binary and empty-file
    /// changes carry no such pair), so a bare pair is a truncated patch.
    private var headerAwaitingHunk = false
    private var remainingOld = 0
    private var remainingNew = 0
    private var inHunk: Bool { remainingOld > 0 || remainingNew > 0 }
    /// Whether the previous line was a hunk body line, so a
    /// `\ No newline at end of file` marker is legal.
    private var markerAllowed = false

    /// Extended header lines git emits between `diff --git` and the hunks.
    private static let knownHeaders = [
        "index ", "old mode ", "new mode ", "deleted file mode ", "new file mode ",
        "similarity index ", "dissimilarity index ", "rename from ", "rename to ",
        "copy from ", "copy to ", "Binary files "
    ]

    mutating func consume(_ line: ArraySlice<UInt8>, number: Int) throws {
        if inHunk { return try consumeBody(line, number: number) }
        let text = String(decoding: line, as: UTF8.self)
        func fail(_ reason: String) -> DiffScope.ParseError { .init(line: number, reason: reason) }

        if text.hasPrefix("\\") {
            guard markerAllowed else { throw fail("no-newline marker outside a hunk body") }
            markerAllowed = false
            return
        }
        markerAllowed = false

        if headerAwaitingHunk, text.hasPrefix("diff --git ") || text.hasPrefix("--- ") {
            throw fail("file header without any hunk (truncated patch)")
        }

        if text.hasPrefix("diff --git ") {
            target = .none
            sawMinusHeader = false
        } else if text.hasPrefix("diff --cc ") || text.hasPrefix("diff --combined ") || text.hasPrefix("@@@") {
            throw fail("combined diffs are not supported")
        } else if text.hasPrefix("--- ") {
            target = .none
            sawMinusHeader = true
        } else if text.hasPrefix("+++ ") {
            guard sawMinusHeader else { throw fail("'+++' header without '---'") }
            target = try Self.postImageTarget(String(text.dropFirst(4)), number: number)
            headerAwaitingHunk = true
        } else if text.hasPrefix("@@ ") {
            try beginHunk(text, number: number)
        } else if !Self.knownHeaders.contains(where: text.hasPrefix) {
            throw fail("unrecognised line outside a hunk: \(text.prefix(60))")
        }
    }

    private mutating func consumeBody(_ line: ArraySlice<UInt8>, number: Int) throws {
        func fail(_ reason: String) -> DiffScope.ParseError { .init(line: number, reason: reason) }
        switch line.first {
        case UInt8(ascii: " "):
            guard remainingOld > 0, remainingNew > 0 else { throw fail("context line beyond the declared hunk size") }
            remainingOld -= 1
            remainingNew -= 1
        case UInt8(ascii: "-"):
            guard remainingOld > 0 else { throw fail("removed line beyond the declared hunk size") }
            remainingOld -= 1
        case UInt8(ascii: "+"):
            guard remainingNew > 0 else { throw fail("added line beyond the declared hunk size") }
            remainingNew -= 1
        case UInt8(ascii: "\\"):
            guard markerAllowed else { throw fail("no-newline marker outside a hunk body") }
            markerAllowed = false
            return
        default:
            throw fail("line inside a hunk is not a context, added or removed line")
        }
        markerAllowed = true
    }

    private mutating func beginHunk(_ header: String, number: Int) throws {
        func fail(_ reason: String) -> DiffScope.ParseError { .init(line: number, reason: reason) }
        guard let hunk = Self.hunkHeader(header) else { throw fail("malformed hunk header: \(header.prefix(60))") }
        headerAwaitingHunk = false
        switch target {
        case .none: throw fail("hunk before any post-image file header")
        case .deleted: break
        case let .file(path):
            if hunk.newCount > 0 {
                let (end, overflow) = hunk.newStart.addingReportingOverflow(hunk.newCount)
                guard hunk.newStart >= 1, !overflow else { throw fail("hunk range out of bounds") }
                changed[path, default: []].append(hunk.newStart ..< end)
            }
        }
        remainingOld = hunk.oldCount
        remainingNew = hunk.newCount
    }

    func finish(lineCount: Int) throws -> [String: [Range<Int>]] {
        guard !inHunk else {
            throw DiffScope.ParseError(line: lineCount, reason: "diff ends inside a hunk (truncated output)")
        }
        guard !headerAwaitingHunk else {
            throw DiffScope.ParseError(line: lineCount, reason: "file header without any hunk (truncated patch)")
        }
        return changed
    }

    // MARK: - Header decoding

    private static func hunkHeader(_ header: String) -> HunkHeader? {
        // `@@ -a[,b] +c[,d] @@ [section]`
        let fields = header.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
        guard fields.count >= 4, fields[0] == "@@", fields[3] == "@@",
              let old = range(fields[1], sign: "-"), let new = range(fields[2], sign: "+")
        else { return nil }
        return HunkHeader(oldCount: old.count, newStart: new.start, newCount: new.count)
    }

    /// `-12,3` / `+14` — an omitted count means one line. Digits only, so a bare
    /// sign, a negative or an empty count is rejected rather than defaulted.
    private static func range(_ token: Substring, sign: Character) -> (start: Int, count: Int)? {
        guard token.first == sign else { return nil }
        let parts = token.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }),
              let start = Int(parts[0]), let count = parts.count == 2 ? Int(parts[1]) : 1
        else { return nil }
        return (start, count)
    }

    /// The `+++` operand: `/dev/null`, `b/<path>`, or a quoted `"b/<path>"`.
    private static func postImageTarget(_ operand: String, number: Int) throws -> Target {
        func fail(_ reason: String) -> DiffScope.ParseError { .init(line: number, reason: reason) }
        // git marks a label containing a space with one trailing tab, quoted or not.
        var label = operand
        if label.hasSuffix("\t") { label.removeLast() }
        var path = label
        if label.hasPrefix("\"") { path = try unquote(label, number: number) }
        if path == "/dev/null" { return .deleted }
        guard !path.unicodeScalars.contains("\u{FFFD}") else { throw fail("post-image path is not valid UTF-8") }
        guard path.hasPrefix("b/"), path.count > 2 else {
            throw fail("post-image path lacks the 'b/' prefix: \(operand.prefix(60))")
        }
        return .file(String(path.dropFirst(2)))
    }

    /// Decodes git's C-style quoting (`\t`, `\"`, `\\`, `\ooo` octal bytes).
    private static func unquote(_ operand: String, number: Int) throws -> String {
        func fail(_ reason: String) -> DiffScope.ParseError { .init(line: number, reason: reason) }
        let bytes = Array(operand.utf8)
        guard bytes.count >= 2, bytes.last == UInt8(ascii: "\"") else { throw fail("unterminated quoted path") }
        let simple: [UInt8: UInt8] = [
            UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "f"): 12, UInt8(ascii: "n"): 10,
            UInt8(ascii: "r"): 13, UInt8(ascii: "t"): 9, UInt8(ascii: "v"): 11,
            UInt8(ascii: "\\"): UInt8(ascii: "\\"), UInt8(ascii: "\""): UInt8(ascii: "\"")
        ]
        var out: [UInt8] = []
        var index = 1
        let end = bytes.count - 1
        while index < end {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "\\") else {
                guard byte != UInt8(ascii: "\"") else { throw fail("unescaped quote inside a quoted path") }
                out.append(byte)
                index += 1
                continue
            }
            index += 1
            guard index < end else { throw fail("dangling escape in a quoted path") }
            if let value = simple[bytes[index]] {
                out.append(value)
                index += 1
            } else if (UInt8(ascii: "0") ... UInt8(ascii: "3")).contains(bytes[index]), index + 2 < end {
                let digits = bytes[index ..< index + 3].map { Int($0) - 48 }
                guard digits.allSatisfy({ (0 ... 7).contains($0) }) else { throw fail("invalid octal escape in a quoted path") }
                out.append(UInt8(digits[0] * 64 + digits[1] * 8 + digits[2]))
                index += 3
            } else {
                throw fail("invalid escape in a quoted path")
            }
        }
        guard let decoded = String(bytes: out, encoding: .utf8) else { throw fail("quoted path is not valid UTF-8") }
        return decoded
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0" ... "9").contains(self) }
}
