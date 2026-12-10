import Foundation

public struct ConfigurationIssue: Codable, Sendable, Hashable, CustomStringConvertible {
    public enum Severity: String, Codable, Sendable {
        case warning
        case error
    }

    public let severity: Severity
    public let path: String
    public let message: String

    public init(severity: Severity, path: String, message: String) {
        self.severity = severity
        self.path = path
        self.message = message
    }

    public var description: String { "\(severity.rawValue): \(path): \(message)" }
}

/// `config`'s fully-computed verdict — every issue already collected, `valid`
/// already decided — mirroring `QualityGateResult`/`BuildDiagnosis`'s own
/// shape: a stored `schemaVersion` set internally, never a caller-supplied
/// init param, and `valid` stored rather than left purely computed so
/// `mutantkit config --json` exposes the same verdict `ConfigCommand` itself
/// branches its exit code on (`ConfigurationIssue.severity == .error`, not
/// merely "any issue at all" — a config with only warnings is still `valid`,
/// exactly as the text path's exit code already treats it).
public struct ConfigurationValidationResult: Codable, Sendable, Hashable {
    public let schemaVersion: Int
    public let valid: Bool
    public let issues: [ConfigurationIssue]

    public init(issues: [ConfigurationIssue]) {
        schemaVersion = SchemaVersion.configurationValidationResult
        self.issues = issues
        valid = !issues.contains { $0.severity == .error }
    }
}

