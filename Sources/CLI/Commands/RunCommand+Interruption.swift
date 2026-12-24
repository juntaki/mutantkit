import ArgumentParser
import Foundation
import MutationExecution
import MutationModel

/// Turns SIGINT/SIGTERM/SIGHUP into a `RunStopRequest` for the lifetime of a
/// run, and escalates on repeats:
///
/// 1. first signal: stop starting new mutants; mutants already running finish
///    (each is bounded by the mutant timeout) and are checkpointed as usual;
/// 2. second signal: cancel the run, which terminates the in-flight child
///    process trees through `ProcessSupervisor`'s own termination path;
/// 3. third signal: exit immediately. Nothing is lost by this — every finished
///    mutant was already flushed to the checkpoint when it completed.
///
/// A strategy that does not checkpoint per mutant has no graceful stage (nothing
/// finished could be kept, and it would only wait on a long build or coverage pass):
/// its first signal goes straight to step 2.
///
/// The same signal arriving again within `repeatWindow` of the one that was just acted on is the same
/// request, not an escalation: a plain `timeout -s TERM N` delivers SIGTERM to the child and then to its
/// process group, so one request reaches the process twice. A different signal, or the same one after the
/// window, escalates as above (a deliberate second Ctrl-C keeps its meaning; one within the window is ignored).
///
/// The decision logic lives in `handle(signalName:)` so tests drive it
/// directly instead of signalling the test process.
final class RunSignalHandler: @unchecked Sendable {
    static let handledSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]
    /// How long a repeat of the signal just acted on is still the same request.
    static let repeatWindow: TimeInterval = ToolBudgets.repeatedSignalWindowSeconds

    private let stop: RunStopRequest
    private let hasGracefulStage: Bool
    private let onForce: @Sendable () -> Void
    private let onAbort: @Sendable () -> Void
    private let log: @Sendable (String) -> Void
    private let now: @Sendable () -> TimeInterval
    /// The signal that last moved the escalation, and when. Touched only from `handle`, which runs on `queue`.
    private var lastActed: (name: String, at: TimeInterval)?
    private var sources: [DispatchSourceSignal] = []
    /// What each handled signal did before `start()`.
    private var previousActions: [(number: Int32, action: sigaction)] = []
    private let queue = DispatchQueue(label: "mutantkit.run.signals")

    init(
        stop: RunStopRequest,
        hasGracefulStage: Bool = true,
        onForce: @escaping @Sendable () -> Void,
        onAbort: @escaping @Sendable () -> Void = { _exit(MutantKitExit.interrupted) },
        log: @escaping @Sendable (String) -> Void = { StderrDiagnostics.write($0) },
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.now = now
        self.stop = stop
        self.hasGracefulStage = hasGracefulStage
        self.onForce = onForce
        self.onAbort = onAbort
        self.log = log
    }

    static func name(of signalNumber: Int32) -> String {
        switch signalNumber {
        case SIGINT: "SIGINT"
        case SIGTERM: "SIGTERM"
        case SIGHUP: "SIGHUP"
        default: "signal \(signalNumber)"
        }
    }

    func start() {
        for number in Self.handledSignals {
            var previous = sigaction()
            if sigaction(number, nil, &previous) == 0 { previousActions.append((number, previous)) }
            // The default disposition would kill the process before the
            // dispatch source ever saw the signal.
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [self] in handle(signalName: Self.name(of: number)) }
            source.resume()
            sources.append(source)
        }
    }

    /// Restores the dispositions the process had before `start()`, so a signal
    /// after the run no longer goes to a handler nobody is listening to.
    func finish() {
        for source in sources { source.cancel() }
        sources = []
        for var previous in previousActions { sigaction(previous.number, &previous.action, nil) }
        previousActions = []
    }

    func handle(signalName: String) {
        let time = now()
        if let last = lastActed, last.name == signalName, time - last.at < Self.repeatWindow { return }
        lastActed = (signalName, time)
        var phase = stop.request(signal: signalName)
        if phase == .graceful, !hasGracefulStage { phase = stop.request(signal: signalName) }
        switch phase {
        case .running:
            break
        case .graceful:
            log("\n\(signalName): no new mutants will start; waiting for the ones in flight. Results so far are checkpointed. "
                + "Signal again to terminate them now.\n")
        case .forced:
            log("\n\(signalName): terminating in-flight work. Signal again to exit immediately.\n")
            onForce()
        case .abort:
            log("\n\(signalName): exiting immediately. Whatever finished is already saved.\n")
            onAbort()
        }
    }
}

