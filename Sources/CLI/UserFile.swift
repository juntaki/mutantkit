import Foundation

/// A file a person named on the command line (`--report`, `--plan`,
/// `--config`, a rules file, ...) that could not be used, worded for them:
/// it names the path and what the file was supposed to be, and says how to
/// get a usable one, instead of surfacing a Foundation or Codable description.
struct UserFileError: Error, CustomStringConvertible, LocalizedError {
    /// What the file is called in the message ("report", "plan", "configuration").
    let path: String
    let role: String
    /// How to get a usable file; appended to the missing and wrong-format messages.
    let remedy: String
    let underlying: Error
    /// What a file of this kind looks like, used when its contents cannot be decoded.
    var expected = "JSON"

    var description: String {
        let hint = remedy.isEmpty ? "" : " \(remedy)"
        if let cocoa = underlying as? CocoaError, cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile {
            return "No \(role) at \(path).\(hint)"
        }
        if underlying is DecodingError {
            return "\(path) is not a MutantKit \(role) (it is not the \(expected)).\(hint)"
        }
        if underlying is UserFileIsDirectory {
            return "\(path) is a directory, not a \(role).\(hint)"
        }
        if underlying is CocoaError {
            return "Could not read the \(role) at \(path): \(underlying.localizedDescription)"
        }
        // A well-formed file this build rejects (e.g. an unsupported schema
        // version) already carries a specific, actionable message.
        return "\(underlying)"
    }

    var errorDescription: String? { description }
}

struct UserFileIsDirectory: Error {}

/// The one place the CLI reads a path a person typed. `UserFileLoaderGuardTests`
/// fails when another CLI source reads a file without going through here
/// (or being listed, with a reason, as not user-supplied).
enum UserFile {
    static func data(at path: String, role: String, remedy: String, expected: String = "JSON") throws -> Data {
        do {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                throw UserFileIsDirectory()
            }
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw UserFileError(path: path, role: role, remedy: remedy, underlying: error, expected: expected)
        }
    }

    static func text(at path: String, role: String, remedy: String) throws -> String {
        let bytes = try data(at: path, role: role, remedy: remedy)
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw UserFileError(
                path: path, role: role, remedy: remedy,
                underlying: CocoaError(.fileReadInapplicableStringEncoding)
            )
        }
        return text
    }

    /// Reads and decodes. A `DecodingError` becomes the "is not a ..." message;
    /// any other error from `decode` (an unsupported schema version, a failed
    /// integrity check) is rethrown as is, because it is already specific.
    static func decoded<T>(
        at path: String, role: String, remedy: String, expected: String = "JSON",
        _ decode: (Data) throws -> T
    ) throws -> T {
        let bytes = try data(at: path, role: role, remedy: remedy, expected: expected)
        do {
            return try decode(bytes)
        } catch let error as DecodingError {
            throw UserFileError(path: path, role: role, remedy: remedy, underlying: error, expected: expected)
        }
    }
}
