import Foundation
import MutationModel
import SwiftFrontend

/// One explicit reason to exclude a concrete mutation from execution.
///
/// This is intentionally separate from source excludes: source excludes prevent
/// discovery entirely, while suppression keeps the mutation visible in the plan
/// as `.userRequested`, preserving `discovered == planned + skipped` and making
/// the omission auditable.
public enum MutationSuppressionRule: Sendable, Hashable {
    case mutationID(String)
    case operatorID(String)
    case fileGlob(String)
    case fileLine(file: String, line: Int)
    /// An inclusive range of start lines in one file.
    case fileLines(file: String, lines: ClosedRange<Int>)
    /// A type or member name path; covers everything nested inside it.
    case declaration([String])
    /// A single line, scoped to one operator — what an inline
    /// `// mutantkit:disable-next-line <operatorID>` comment produces (see
    /// `InlineMutationSuppressionScanner`). Distinct from `fileLine`, which
    /// suppresses every operator on that line: an inline comment that names
    /// an operator must not silently also suppress a sibling mutation from
    /// a different operator anchored at the same line.
    case fileLineOperator(file: String, line: Int, operatorID: String)

    fileprivate var description: String {
        switch self {
        case let .mutationID(id): "id:\(id)"
        case let .operatorID(id): "operator:\(id)"
        case let .fileGlob(pattern): "file:\(pattern)"
        case let .fileLine(file, line): "line:\(file):\(line)"
        case let .fileLines(file, lines): "lines:\(file):\(lines.lowerBound)-\(lines.upperBound)"
        case let .declaration(path): "decl:\(path.joined(separator: "."))"
        case let .fileLineOperator(file, line, operatorID): "line:\(file):\(line) operator:\(operatorID)"
        }
    }

    fileprivate func matches(_ point: MutationPoint) -> Bool {
        switch self {
        case let .mutationID(id):
            point.id.rawValue == id
        case let .operatorID(id):
            point.operatorID == id
        case let .fileGlob(pattern):
            // v1 contract (2026-09-12): MutantKit's own `Glob` grammar
            // (`SourceFileWalker.swift`), not POSIX `fnmatch` — a bare `*`
            // never crosses a `/` here, unlike `fnmatch(pattern, path, 0)`
            // without `FNM_PATHNAME`. Deliberately `Glob.matches`, not
            // `Glob.matchesAny`: naming a directory in `file:` does not
            // implicitly cover its contents the way `sources.exclude`'s
            // ancestor convenience does — that is a distinct, additive
            // source-selection-layer semantic this rule does not opt into,
            // so a descendant must be named explicitly (`Sources/Generated/**`).
            Glob.matches(pattern: pattern, path: point.file)
        case let .fileLine(file, line):
            point.file == file && point.line == line
        case let .fileLines(file, lines):
            point.file == file && lines.contains(point.line)
        case let .declaration(query):
            Self.declaration(point.enclosingDeclaration, contains: query)
        case let .fileLineOperator(file, line, operatorID):
            point.file == file && point.line == line && point.operatorID == operatorID
        }
    }

    /// `query` must be a contiguous run of the declaration's name tokens. A
    /// query token without `(` also matches every overload of that base name.
    private static func declaration(_ declaration: DeclarationIdentity, contains query: [String]) -> Bool {
        let tokens = declaration.path.flatMap(declaredTokens)
        guard !query.isEmpty, tokens.count >= query.count else { return false }
        return (0 ... tokens.count - query.count).contains { start in
            zip(tokens[start...], query).allSatisfy { token, wanted in
                token == wanted || (!wanted.contains("(") && token.prefix { $0 != "(" } == wanted)
            }
        }
    }

    /// A declaration component's tokens. An extension's generic arguments are
    /// dropped, so `extension Cart<Int>` is still `Cart`.
    private static func declaredTokens(_ component: String) -> [String] {
        guard component.hasPrefix("extension ") else { return nameTokens(component) }
        var depth = 0
        let bare = component.filter { character in
            if character == "<" { depth += 1 }
            defer { if character == ">" { depth -= 1 } }
            return depth == 0
        }
        return nameTokens(bare)
    }