public enum ConfigurationValidator {
    /// - Parameter projectRoot: the real, on-disk directory `project
    ///   .derivedDataPath` will eventually be resolved against — the same
    ///   tree `WorkspaceManager` clones into every worker's sandbox,
    ///   symlinks and all (see `derivedDataPath`'s validation below for why
    ///   this can only be checked here, not purely from the configuration
    ///   string). `nil` when no real project directory is known yet (a
    ///   config-only check, or a unit test that never touches disk): the
    ///   component-string checks below still run, but the symlink check does
    ///   not, since there is nothing on disk to resolve it against.
    public static func validate(_ configuration: Configuration, projectRoot: URL? = nil) -> [ConfigurationIssue] {
        var issues: [ConfigurationIssue] = []

        if configuration.version != 1 {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "version",
                message: "Unsupported configuration version \(configuration.version); expected 1."
            ))
        }

        if let workers = configuration.execution.workers, workers < 1 {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.workers",
                message: "Must be at least 1."
            ))
        }

        if let maxMutants = configuration.execution.budget.maxMutants, maxMutants < 1 {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.budget.maxMutants",
                message: "Must be at least 1 when present."
            ))
        }

        if let maxDuration = configuration.execution.budget.maxDurationSeconds,
           !ConfigurationLimits.isPositiveDuration(maxDuration) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.budget.maxDurationSeconds",
                message: "Must be greater than zero and at most \(ConfigurationLimits.maximumDurationText) when present."
            ))
        }

        let coverageWorkerRange = 1 ... ConfigurationLimits.maximumCoverageWorkers
        if let coverageWorkers = configuration.execution.coverageWorkers,
           !coverageWorkerRange.contains(coverageWorkers) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.coverageWorkers",
                message: "Must be between 1 and \(ConfigurationLimits.maximumCoverageWorkers) when present."
            ))
        }

        issues += validateBudgetSampling(configuration.execution.budget) + validateEvidence(configuration.evidence)
        issues += validateTimeouts(configuration.timeouts)
        issues += validateQualityGate(configuration.qualityGate)
        issues += validateExecutionDependencies(configuration.execution)

        // `.schemata` is now consumed — `RunCommand` dispatches to
        // `SchemataRunOrchestration` for it (SwiftPM only; see the schemata
        // production-integration plan). Unsupported project kinds fail
        // closed at run time instead (`SchemataRunOrchestration
        // .OrchestrationError.adapterNotSchemataCapable`), not here: this
        // preflight runs before the project adapter is even resolved, so it
        // cannot yet know whether `.schemata` is viable for this project.

        issues += validateDerivedDataPath(configuration.project.derivedDataPath, projectRoot: projectRoot)
        issues += validateXcodeTestTargets(configuration) + validateProfileCoverageSkip(configuration.execution)

        return issues
    }

    private static func validateExecutionDependencies(_ execution: ExecutionSettings) -> [ConfigurationIssue] {
        var issues: [ConfigurationIssue] = []

        if execution.selectCoveringTests, !execution.measureCoverage {
            issues.append(ConfigurationIssue(
                severity: .warning,
                path: "execution.selectCoveringTests",
                message: "Per-test selection enables coverage instrumentation implicitly; "
                    + "setting measureCoverage=true makes that cost explicit in configuration."
            ))
        }

        if let batchSize = execution.testBatchSize, batchSize < 1 {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.testBatchSize",
                message: "Must be at least 1 when present."
            ))
        }

        if !(0 ... 1).contains(execution.noOpCanarySampleRate) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.noOpCanarySampleRate",
                message: "Must be between 0 and 1 (a fraction of hash-matched mutants to sample), not "
                    + "\(execution.noOpCanarySampleRate)."
            ))
        }

        // Batching only batches mutants that have a known, narrowed test
        // selection (see `Configuration.execution.testBatchSize`). Without
        // `selectCoveringTests`, no mutant has one, so a `testBatchSize` set
        // here would take the batched code path while batching nothing — pure
        // overhead with no speedup, and a configuration that looks like it
        // asked for batching but silently got none.
        if execution.testBatchSize != nil,
           !execution.selectCoveringTests {
            issues.append(ConfigurationIssue(
                severity: .warning,
                path: "execution.testBatchSize",
                message: "Batching only applies to mutants with known covering tests; without selectCoveringTests it has no effect."
            ))
        }

        // `earlyAbortSelectedTests` wraps the covering-tests adapter, so it is
        // inert without `selectCoveringTests` (see RunCommand's test-adapter
        // selection). Flag it rather than silently ignoring the setting.
        if execution.earlyAbortSelectedTests,
           !execution.selectCoveringTests {
            issues.append(ConfigurationIssue(
                severity: .warning,
                path: "execution.earlyAbortSelectedTests",
                message: "Early-abort ordering only applies when selectCoveringTests is enabled; "
                    + "without it, earlyAbortSelectedTests has no effect."
            ))
        }

        return issues
    }

    /// `profileCoverageSkip` only matters to `ExecutionProfileResolver` —
    /// it gates whether `optimized`/`experimental` are permitted to bundle
    /// `measureCoverage` + `selectCoveringTests` in (see that field's own
    /// doc comment for why this is opt-in at all). `.reference` never
    /// resolves a profile (`ExecutionProfileResolver.resolve` returns
    /// `current` unchanged for it), so setting this without also choosing
    /// `optimized`/`experimental` does nothing.
    private static func validateEvidence(_ evidence: EvidenceSettings?) -> [ConfigurationIssue] {
        var issues: [ConfigurationIssue] = []
        if let keep = evidence?.keep, keep < 1 {
            issues.append(ConfigurationIssue(severity: .error, path: "evidence.keep", message: "Must be at least 1 when present."))
        }
        if evidence?.pruneLegacy == true, evidence?.keep == nil {
            issues.append(ConfigurationIssue(
                severity: .error, path: "evidence.pruneLegacy", message: "Only takes effect together with evidence.keep."
            ))
        }
        return issues
    }

    private static func validateProfileCoverageSkip(_ execution: ExecutionSettings) -> [ConfigurationIssue] {
        guard execution.profileCoverageSkip, execution.profile == .reference else { return [] }
        return [ConfigurationIssue(
            severity: .warning,
            path: "execution.profileCoverageSkip",
            message: "Only takes effect under execution.profile: optimized or experimental; "
                + "with profile: reference (the default), it has no effect."
        )]
    }

    private static func validateXcodeTestTargets(_ configuration: Configuration) -> [ConfigurationIssue] {
        guard configuration.tests.targets.isEmpty,
              configuration.project.kind == .xcodeProject || configuration.project.kind == .xcodeWorkspace
        else {
            return []
        }
        return [ConfigurationIssue(
            severity: .warning,
            path: "tests.targets",
            message: "No explicit test target is configured; xcodebuild may execute every test target in the scheme."
        )]
    }

    /// Every worker builds inside its own sandbox copy of the project, and
    /// `derivedDataPath(in:)` resolves a relative path against that
    /// per-worker workspace to keep each worker's build products isolated.
    /// An absolute path bypasses that entirely: every concurrent worker
    /// would pass xcodebuild the same `-derivedDataPath`, so one worker's
    /// build can overwrite the binaries another is about to test, and
    /// mutants get scored against each other's products. This is silently
    /// wrong output, not a workable-but-suboptimal configuration.
    ///
    /// A relative path is not automatically safe either: a security review
    /// of the first version of this check found `hasPrefix("/")` alone does
    /// not stop `../../shared-dd` (or any path with a `..` component) from
    /// resolving outside the per-worker sandbox just as an absolute path
    /// would — checked component-by-component, not with a substring search,
    /// since a component like `foo..bar` is a legal, harmless directory name
    /// that must not trip this on `..` as a substring.
    ///
    /// A follow-up review considered three more cases, resolved as follows:
    ///  - An empty string, `"."`, or a path made of nothing but `"."`
    ///    components resolves to the workspace root itself once
    ///    `URL.appendingPathComponent` collapses `"."` away — DerivedData
    ///    would then coexist with the sandbox's own source tree.
    ///  - A symlinked path component (e.g. `ExternalDD/build` where
    ///    `ExternalDD` is a symlink) is invisible to the two checks above:
    ///    they only see the configured *string*, and a symlink target is a
    ///    fact about the filesystem, not the string. It can only be checked
    ///    once a real directory exists to resolve it against — `projectRoot`
    ///    here — which is why this function, unlike the rest of
    ///    `ConfigurationValidator`, does filesystem I/O at all.
    ///    `WorkspaceManager` recreates symlinks rather than following them
    ///    when cloning the project into a worker's sandbox, so the same
    ///    symlink exists in every sandbox and checking it against the
    ///    original project root is representative of all of them.
    ///  - Windows-style separators (`..\foo`) and `~` expansion were also
    ///    considered and are non-issues: this tool only runs on macOS/Xcode,
    ///    where a backslash is a legal filename character, not a path
    ///    separator, and nothing in this codebase ever expands `~`.
    ///
    /// - Parameter projectRoot: see `validate`'s own parameter of the same
    ///   name. `nil` skips only the symlink check; the string-only checks
    ///   above always run.
    private static func validateDerivedDataPath(_ derivedDataPath: String?, projectRoot: URL?) -> [ConfigurationIssue] {
        guard let derivedDataPath else { return [] }

        let components = derivedDataPath.split(separator: "/", omittingEmptySubsequences: false)
        let escapesSandbox = derivedDataPath.hasPrefix("/") || components.contains("..")
        let resolvesToWorkspaceRoot = components.allSatisfy { $0.isEmpty || $0 == "." }

        if escapesSandbox {
            return [ConfigurationIssue(
                severity: .error,
                path: "project.derivedDataPath",
                message: "Must be a relative path with no '..' component, so each worker's sandbox "
                    + "resolves its own DerivedData strictly inside itself; '\(derivedDataPath)' "
                    + "would let every concurrent worker share or escape into the same directory, "
                    + "overwriting each other's build products."
            )]
        }
        if resolvesToWorkspaceRoot {
            return [ConfigurationIssue(
                severity: .error,
                path: "project.derivedDataPath",
                message: "Must not resolve to the workspace root itself; '\(derivedDataPath)' would put "
                    + "DerivedData directly on top of the sandbox's own source tree instead of in a "
                    + "dedicated subdirectory of it. Use a relative subdirectory, e.g. '.mutantkit/DerivedData'."
            )]
        }
        guard let projectRoot else { return [] }

        let resolvedRoot = resolvingSymlinksEvenIfMissing(projectRoot)
        let candidate = resolvingSymlinksEvenIfMissing(projectRoot.appendingPathComponent(derivedDataPath))
        let rootComponents = resolvedRoot.pathComponents
        let isStrictDescendant = candidate.pathComponents.count > rootComponents.count
            && Array(candidate.pathComponents.prefix(rootComponents.count)) == rootComponents
        guard !isStrictDescendant else { return [] }

        return [ConfigurationIssue(
            severity: .error,
            path: "project.derivedDataPath",
            message: "'\(derivedDataPath)' resolves to \(candidate.path), outside the project directory, "
                + "once symlinks are followed — most likely a symlinked path component. Every concurrent "
                + "worker's sandbox recreates that same symlink (see WorkspaceManager), so every worker "
                + "would still share or escape into \(candidate.path), exactly as an absolute or "
                + "'..'-traversing path would."
        )]
    }

    /// `URL.resolvingSymlinksInPath()` only resolves the parts of a path that
    /// actually exist on disk — confirmed against a real symlink: it happily
    /// resolves the symlink itself, but appending a component that does not
    /// exist yet (e.g. `ExternalDD/build`, where `build` is a directory
    /// `xcodebuild` has not created yet) leaves the whole path unresolved,
    /// symlink included. That is exactly the case that matters here: nothing
    /// requires `project.derivedDataPath` to already exist before a run
    /// starts, so trusting `resolvingSymlinksInPath()` alone would silently
    /// pass a validation this run right up until the moment a *second* run
    /// (or an earlier `xcodebuild` step) had already created that directory.
    /// This resolves symlinks in the longest ancestor that does exist, then
    /// reattaches whatever trailing components do not.
    private static func resolvingSymlinksEvenIfMissing(_ url: URL) -> URL {
        let fileManager = FileManager.default
        var existingAncestor = url.standardizedFileURL
        var missingSuffix: [String] = []
        while !fileManager.fileExists(atPath: existingAncestor.path), existingAncestor.pathComponents.count > 1 {
            missingSuffix.append(existingAncestor.lastPathComponent)
            existingAncestor = existingAncestor.deletingLastPathComponent()
        }
        return missingSuffix.reversed().reduce(existingAncestor.resolvingSymlinksInPath()) {
            $0.appendingPathComponent($1)
        }.standardizedFileURL
    }

    /// `stratifyBy: .operatorSubtype` has its own knob (`minimumPerOperator`)
    /// that only makes sense in that mode — split out so `validate` itself
    /// does not have to grow a branch per knob.
    private static func validateBudgetSampling(_ budget: BudgetSettings) -> [ConfigurationIssue] {
        var issues: [ConfigurationIssue] = []

        if budget.selection == .v2 {
            issues += validateBudgetSelectionV2(budget)
        } else if budget.minimumPerStratum != nil || budget.weight != nil {
            // v1-only knobs still get evaluated below (`stratifyBy`), but v2's
            // own knobs are meaningless there — warn the same way
            // `minimumPerOperator` is warned about outside `.operatorSubtype`.
            if budget.minimumPerStratum != nil {
                issues.append(ConfigurationIssue(
                    severity: .warning,
                    path: "execution.budget.minimumPerStratum",
                    message: "Only applies under selection: v2; ignored otherwise."
                ))
            }
            if budget.weight != nil {
                issues.append(ConfigurationIssue(
                    severity: .warning,
                    path: "execution.budget.weight",
                    message: "Only applies under selection: v2; ignored otherwise."
                ))
            }
        }

        guard budget.stratifyBy == .operatorSubtype else {
            if budget.minimumPerOperator != nil {
                issues.append(ConfigurationIssue(
                    severity: .warning,
                    path: "execution.budget.minimumPerOperator",
                    message: "Only applies under stratifyBy: operatorSubtype; ignored otherwise."
                ))
            }
            return issues
        }

        // operatorSubtype has to know how many mutants it is dividing among
        // operators; without maxMutants it has no budget to allocate at all,
        // and doing nothing would defeat the entire point of asking for it.
        if budget.maxMutants == nil {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.budget.stratifyBy",
                message: "'operatorSubtype' requires execution.budget.maxMutants to be set."
            ))
        }
        if let minimumPerOperator = budget.minimumPerOperator, minimumPerOperator < 1 {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.budget.minimumPerOperator",
                message: "Must be at least 1 when present."
            ))
        }
        return issues
    }

    /// `selection: .v2`'s own validation (the budget-selection budget and compatibility semantics). Weight
    /// *completeness* against the real operator set is not checkable here —
    /// operators aren't known until planning-time discovery — so only each
    /// configured value's range is checked; `BudgetSelectorV2.allocateCounts`
    /// itself enforces full-coverage-or-nothing at plan time and throws
    /// `.invalidWeightConfiguration` if violated (`MutationPlanner`
    /// surfaces that as `PlannerError.budgetSelectionV2Failed`).
    private static func validateBudgetSelectionV2(_ budget: BudgetSettings) -> [ConfigurationIssue] {
        var issues: [ConfigurationIssue] = []

        // Withdrawn 2026-09-05, unconditionally and before any other check.
        //
        // v2's own evaluation closed inconclusive and concluded that it
        // should ship neither as the default nor as an opt-in production
        // feature on the strength of that evaluation — it lost to v1 on both
        // of the larger corpora measured. It shipped anyway, reachable from a
        // plain `execution.budget.selection: v2`, in v0.1.0 and v0.2.0. See
        // The budget-selection v2 spec for the specification and the current status.
        //
        // Rejected here with a named, actionable message rather than deleted
        // from `BudgetSettings`: deleting the key would turn an existing
        // `selection: v2` config into the generic unknown-key error, which
        // does not say why it went away.
        //
        // Nothing else is removed. The `.v2` planner dispatch,
        // `BudgetSelectorV2` itself, its test suite and `BudgetV2Eval` all
        // remain, because the evaluation names a re-run that would clear
        // them; lifting the withdrawal is deleting this one `issues.append`.
        // The checks below stay for the same reason — unreachable for a user
        // today, correct again the moment it is lifted.
        issues.append(ConfigurationIssue(
            severity: .error,
            path: "execution.budget.selection",
            message: """
            Budget Selection v2 is withdrawn pending evaluation and cannot be used. \
            Remove execution.budget.selection (and any minimumPerStratum/weight), or set \
            selection: v1.
            """
        ))

        // v2 has to know how many mutants it is dividing among strata; without
        // maxMutants there is no budget to allocate, same requirement as
        // stratifyBy: operatorSubtype above.
        if budget.maxMutants == nil {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.budget.selection",
                message: "'v2' requires execution.budget.maxMutants to be set."
            ))
        }
        if let minimumPerStratum = budget.minimumPerStratum, minimumPerStratum < 1 {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "execution.budget.minimumPerStratum",
                message: "Must be at least 1 when present."
            ))
        }
        if let weight = budget.weight {
            let weightValidRange = 1 ... 1_000_000
            for (stratumID, value) in weight.sorted(by: { $0.key < $1.key }) where !weightValidRange.contains(value) {
                issues.append(ConfigurationIssue(
                    severity: .error,
                    path: "execution.budget.weight.\(stratumID)",
                    message: "Must be an integer in \(weightValidRange), got \(value)."
                ))
            }
        }
        return issues
    }

    public static func hasErrors(_ configuration: Configuration) -> Bool {
        validate(configuration).contains { $0.severity == .error }
    }
}

