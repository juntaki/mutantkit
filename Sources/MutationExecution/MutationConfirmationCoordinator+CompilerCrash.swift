import MutationModel
import SwiftFrontend

extension MutationConfirmationCoordinator {
    /// What the independent rebuild of a crashed mutant did.
    struct CompilerCrashRebuild: Sendable {
        /// The rebuild as it ran; `nil` when no build command ran or came back.
        let observation: CompilerCrashBuildObservation?
        /// Why it did not reproduce the first crash, for the diagnosis; `nil` when it did.
        let shortfall: String?
    }

    /// Rebuilds a mutant whose first build ended in a compiler crash, from scratch in a sandbox
    /// independent of the one the crash was observed in.
    ///
    /// The crash is reproduced only when the confirming build is a compiler-crash candidate (the compiler
    /// process died with no diagnostic and no environment marker) whose signature, the signal, what the
    /// compiler was processing and its top frames, equals `signature`. Anything else carries what the second
    /// attempt actually did, and the caller keeps the first failure as an infrastructure failure. This never
    /// decides a verdict; the verifier does, from the observations the caller records.
    func confirmCompilerCrash(_ point: MutationPoint, matching signature: CompilerCrashSignature) async -> CompilerCrashRebuild {
        let sandbox: Sandbox
        do {
            sandbox = try await workspaces.createSandbox(id: "\(point.id.rawValue)-compiler-crash-confirm")
        } catch {
            return CompilerCrashRebuild(observation: nil, shortfall: "the confirming sandbox could not be created: \(error)")
        }
        let result = await rebuild(point, matching: signature, in: sandbox)
        try? await workspaces.destroySandbox(sandbox)
        return result
    }

    private func rebuild(
        _ point: MutationPoint, matching signature: CompilerCrashSignature, in sandbox: Sandbox
    ) async -> CompilerCrashRebuild {
        let applied: AppliedMutation
        do {
            let sourceURL = try workspaces.resolveSourceURL(in: sandbox, relativePath: point.file)
            applied = try MutationApplication.applyInPlace(point, fileAt: sourceURL)
        } catch {
            return CompilerCrashRebuild(observation: nil, shortfall: "the mutation could not be applied in the confirming sandbox: \(error)")
        }
        func observed(_ command: CommandRecord, _ signature: CompilerCrashSignature?) -> CompilerCrashBuildObservation {
            CompilerCrashBuildObservation(command: command, sourceHash: applied.evidence.sourceAfterHash, signature: signature)
        }

        do {
            let artifact = try await build.buildMutant(applied, in: sandbox.workspaceRoot)
            return CompilerCrashRebuild(observation: observed(artifact.command, nil), shortfall: "the confirming build succeeded")
        } catch let failure as BuildFailure {
            guard failure.kind == .infrastructure, failure.isCompilerCrashCandidate, let confirming = failure.compilerCrashSignature else {
                return CompilerCrashRebuild(
                    observation: observed(failure.command, nil),
                    shortfall: "the confirming build failed without an identifiable compiler crash: \(failure.diagnosis)"
                )
            }
            return CompilerCrashRebuild(
                observation: observed(failure.command, confirming),
                shortfall: confirming == signature ? nil : "the confirming build crashed the compiler differently (\(confirming.signal))"
            )
        } catch {
            return CompilerCrashRebuild(observation: nil, shortfall: "the confirming build could not be run: \(error)")
        }
    }
}
