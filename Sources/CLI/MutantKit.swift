import ArgumentParser
import Foundation
import MutationExecution
import MutationModel

// Glibc's `stdout` is shared mutable state, which Swift 6 refuses to reference; the C shim sets it.
#if !canImport(Darwin)
    import MutantKitPlatformC
#endif

/// The process entry point, separate from `MutantKit` itself only so stdout's
/// buffering can be set before ArgumentParser writes anything to it.
///
/// A C runtime gives stdout line buffering when it is a terminal and *block*
/// buffering otherwise. Every long-running command here is routinely run into
/// a pipe — a CI log, a `tee`, an agent's captured output — and block
/// buffering means a run that takes hours emits nothing until a 4KB buffer
/// fills or the process exits. Confirmed in the field: a real run's per-test
/// coverage pass and its mutant loop were both invisible from outside, and
/// `ps` was the only way to tell the run was alive. Some CI systems also kill
/// a job that has produced no output for long enough, which turns this from
/// an ergonomic problem into a failed run.
///
/// `_IOLBF`, not `_IONBF`: a line at a time is exactly the granularity every
/// writer here produces, and unbuffered would make a syscall per byte for no
/// added promptness. (This repo's own private probe executables already do
/// the same thing for the same reason; the shipped binary simply never did.)
@main
enum MutantKitMain {
    static func main() async {
        #if canImport(Darwin)
            setvbuf(stdout, nil, _IOLBF, 0)
        #else
            _ = mutantkit_stdout_line_buffered()
        #endif
        // Before anything is spawned: every supervised attempt holds pipes and (Linux) cgroup and pidfd handles.
        // `run` reads the effective limit back into its resource snapshot. Spawned tools inherit the raised soft limit;
        // it is the hard limit the user already granted this user.
        let raise = FileDescriptorBudget.raiseSoftLimitToHard()
        if raise.raiseFailed {
            let inForce = raise.effectiveSoft.map(String.init) ?? "unknown"
            StderrDiagnostics.warning("could not raise the open-file limit; the soft limit stays at \(inForce)")
        }
        await MutantKit.main()
    }
}

struct MutantKit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mutantkit",
        abstract: "Trustworthy mutation testing for Swift and Apple platforms.",
        discussion: """
        MutantKit introduces small faults into your code and checks whether your tests \
        notice. Every mutant it reports can be proven to have been applied and executed; \
        when that cannot be proven, MutantKit reports no score rather than a misleading one.

        Start with `mutantkit setup` — it detects your project, checks your environment, and \
        writes a starting `mutantkit.yml` in one step. Prefer to go one step at a time? \
        `mutantkit doctor` checks the environment alone, and `mutantkit init` writes the \
        config alone.
        """,
        version: ToolVersion.summary,
        subcommands: [
            SetupCommand.self,
            InitCommand.self,
            DoctorCommand.self,
            ConfigCommand.self,
            DryRunCommand.self,
            PlanCommand.self,
            RunCommand.self,
            ExecutionProfileCommand.self,
            GateCommand.self,
            PerfCommand.self,
            HistoryCommand.self,
            VerifyCommand.self,
            VerifyRunCommand.self,
            TrustCommand.self,
            InspectCommand.self,
            SurvivorsCommand.self,
            FixPlanCommand.self,
            NextCommand.self,
            ReproduceCommand.self,
            ShardCommand.self,
            MergeCommand.self,
            MigrateCommand.self,
            OperatorCatalogCommand.self,
            CleanLegacySimulatorClonesCommand.self
        ],
        defaultSubcommand: nil
    )
}

// MARK: - Exit codes

/// Exit codes are an API: CI depends on them, so they are enumerated rather than
/// improvised at each call site.
enum MutantKitExit {
    /// The run completed and its results are trustworthy. Surviving mutants do
    /// NOT make this non-zero by default — a survivor is a finding, not a tool
    /// failure, and a suite is not broken for having one.
    static let success: Int32 = 0
    /// The tool could not do its job: bad config, unreadable plan, no project.
    static let operationalError: Int32 = 1
    /// The run happened but its own invariants did not reconcile, so no score was
    /// produced. Distinct from an operational error because the difference
    /// matters to whoever reads the CI log.
    static let integrityFailure: Int32 = 2
    /// Mutants survived and the caller asked for that to fail the build.
    static let survivorsFound: Int32 = 3
    /// A trusted report missed an explicit CI mutation-quality threshold.
    static let qualityGateFailure: Int32 = 4
    /// `trust` found nothing wrong but could not verify every required check
    /// (typically: no plan was available), so it does not vouch for the
    /// report. Distinct from `integrityFailure`, which means a mismatch.
    static let notFullyVerified: Int32 = 5
    /// `run --require-schemata` asked for a valid schemata measurement and the run
    /// fell back to isolated execution (or never used schemata) beyond what was allowed.
    static let qualificationFailed: Int32 = 6
    /// `run` was stopped by SIGINT/SIGTERM/SIGHUP (or its escalation). Finished
    /// mutants are checkpointed and, when any exist, a clearly-marked partial
    /// report was written; re-running the same command resumes. Never a
    /// success: the plan was not fully measured.
    static let interrupted: Int32 = 7
    /// `run` finished, but more than `InfrastructureResultPolicy.maximumShare` of its mutants ended as
    /// infrastructure failures, so the score describes only the few that reached a test. The report is
    /// written; `gate` refuses it too.
    static let infrastructureDominated: Int32 = 8