/// JSON Schema draft for editor completion and static validation of the stable
/// public configuration surface. Kept in code so the schema version moves in
/// lock-step with `Configuration` rather than becoming a stale checked-in copy.
///
/// `ConfigurationSchemaParityTests` asserts every `Codable` key of every
/// settings struct appears here, so adding a public setting without adding it
/// to the schema fails the build. Extend a section by adding to `properties`
/// in both places at once.
///
/// `$id` below must stay byte-identical to `Schema/mutantkit-v1.json`'s own
/// `$id` — that checked-in file is this exact document, actually hosted, and
/// `ConfigurationSchemaParityTests`'s drift guard fails the build the moment
/// the two disagree (on the `$id` line or anything else).
///
/// `$id` points at a `raw.githubusercontent.com` URL pinned to the `v0.3.0`
/// release tag, not `main`. This file (`Schema/mutantkit-v1.json`) was new
/// when introduced and did not exist on the last cut tag at the time
/// (`v0.2.0`), so it was initially pinned to `main` instead — a tag pin
/// would have 404'd for every consumer from the moment that work merged,
/// defeating the point of hosting an editor-facing schema at all. Re-pinned
/// to `v0.3.0` once that tag shipped and actually included this file
/// (verified: `git show v0.3.0:Schema/mutantkit-v1.json` succeeds), per the
/// plan this comment already laid out — regaining the stronger, citably
/// stable guarantee a tag pin gives over a branch URL that can in principle
/// drift out from under a consumer with no version bump to warn them.
/// Re-pin again to the next release tag whenever this document's content
/// actually changes (bump here, in `Schema/mutantkit-v1.json`, and in
/// `ConfigurationLoader.schemaURL` together) — config format version 1
/// (`Configuration.version`) has never changed shape, so there has been no
/// occasion to do this yet. If an incompatible version 2 ever ships, it
/// gets its own file (`mutantkit-v2.json`) and its own `$id` rather than
/// mutating this one out from under existing consumers.
public enum ConfigurationJSONSchema {
    public static let document = #"""
    {
      "$schema": "https://json-schema.org/draft/2020-12/schema",
      "$id": "https://raw.githubusercontent.com/juntaki/mutantkit/v0.3.0/Schema/mutantkit-v1.json",
      "title": "MutantKit configuration",
      "type": "object",
      "additionalProperties": false,
      "properties": {
        "version": { "type": "integer", "const": 1 },
        "project": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "kind": { "enum": ["auto", "swiftPackageMacOS", "swiftPackageApple", "xcodeProject", "xcodeWorkspace"] },
            "path": { "type": ["string", "null"] },
            "scheme": { "type": ["string", "null"] },
            "destination": { "type": ["string", "null"] },
            "derivedDataPath": { "type": ["string", "null"] }
          }
        },
        "sources": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "include": { "type": "array", "items": { "type": "string" } },
            "exclude": { "type": "array", "items": { "type": "string" } }
          }
        },
        "tests": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "targets": { "type": "array", "items": { "type": "string" } },
            "extraArguments": { "type": "array", "items": { "type": "string" } },
            "parallel": { "type": "boolean" }
          }
        },
        "operators": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "profile": { "enum": ["default", "stronger", "all", "conservative", "experimental", null] },
            "disable": { "type": "array", "items": { "type": "string" } },
            "enable": { "type": "array", "items": { "type": "string" } },
            "sideEffectCallRemoval": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": { "excludeCalls": { "type": "array", "items": { "type": "string" } } }
            }
          }
        },
        "execution": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "profile": { "enum": ["reference", "optimized", "experimental"] },
            "strategy": { "enum": ["isolated", "schemata"] },
            "workers": { "anyOf": [{ "type": ["integer", "null"], "minimum": 1 }, { "const": "auto" }] },
            "budget": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": {
                "maxMutants": { "type": ["integer", "null"], "minimum": 1 },
                "maxDurationSeconds": { "type": ["number", "null"], "exclusiveMinimum": 0, "maximum": 31622400 },
                "seed": { "type": ["integer", "null"], "minimum": 0 },
                "stratifyBy": { "enum": ["subtype", "operatorSubtype", null] },
                "minimumPerOperator": { "type": ["integer", "null"], "minimum": 1 },
                "selection": { "enum": ["v1", "v2", null], "description": "v1 only. 'v2' is withdrawn pending evaluation and is rejected at configuration validation." },
                "minimumPerStratum": { "type": ["integer", "null"], "minimum": 1 },
                "weight": {
                  "type": ["object", "null"],
                  "additionalProperties": { "type": "integer", "minimum": 1, "maximum": 1000000 }
                }
              }
            },
            "diffBase": { "type": ["string", "null"] },
            "measureCoverage": { "type": "boolean" },
            "selectCoveringTests": { "type": "boolean" },
            "incrementalBuild": { "type": "boolean" },
            "retestKilledMutants": { "type": "boolean" },
            "confirmCrashKills": { "type": "boolean" },
            "confirmTimedOutMutants": { "type": "boolean" },
            "earlyAbortSelectedTests": { "type": "boolean" },
            "testBatchSize": { "type": ["integer", "null"], "minimum": 1 },
            "noOpCanarySampleRate": { "type": "number", "minimum": 0, "maximum": 1 },
            "simulatorPool": { "type": "boolean" },
            "sharedModuleCache": { "type": "boolean" },
            "cleanSubtreeCloning": { "type": "boolean" },
            "profileCoverageSkip": { "type": "boolean" },
            "coverageGranularity": { "enum": ["test", "suite"] },
            "coverageWorkers": { "type": ["integer", "null"], "minimum": 1, "maximum": 256, "description": "Concurrent per-test coverage measurements, 1 to 256. Unset: half the host's active processors, from one to eight. Set or unset, lowered when the open-file limit cannot carry it." }
          }
        },
        "timeouts": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "baseline": { "anyOf": [{ "type": "number", "exclusiveMinimum": 0, "maximum": 31622400 }, { "type": "string" }], "description": "Seconds or a duration such as 90s; greater than 0, at most 366 days." },
            "mutant": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": {
                "strategy": { "enum": ["fixed", "adaptive"] },
                "multiplier": { "type": "number", "exclusiveMinimum": 0 },
                "minimum": { "anyOf": [{ "type": "number", "exclusiveMinimum": 0, "maximum": 31622400 }, { "type": "string" }], "description": "Seconds or a duration such as 30s; greater than 0, at most 366 days. Must not exceed maximum under the adaptive strategy." },
                "maximum": { "anyOf": [{ "type": "number", "exclusiveMinimum": 0, "maximum": 31622400 }, { "type": "string" }], "description": "Seconds or a duration such as 5m; greater than 0, at most 366 days." },
                "overheadAllowance": { "anyOf": [{ "type": "number", "minimum": 0, "maximum": 31622400 }, { "type": "string" }], "description": "Seconds or a duration; 0 or more, at most 366 days." }
              }
            },
            "terminationGracePeriod": { "anyOf": [{ "type": "number", "minimum": 0, "maximum": 31622400 }, { "type": "string" }], "description": "Seconds or a duration; 0 (SIGKILL immediately) or more, at most 366 days." }
          }
        },
        "reports": {
          "type": "array",
          "items": { "enum": ["console", "xcode", "json", "stryker-json", "html", "ci-summary", "sonar", "github-actions", "sarif"] },
          "uniqueItems": true
        },
        "qualityGate": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "testedScore": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": { "minimum": { "type": ["number", "null"], "minimum": 0, "maximum": 100 } }
            },
            "effectiveScore": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": { "minimum": { "type": ["number", "null"], "minimum": 0, "maximum": 100 } }
            },
            "regression": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": { "maximumDrop": { "type": ["number", "null"], "minimum": 0, "maximum": 100 } }
            },
            "survived": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": { "newMaximum": { "type": ["integer", "null"], "minimum": 0 } }
            },
            "integrityViolations": {
              "type": ["object", "null"],
              "additionalProperties": false,
              "properties": { "maximum": { "type": ["integer", "null"], "enum": [0, null], "description": "Only 0 is supported: the gate always fails on an integrity violation." } }
            }
          }
        },
        "evidence": {
          "type": ["object", "null"],
          "additionalProperties": false,
          "properties": {
            "archive": { "type": "boolean" },
            "keep": { "type": ["integer", "null"], "minimum": 1 },
            "pruneLegacy": { "type": "boolean" }
          }
        }
      }
    }
    """#
}

extension ConfigurationValidator {
    private static func validateQualityGate(_ gate: QualityGateSettings) -> [ConfigurationIssue] {
        var issues: [ConfigurationIssue] = []
        func percent(_ value: Double?, _ path: String) {
            guard let value, !(value.isFinite && (0 ... 100).contains(value)) else { return }
            issues.append(ConfigurationIssue(
                severity: .error, path: path, message: "Must be a finite percentage between 0 and 100."
            ))
        }
        percent(gate.testedScore?.minimum, "qualityGate.testedScore.minimum")
        percent(gate.effectiveScore?.minimum, "qualityGate.effectiveScore.minimum")
        percent(gate.regression?.maximumDrop, "qualityGate.regression.maximumDrop")
        if let maximum = gate.integrityViolations?.maximum, maximum != 0 {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "qualityGate.integrityViolations.maximum",
                message: "Must be 0 (found \(maximum)): the gate always fails on an integrity violation."
            ))
        }
        if let newMaximum = gate.survived?.newMaximum, newMaximum < 0 {
            issues.append(ConfigurationIssue(
                severity: .error, path: "qualityGate.survived.newMaximum", message: "Must be zero or more."
            ))
        }
        return issues
    }

    private static func validateTimeouts(_ timeouts: TimeoutSettings) -> [ConfigurationIssue] {
        var issues: [ConfigurationIssue] = []

        if !ConfigurationLimits.isPositiveDuration(timeouts.baselineSeconds) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "timeouts.baseline",
                message: "Must be greater than zero and at most \(ConfigurationLimits.maximumDurationText)."
            ))
        }
        if !ConfigurationLimits.isNonNegativeDuration(timeouts.terminationGracePeriodSeconds) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "timeouts.terminationGracePeriod",
                message: "Must be zero (SIGKILL immediately) or more, and at most \(ConfigurationLimits.maximumDurationText)."
            ))
        }

        let mutant = timeouts.mutant
        if !ConfigurationLimits.isPositiveDuration(mutant.minimumSeconds)
            || !ConfigurationLimits.isPositiveDuration(mutant.maximumSeconds) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "timeouts.mutant",
                message: "Minimum and maximum timeout values must be greater than zero and at most "
                    + "\(ConfigurationLimits.maximumDurationText)."
            ))
        }
        if !ConfigurationLimits.isNonNegativeDuration(mutant.overheadAllowanceSeconds) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "timeouts.mutant.overheadAllowance",
                message: "Must be zero or more, and at most \(ConfigurationLimits.maximumDurationText)."
            ))
        }
        // Only meaningful for `.adaptive`: `.resolve(baselineDuration:)` never
        // reads `minimumSeconds` under `.fixed` (it returns `maximumSeconds`
        // outright), so a `.fixed` config that only sets `maximum` and leaves
        // `minimum` at its default would otherwise be flagged for a
        // relationship between two numbers that do not interact.
        if mutant.strategy == .adaptive, mutant.minimumSeconds > mutant.maximumSeconds {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "timeouts.mutant",
                message: "minimum must not exceed maximum."
            ))
        }
        if !(mutant.multiplier.isFinite && mutant.multiplier > 0) {
            issues.append(ConfigurationIssue(
                severity: .error,
                path: "timeouts.mutant.multiplier",
                message: "Must be a finite number greater than zero."
            ))
        }

        return issues
    }
}

/// Finite, meaningful ranges for numeric durations. The upper bound rejects
/// values that only overflow later when converted to clock units.
public enum ConfigurationLimits {
    public static let maximumDurationSeconds: Double = 366 * 24 * 3600
    static let maximumDurationText = "366 days"
    /// Ceiling for `execution.coverageWorkers`: each worker clones the build products and runs its own test process.
    public static let maximumCoverageWorkers = 256

    static func isPositiveDuration(_ value: Double) -> Bool {
        value.isFinite && value > 0 && value <= maximumDurationSeconds
    }

    static func isNonNegativeDuration(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= maximumDurationSeconds
    }
}
