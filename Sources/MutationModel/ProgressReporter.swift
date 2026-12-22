import Foundation

/// Reports "N/total" progress to stderr as mutants finish. An actor, not a
/// lock — like `OperationalIssueLog`, completions come from the same
/// concurrent task group that runs `MutationRunner.finalize` for each
/// mutation, so recording a completion has to be safe to call concurrently.
///
/// A long real-project run (hundreds of mutants, each its own build/test
/// cycle) previously gave a human watching it no signal beyond silence
/// until the final report — this exists so "is it stuck or just slow" has
/// an answer without reaching for `wc -l` on the checkpoint file.
public actor ProgressReporter {
    private let total: Int
    private let label: String
    private let startedAt: Date
    private var completed = 0
    /// When the first unit finished. The ETA rate is measured from here, not from `startedAt`, so fixed up-front cost
    /// (baseline, first build) is not multiplied by the number of units left.
    private var firstCompletionAt: Date?
    private let interactive: Bool
    private var tally = OutcomeTally()
    private var lineIsOpen = false
    /// A phase with few, long units (the isolated fallbacks of a hybrid run: one build each, many minutes) also says
    /// when each unit starts and finishes, and repeats what is running while nothing else is written.
    private let announcesStarts: Bool
    private let heartbeatSeconds: Double
    private var inFlight: [String: Date] = [:]
    private var lastWriteAt: Date
    private var heartbeatTask: Task<Void, Never>?

    /// What the finished mutants so far turned out to be, in the buckets a
    /// person watching a run cares about. `other` is everything else
    /// (no coverage, infrastructure failures...) so the parts always add up.
    struct OutcomeTally: Equatable {
        var killed = 0
        var survived = 0
        var unviable = 0
        var unstable = 0
        var notMaterialized = 0
        var other = 0

        var total: Int { killed + survived + unviable + unstable + notMaterialized + other }

        mutating func add(_ outcome: MutationOutcome) {
            switch outcome {
            case .killedByAssertion, .killedByCrash, .verifiedTimeout: killed += 1
            case .survived: survived += 1
            case .unviable: unviable += 1
            case .flaky, .timedOut: unstable += 1
            case .notMaterialized: notMaterialized += 1
            default: other += 1
            }
        }

        var description: String? {
            guard total > 0 else { return nil }
            var parts = ["killed \(killed)", "survived \(survived)"]
            if unviable > 0 { parts.append("unviable \(unviable)") }
            if unstable > 0 { parts.append("unstable \(unstable)") }
            if notMaterialized > 0 { parts.append("not materialized \(notMaterialized)") }
            if other > 0 { parts.append("other \(other)") }
            return parts.joined(separator: ", ")
        }
    }

    /// - Parameter label: what is being counted, when that is not obvious
    ///   from context. A run reports more than one kind of progress — the
    ///   per-test coverage pass counts tests, the schemata backend counts
    ///   embedded mutants, the isolated backend counts mutants — and two unlabelled
    ///   `[12/50]` streams interleaved on one terminal cannot be told apart.
    ///
    /// - Parameter interactive: whether stderr is a terminal. A terminal gets
    ///   one line rewritten in place; anything else (CI logs, files, pipes)
    ///   gets one plain line per completion, which stays greppable.
    public init(
        total: Int, label: String = "", startedAt: Date = Date(), interactive: Bool = isatty(STDERR_FILENO) != 0,
        announcesStarts: Bool = false, heartbeatSeconds: Double = ToolBudgets.progressHeartbeatSeconds
    ) {
        self.total = total
        self.label = label
        self.startedAt = startedAt
        self.interactive = interactive
        self.announcesStarts = announcesStarts
        self.heartbeatSeconds = heartbeatSeconds
        lastWriteAt = startedAt
    }

    /// How many completions have been recorded so far.
    public var completedCount: Int { completed }

    /// - Parameter outcome: the finished mutant's outcome, when it is a
    ///   mutant (the coverage and chunk counters have none), for the
    ///   killed/survived/... breakdown.
    public func recordCompletion(outcome: MutationOutcome? = nil, id: String? = nil, now: Date = Date()) {
        completed += 1
        if firstCompletionAt == nil { firstCompletionAt = now }
        if let outcome { tally.add(outcome) }
        if let id, let began = inFlight.removeValue(forKey: id) {
            emit("\(prefix)finished \(id) in \(Self.formatDuration(now.timeIntervalSince(began)))\n", now: now)
            if inFlight.isEmpty { stopHeartbeat() }
        }
        guard let line = line(now: now) else { return }
        StderrDiagnostics.write(Self.rendered(line, interactive: interactive, final: completed >= total))
        lastWriteAt = now
        lineIsOpen = interactive && completed < total
    }

    /// A unit of work (`id`) began. Only a reporter that `announcesStarts` says anything.
    public func started(_ id: String, now: Date = Date()) {
        guard announcesStarts else { return }
        inFlight[id] = now
        emit("\(prefix)started \(id) (\(inFlight.count) running)\n", now: now)
        if heartbeatTask == nil {
            let interval = heartbeatSeconds
            heartbeatTask = Task { [weak self] in
                var wait = interval
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(max(0.01, wait) * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    wait = await self.heartbeat()
                }
            }
        }
    }

    /// Repeats what is running when nothing was written for a heartbeat interval.
    /// Returns how long to wait before the next one: a full interval after the last line written.
    @discardableResult
    func heartbeat(now: Date = Date()) -> Double {
        if now.timeIntervalSince(lastWriteAt) >= heartbeatSeconds * 0.9, let text = heartbeatLine(now: now) {
            emit(text, now: now)
        }
        return max(0.01, lastWriteAt.addingTimeInterval(heartbeatSeconds).timeIntervalSince(now))
    }

    /// The heartbeat text, or `nil` when nothing is running. Pure apart from reading state, for testing.
    func heartbeatLine(now: Date) -> String? {
        guard !inFlight.isEmpty else { return nil }
        let oldest = inFlight.sorted { $0.value < $1.value }.prefix(3)
            .map { "\($0.key) \(Self.formatDuration(now.timeIntervalSince($0.value)))" }
        let more = inFlight.count > oldest.count ? ", +\(inFlight.count - oldest.count) more" : ""
        return "\(prefix)[\(completed)/\(total)] still running \(inFlight.count) — \(oldest.joined(separator: ", "))\(more)\n"
    }

    private var prefix: String { label.isEmpty ? "" : "\(label) " }

    private func emit(_ text: String, now: Date) {
        if lineIsOpen { StderrDiagnostics.note(""); lineIsOpen = false }
        StderrDiagnostics.write(text)
        lastWriteAt = now
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    /// Ends a rewritten-in-place line so whatever prints next starts on a
    /// fresh one. A no-op for plain output and for a line already ended.
    public func finish() {
        stopHeartbeat()
        inFlight.removeAll()
        guard lineIsOpen else { return }
        lineIsOpen = false
        StderrDiagnostics.note("")
    }

    /// The bytes written for one `line`. Pure, for the same reason `line` is.
    static func rendered(_ line: String, interactive: Bool, final: Bool) -> String {
        guard interactive else { return line }
        let body = line.hasSuffix("\n") ? String(line.dropLast()) : line
        return "\r\u{1B}[2K" + body + (final ? "\n" : "")
    }

    /// The line `recordCompletion` writes, or `nil` when there is nothing to
    /// report. Pulled out as a pure function — the same split
    /// `DryRunCommand.passedOutput` makes — so the format, the label and the
    /// ETA arithmetic are directly testable, rather than only observable by
    /// watching a real hours-long run's stderr.
    func line(now: Date) -> String? {
        guard total > 0 else { return nil }

        let elapsed = now.timeIntervalSince(startedAt)
        let percent = Int((Double(completed) / Double(total) * 100).rounded())
        // ETA is the mean time between completions, measured from the first one, times what is left: the cost before
        // the first completion (baseline, first build) is paid once, not per remaining unit. One completion gives no
        // rate yet, so it says "estimating". A rough estimate, not a promise.
        let etaText: String
        if completed >= 2, let first = firstCompletionAt {
            let perUnit = max(0, now.timeIntervalSince(first)) / Double(completed - 1)
            etaText = "~" + Self.formatDuration(perUnit * Double(max(0, total - completed)))
        } else {
            etaText = "estimating"
        }

        let breakdown = tally.description.map { " — \($0)" } ?? ""
        return "\(prefix)[\(completed)/\(total)] \(percent)% — elapsed \(Self.formatDuration(elapsed)), ETA \(etaText)\(breakdown)\n"
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let totalSeconds = max(0, Int(seconds.rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 { return String(format: "%dh%02dm", hours, minutes) }
        if minutes > 0 { return String(format: "%dm%02ds", minutes, secs) }
        return "\(secs)s"
    }
}
