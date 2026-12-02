import Foundation

/// The one place MutantKit writes human-facing diagnostics to standard
/// error. Every `warning`/`error` carries the same lowercase prefix, so a
/// reader (or a log grep) can tell severities apart; `note` is an
/// unprefixed line for messages that are statements or instructions
/// rather than warnings. `write` passes already-formatted text through
/// unchanged for the sinks that compose their own lines (progress
/// rendering, injected `report`/`emit` defaults).
///
/// A guard test (`StderrDiagnosticsWriterGuardTests`) keeps raw
/// `FileHandle.standardError.write` out of `Sources/` outside this file.
public enum StderrDiagnostics {
    public enum Severity { case warning, error, note }

    /// The exact bytes `warning`/`error`/`note` write. Pure, for tests.
    static func formatted(_ severity: Severity, _ message: String) -> String {
        switch severity {
        case .warning: "warning: \(message)\n"
        case .error: "error: \(message)\n"
        case .note: "\(message)\n"
        }
    }

    /// `warning: <message>` + newline.
    public static func warning(_ message: String) { write(formatted(.warning, message)) }

    /// `error: <message>` + newline.
    public static func error(_ message: String) { write(formatted(.error, message)) }

    /// `<message>` + newline, no prefix.
    public static func note(_ message: String) { write(formatted(.note, message)) }

    /// `text` exactly as given (no prefix, no newline added).
    public static func write(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}
