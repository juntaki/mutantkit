import Foundation
import MutationModel

/// The unmutated build products, kept for the whole run so a kill's baseline
/// control can run them, plus a memo of the control runs made so far.
///
/// A control is the same tests, the same selection, run on the unmutated build
/// in a fresh clone of these products. Because the products and the selection
/// fully determine what runs, two kills with the same selection share one
/// control run: with whole-suite runs that is one extra execution per run, not
/// one per kill. The trade-off is that the control is not adjacent in time to
/// each kill's retest, so a fault that appears and disappears between the two
/// is not seen by it; a fault that is deterministic for the environment, which
/// is what a same-artifact retest cannot rule out, is.
///
/// Only established when `retestKilledMutants` is on; with it off nothing here
/// exists and no extra work is done.
actor BaselineControlSource {
    /// The retained clone, destroyed by `teardown()`. It already has the shape
    /// the adapter needs (see `WorkspaceManager.cloneProductsForConfirmationRetest`:
    /// nested under the products' scratch-relative path for SwiftPM, flat
    /// otherwise), so every control run copies it as it is, whatever layout
    /// the toolchain gave the products.
    nonisolated let retained: URL
    nonisolated let workspaces: WorkspaceManager
    nonisolated let artifact: BuildArtifact
    nonisolated let memo = BaselineControlMemo()
    /// The sandbox the baseline was compiled in, kept alive until `teardown()`.
    /// The retained products are a copy, but the binaries in them still carry
    /// that sandbox's absolute paths (`#filePath`), which tests use to find
    /// fixtures and golden files; a control run must see them exist, as the
    /// baseline and every mutant's retest did.
    private var originSandbox: Sandbox?

    private init(retained: URL, workspaces: WorkspaceManager, artifact: BuildArtifact) {
        self.retained = retained
        self.workspaces = workspaces
        self.artifact = artifact
    }

    /// Clones the baseline's just-built, not-yet-tested products, or returns
    /// `nil` when no control is needed (`retestKilledMutants` is off, no `workspaces`)
    /// or the products cannot be cloned (the control is then simply unavailable
    /// and kills stay unconfirmed; nothing else is affected).
    ///
    /// Called right after the baseline build, before the baseline test run:
    /// that run may instrument the products, and the control must run the same
    /// uninstrumented products a mutant's retest does.
    static func establish(
        _ execution: ExecutionSettings, from artifact: BuildArtifact, workspaces: WorkspaceManager?, test: any TestAdapter
    ) async -> BaselineControlSource? {
        guard execution.retestKilledMutants, let workspaces else { return nil }
        do {
            let retained = try await workspaces.cloneProductsForConfirmationRetest(
                from: artifact.productsDirectory, id: "baseline-control", for: test
            )
            return BaselineControlSource(retained: retained, workspaces: workspaces, artifact: artifact)
        } catch {
            return nil
        }
    }

    /// Takes over the baseline's compilation sandbox from its creator, who
    /// must then not destroy it: `teardown()` does.
    func adoptOrigin(_ sandbox: Sandbox) {
        originSandbox = sandbox
    }

    /// Whether `teardown()` still has the origin sandbox to remove.
    var originSandboxPath: URL? { originSandbox?.containerRoot }

    func teardown() async {
        try? await workspaces.destroyProductsClone(at: retained)
        if let origin = originSandbox {
            originSandbox = nil
            try? await workspaces.destroySandbox(origin)
        }
    }

    /// Hands `sandbox` to `control` when there is one, otherwise destroys it.
    static func retainOrDestroy(
        _ sandbox: Sandbox, control: BaselineControlSource?, workspaces: WorkspaceManager
    ) async {
        if let control {
            await control.adoptOrigin(sandbox)
        } else {
            try? await workspaces.destroySandbox(sandbox)
        }
    }

    /// Runs `body`, then disposes of `source` whether it returned or threw.
    static func disposing<T>(_ source: BaselineControlSource?, _ body: () async throws -> T) async throws -> T {
        do {
            let value = try await body()
            await source?.teardown()
            return value
        } catch {
            await source?.teardown()
            throw error
        }
    }
}

/// One control run per key, shared by every caller that asks for the same key
/// while or after it runs.
///
/// A control that could not be established for a transient reason (it timed
/// out, hit an infrastructure failure, or produced no per-test summary) is not
/// kept for the rest of the run: the next request for that key runs it again,
/// up to `maximumAttempts` runs per key, after which the last observation
/// stands. Callers already waiting on a run all receive its result. A retry
/// can only let a later kill be confirmed by a control that now ran cleanly;
/// no earlier result is revisited, and a control never turns a non-kill into a
/// kill, so a kill can still only be lost, never gained, through it.
actor BaselineControlMemo {
    static let maximumAttempts = 3

    private struct Finished: Sendable {
        let observation: BaselineControlObservation
        let cancelled: Bool
    }

    private var runs: [String: Task<Finished, Never>] = [:]
    private var attempts: [String: Int] = [:]
    private var started = 0

    /// How many control runs were started, including bounded retries, not counting cancelled ones.
    var startedCount: Int { started }

    /// Cancelling any caller waiting on a run cancels that run. A cancelled run
    /// says nothing about the build, so it is neither kept nor counted: its
    /// cancelled callers get `nil`, and any other caller runs the control again.
    func observation(
        key: String, produce: @escaping @Sendable () async -> BaselineControlObservation
    ) async -> BaselineControlObservation? {
        while true {
            let task = runs[key] ?? start(key: key, produce: produce)
            let finished = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            if !finished.cancelled { return finished.observation }
            if Task.isCancelled { return nil }
        }
    }

    private func start(
        key: String, produce: @escaping @Sendable () async -> BaselineControlObservation
    ) -> Task<Finished, Never> {
        attempts[key, default: 0] += 1
        started += 1
        // The task settles its own entry, so no caller ever finds a finished run that should not be kept.
        let task = Task {
            let observation = await produce()
            let cancelled = Task.isCancelled
            if cancelled {
                runs[key] = nil
                attempts[key, default: 0] -= 1
                started -= 1
            } else if observation.isTransientlyNotEstablished, attempts[key, default: 0] < Self.maximumAttempts {
                runs[key] = nil
            }
            return Finished(observation: observation, cancelled: cancelled)
        }
        runs[key] = task
        return task
    }
}

extension BaselineControlObservation {
    /// A control whose outcome says nothing about the tests or the build and
    /// may differ on another run: no verdict (timeout, infrastructure failure)
    /// or a pass with no per-test summary. A crash or a failing run is a
    /// result, not a transient, and is kept.
    var isTransientlyNotEstablished: Bool {
        switch run.status {
        case .timedOut, .infrastructureFailure:
            return true
        case .passed:
            return (run.summary?.total ?? 0) == 0
        case .failed, .crashed:
            return false
        }
    }
}
