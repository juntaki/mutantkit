import Foundation

/// One build of a mutant whose compiler crash is being confirmed, as the verifier needs to see it: the command
/// that ran (with its exit status and the sandbox it ran in), the hash of the mutated source it compiled, and
/// the crash signature taken from that build's own output.
public struct CompilerCrashBuildObservation: Codable, Equatable, Sendable {
    public let command: CommandRecord
    public let sourceHash: String
    /// `nil` when this build did not end in an identifiable compiler crash.
    public let signature: CompilerCrashSignature?

    public init(command: CommandRecord, sourceHash: String, signature: CompilerCrashSignature?) {
        self.command = command
        self.sourceHash = sourceHash
        self.signature = signature
    }

    /// The build ended with a recorded non-zero exit status. A missing status is not read as one.
    var exitedNonZero: Bool {
        guard let exitCode = command.exitCode else { return false }
        return exitCode != 0
    }
}

/// The primary crashed build and the independent rebuild in a fresh sandbox, whatever the rebuild did. The
/// verifier accepts `.confirmedCompilerCrash` only when this record shows the same crash twice, never on the
/// build kind the runner assigned.
public struct CompilerCrashConfirmation: Codable, Equatable, Sendable {
    public let primary: CompilerCrashBuildObservation
    public let confirming: CompilerCrashBuildObservation

    public init(primary: CompilerCrashBuildObservation, confirming: CompilerCrashBuildObservation) {
        self.primary = primary
        self.confirming = confirming
    }

    /// Why this record cannot establish a repeated crash, or `nil` when it does: the primary is the build the
    /// outcome reports, both builds compiled the mutated source and failed with a recorded non-zero exit, the
    /// rebuild ran somewhere other than the primary build, and the two crashes have the same signature.
    func problem(primaryCommand: CommandRecord?, mutatedSourceHash: String) -> String? {
        guard primaryCommand == primary.command else {
            return "the recorded primary crash is not the build this outcome reports"
        }
        guard primary.sourceHash == mutatedSourceHash, confirming.sourceHash == mutatedSourceHash else {
            return "a crashed build did not compile this mutant's source"
        }
        guard primary.exitedNonZero, confirming.exitedNonZero else {
            return "a crashed build has no recorded non-zero exit status"
        }
        guard primary.command.workingDirectory != confirming.command.workingDirectory else {
            return "the confirming build did not run in a sandbox of its own"
        }
        guard let signature = primary.signature, signature == confirming.signature else {
            return "the two builds did not crash the same way"
        }
        return nil
    }
}
