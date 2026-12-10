/// The baseline's per-test durations (`classname/name` -> seconds, as the xunit report spells them), indexed
/// once so that looking a test up does not scan every entry.
struct BaselineDurationIndex: Sendable {
    /// Each reported name, and each of its `/` prefixes, so that a test answers for its parameterised
    /// children (`name/...`), as the filter that selects it does.
    private let totals: [String: Double]

    init(_ durations: [String: Double]) {
        var totals: [String: Double] = [:]
        // In name order: a sum over a dictionary's own order differs in its last bits from process to process.
        for name in durations.keys.sorted() {
            let seconds = durations[name] ?? 0
            totals[name, default: 0] += seconds
            for slash in name.indices where name[slash] == "/" {
                totals[String(name[..<slash]), default: 0] += seconds
            }
        }
        self.totals = totals
    }

    /// What one test took in the baseline, or `nil` when it has no duration.
    func seconds(of test: TestIdentifier) -> Double? {
        totals[Self.reportName(of: test)]
    }

    /// What `tests` took in the baseline, or `nil` when any of them has no duration.
    func seconds(of tests: Set<TestIdentifier>) -> Double? {
        var total = 0.0
        for test in tests {
            guard let seconds = seconds(of: test) else { return nil }
            total += seconds
        }
        return total
    }

    /// The report's spelling of a listed test. `swift test list` separates nested suites with `/`
    /// (`Target.Outer/Inner/method()`) and names a suite-less function `Target.function()`; the report
    /// writes `Target.Outer.Inner/method()` and `Target/function()`.
    private static func reportName(of test: TestIdentifier) -> String {
        var suites = test.qualifiedName.split(separator: "/")
        let method = suites.popLast() ?? ""
        return "\(([Substring(test.target)] + suites).joined(separator: "."))/\(method)"
    }
}
