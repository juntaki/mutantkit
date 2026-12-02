import Foundation

/// Writes a rewritten source (a mutation, a lowered schemata unit) so an incremental build cannot take it for the
/// version it compiled before.
///
/// The Swift driver skips a source whose modification time equals the one it recorded at the previous build, and on
/// Linux it compares whole seconds: a mutant written in the same second as the previous one in a reused build tree
/// was not recompiled, and its tests ran against the previous mutant's product. So the written file gets a whole-second
/// modification time strictly later than the one it had before the write and than every earlier time given to this
/// path. A pristine file always carries its staged copy's time (`WorkspaceManager` preserves it on every copy), which
/// is earlier than every stamp given to that path, so every version of a file a build can see has a distinct second.
public enum SourceRewrite {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var lastStamp: [String: Int64] = [:]

    public static func write(_ contents: Data, to url: URL, now: Date = Date()) throws {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let previous = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        try contents.write(to: url, options: .atomic)
        let stamp = nextStamp(for: path, previous: previous, now: now)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: TimeInterval(stamp))], ofItemAtPath: path
        )
    }

    static func nextStamp(for path: String, previous: Date?, now: Date) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        var stamp = Int64(now.timeIntervalSince1970.rounded(.down))
        if let previous { stamp = max(stamp, Int64(previous.timeIntervalSince1970.rounded(.down)) + 1) }
        if let last = lastStamp[path] { stamp = max(stamp, last + 1) }
        lastStamp[path] = stamp
        return stamp
    }
}