extension RunCommand {
    /// Runs `body` in its own task so a forced stop can cancel it, with
    /// `stop`'s signal handling installed for exactly that long. A forced stop
    /// that ends the run in an error is an interruption, not a failure.
    static func withInterruptHandling(
        stop: RunStopRequest, hasGracefulStage: Bool = true, body: @escaping @Sendable () async throws -> RunReport
    ) async throws -> RunReport {
        let work = Task { try await body() }
        let handler = RunSignalHandler(stop: stop, hasGracefulStage: hasGracefulStage, onForce: { work.cancel() })
        handler.start()
        defer { handler.finish() }
        do {
            return try await work.value
        } catch where stop.isForced && !(error is RunAbortedError) {
            // Whatever the cancellation surfaced as (a planning step may have caught it first), a forced
            // stop is an interruption; an unverified cleanup still outranks it.
            print("\n" + cancelledSummary(signalName: stop.signalName, checkpointed: hasGracefulStage))
            throw ExitCode(MutantKitExit.interrupted)
        }
    }

    /// What an isolated run does that a schemata run, its isolated fallback included, does not.
    static func schemataUnsupportedModesNote(_ execution: ExecutionSettings) -> String {
        let note = "The schemata strategy does not checkpoint or resume, and its isolated fallbacks are evaluated again every run; "
            + "its schemata-scored mutants reuse cached results for an unchanged tree unless --no-resume is given."
        return execution.earlyAbortSelectedTests
            ? note + " execution.earlyAbortSelectedTests does not stop its isolated fallbacks early."
            : note
    }

    /// What to tell the user when a forced stop cancelled a run that has no report to write: the
    /// strategy keeps no per-mutant checkpoint, so nothing it had started is kept.
    static func cancelledSummary(signalName: String?, checkpointed: Bool) -> String {
        let head = "Interrupted (\(signalName ?? "signal")): the run was cancelled and its in-flight work terminated; "
        return head + (checkpointed
            ? "mutants that finished are in the checkpoint. Run the same command to resume."
            : "nothing was recorded. Run the command again to start over.")
    }

    /// Quotes an argument only when a shell would otherwise split or expand it.
    private static func shellQuoted(_ argument: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        if !argument.isEmpty, argument.unicodeScalars.allSatisfy(safe.contains) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The command that continues an interrupted run: the one that was typed,
    /// minus `--no-resume` (which would throw the checkpoint away).
    static func resumeCommand(arguments: [String]) -> String {
        arguments.filter { $0 != "--no-resume" }.map(shellQuoted).joined(separator: " ")
    }

    /// What to tell the user after an interrupted run. `nil` when the run was
    /// not interrupted, or the signal arrived too late to change anything (a
    /// complete report that passed integrity is just a complete report).
    static func interruptionSummary(
        report: RunReport, stop: RunStopRequest?, checkpointURL: URL, checkpointed: Bool, arguments: [String]
    ) -> String? {
        guard let stop, stop.isStopRequested, report.interruption != nil || !report.baseline.passed else { return nil }
        let resumable = !checkpointURL.lastPathComponent.hasSuffix("-unfingerprinted.jsonl")
        var lines: [String] = []
        if let interruption = report.interruption {
            lines.append(
                "Interrupted (\(interruption.signal)): \(interruption.completedMutants) of \(interruption.plannedMutants) "
                    + "mutants have a result. This report is PARTIAL: it has no score and is not a trustworthy measurement."
            )
        } else {
            lines.append("Interrupted (\(stop.signalName ?? "signal")) before the baseline finished; nothing was recorded.")
        }
        if !checkpointed {
            // Schemata keeps no per-mutant checkpoint: what finished is in this report and nowhere else.
            if report.interruption != nil {
                lines.append("Mutants that finished are in this report; nothing is saved for resume. Run the command again to start over.")
            }
        } else if resumable {
            lines.append("Finished mutants are saved in \(checkpointURL.path).")
            lines.append("Resume with: \(resumeCommand(arguments: arguments))")
            lines.append(
                "Resuming needs the same project files (untracked ones included, such as a log redirected into the project), "
                    + "configuration and toolchain; if any differ, the run says what changed and starts over."
            )
        } else {
            lines.append("This run could not fingerprint its inputs, so its results are not saved for resume.")
        }
        return lines.joined(separator: "\n")
    }
}