    /// Drops a leading `extension ` and splits on every `.` outside parentheses,
    /// so `extension Foo.Bar` reads the same as `Foo` nesting `Bar`.
    fileprivate static func nameTokens(_ component: String) -> [String] {
        let name = component.hasPrefix("extension ") ? component.dropFirst("extension ".count) : component[...]
        var tokens = [""]
        var depth = 0
        for character in name {
            if character == ".", depth == 0 {
                tokens.append("")
                continue
            }
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            tokens[tokens.count - 1].append(character)
        }
        return tokens
    }
}

public struct MutationSuppressionSet: Sendable, Hashable {
    public let rules: [MutationSuppressionRule]

    public init(rules: [MutationSuppressionRule]) {
        self.rules = rules
    }

    /// Parses the compact `.mutantkitignore` format:
    ///
    ///     id:mut_abcd...
    ///     operator:swift.core.logical-connector-replacement
    ///     file:Sources/Generated/**
    ///     line:Sources/Foo.swift:42
    ///     lines:Sources/Foo.swift:10-20
    ///     decl:Cart.total
    ///
    /// The `--include-file` of `plan` uses the same grammar.
    /// Blank lines and `#` comments are ignored. Unknown lines are rejected so a
    /// typo cannot silently turn a requested suppression into an executed mutant.
    public static func parse(_ text: String) throws -> MutationSuppressionSet {
        var rules: [MutationSuppressionRule] = []
        for (offset, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let rule = rule(from: line) else {
                throw MutationSuppressionError.invalidLine(offset + 1, line)
            }
            rules.append(rule)
        }
        return MutationSuppressionSet(rules: rules)
    }

    /// `nil` for anything outside the grammar.
    private static func rule(from line: String) -> MutationSuppressionRule? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let rest = String(line[line.index(after: colon)...])
        let value = rest.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        switch line[..<colon] {
        case "id": return .mutationID(value)
        case "operator": return .operatorID(value)
        case "file": return .fileGlob(value)
        case "line": return fileLineRule(rest)
        case "lines": return fileLinesRule(rest)
        case "decl":
            let path = MutationSuppressionRule.nameTokens(value)
            return path.allSatisfy { !$0.isEmpty } ? .declaration(path) : nil
        default: return nil
        }
    }

    /// `<file>:<tail>`, split at the last colon.
    private static func splitFile(_ value: String) -> (file: String, tail: Substring)? {
        guard let colon = value.lastIndex(of: ":"), colon != value.startIndex else { return nil }
        return (String(value[..<colon]), value[value.index(after: colon)...])
    }

    private static func fileLineRule(_ value: String) -> MutationSuppressionRule? {
        guard let parts = splitFile(value), let number = Int(parts.tail), number > 0 else { return nil }
        return .fileLine(file: parts.file, line: number)
    }

    private static func fileLinesRule(_ value: String) -> MutationSuppressionRule? {
        guard let parts = splitFile(value), let dash = parts.tail.firstIndex(of: "-"),
              let start = Int(parts.tail[..<dash]), let end = Int(parts.tail[parts.tail.index(after: dash)...]),
              start > 0, end >= start
        else { return nil }
        return .fileLines(file: parts.file, lines: start ... end)
    }

    public func matchingRule(for point: MutationPoint) -> MutationSuppressionRule? {
        rules.first { $0.matches(point) }
    }

    /// The suppression gate: moves every point a rule matches to the explicit
    /// skipped ledger (`.userRequested`, naming the rule) and returns the rest.
    /// Pure and order-preserving; the caller sorts and derives plan identity.
    public func apply(
        to points: [MutationPoint],
        _ skipped: [SkippedMutation]
    ) -> ([MutationPoint], [SkippedMutation]) {
        guard !rules.isEmpty else { return (points, skipped) }

        var kept: [MutationPoint] = []
        var skipped = skipped
        for point in points {
            if let rule = matchingRule(for: point) {
                skipped.append(SkippedMutation(
                    id: point.id,
                    file: point.file,
                    reason: .userRequested,
                    detail: "Suppressed by rule `\(rule.description)` "
                        + "(from .mutantkitignore or an inline `mutantkit:disable` source comment).",
                    operatorID: point.operatorID
                ))
            } else {
                kept.append(point)
            }
        }
        return (kept, skipped)
    }
}

