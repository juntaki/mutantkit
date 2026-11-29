@testable import CLI
import Foundation
import MutationModel
import Testing

/// The JSON Schema and `ConfigurationValidator` each state a range for every
/// numeric key, and they are written by hand in two places. This suite reads
/// the bound out of the *schema* and drives the *validator* at, and just
/// outside, that bound, so a range that is tightened in one place only fails
/// here. It also refuses a numeric key that nobody listed, so a new setting
/// must state its bound to both sides.
@Suite("Configuration: schema numeric bounds equal the validator's")
struct ConfigurationNumericBoundsParityTests {
    private struct Key: Sendable {
        let path: String
        /// Where the validator reports it, when that differs from `path`.
        var issuePath: String?
        let isInteger: Bool
        /// Settings under which the validator checks this key at all.
        var context: (@Sendable (inout Configuration) -> Void)?
        let set: @Sendable (inout Configuration, Double) -> Void
        var schemaPath: [String] { path.split(separator: ".").map(String.init) }
    }

    private static func int(
        _ path: String,
        context: (@Sendable (inout Configuration) -> Void)? = nil,
        _ set: @escaping @Sendable (inout Configuration, Int) -> Void
    ) -> Key {
        Key(path: path, isInteger: true, context: context) { configuration, value in set(&configuration, Int(value)) }
    }

    private static func number(
        _ path: String, issuePath: String? = nil, _ set: @escaping @Sendable (inout Configuration, Double) -> Void
    ) -> Key {
        Key(path: path, issuePath: issuePath, isInteger: false, set: set)
    }

    /// `minimumPerOperator` is only range-checked when stratifying by operator subtype.
    private static let operatorStrata: @Sendable (inout Configuration) -> Void = {
        $0.execution.budget.stratifyBy = .operatorSubtype
        $0.execution.budget.maxMutants = 10
    }

    /// `minimumPerStratum` and `weight` are only range-checked under selection v2.
    private static let selectionV2: @Sendable (inout Configuration) -> Void = {
        $0.execution.budget.selection = .v2
        $0.execution.budget.maxMutants = 10
    }

    private static let keys: [Key] = [
        int("execution.workers") { $0.execution.workers = $1 },
        int("execution.budget.maxMutants") { $0.execution.budget.maxMutants = $1 },
        number("execution.budget.maxDurationSeconds") { $0.execution.budget.maxDurationSeconds = $1 },
        int("execution.budget.minimumPerOperator", context: operatorStrata) { $0.execution.budget.minimumPerOperator = $1 },
        int("execution.budget.minimumPerStratum", context: selectionV2) { $0.execution.budget.minimumPerStratum = $1 },
        int("execution.testBatchSize") { $0.execution.testBatchSize = $1 },
        number("execution.noOpCanarySampleRate") { $0.execution.noOpCanarySampleRate = $1 },
        int("execution.coverageWorkers") { $0.execution.coverageWorkers = $1 },
        number("timeouts.baseline") { $0.timeouts.baselineSeconds = $1 },
        number("timeouts.mutant.multiplier") { $0.timeouts.mutant.multiplier = $1 },
        number("timeouts.mutant.minimum", issuePath: "timeouts.mutant") { $0.timeouts.mutant.minimumSeconds = $1 },
        number("timeouts.mutant.maximum", issuePath: "timeouts.mutant") { $0.timeouts.mutant.maximumSeconds = $1 },
        number("timeouts.mutant.overheadAllowance") { $0.timeouts.mutant.overheadAllowanceSeconds = $1 },
        number("timeouts.terminationGracePeriod") { $0.timeouts.terminationGracePeriodSeconds = $1 },
        number("qualityGate.testedScore.minimum") { $0.qualityGate.testedScore = .init(minimum: $1) },
        number("qualityGate.effectiveScore.minimum") { $0.qualityGate.effectiveScore = .init(minimum: $1) },
        number("qualityGate.regression.maximumDrop") { $0.qualityGate.regression = .init(maximumDrop: $1) },
        int("qualityGate.survived.newMaximum") { $0.qualityGate.survived = .init(newMaximum: $1) },
        int("evidence.keep") { $0.evidence = EvidenceSettings(keep: $1) }
    ]