    /// Runs `body`, mapping any error it throws — other than one that
    /// already carries its own deliberate exit code (`ExitCode`) — to
    /// `operationalError`, explicitly. A JSON decode failure, a
    /// `ConfigurationLoader` error, or plain file I/O reaching this point
    /// would otherwise propagate unmapped and fall through to
    /// `ArgumentParser`'s own default failure exit code, which today
    /// happens to equal `operationalError` only by coincidence, not by
    /// design — this tool's exit codes are a stable, deliberate API (see
    /// this enum's own doc comment), and every path that reaches one should
    /// say so on purpose rather than by accident.
    static func onFailure<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let exitCode as ExitCode {
            throw exitCode
        } catch {
            StderrDiagnostics.error("\(error)")
            throw ExitCode(operationalError)
        }
    }
}

// MARK: - Shared options

struct CommonOptions: ParsableArguments {
    @Option(name: .long, help: "Path to the project root. Defaults to the current directory.")
    var projectRoot: String?

    @Option(name: [.customLong("config"), .customShort("c")], help: "Path to mutantkit.yml.")
    var configPath: String?

    var resolvedProjectRoot: URL {
        URL(fileURLWithPath: projectRoot ?? FileManager.default.currentDirectoryPath)
            .standardizedFileURL
    }
}

/// Flags that override the config file.
///
/// Every one is optional with no default, so "not passed" is distinguishable
/// from "passed the default value". Without that distinction a flag's default
/// would silently outrank the user's config file, which inverts the documented
/// precedence.
struct OverrideOptions: ParsableArguments {
    @Option(name: .long, help: "Xcode scheme to build.")
    var scheme: String?

    @Option(name: .long, help: "xcodebuild destination, e.g. 'platform=iOS Simulator,name=<device name>' (an installed simulator).")
    var destination: String?

    @Option(name: .long, help: "Concurrent mutants. Defaults to half the core count.")
    var workers: Int?

    @Option(name: .long, help: "Operator profile: default, stronger, or all (legacy: conservative, experimental).")
    var profile: String?

    /// Deliberately a separate flag from `--profile` above, not a shared
    /// name: that one already means `operators.profile` (a different
    /// setting entirely — which mutation operators run at all, not how
    /// they execute), and reusing it here would make one flag silently
    /// mean two unrelated things depending on which config key happened to
    /// read it.
    @Option(name: .long, help: "Execution profile: reference, optimized, or experimental. See `mutantkit execution-profile`.")
    var executionProfile: String?

    @Option(name: .long, help: "Plan, or run, at most this many mutants.")
    var maxMutants: Int?

    func apply(to configuration: inout Configuration) throws {
        if let scheme { configuration.project.scheme = scheme }
        if let destination { configuration.project.destination = destination }
        // Named after the flag the user typed, not the configuration key the value would land in.
        if let workers {
            try OptionRules.enforce(OptionRules.integer("--workers", workers, atLeast: 1))
            configuration.execution.workers = workers
        }
        if let maxMutants {
            try OptionRules.enforce(OptionRules.integer("--max-mutants", maxMutants, atLeast: 1))
            configuration.execution.budget.maxMutants = maxMutants
        }
        if let executionProfile {
            guard let parsed = ExecutionProfile(rawValue: executionProfile) else {
                // v0.5 Stable Contracts: diagnostics go to stderr, not
                // stdout — this is shared by every command with an
                // `--execution-profile`/`--profile` override, several of
                // which support `--json`, and a diagnostic printed to
                // stdout ahead of that branch is exactly the kind of prose
                // leak fixed elsewhere in this pass (OperatorCatalogCommand,
                // NextCommand, FixPlanCommand).
                StderrDiagnostics.note("Unknown execution profile '\(executionProfile)'. Expected: reference, optimized, experimental.")
                throw ExitCode(MutantKitExit.operationalError)
            }
            configuration.execution.profile = parsed
        }
        if let profile {
            guard let parsed = OperatorProfile(rawValue: profile) else {
                // Bad input, not a usage-syntax error `ArgumentParser`'s own
                // `ValidationError` (exit 64) would suggest: every other bad-
                // input case in the commands that reach here already throws
                // `MutantKitExit.operationalError` explicitly, and this one
                // should be no different (see the CLI's own exit-code
                // contract, `MutantKitExit`). Diagnostics go to stderr, not
                // stdout — see the identical note above.
                StderrDiagnostics.note("Unknown operator profile '\(profile)'. Expected: default, stronger, all (legacy: conservative, experimental).")
                throw ExitCode(MutantKitExit.operationalError)
            }
            configuration.operators.profile = parsed
        }
    }
}