/// A planning-time narrowing: only mutants matching one of `rules` stay in scope.
public struct MutationIncludeFilter: Sendable, Hashable {
    public let rules: MutationSuppressionSet
    /// The include file as the user named it, recorded in each skip's detail.
    public let source: String

    public init(rules: MutationSuppressionSet, source: String) {
        self.rules = rules
        self.source = source
    }

    struct Gated {
        let points: [MutationPoint]
        let skipped: [SkippedMutation]
        let summary: Summary
    }

    /// What the gate saw, for the caller's diagnostics.
    public struct Summary: Sendable, Hashable {
        /// Mutants that reached the gate.
        public let considered: Int
        public let kept: Int
        /// Rules that matched none of the considered mutants, in file order.
        public let unmatchedRules: [String]
    }

    /// The include gate: moves every point no rule matches to the skipped ledger
    /// as `.notIncluded`. Pure and order-preserving.
    func apply(
        to points: [MutationPoint],
        _ skipped: [SkippedMutation]
    ) -> Gated {
        var kept: [MutationPoint] = []
        var skipped = skipped
        var unmatched = Set(rules.rules)
        for point in points {
            let matching = rules.rules.filter { $0.matches(point) }
            unmatched.subtract(matching)
            if matching.isEmpty {
                skipped.append(SkippedMutation(
                    id: point.id,
                    file: point.file,
                    reason: .notIncluded,
                    detail: "\(point.displayLocation) matches no --include-file rule (\(source)).",
                    operatorID: point.operatorID
                ))
            } else {
                kept.append(point)
            }
        }
        let summary = Summary(
            considered: points.count,
            kept: kept.count,
            unmatchedRules: rules.rules.filter(unmatched.contains).map(\.description)
        )
        return Gated(points: kept, skipped: skipped, summary: summary)
    }
}

extension PlanningExternalInputs {
    func applyIncludeGate(
        _ points: [MutationPoint],
        _ skipped: [SkippedMutation]
    ) -> ([MutationPoint], [SkippedMutation]) {
        guard let includes else { return (points, skipped) }

        let gated = includes.apply(to: points, skipped)
        onIncludeGate?(gated.summary)
        return (gated.points, gated.skipped)
    }
}

extension MutationSuppressionSet {
    /// Turns each file's inline directives into suppression rules, in path
    /// order. Malformed comments and unknown operator IDs throw.
    static func inlineRules(
        _ scans: [String: InlineSuppressionScan],
        registry: MutationRegistry
    ) throws -> [MutationSuppressionRule] {
        let knownIDs = Set(registry.allDescriptors.map(\.id))
        var rules: [MutationSuppressionRule] = []
        for file in scans.keys.sorted() {
            let scan = scans[file]!
            if let bad = scan.malformed.first {
                throw PlannerError.invalidSuppressionDirective(
                    file: file, line: bad.commentLine,
                    detail: "`\(bad.text)` is not `mutantkit:disable-next-line` or `mutantkit:disable-line` "
                        + "optionally followed by comma-separated operator IDs."
                )
            }
            for directive in scan.directives {
                if let unknown = directive.operatorIDs.first(where: { !knownIDs.contains($0) }) {
                    throw PlannerError.invalidSuppressionDirective(
                        file: file, line: directive.commentLine,
                        detail: "unknown operator ID `\(unknown)`."
                    )
                }
                if directive.operatorIDs.isEmpty {
                    rules.append(.fileLine(file: file, line: directive.targetLine))
                } else {
                    rules += directive.operatorIDs.map {
                        .fileLineOperator(file: file, line: directive.targetLine, operatorID: $0)
                    }
                }
            }
        }
        return rules
    }
}

public enum MutationSuppressionError: Error, CustomStringConvertible {
    case invalidLine(Int, String)

    public var description: String {
        switch self {
        case let .invalidLine(number, line):
            "Invalid mutation rule on line \(number): `\(line)`. "
                + "Expected id:, operator:, file:, line:<file>:<line>, lines:<file>:<start>-<end>, or decl:<name>."
        }
    }
}
