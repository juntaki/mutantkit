import Foundation
import MutationModel

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The closure as a cache identity.
///
/// `digest` describes what is copied. A symbolic link is copied as its link
/// text, so a link can make the sandbox read bytes `digest` does not cover:
/// an absolute one reads the original filesystem, and a relative one that
/// climbs out of the copied layout reads whatever surrounds the sandbox.
public extension SandboxInputClosure {
    /// `digest`, leaving out the project entries at `excludingProjectRelativePaths`
    /// (and anything below a directory named there): files that are copied into
    /// every sandbox but that the caller has decided cannot affect what a
    /// cache or checkpoint holds (the configuration file, the plan file).
    /// Adds the content of every file an absolute link points at.
    ///
    /// Throws when what a link reads cannot be proven: a relative link leaving
    /// the layout, or an absolute one whose target cannot be read or is not a
    /// regular file (a directory is never walked).
    func digest(excludingProjectRelativePaths: Set<String>) throws -> String {
        var referents: [String] = []
        let foldedLinks = Set(roots.flatMap { root in
            root.entries.filter { $0.kind == .symbolicLink }
                .map { Self.containerPath($0.relativePath, in: root).lowercased() }
        })
        for (index, root) in roots.enumerated() {
            for entry in root.entries where entry.kind == .symbolicLink {
                if index == 0, Self.isExcluded(entry.relativePath, by: excludingProjectRelativePaths) { continue }
                let source = root.sourceRoot.appendingPathComponent(entry.relativePath).path
                let target = entry.linkTarget ?? ""
                if target.hasPrefix("/") {
                    let referent = try Self.referent(atAbsolute: target, link: source)
                    referents.append("\(index)|\(entry.relativePath.utf8.count):\(entry.relativePath)|\(referent)")
                } else if leavesLayout(Self.containerPath(entry.relativePath, in: root), foldedLinks: foldedLinks) {
                    throw SandboxInputClosureError.unreadable(
                        path: source, reason: "it is a relative link to somewhere outside what the sandbox copies"
                    )
                }
            }
        }
        let copied = Self.digest(excludes: excludes, roots: roots, excludingProjectRelativePaths: excludingProjectRelativePaths)
        return ContentHash.of(([copied] + referents).joined(separator: "\n"))
    }

    /// Whether resolving `path` (container-relative) inside a sandbox climbs
    /// above the container. Follows the captured relative links the way the
    /// filesystem would, so `..` after a linked directory is not read
    /// lexically. An absolute link ends the walk (it is accounted for as its
    /// own entry), and so does a loop, which reads nothing. A name that matches
    /// a link only when case is ignored counts as leaving: whether the sandbox
    /// follows it depends on the volume.
    private func leavesLayout(_ path: String, foldedLinks: Set<String>) -> Bool {
        var position: [Substring] = []
        var pending = ArraySlice(path.split(separator: "/"))
        var followed = 0
        while let component = pending.popFirst() {
            if component == "." { continue }
            if component == ".." {
                if position.popLast() == nil { return true }
                continue
            }
            position.append(component)
            let reached = position.joined(separator: "/")
            guard let target = linkTarget(atContainerPath: reached) else {
                if foldedLinks.contains(reached.lowercased()) { return true }
                continue
            }
            followed += 1
            if target.hasPrefix("/") || followed > 40 { return false }
            position.removeLast()
            pending = ArraySlice(target.split(separator: "/") + pending)
        }
        return false
    }

    private static func containerPath(_ relativePath: String, in root: Root) -> String {
        root.containerRelativePath.isEmpty ? relativePath : root.containerRelativePath + "/" + relativePath
    }

    private func linkTarget(atContainerPath path: String) -> String? {
        for root in roots {
            let prefix = Self.containerPath("", in: root)
            if path.hasPrefix(prefix), let entry = root.entry(at: String(path.dropFirst(prefix.count))) {
                return entry.linkTarget
            }
        }
        return nil
    }

    private static func referent(atAbsolute target: String, link: String) throws -> String {
        var info = stat()
        guard stat(target, &info) == 0 else {
            let failure = errno
            if failure == ENOENT || failure == ENOTDIR { return "missing" }
            throw SandboxInputClosureError.unreadable(path: link, reason: String(cString: strerror(failure)))
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw SandboxInputClosureError.unreadable(path: link, reason: "it is an absolute link to something other than a file")
        }
        return try hash(of: URL(fileURLWithPath: target).resolvingSymlinksInPath())
    }
}