    /// Numeric keys whose range is not enforced by `ConfigurationValidator`.
    /// Each is checked by its own test below instead.
    private static let checkedElsewhere: Set<String> = [
        "version", "execution.budget.seed", "execution.budget.weight", "qualityGate.integrityViolations.maximum"
    ]

    private var schema: [String: Any] {
        get throws {
            let data = Data(ConfigurationJSONSchema.document.utf8)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    private func node(_ path: [String], in schema: [String: Any]) throws -> [String: Any] {
        var current = schema
        for component in path {
            let properties = try #require(current["properties"] as? [String: Any], "\(path)")
            current = try #require(properties[component] as? [String: Any], "\(path)")
            if let alternatives = current["anyOf"] as? [[String: Any]] {
                let description = current["description"]
                current = try #require(alternatives.first { $0["type"] != nil }, "\(path)")
                if let description { current["description"] = description }
            }
        }
        return current
    }

    private func errorPaths(_ configuration: Configuration) -> Set<String> {
        Set(ConfigurationValidator.validate(configuration).filter { $0.severity == .error }.map(\.path))
    }

    private func baseConfiguration() -> Configuration {
        var configuration = Configuration()
        // `.fixed` keeps minimum/maximum independent of each other.
        configuration.timeouts.mutant.strategy = .fixed
        return configuration
    }

    @Test("Every numeric key in the schema is covered by this suite")
    func everyNumericKeyIsListed() throws {
        var found: Set<String> = []
        func walk(_ node: [String: Any], path: String) {
            if let properties = node["properties"] as? [String: Any] {
                for (key, value) in properties {
                    guard var child = value as? [String: Any] else { continue }
                    if let alternatives = child["anyOf"] as? [[String: Any]],
                       let first = alternatives.first(where: { $0["type"] != nil }) {
                        child = first
                    }
                    walk(child, path: path.isEmpty ? key : "\(path).\(key)")
                }
            }
            if let additional = node["additionalProperties"] as? [String: Any] { walk(additional, path: path) }
            let types = (node["type"] as? [String]) ?? (node["type"] as? String).map { [$0] } ?? []
            if types.contains("integer") || types.contains("number") { found.insert(path) }
        }
        walk(try schema, path: "")
        let listed = Set(Self.keys.map(\.path)).union(Self.checkedElsewhere)
        #expect(found.subtracting(listed).isEmpty, "unlisted numeric keys: \(found.subtracting(listed).sorted())")
        #expect(listed.subtracting(found).isEmpty, "listed but not in schema: \(listed.subtracting(found).sorted())")
    }

    @Test("The validator accepts the schema's bounds and rejects the first value outside them")
    func boundsAgree() throws {
        let schema = try schema
        for key in Self.keys {
            let spec = try node(key.schemaPath, in: schema)
            let reported = key.issuePath ?? key.path
            let step: Double = key.isInteger ? 1 : 1e-6
            func check(_ value: Double, valid: Bool, _ why: String) {
                var configuration = baseConfiguration()
                key.context?(&configuration)
                key.set(&configuration, value)
                #expect(
                    errorPaths(configuration).contains(reported) != valid,
                    "\(key.path) = \(value): schema says \(valid ? "valid" : "invalid") (\(why))"
                )
            }
            if let minimum = (spec["minimum"] as? NSNumber)?.doubleValue {
                check(minimum, valid: true, "minimum")
                check(minimum - step, valid: false, "below minimum")
            } else if let exclusive = (spec["exclusiveMinimum"] as? NSNumber)?.doubleValue {
                check(exclusive, valid: false, "exclusiveMinimum")
                check(exclusive + step, valid: true, "above exclusiveMinimum")
            } else {
                check(-1e9, valid: true, "no lower bound in schema")
            }
            if let maximum = (spec["maximum"] as? NSNumber)?.doubleValue {
                check(maximum, valid: true, "maximum")
                check(maximum + step, valid: false, "above maximum")
            } else {
                check(1e9, valid: true, "no upper bound in schema")
            }
        }
    }

    @Test("budget.weight values: the schema's range is the validator's")
    func weightBounds() throws {
        let schema = try schema
        let spec = try #require(
            try node(["execution", "budget", "weight"], in: schema)["additionalProperties"] as? [String: Any]
        )
        let minimum = try #require((spec["minimum"] as? NSNumber)?.intValue)
        let maximum = try #require((spec["maximum"] as? NSNumber)?.intValue)
        for (value, valid) in [(minimum, true), (minimum - 1, false), (maximum, true), (maximum + 1, false)] {
            var configuration = baseConfiguration()
            Self.selectionV2(&configuration)
            configuration.execution.budget.weight = ["k": value]
            #expect(errorPaths(configuration).contains("execution.budget.weight.k") != valid, "weight \(value)")
        }
    }

