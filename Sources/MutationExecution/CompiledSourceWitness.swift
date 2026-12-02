import Foundation
import MutationModel
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Proof that a build compiled one source file, for a build in a tree an earlier build already compiled in.
///
/// A product that differs from the baseline's does not show which source it was compiled from: an incremental build
/// that skipped the mutated file still links the previous mutant's object, and that product differs from the baseline
/// too. The Swift driver names every compile's per-file outputs in an output file map (SwiftPM's
/// `output-file-map.json`, Xcode's and swift-build's `<Target>-OutputFileMap.json`), and the frontend writes the
/// file's dependency and diagnostics outputs on every compile of it — even when the object comes out byte-identical
/// and is left untouched, as for an equivalent mutant. So the file was compiled in a build when, for every map that
/// lists it, one of those outputs was written during the build.
public enum CompiledSourceWitness {
    /// The per-file outputs a compile of the file writes: its dependency and diagnostics files, and its object.
    static let outputKinds = ["dependencies", "diagnostics", "object"]

    /// Signatures of the source's per-file outputs, keyed by output path; `nil` for an output not on disk.
    public struct Snapshot: Sendable, Equatable {
        let outputs: [String: Signature?]
    }

    struct Signature: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
    }

    /// The source's outputs as they are now. Taken before the build; empty when nothing has compiled it yet.
    public static func observe(source: URL, buildRoot: URL) -> Snapshot {
        Snapshot(outputs: currentLookup(source: source, buildRoot: buildRoot).compiles.reduce(into: [:]) { result, compile in
            for output in compile { result[output] = signature(of: output) }
        })
    }

    /// What a build that ran since a snapshot did with one source.
    public enum Finding: Sendable, Equatable {
        /// Every compile of the file the output file maps name wrote at least one of its outputs.
        case compiled
        /// A map names the file and one of its compiles wrote nothing, or no map exists to tell, or a map lists a
        /// file of that name (any case) that does not resolve to it.
        case notCompiled
        /// Maps exist and none lists a file of that name: no target this build compiles holds it, so its product
        /// cannot contain the mutation either way (the product-hash comparison reports that).
        case notInBuild
    }

    public static func finding(source: URL, buildRoot: URL, since before: Snapshot) -> Finding {
        let lookup = currentLookup(source: source, buildRoot: buildRoot)
        guard !lookup.compiles.isEmpty else { return lookup.mapCount > 0 && !lookup.nameListed ? .notInBuild : .notCompiled }
        let allWrote = lookup.compiles.allSatisfy { outputs in
            outputs.contains { output in
                guard let now = signature(of: output) else { return false }
                return before.outputs[output] ?? nil != now
            }
        }
        return allWrote ? .compiled : .notCompiled
    }

    /// Throws an infrastructure `BuildFailure` when the build is not shown to have compiled `source` although a
    /// target it builds holds it: that product is not this mutant's, whatever its hash.
    public static func requireCompiled(
        source: URL, buildRoot: URL, since before: Snapshot, command: CommandRecord
    ) throws {
        guard finding(source: source, buildRoot: buildRoot, since: before) == .notCompiled else { return }
        throw BuildFailure(
            kind: .infrastructure,
            diagnosis: """
            The build did not compile the mutated file \(source.lastPathComponent): no output the compiler writes for \
            it changed, so the product cannot be attributed to this mutant.
            """,
            command: command, output: ""
        )
    }

    /// For each output file map under `buildRoot` that lists `source`, the paths of that compile's per-file outputs,
    /// and how many maps there are. The maps found by the last walk of `buildRoot` are tried first; the tree is walked
    /// again when none lists the file.
    struct Lookup {
        let compiles: [[String]]
        let mapCount: Int
        let nameListed: Bool
    }

    static func currentLookup(source: URL, buildRoot: URL) -> Lookup {
        let root = canonicalPath(buildRoot.path)
        if let cached = mapCache.withLock({ $0[root] }) {
            let found = outputs(of: source, in: cached)
            if !found.compiles.isEmpty { return Lookup(compiles: found.compiles, mapCount: cached.count, nameListed: true) }
        }
        let maps = outputFileMaps(under: buildRoot)
        mapCache.withLock { $0[root] = maps }
        let found = outputs(of: source, in: maps)
        return Lookup(compiles: found.compiles, mapCount: maps.count, nameListed: found.nameListed)
    }

    private static let mapCache = LockedMaps()

    private final class LockedMaps: @unchecked Sendable {
        private let lock = NSLock()
        private var maps: [String: [URL]] = [:]

        func withLock<T>(_ body: (inout [String: [URL]]) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&maps)
        }
    }

    /// The per-file outputs of every compile the maps list for `source`, and whether any map lists a file of the
    /// same name in any case: a listed name that does not resolve to `source` must not read as "not in the build".
    static func outputs(of source: URL, in maps: [URL]) -> (compiles: [[String]], nameListed: Bool) {
        let wanted = canonicalPath(source.path)
        let name = source.lastPathComponent.lowercased()
        var nameListed = false
        let compiles = maps.compactMap { map -> [String]? in
            guard let data = FileManager.default.contents(atPath: map.path),
                  let entries = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            for (key, value) in entries where !key.isEmpty && (key as NSString).lastPathComponent.lowercased() == name {
                nameListed = true
                guard canonicalPath(key) == wanted, let outputs = value as? [String: Any] else { continue }
                let paths = outputKinds.compactMap { outputs[$0] as? String }
                return paths.isEmpty ? nil : paths
            }
            return nil
        }
        return (compiles, nameListed)
    }

    /// Directories under a build root that never hold an output file map: package checkouts, module caches, index
    /// stores and built bundles. Skipping them keeps the walk to the intermediates.
    static let skippedDirectoryNames: Set<String> = [
        "checkouts", "repositories", "artifacts", "ModuleCache", "SwiftExplicitPrecompiledModules", "index",
        "Index.noindex", "Logs", "SourcePackages", "Products", "plugins", "prebuilts"
    ]
    static let skippedDirectoryExtensions: Set<String> = [
        "swiftmodule", "xctest", "app", "framework", "dSYM", "bundle", "xcresult", "o"
    ]

    static func outputFileMaps(under root: URL) -> [URL] {
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return [] }
        var maps: [URL] = []
        var seen: Set<String> = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                walker.skipDescendants()
                continue
            }
            if values?.isDirectory == true {
                if skippedDirectoryNames.contains(url.lastPathComponent)
                    || skippedDirectoryExtensions.contains(url.pathExtension) {
                    walker.skipDescendants()
                }
                continue
            }
            let name = url.lastPathComponent
            guard name == "output-file-map.json" || name.hasSuffix("-OutputFileMap.json") else { continue }
            if seen.insert(canonicalPath(url.path)).inserted { maps.append(url) }
        }
        return maps
    }

    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func signature(of path: String) -> Signature? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
            let time = info.st_mtimespec
        #else
            let time = info.st_mtim
        #endif
        return Signature(
            device: UInt64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
            seconds: Int(time.tv_sec), nanoseconds: Int(time.tv_nsec)
        )
    }
}
