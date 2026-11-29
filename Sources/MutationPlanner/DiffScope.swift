import MutationModel

/// The lines a diff touched, and the rule for deciding whether a mutation is in
/// scope for a pull-request run.
///
/// This type never runs `git`. The caller resolves a base ref into changed lines
/// and injects the result, which keeps the planner free of subprocesses, keeps
/// scope decisions testable without a repository on disk, and lets a CI system
/// that already knows the diff hand it over instead of paying for it twice.
public struct DiffScope: Sendable, Hashable {
    /// Changed line ranges per repository-relative path, 1-based, half-open.
    /// Normalized on construction: sorted and overlap-merged.
    public let changedLines: [String: [Range<Int>]]

    public init(changedLines: [String: [Range<Int>]]) {
        self.changedLines = changedLines.compactMapValues { ranges in
            let merged = Self.normalize(ranges)
            return merged.isEmpty ? nil : merged
        }
    }

    public var isEmpty: Bool { changedLines.isEmpty }

    public var changedFiles: [String] { changedLines.keys.sorted() }

    /// Whether a 1-based line of a file was touched.
    public func contains(file: String, line: Int) -> Bool {
        guard let ranges = changedLines[file] else { return false }
        return ranges.contains { $0.contains(line) }
    }

    /// Splits points into those the diff touched and those it did not.
    ///
    /// A mutation is in scope when its line falls inside a changed range of its
    /// own file. `line` is display-only everywhere else in the tool — it is not
    /// an anchor and it shifts — but scoping is itself a display-level judgement
    /// about which code a reviewer is looking at, so a shifted line costs
    /// nothing worse than a mutant included or excluded at the edge of a hunk.
    public func split(_ points: [MutationPoint]) -> (inScope: [MutationPoint], outOfScope: [MutationPoint]) {
        var inScope: [MutationPoint] = []
        var outOfScope: [MutationPoint] = []
        for point in points {
            if contains(file: point.file, line: point.line) {
                inScope.append(point)
            } else {
                outOfScope.append(point)
            }
        }
        return (inScope, outOfScope)
    }

    private static func normalize(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let sorted = ranges.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound ..< max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