    @Test("budget.seed: the schema forbids negatives because the loader does")
    func seedBound() throws {
        let spec = try node(["execution", "budget", "seed"], in: try schema)
        #expect((spec["minimum"] as? NSNumber)?.intValue == 0)
        #expect(throws: ConfigurationError.self) {
            try ConfigurationLoader.parse("version: 1\nexecution:\n  budget:\n    seed: -1\n", environment: [:])
        }
        #expect(try ConfigurationLoader.parse(
            "version: 1\nexecution:\n  budget:\n    seed: 0\n", environment: [:]
        ).execution.budget.seed == 0)
    }

    @Test("integrityViolations.maximum: the schema allows exactly what resolvedThresholds accepts")
    func integrityToleranceBound() throws {
        let spec = try node(["qualityGate", "integrityViolations", "maximum"], in: try schema)
        let allowed = try #require(spec["enum"] as? [Any])
        #expect(allowed.compactMap { ($0 as? NSNumber)?.intValue }.sorted() == [0])
        #expect(throws: Never.self) {
            try QualityGateSettings(integrityViolations: .init(maximum: 0)).resolvedThresholds()
        }
        var configuration = baseConfiguration()
        configuration.qualityGate.integrityViolations = .init(maximum: 1)
        #expect(errorPaths(configuration).contains("qualityGate.integrityViolations.maximum"))
        configuration.qualityGate.integrityViolations = .init(maximum: 0)
        #expect(!errorPaths(configuration).contains("qualityGate.integrityViolations.maximum"))
        #expect(throws: QualityGateSettingsError.self) {
            try QualityGateSettings(integrityViolations: .init(maximum: 1)).resolvedThresholds()
        }
    }

    @Test("Schema descriptions state the range the validator enforces")
    func durationDescriptions() throws {
        let schema = try schema
        for key in [
            "timeouts.baseline", "timeouts.mutant.minimum", "timeouts.mutant.maximum",
            "timeouts.mutant.overheadAllowance", "timeouts.terminationGracePeriod"
        ] {
            let spec = try node(key.split(separator: ".").map(String.init), in: schema)
            let description = try #require(spec["description"] as? String)
            #expect(description.contains("366 days"), "\(key): \(description)")
        }
    }

    @Test("coverageWorkers has a finite ceiling in the loader's validator")
    func coverageWorkersCeiling() throws {
        let spec = try node(["execution", "coverageWorkers"], in: try schema)
        #expect((spec["maximum"] as? NSNumber)?.intValue == ConfigurationLimits.maximumCoverageWorkers)
    }

    // MARK: - null sections

    /// A section written as a bare key (`execution:`, or one whose lines are all
    /// commented out) is YAML null. The loader reads it as "no settings", so the
    /// schema must accept it too rather than flag a file the loader runs.
    private static let sections = [
        "project", "sources", "tests", "operators", "execution", "timeouts", "qualityGate", "evidence",
        "execution.budget", "timeouts.mutant", "qualityGate.testedScore", "qualityGate.effectiveScore",
        "qualityGate.regression", "qualityGate.survived", "qualityGate.integrityViolations",
        "operators.sideEffectCallRemoval"
    ]

    private func yaml(nullAt path: String) -> String {
        let parts = path.split(separator: ".")
        var lines = path == "version" ? [] : ["version: 1"]
        for (depth, part) in parts.enumerated() {
            lines.append(String(repeating: "  ", count: depth) + part + ":" + (depth == parts.count - 1 ? " null" : ""))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @Test("Every object section in the schema accepts null, and is exactly the list this suite drives")
    func schemaAcceptsNullSections() throws {
        let schema = try schema
        var found: Set<String> = []
        func walk(_ node: [String: Any], path: String) {
            guard let properties = node["properties"] as? [String: Any] else { return }
            if !path.isEmpty { found.insert(path) }
            for (key, value) in properties {
                guard let child = value as? [String: Any] else { continue }
                walk(child, path: path.isEmpty ? key : "\(path).\(key)")
            }
        }
        walk(schema, path: "")
        #expect(found == Set(Self.sections), "sections: \(found.symmetricDifference(Self.sections).sorted())")
        for path in Self.sections {
            let types = try node(path.split(separator: ".").map(String.init), in: schema)["type"] as? [String]
            #expect(types?.contains("object") == true && types?.contains("null") == true, "\(path): \(String(describing: types))")
        }
    }

    @Test("The loader reads a null section as the defaults, as the schema now says")
    func nullSectionIsDefaults() throws {
        for path in Self.sections {
            let parsed = try ConfigurationLoader.parse(yaml(nullAt: path), environment: [:])
            #expect(parsed == (try ConfigurationLoader.parse("version: 1\n", environment: [:])), "\(path): null")
        }
    }

    // MARK: - null leaves

    private func allowsNull(_ node: [String: Any]) -> Bool {
        let types = (node["type"] as? [String]) ?? (node["type"] as? String).map { [$0] } ?? []
        if types.contains("null") { return true }
        if (node["enum"] as? [Any])?.contains(where: { $0 is NSNull }) == true { return true }
        return (node["anyOf"] as? [[String: Any]])?.contains(where: allowsNull) == true
    }

    /// Every non-section key in the schema, with whether the schema accepts `null` there.
    private func leaves() throws -> [(path: String, schemaAllowsNull: Bool)] {
        var found: [(String, Bool)] = []
        func walk(_ node: [String: Any], path: String) {
            if let properties = node["properties"] as? [String: Any] {
                for (key, value) in properties {
                    guard let child = value as? [String: Any] else { continue }
                    walk(child, path: path.isEmpty ? key : "\(path).\(key)")
                }
            } else if !path.isEmpty {
                found.append((path, allowsNull(node)))
            }
        }
        walk(try schema, path: "")
        return found.sorted { $0.0 < $1.0 }
    }

    @Test("An explicit null on any scalar or array key is accepted by the loader exactly when the schema accepts it")
    func nullLeavesAgree() throws {
        var disagreements: [String] = []
        for (path, schemaAllowsNull) in try leaves() {
            let loaderAccepts: Bool
            do {
                _ = try ConfigurationLoader.parse(yaml(nullAt: path), environment: [:])
                loaderAccepts = true
            } catch {
                loaderAccepts = false
            }
            if loaderAccepts != schemaAllowsNull {
                disagreements.append("\(path): schema \(schemaAllowsNull ? "accepts" : "rejects") null, loader \(loaderAccepts ? "accepts" : "rejects") it")
            }
        }
        #expect(disagreements.isEmpty, "\(disagreements.joined(separator: "\n"))")
    }
}
