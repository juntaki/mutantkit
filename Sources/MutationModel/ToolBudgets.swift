#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The one place every external-tool wall-clock budget, grace period, retry
/// delay and poll sleep is named. A bare `timeoutSeconds: 60` at a call site
/// says nothing about why it is 60 and cannot be changed (or scaled with host
/// load) in one move; `ToolBudgetGuardTests` fails on such a literal outside
/// this file and `BenchmarkBudgets.swift`.
///
/// Values are the ones the call sites used before they were named.
public enum ToolBudgets {
    // MARK: Tool wall-clock budgets (seconds)

    /// Read-only tools that inspect local state: `xcodebuild -list`,
    /// target/scheme resolution (`swift package describe`/dependency graph), `xcresulttool`.
    /// These are the calls that should be grown with host load
    /// (`LoadScaledBudget` / `ScaledReadOnlyTool`); not every caller does yet.
    public static let readOnlyToolSeconds: Double = 120
    /// A short metadata probe (`xcrun --find`, `swift --version`, fingerprint
    /// helpers). Read-only.
    public static let quickProbeSeconds: Double = 30
    /// A bounded child that is neither a quick probe nor a long read:
    /// diagnostics, project detection, coverage export, SwiftPM manifest dumps (local-dependency resolver),
    /// `-showdestinations`, the planner preview, `simctl list` (the one grown with
    /// host load here, `LoadScaledBudget`). Read-only except where noted
    /// at the call site.
    public static let boundedToolSeconds: Double = 60
    /// Merging profiles and exporting coverage for every test bundle.
    public static let coverageExportSeconds: Double = 300

    // MARK: Process termination (seconds)

    /// How long a process group gets to exit on SIGTERM before SIGKILL.
    public static let terminationGraceSeconds: Double = 5 // also the config default `timeouts.terminationGracePeriod`
    /// How long to keep reading a killed process's output before giving up.
    public static let outputDrainGraceSeconds: Double = 5
    /// How long to verify, after SIGKILL, that the group is really gone.
    public static let postKillVerificationSeconds: Double = 5
    /// One drain wait on the supervised process's pipes (used twice per run).
    public static let pipeDrainWaitSeconds: Double = 2

    /// Stall-watch poll of a supervised process's progress file.
    public static let stallCheckIntervalSeconds: Double = 0.5
    /// Descendant-tracking poll: unloaded baseline and adaptive ceiling.
    public static let descendantPollBaselineMicroseconds: useconds_t = 1000
    public static let descendantPollMaximumMicroseconds: useconds_t = 50000
    /// Longest gap between descendant scans while no supervised process forks (macOS): forks wake the scan
    /// immediately, so this is a backstop, equal to the polling ceiling the scan used to back off to under load.
    public static let descendantIdleScanSeconds: Double = 0.05
    /// Post-kill verification poll slice.
    public static let postKillSliceSeconds: Double = 0.05

    /// `poll(2)` slice of pipe readers.
    public static let pipeReadPollSliceMilliseconds: Int32 = 50

    // MARK: Mutation test timeouts (seconds): configuration defaults

    public static let baselineTimeoutSeconds: Double = 600
    public static let mutantTimeoutMinimumSeconds: Double = 30
    public static let mutantTimeoutMaximumSeconds: Double = 300
    public static let mutantTimeoutOverheadAllowanceSeconds: Double = 60
    /// Smallest shared allowance for which a native (xcodebuild) timeout is
    /// trusted; the only value exercised against a real hang.
    public static let nativeTimeoutAllowanceFloorSeconds: Double = 60

    // MARK: Simulator (seconds)

    public static let simulatorBootSeconds: Double = 90
    public static let simulatorBootRetryDelaySeconds: Double = 5
    /// Delay between base-device restore attempts.
    public static let simulatorRestoreRetryDelaySeconds: Double = 2
    /// How long an unbound clone record is kept before recovery concludes the
    /// clone was never created.
    public static let unboundCloneRecordGraceSeconds: Double = 600
    /// `simctl` probe in host-resource preflight.
    public static let simctlProbeSeconds: UInt64 = 5
    /// Grace after SIGTERM before SIGKILL for a wedged `simctl` probe.
    public static let simctlKillGraceSeconds: UInt64 = 1

    // MARK: Progress output (seconds)

    /// Quiet period after which the progress reporter writes a heartbeat line.
    public static let progressHeartbeatSeconds: Double = 60

    // MARK: Lock and cache grace (seconds)

    /// An ownerless cache lock file is collected only once this old.
    public static let orphanLockGraceSeconds: Double = 600

    /// A legacy un-owned cache directory is removed only once idle this long.
    public static let legacyDirectoryIdleSeconds: Double = 24 * 3600
    /// Slack when deciding that a run "landed on" its native xcodebuild timeout.
    public static let nativeTimeoutDurationToleranceSeconds: Double = 1

    // MARK: Run interruption (seconds)

    /// A repeat of the signal just acted on within this long is the same stop request, not an escalation
    /// (`timeout` signals a child and then its process group).
    public static let repeatedSignalWindowSeconds: Double = 1.5

    // MARK: Sleeps (microseconds / nanoseconds)

    /// Pause between attempts to take the run-isolation flock.
    public static let isolationLockRetryMicroseconds: UInt32 = 50000
    /// Pause between process-table read attempts.
    public static let processTableRetryMicroseconds: UInt32 = 1000
    /// Pause between post-kill verification samples.
    public static let postKillSampleMicroseconds: UInt32 = 10000
    /// Pause before re-asking `xcodebuild -list` after an empty answer.
    public static let emptySchemeRetryNanoseconds: UInt64 = 500_000_000
}
