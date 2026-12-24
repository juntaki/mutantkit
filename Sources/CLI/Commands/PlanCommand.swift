import ArgumentParser
import Foundation
import MutationModel
import MutationPlanner

struct PlanCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Discover mutations and write a Mutation Plan.",
        discussion: """
        Planning never writes to your source. It produces a JSON plan that is the \
        single source of truth for everything downstream — running, sharding, \
        resuming and reproducing all read it and nothing else.
        """
    )

    @OptionGroup var common: CommonOptions
    @OptionGroup var overrides: OverrideOptions

    @Option(name: [.customLong("output"), .customShort("o")], help: "Where to write the plan.")
    var output = "plan.json"

    @Option(name: .long, help: """
    Only mutate code changed against this git ref, e.g. origin/main. \
    Untracked (non-ignored) .swift files count as fully changed.
    """)
    var diffBase: String?

    @Option(name: .long, help: "Alias for --diff-base, matching incremental mutation-testing terminology.")
    var since: String?

    @Option(name: .long, help: "Mutation suppression file. Defaults to .mutantkitignore when that file exists.")
    var ignoreFile: String?

    @Option(name: .long, help: """
    Only plan mutations matching a rule in this file (same grammar as .mutantkitignore). \
    The rest are recorded as skipped (notIncluded).
    """)
    var includeFile: String?

    func run() async throws {
        let root = common.resolvedProjectRoot
        var settings = try ConfigurationLoader.load(explicitPath: common.configPath, projectRoot: root)
        try overrides.apply(to: &settings)

        try ConfigurationPreflight.run(settings, projectRoot: root)
        // Resolved separately from `settings.sources`, never assigned back
        // into it: `settings.configurationHash` (recorded in the plan, and
        // what `run` later recomputes from its own freshly-loaded
        // `mutantkit.yml` to check compatibility) must keep reflecting the
        // config file exactly as written, not this run's live-expanded
        // scope — see `MutationPlanner.makePlan`'s own doc comment on
        // `PlanningExternalInputs.sourcesOverride`.
        let liveSwiftPMSources = await SwiftPMLiveSourceResolution.resolve(configuration: settings, root: root)

        try Self.validateDiffBaseAndSince(diffBase: diffBase, since: since)
        let includes = try includeFile.map { try Self.loadIncludeFilter($0, root: root) }
        let diffBaseOverride = diffBase ?? since
        if let base = diffBaseOverride {
            settings.execution.diffBase = base
        }

        // Gathered here because the planner runs no subprocesses — keeping it
        // pure is what makes plans testable without a toolchain.
        let toolchain = try await resolvedToolchain(root: root)

        var scope: DiffScope?
        if let base = settings.execution.diffBase {
            scope = try await GitDiff.changedLines(since: base, in: root)
            print("Diff scope against \(base): \(scope?.changedFiles.count ?? 0) changed file(s)")
        }

        let defaultIgnore = root.appendingPathComponent(".mutantkitignore")
        let suppressionURL: URL? = if let ignoreFile {
            URL(fileURLWithPath: ignoreFile, relativeTo: root).standardizedFileURL
        } else if FileManager.default.fileExists(atPath: defaultIgnore.path) {
            defaultIgnore
        } else {
            nil
        }

        var externalRules = MutationSuppressionSet(rules: [])
        if let suppressionURL {
            externalRules = try Self.loadRules(suppressionURL, flag: "--ignore-file")
        }

        // Inline `mutantkit:disable` comments are read by the planner from the
        // same source snapshot it discovers from, so CLI and programmatic
        // callers get identical suppression and the budget sees only eligible
        // mutants.
        let includeSource = includes?.source ?? ""
        var plan = try await MutationPlanner().makePlan(
            configuration: settings,
            projectRoot: root,
            toolchain: toolchain,
            diffScope: scope,
            inputs: PlanningExternalInputs(
                sourcesOverride: liveSwiftPMSources,
                suppressions: externalRules,
                includes: includes,
                onIncludeGate: { Self.report($0, source: includeSource) }
            )
        )

        plan.diffBaseOverride = diffBaseOverride
        plan.maxMutantsOverride = overrides.maxMutants

        let suppressed = plan.skipped.filter { $0.reason == .userRequested }.count
        if suppressed > 0 || suppressionURL != nil {
            print("Mutation suppressions: \(suppressed) mutation(s) skipped "
                + "(\(suppressionURL.map { "\($0.path), " } ?? "")inline source comments)")
        }

        let url = URL(fileURLWithPath: output)
        let encoded = try plan.encoded()
        try encoded.write(to: url, options: .atomic)

        Self.warnIfNothingDiscovered(plan)

        print("""

        Plan \(plan.planID)
          discovered: \(plan.discoveredCount)
          planned:    \(plan.mutations.count)
          skipped:    \(plan.skipped.count)
          operators:  \(plan.operators.map(\.id).joined(separator: ", "))
          files:      \(plan.sourceFileHashes.count)

        Wrote \(url.path)
        Next: `mutantkit run --plan \(output)`
        """)

        if !plan.skipped.isEmpty {
            let summary = SkipReasonCount.tally(plan.skipped)
                .map { "\($0.reason.rawValue): \($0.count)" }
                .joined(separator: ", ")
            print("\nSkipped breakdown — \(summary)")
        }

        // Only budget sampling narrows an eligible pool per operator, so this
        // is silent when nothing was budget-dropped — an unbudgeted plan (or
        // one small enough that every eligible mutant was kept) has nothing
        // here worth printing.
        let operatorBudget = OperatorBudgetSummary.tally(mutations: plan.mutations, skipped: plan.skipped)
        if operatorBudget.contains(where: { $0.budgetDropped > 0 }) {
            print("\nBudget selection by operator:")
            for entry in operatorBudget {
                print("  \(entry.operatorID): eligible \(entry.eligible), selected \(entry.selected), " +
                    "budgetDropped \(entry.budgetDropped)")
            }
        }
    }

    /// A rejected rule names its file: both rule files share one grammar.
    private static func loadRules(_ url: URL, flag: String) throws -> MutationSuppressionSet {
        let text: String
        do {
            text = try UserFile.text(
                at: url.path, role: "rules file",
                remedy: "The file holds one rule per line, such as `file:Sources/Foo.swift`."
            )
        } catch {
            StderrDiagnostics.note("\(flag): \(error)")
            throw ExitCode(MutantKitExit.operationalError)
        }
        do {
            return try MutationSuppressionSet.parse(text)
        } catch let error as MutationSuppressionError {
            StderrDiagnostics.note("\(url.path): \(error)")
            throw ExitCode(MutantKitExit.operationalError)
        }
    }

    /// A file with no rules is bad input: it would plan nothing.
    static func loadIncludeFilter(_ path: String, root: URL) throws -> MutationIncludeFilter {
        let url = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
        let rules = try loadRules(url, flag: "--include-file")
        guard !rules.rules.isEmpty else {
            StderrDiagnostics.note("--include-file \(path) contains no rules.")
            throw ExitCode(MutantKitExit.operationalError)
        }
        return MutationIncludeFilter(rules: rules, source: path)
    }

    /// Include typos narrow silently, so every rule that matched nothing is named.
    private static func report(_ summary: MutationIncludeFilter.Summary, source: String) {
        print("Include filter: kept \(summary.kept) of \(summary.considered) (\(source))")
        for rule in summary.unmatchedRules {
            StderrDiagnostics.note("warning: include rule `\(rule)` matched no mutant.")
        }
        if summary.kept == 0, summary.considered > 0 {
            StderrDiagnostics.note("warning: include rules kept 0 of \(summary.considered) mutants.")
        }
    }

    /// Pulled out of `run()` so this bad-input check is directly testable —
    /// mirroring how `RunCommand` pulls out its own validation/history
    /// helpers for the same reason. Bad input, not a usage-syntax error:
    /// every other bad-input case in this command already throws
    /// `MutantKitExit.operationalError` explicitly rather than
    /// `ArgumentParser`'s own `ValidationError` (exit 64), and this one
    /// should be no different (see `MutantKitExit`'s own exit-code
    /// contract).
    static func validateDiffBaseAndSince(diffBase: String?, since: String?) throws {
        if diffBase != nil, since != nil, diffBase != since {
            // v0.5 Stable Contracts: diagnostics go to stderr, not stdout.
            StderrDiagnostics.note("Pass either --diff-base or --since, not two different refs.")
            throw ExitCode(MutantKitExit.operationalError)
        }
    }

    // A plan is the single source of truth everything downstream reads —
    // writing one now would bake an under-evidenced toolchain identity into
    // it permanently, with no way for `verify`/`run` to later tell
    // "provably unknown" apart from "the probe just happened to fail."
    // Failing here instead means every plan.json that does get written
    // always has a trustworthy toolchain identity.
    private func resolvedToolchain(root: URL) async throws -> ToolchainFingerprint {
        // A containment refusal (Linux without a delegated cgroup) propagates with its own remedy.
        let toolchainProbe = try await ToolchainProbe.fingerprint(workingDirectory: root)
        guard let toolchain = Self.toolchainForPlanning(from: toolchainProbe) else {
            // v0.5 Stable Contracts: diagnostics go to stderr, not stdout.
            StderrDiagnostics.write("""
            Could not establish this machine's toolchain identity: a probe \
            (swift/xcodebuild/xcrun) failed, timed out, or produced no \
            parseable output. Writing a plan now would record an \
            under-evidenced toolchain identity in plan.json. Re-run \
            `mutantkit plan` once the toolchain can be probed cleanly.\n
            """)
            throw ExitCode(MutantKitExit.operationalError)
        }
        return toolchain
    }

    /// v0.5 Stable Contracts: a real-project discovery pass found a config
    /// whose `sources.include` glob (the `setup`-generated SwiftPM-shaped
    /// `Sources/**` default, against a project whose real sources live
    /// elsewhere — a plain Xcode-app-template layout, in the case that
    /// surfaced this) matched nothing at all. `plan` still exited 0 with a
    /// plausible-looking "discovered: 0" summary and wrote a technically-
    /// valid, entirely empty plan — nothing distinguished "this project
    /// genuinely has zero eligible mutation sites" from "sources.include
    /// matches no real file." Both are real possibilities; only the second
    /// is almost always a misconfiguration, and it is the overwhelmingly
    /// more likely one for any project with actual production code.

    private static func warnIfNothingDiscovered(_ plan: MutationPlan) {
        guard plan.discoveredCount == 0 else { return }
        StderrDiagnostics.write("""
        warning: zero mutations discovered. This is either a genuinely trivial project, \
        or sources.include/exclude in mutantkit.yml does not match this project's real \
        source layout (a common cause: setup's generated default of "Sources/**" assumes \
        a SwiftPM-style layout, which a plain Xcode-app-template project — sources directly \
        under a folder named after the app, not "Sources/" — does not follow). Check \
        sources.include against your project's actual source directories.\n\n
        """)
    }
}

extension PlanCommand {
    /// The fingerprint to plan with, or `nil` when `probe`'s own toolchain
    /// identity was under-evidenced. Split out from `run()` purely so this
    /// decision can be pinned by a direct, no-subprocess unit test
    /// (`PlanCommandToolchainEvidenceTests`) that hand-constructs
    /// `ToolchainProbeResult` values, mirroring `ToolchainProbe
    /// .combinedIdentityEvidenceComplete`'s own reason for existing as a
    /// standalone function.
    static func toolchainForPlanning(from probe: ToolchainProbeResult) -> ToolchainFingerprint? {
        probe.identityEvidenceComplete ? probe.fingerprint : nil
    }
}
